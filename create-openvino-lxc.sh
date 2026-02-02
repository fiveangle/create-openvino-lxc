#!/bin/bash
set -e

# Configuration


HOSTNAME="${1:-openvino-gpu-lxc}"

CTID=$(pvesh get /cluster/nextid)
MEMORY=4096
CORES=4
DISK_SIZE=16
STORAGE="local-zfs"
TEMPLATE="debian-13-standard_13.1-2_amd64.tar.zst"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# Check if running as root
[[ $EUID -ne 0 ]] && error "This script must be run as root"

# Check for Intel GPU
if [[ ! -d /dev/dri ]]; then
    error "No /dev/dri found - Intel GPU not available"
fi

log "Creating OpenVINO LXC container (ID: $CTID, Hostname: $HOSTNAME)"

# Get render and video group IDs from host
RENDER_GID=$(getent group render | cut -d: -f3)
VIDEO_GID=$(getent group video | cut -d: -f3)
log "Host render GID: $RENDER_GID, video GID: $VIDEO_GID"

# Download template if not present
if [[ ! -f "/var/lib/vz/template/cache/$TEMPLATE" ]]; then
    log "Downloading Debian 13 template..."
    pveam download local "$TEMPLATE"
fi

# Create container
log "Creating LXC container..."
pct create "$CTID" "local:vztmpl/$TEMPLATE" \
    --hostname "$HOSTNAME" \
    --memory "$MEMORY" \
    --cores "$CORES" \
    --net0 name=eth0,bridge=vmbr0,ip=dhcp \
    --rootfs "$STORAGE:$DISK_SIZE" \
    --unprivileged 1 \
    --features nesting=1

# Add GPU passthrough configuration
log "Configuring GPU passthrough..."
cat >> "/etc/pve/lxc/$CTID.conf" <<EOF
lxc.cgroup2.devices.allow: c 226:* rwm
lxc.mount.entry: /dev/dri dev/dri none bind,optional,create=dir
lxc.idmap: u 0 100000 65536
lxc.idmap: g 0 100000 $VIDEO_GID
lxc.idmap: g $VIDEO_GID $VIDEO_GID 1
lxc.idmap: g $((VIDEO_GID + 1)) $((100000 + VIDEO_GID + 1)) $((RENDER_GID - VIDEO_GID - 1))
lxc.idmap: g $RENDER_GID $RENDER_GID 1
lxc.idmap: g $((RENDER_GID + 1)) $((100000 + RENDER_GID + 1)) $((65536 - RENDER_GID - 1))
EOF

# Update /etc/subgid if needed
if ! grep -q "root:$RENDER_GID:1" /etc/subgid; then
    log "Adding render GID to /etc/subgid..."
    echo "root:$RENDER_GID:1" >> /etc/subgid
fi
if ! grep -q "root:$VIDEO_GID:1" /etc/subgid; then
    log "Adding video GID to /etc/subgid..."
    echo "root:$VIDEO_GID:1" >> /etc/subgid
fi

# Start container
log "Starting container..."
pct start "$CTID"
sleep 5

# Wait for container to be ready
log "Waiting for container to initialize..."
for i in {1..30}; do
    if pct exec "$CTID" -- test -f /etc/os-release 2>/dev/null; then
        break
    fi
    sleep 1
done

# Configure locale first (before any apt operations that trigger perl warnings)
log "Configuring locale..."
pct exec "$CTID" -- env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -c "
sed -i 's/# en_US.UTF-8/en_US.UTF-8/' /etc/locale.gen
locale-gen en_US.UTF-8 >/dev/null 2>&1
update-locale LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
"

# Configure container
log "Configuring container internals..."
pct exec "$CTID" -- bash -c "
export LANG=en_US.UTF-8
export LC_ALL=en_US.UTF-8
set -e

# Update package lists
apt-get update -qq

