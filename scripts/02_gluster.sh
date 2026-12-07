#!/usr/bin/env bash
# 02_gluster.sh - sets up GlusterFS replica-3 storage across the 3 managers
# and mounts the volume on both workers.
#
# On managers (manager-01..03): installs glusterfs-server, formats the second
# 10 GB data disk as XFS, mounts it at /data/brick1, and creates /data/brick1/gv_apps.
# On manager-01: probes peers over Tailscale IPs, creates/starts replica-3
# volume gv_apps, and restricts access with auth.allow to the 5 cluster IPs.
# On workers (worker-01..02): installs glusterfs-client, adds an _netdev fstab
# entry with backup-volfile-servers, and mounts /mnt/gv_apps.
#
# Safe to run again: every step checks current state before changing anything.
#
# Usage:
#   bash scripts/02_gluster.sh
#   BRICK_DISK=/dev/sdb bash scripts/02_gluster.sh   # optional manual disk override
#
# Requirements: Stage 0-1 complete (check.sh preflight green on all 5 VMs).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

VOL_NAME="gv_apps"
MOUNT_BRICK="/data/brick1"
BRICK_DIR="${MOUNT_BRICK}/${VOL_NAME}"
MOUNT_CLIENT="/mnt/gv_apps"
BRICK_DISK="${BRICK_DISK:-}"

# Gluster replica-3 + auth.allow require all 5 real Tailscale IPs
for name in $ALL_NODES; do
  node_ready "$name" || die "$name has no real Tailscale IP in $NODES_FILE yet (finish Stage 0-1 first)"
done

M1_IP="$(node_ip manager-01)"
M2_IP="$(node_ip manager-02)"
M3_IP="$(node_ip manager-03)"
W1_IP="$(node_ip worker-01)"
W2_IP="$(node_ip worker-02)"
ALLOWED_IPS="${M1_IP},${M2_IP},${M3_IP},${W1_IP},${W2_IP}"

# Local helper scripts (different remote names so running on manager-01 never overwrites itself)
L_MGR="/tmp/swarm_gluster_mgr.sh"
L_VOL="/tmp/swarm_gluster_vol.sh"
L_WRK="/tmp/swarm_gluster_wrk.sh"
R_MGR="/tmp/swarm_gluster_mgr.remote.sh"
R_VOL="/tmp/swarm_gluster_vol.remote.sh"
R_WRK="/tmp/swarm_gluster_wrk.remote.sh"

cleanup() {
  rm -f "$L_MGR" "$L_VOL" "$L_WRK"
}
trap cleanup EXIT

# ---------- Helper 1: runs on each manager (disk + brick + glusterd) ----------
cat > "$L_MGR" << 'REMOTE_MGR'
#!/usr/bin/env bash
# usage: swarm_gluster_mgr.remote.sh MOUNT_BRICK BRICK_DIR [BRICK_DISK]
set -eu
set -o pipefail
MOUNT_BRICK="$1"
BRICK_DIR="$2"
BRICK_DISK="${3:-}"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
APT="apt-get -o DPkg::Lock::Timeout=180"
say() { echo "   - $*"; }

# 1) Install GlusterFS server and XFS tools
say "installing glusterfs-server and xfsprogs"
$APT update -qq
$APT install -y -qq glusterfs-server xfsprogs > /dev/null
systemctl enable --now glusterd > /dev/null 2>&1
systemctl is-active --quiet glusterd || { echo "   ! glusterd is not running" >&2; exit 1; }