# Remap groups to match host GIDs
# First check what GIDs are in use and remap conflicts
for gid in $VIDEO_GID $RENDER_GID; do
    existing=\$(getent group \$gid 2>/dev/null | cut -d: -f1 || true)
    if [[ -n \"\$existing\" ]]; then
        # Find an unused GID
        new_gid=800
        while getent group \$new_gid &>/dev/null; do
            ((new_gid++))
        done
        groupmod -g \$new_gid \"\$existing\" 2>/dev/null || true
    fi
done

# Now set correct GIDs
groupmod -g $VIDEO_GID video 2>/dev/null || groupadd -g $VIDEO_GID video 2>/dev/null || true
groupmod -g $RENDER_GID render 2>/dev/null || groupadd -g $RENDER_GID render 2>/dev/null || true



# Install prerequisites
echo 'Installing prerequisites...'
apt-get install -y -qq wget gpg python3-pip python3-venv clinfo >/dev/null

# Add Intel GPU repository
wget -qO- https://repositories.intel.com/gpu/intel-graphics.key | gpg --dearmor -o /usr/share/keyrings/intel-graphics.gpg
echo 'deb [arch=amd64 signed-by=/usr/share/keyrings/intel-graphics.gpg] https://repositories.intel.com/gpu/ubuntu noble client' > /etc/apt/sources.list.d/intel-gpu.list

# Add OpenVINO repository
wget -qO- https://apt.repos.intel.com/intel-gpg-keys/GPG-PUB-KEY-INTEL-SW-PRODUCTS.PUB | gpg --dearmor -o /usr/share/keyrings/oneapi-archive-keyring.gpg
echo 'deb [signed-by=/usr/share/keyrings/oneapi-archive-keyring.gpg] https://apt.repos.intel.com/openvino/2025 ubuntu24 main' > /etc/apt/sources.list.d/intel-openvino-2025.list

apt-get update -qq

# Install VA-API and media drivers
echo 'Installing VA-API drivers...'
apt-get install -y -qq vainfo intel-media-va-driver-non-free ocl-icd-libopencl1 >/dev/null

# Install OpenVINO system packages
echo 'Installing OpenVINO...'
apt-get install -y -qq openvino >/dev/null

# Download and install legacy Intel compute runtime for pre-Gen12 GPUs (Skylake, etc.)
echo 'Installing Intel legacy compute runtime for older GPUs...'
mkdir -p /tmp/neo && cd /tmp/neo
wget -q https://github.com/intel/intel-graphics-compiler/releases/download/igc-1.0.17537.20/intel-igc-core_1.0.17537.20_amd64.deb
wget -q https://github.com/intel/intel-graphics-compiler/releases/download/igc-1.0.17537.20/intel-igc-opencl_1.0.17537.20_amd64.deb
wget -q https://github.com/intel/compute-runtime/releases/download/24.35.30872.22/intel-opencl-icd-legacy1_24.35.30872.22_amd64.deb
wget -q https://github.com/intel/compute-runtime/releases/download/24.35.30872.22/intel-level-zero-gpu-legacy1_1.3.30872.22_amd64.deb
wget -q https://github.com/intel/compute-runtime/releases/download/24.35.30872.22/libigdgmm12_22.5.0_amd64.deb
dpkg -i *.deb >/dev/null 2>&1 || true
rm -rf /tmp/neo

# Create user for OpenVINO and add root to GPU groups
useradd -m -s /bin/bash ovuser 2>/dev/null || true
usermod -aG render,video ovuser
usermod -aG render,video root



# Setup Python venv with OpenVINO
echo 'Setting up Python environment...'
su - ovuser -c '
python3 -m venv ~/openvino-env
source ~/openvino-env/bin/activate
pip install -q --upgrade pip
pip install -q openvino
'
"

# Verify setup
log "Verifying GPU access..."
GPU_CHECK=$(pct exec "$CTID" -- bash -c "su - ovuser -c 'clinfo -l 2>/dev/null'" 2>/dev/null || echo "FAILED")

if echo "$GPU_CHECK" | grep -q "Intel"; then
    log "OpenCL GPU detected: "
    echo "$GPU_CHECK"
else
    warn "OpenCL GPU not detected. This may indicate:"
    warn "  - Your GPU is newer (Gen12+) and needs standard (non-legacy) drivers"
    warn "  - GPU passthrough configuration issue"
fi

# Verify OpenVINO
log "Verifying OpenVINO..."
OV_CHECK=$(pct exec "$CTID" -- bash -c "su - ovuser -c 'source ~/openvino-env/bin/activate && python3 -c \"import openvino as ov; print(ov.Core().available_devices)\"'" 2>/dev/null || echo "FAILED")

if echo "$OV_CHECK" | grep -q "GPU"; then
    log "OpenVINO GPU acceleration enabled!"
    echo "Available devices: $OV_CHECK"
else
    warn "OpenVINO GPU not detected. CPU inference is still available."
    echo "Available devices: $OV_CHECK"
fi

# Set root password interactively
echo ""
log "Setting root password for container..."
while ! pct exec "$CTID" -- passwd root; do
    warn "Password setting failed. Please try again."
done

echo ""
log "==================================="
log "Container $CTID ($HOSTNAME) created successfully!"
log "==================================="
echo ""
echo "To access the container:"
echo "  pct enter $CTID"
echo ""
echo "To use OpenVINO as ovuser:"
echo "  su - ovuser"
echo "  source ~/openvino-env/bin/activate"
echo "  python3 -c \"import openvino as ov; print(ov.Core().available_devices)\""
echo ""
echo "To use GPU as root (requires login shell for group membership):"
echo "  pct enter $CTID           # then run: clinfo -l"
echo "  # Or from host:"
echo "  pct exec $CTID -- su -l root -c 'clinfo -l'"
echo ""