# 2) Locate, format (XFS), and persistently mount the second disk
find_brick_disk() {
  if [ -n "$BRICK_DISK" ]; then
    [ -b "$BRICK_DISK" ] || { echo "   ! BRICK_DISK '$BRICK_DISK' is not a block device" >&2; return 1; }
    echo "$BRICK_DISK"
    return 0
  fi

  local labeled
  labeled="$(blkid -L gluster-brick1 2>/dev/null | head -n1 || true)"
  if [ -n "$labeled" ]; then
    echo "$labeled"
    return 0
  fi

  local candidates=() d dev kids mounts fs
  while read -r d; do
    [ -n "$d" ] || continue
    dev="/dev/$d"
    kids="$(lsblk -nr -o NAME "$dev" | wc -l)"
    [ "$kids" -eq 1 ] || continue
    mounts="$(lsblk -nr -o MOUNTPOINT "$dev" | grep -v '^$' || true)"
    [ -z "$mounts" ] || continue
    fs="$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)"
    [ -z "$fs" ] || continue
    candidates+=("$dev")
  done < <(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" { print $1 }')

  if [ "${#candidates[@]}" -eq 1 ]; then
    echo "${candidates[0]}"
    return 0
  elif [ "${#candidates[@]}" -eq 0 ]; then
    echo "   ! no unused second disk found (missing 10 GB disk, or already partitioned/formatted). Set BRICK_DISK=/dev/sdX to override." >&2
    return 1
  else
    echo "   ! multiple unused disks found (${candidates[*]}): refusing to guess. Set BRICK_DISK=/dev/sdX to override." >&2
    return 1
  fi
}

mkdir -p "$MOUNT_BRICK"

if mountpoint -q "$MOUNT_BRICK"; then
  fstype="$(findmnt -no FSTYPE "$MOUNT_BRICK")"
  [ "$fstype" = "xfs" ] || { echo "   ! $MOUNT_BRICK is mounted as '$fstype', expected 'xfs'" >&2; exit 1; }
  say "$MOUNT_BRICK already mounted (xfs)"
else
  disk="$(find_brick_disk)"
  fs="$(blkid -o value -s TYPE "$disk" 2>/dev/null || true)"
  if [ -z "$fs" ]; then
    say "formatting $disk as XFS (512-byte inodes, label gluster-brick1)"
    mkfs.xfs -i size=512 -L gluster-brick1 "$disk" > /dev/null
  elif [ "$fs" = "xfs" ]; then
    say "$disk is already formatted as XFS"
  else
    echo "   ! $disk has existing filesystem '$fs' (expected empty or xfs); aborting to avoid data loss" >&2
    exit 1
  fi

  uuid="$(blkid -s UUID -o value "$disk")"
  [ -n "$uuid" ] || { echo "   ! could not read UUID of $disk" >&2; exit 1; }

  fstab_line="UUID=${uuid} ${MOUNT_BRICK} xfs defaults 0 2"
  if ! grep -qxF "$fstab_line" /etc/fstab; then
    sed -i "\|[[:space:]]${MOUNT_BRICK}[[:space:]]|d" /etc/fstab
    echo "$fstab_line" >> /etc/fstab
    systemctl daemon-reload
  fi

  say "mounting $disk at $MOUNT_BRICK"
  mount "$MOUNT_BRICK"
fi

# 3) Brick directory MUST be a subdirectory of the mount point, never the mount root
mkdir -p "$BRICK_DIR"
say "brick directory ready: $BRICK_DIR"
REMOTE_MGR

# ---------- Helper 2: runs on manager-01 (peer probe + replica-3 volume) ----------
cat > "$L_VOL" << 'REMOTE_VOL'
#!/usr/bin/env bash
# usage: swarm_gluster_vol.remote.sh VOL_NAME BRICK_DIR M1_IP M2_IP M3_IP ALLOWED_IPS
set -eu
set -o pipefail
VOL_NAME="$1"
BRICK_DIR="$2"
M1_IP="$3"
M2_IP="$4"
M3_IP="$5"
ALLOWED_IPS="$6"
say() { echo "   - $*"; }

# 1) Probe manager-02 and manager-03 over Tailscale IPs
for peer in "$M2_IP" "$M3_IP"; do
  say "probing peer $peer"
  gluster peer probe "$peer"
done

say "waiting for both peers to report Connected"
connected=0
for _ in $(seq 1 15); do
  connected="$(gluster peer status | grep -c 'Peer in Cluster (Connected)' || true)"
  if [ "$connected" -ge 2 ]; then break; fi
  sleep 2
done
if [ "$connected" -lt 2 ]; then
  gluster peer status
  echo "   ! expected 2 connected peers, found $connected" >&2
  exit 1
fi
say "all 3 managers are in the Gluster trusted storage pool"

# 2) Create replica-3 volume if it does not exist yet
if gluster volume info "$VOL_NAME" > /dev/null 2>&1; then
  say "volume $VOL_NAME already exists"
else
  say "creating replica-3 volume $VOL_NAME"
  gluster --mode=script volume create "$VOL_NAME" replica 3 \
    "${M1_IP}:${BRICK_DIR}" \
    "${M2_IP}:${BRICK_DIR}" \
    "${M3_IP}:${BRICK_DIR}"
fi

# 3) Restrict volume access to the 5 cluster Tailscale IPs
say "configuring auth.allow = $ALLOWED_IPS"
gluster --mode=script volume set "$VOL_NAME" auth.allow "$ALLOWED_IPS" > /dev/null

# 4) Start volume if not already started
if gluster volume info "$VOL_NAME" | grep -q 'Status: Started'; then
  say "volume $VOL_NAME is already started"
else
  say "starting volume $VOL_NAME"
  gluster --mode=script volume start "$VOL_NAME"
fi

# 5) Wait until all 3 bricks report Online: Y
online=0
for _ in $(seq 1 10); do
  online="$(gluster volume status "$VOL_NAME" detail 2>/dev/null | grep -cE '^Online[[:space:]]*:[[:space:]]*Y$' || true)"
  if [ "$online" -eq 3 ]; then break; fi
  sleep 2
done
if [ "$online" -ne 3 ]; then
  gluster volume status "$VOL_NAME"
  echo "   ! expected 3 online bricks, found $online" >&2
  exit 1
fi
say "all 3 bricks are online"
REMOTE_VOL

# ---------- Helper 3: runs on each worker (glusterfs-client + fstab mount) ----------
cat > "$L_WRK" << 'REMOTE_WRK'
#!/usr/bin/env bash
# usage: swarm_gluster_wrk.remote.sh VOL_NAME MOUNT_CLIENT M1_IP M2_IP M3_IP
set -eu
set -o pipefail
VOL_NAME="$1"
MOUNT_CLIENT="$2"
M1_IP="$3"
M2_IP="$4"
M3_IP="$5"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
APT="apt-get -o DPkg::Lock::Timeout=180"
say() { echo "   - $*"; }

# 1) Install GlusterFS client
say "installing glusterfs-client"
$APT update -qq
$APT install -y -qq glusterfs-client > /dev/null

# 2) Configure persistent _netdev mount with backup-volfile-servers
mkdir -p "$MOUNT_CLIENT"
fstab_line="${M1_IP}:/${VOL_NAME} ${MOUNT_CLIENT} glusterfs defaults,_netdev,backup-volfile-servers=${M2_IP}:${M3_IP} 0 0"
if ! grep -qxF "$fstab_line" /etc/fstab; then
  sed -i "\|[[:space:]]${MOUNT_CLIENT}[[:space:]]|d" /etc/fstab
  echo "$fstab_line" >> /etc/fstab
  systemctl daemon-reload
  say "updated /etc/fstab for $MOUNT_CLIENT"
else
  say "/etc/fstab already up to date"
fi

# 3) Mount the volume if not already mounted
if mountpoint -q "$MOUNT_CLIENT"; then
  fstype="$(findmnt -no FSTYPE "$MOUNT_CLIENT")"
  [ "$fstype" = "fuse.glusterfs" ] || { echo "   ! $MOUNT_CLIENT is mounted as '$fstype', expected 'fuse.glusterfs'" >&2; exit 1; }
  say "$MOUNT_CLIENT already mounted (fuse.glusterfs)"
else
  say "mounting $VOL_NAME at $MOUNT_CLIENT"
  mount "$MOUNT_CLIENT"
fi
REMOTE_WRK

# =====================================================================
# Execution
# =====================================================================

# Step 1: Prepare bricks and glusterd on all 3 managers
for m in $(nodes_by_role manager); do
  log "Setting up Gluster server and brick on $m ($(node_ip "$m"))"
  copy_to "$m" "$L_MGR" "$R_MGR"
  run_on "$m" "sudo -n bash $R_MGR '$MOUNT_BRICK' '$BRICK_DIR' '$BRICK_DISK' && rm -f $R_MGR"
done

# Step 2: Form the trusted pool and create/start gv_apps from manager-01
log "Configuring trusted storage pool and volume '$VOL_NAME' on manager-01"
copy_to manager-01 "$L_VOL" "$R_VOL"
run_on manager-01 "sudo -n bash $R_VOL '$VOL_NAME' '$BRICK_DIR' '$M1_IP' '$M2_IP' '$M3_IP' '$ALLOWED_IPS' && rm -f $R_VOL"

# Step 3: Install client and mount /mnt/gv_apps on both workers
for w in $(nodes_by_role worker); do
  log "Mounting '$VOL_NAME' at $MOUNT_CLIENT on $w ($(node_ip "$w"))"
  copy_to "$w" "$L_WRK" "$R_WRK"
  run_on "$w" "sudo -n bash $R_WRK '$VOL_NAME' '$MOUNT_CLIENT' '$M1_IP' '$M2_IP' '$M3_IP' && rm -f $R_WRK"
done

# Step 4: Quick cross-worker replication smoke test
log "Verifying read/write replication between worker-01 and worker-02"
smoke_token="gluster-ok-$(date +%s)"
smoke_file="${MOUNT_CLIENT}/.gluster_smoke_test"
run_on worker-01 "echo '$smoke_token' | sudo -n tee '$smoke_file' > /dev/null"
got_token="$(run_on worker-02 "cat '$smoke_file'")"
run_on worker-02 "sudo -n rm -f '$smoke_file'"
[ "$got_token" = "$smoke_token" ] || die "replication check failed: wrote '$smoke_token' on worker-01, read '$got_token' on worker-02"

log "GlusterFS setup complete! Volume '$VOL_NAME' is mounted on both workers and replicated across all 3 managers."
log "Next: run 'bash tests/check.sh gluster' (once added) and proceed to scripts/03_swarm.sh"