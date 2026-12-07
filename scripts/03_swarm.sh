#!/usr/bin/env bash
# 03_swarm.sh - initializes a 3-manager, 2-worker Docker Swarm cluster over
# Tailscale IPs, keeps managers active, labels worker-02 with obs=true, and
# creates MTU-tuned overlay networks.
#
# On manager-01: runs docker swarm init bound strictly to its Tailscale IP and
# uses a 10.200.0.0/16 address pool to avoid VirtualBox NAT (10.0.2.0/24).
# On manager-02..03 & worker-01..02: joins the Swarm using each node's own
# Tailscale IP for both --advertise-addr and --data-path-addr.
# On manager-01 (post-join): verifies quorum, ensures all managers stay active,
# sets obs=true on worker-02, and creates the overlay networks.
#
# Safe to run again: checks Swarm state, labels, and networks before changing anything.
#
# Usage:
#   bash scripts/03_swarm.sh
#   OVERLAY_MTU=1180 bash scripts/03_swarm.sh     # override if preflight finds lower path MTU
#
# Requirements: Stage 0-1 complete (check.sh preflight green on all 5 VMs).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

OBS_NODE="${OBS_NODE:-worker-02}"
OVERLAY_MTU="${OVERLAY_MTU:-1200}"
OVERLAY_NETS="${OVERLAY_NETS:-app-net obs-net}"
SWARM_ADDR_POOL="${SWARM_ADDR_POOL:-10.200.0.0/16}"

[[ "$OVERLAY_MTU" =~ ^[0-9]+$ ]] || die "OVERLAY_MTU must be a positive integer (got '$OVERLAY_MTU')"

# All 5 nodes need real Tailscale IPs before forming the Swarm
for name in $ALL_NODES; do
  node_ready "$name" || die "$name has no real Tailscale IP in $NODES_FILE yet (finish Stage 0-1 first)"
done

M1_IP="$(node_ip manager-01)"
MANAGERS="$(nodes_by_role manager | tr '\n' ' ' | sed 's/ *$//')"
WORKERS="$(nodes_by_role worker | tr '\n' ' ' | sed 's/ *$//')"

# Local and remote helper script paths (distinct names so running on manager-01 is safe)
L_INIT="/tmp/swarm_init.sh"
L_JOIN="/tmp/swarm_join.sh"
L_CFG="/tmp/swarm_cfg.sh"
R_INIT="/tmp/swarm_init.remote.sh"
R_JOIN="/tmp/swarm_join.remote.sh"
R_CFG="/tmp/swarm_cfg.remote.sh"

cleanup() {
  rm -f "$L_INIT" "$L_JOIN" "$L_CFG"
}
trap cleanup EXIT

# ---------- Helper 1: runs on manager-01 (swarm init) ----------
cat > "$L_INIT" << 'REMOTE_INIT'
#!/usr/bin/env bash
# usage: swarm_init.remote.sh M1_IP SWARM_ADDR_POOL
set -eu
set -o pipefail
M1_IP="$1"
SWARM_ADDR_POOL="$2"
say() { echo "   - $*"; }

state="$(docker info --format '{{.Swarm.LocalNodeState}}')"
case "$state" in
  active)
    is_mgr="$(docker info --format '{{.Swarm.ControlAvailable}}')"
    [ "$is_mgr" = "true" ] || { echo "   ! manager-01 is already in a Swarm, but NOT as a manager" >&2; exit 1; }
    say "Swarm already initialized on manager-01"
    ;;
  inactive)
    say "initializing Swarm on $M1_IP (addr pool $SWARM_ADDR_POOL)"
    docker swarm init \
      --advertise-addr "$M1_IP" \
      --data-path-addr "$M1_IP" \
      --default-addr-pool "$SWARM_ADDR_POOL" \
      --default-addr-pool-mask-length 24 > /dev/null
    say "Swarm initialized"
    ;;
  *)
    echo "   ! unexpected Swarm state on manager-01: '$state'" >&2
    exit 1
    ;;
esac
REMOTE_INIT

# ---------- Helper 2: runs on manager-02..03 and worker-01..02 (swarm join) ----------
cat > "$L_JOIN" << 'REMOTE_JOIN'
#!/usr/bin/env bash
# usage: swarm_join.remote.sh ROLE NODE_IP M1_IP TOKEN
set -eu
set -o pipefail
ROLE="$1"
NODE_IP="$2"
M1_IP="$3"
TOKEN="$4"
say() { echo "   - $*"; }

state="$(docker info --format '{{.Swarm.LocalNodeState}}')"
case "$state" in
  active)
    is_mgr="$(docker info --format '{{.Swarm.ControlAvailable}}')"
    if [ "$ROLE" = "manager" ] && [ "$is_mgr" != "true" ]; then
      echo "   ! node is already in a Swarm as a worker, expected manager (promote or leave first)" >&2
      exit 1
    fi
    if [ "$ROLE" = "worker" ] && [ "$is_mgr" = "true" ]; then
      echo "   ! node is already in a Swarm as a manager, expected worker (demote or leave first)" >&2
      exit 1
    fi
    say "already joined Swarm as $ROLE"
    ;;
  inactive)
    say "joining Swarm at ${M1_IP}:2377 as $ROLE (advertise/data-path: $NODE_IP)"
    docker swarm join \
      --token "$TOKEN" \
      --advertise-addr "$NODE_IP" \
      --data-path-addr "$NODE_IP" \
      "${M1_IP}:2377" > /dev/null
    say "joined Swarm as $ROLE"
    ;;
  *)
    echo "   ! unexpected Swarm state on $NODE_IP: '$state'" >&2
    exit 1
    ;;
esac
REMOTE_JOIN

# ---------- Helper 3: runs on manager-01 (verify quorum, labels, overlay nets) ----------
cat > "$L_CFG" << 'REMOTE_CFG'
#!/usr/bin/env bash
# usage: swarm_cfg.remote.sh ALL_NODES MANAGERS OBS_NODE OVERLAY_MTU OVERLAY_NETS
set -eu
set -o pipefail
ALL_NODES="$1"
MANAGERS="$2"
OBS_NODE="$3"
OVERLAY_MTU="$4"
OVERLAY_NETS="$5"
say() { echo "   - $*"; }

# 1) Wait until all 5 nodes are Ready and Raft has 1 Leader + 2 Reachable managers
say "waiting for 5 Ready nodes and 3-manager quorum"
ok=0
for _ in $(seq 1 15); do
  ready="$(docker node ls --format '{{.Status}}' | grep -xc 'Ready' || true)"
  leaders="$(docker node ls --format '{{.ManagerStatus}}' | grep -xc 'Leader' || true)"
  reachable="$(docker node ls --format '{{.ManagerStatus}}' | grep -xc 'Reachable' || true)"
  if [ "$ready" -eq 5 ] && [ "$leaders" -eq 1 ] && [ "$reachable" -eq 2 ]; then
    ok=1
    break
  fi
  sleep 2
done

if [ "$ok" -ne 1 ]; then
  docker node ls
  echo "   ! cluster did not reach 5 Ready nodes with 1 Leader + 2 Reachable managers" >&2
  exit 1
fi
say "all 5 nodes Ready and 3-manager Raft quorum is healthy"

# Confirm expected hostnames exist in Swarm before applying node updates
present="$(docker node ls --format '{{.Hostname}}')"
for n in $ALL_NODES; do
  if ! echo "$present" | grep -qxF "$n"; then
    docker node ls
    echo "   ! expected hostname '$n' not found in Swarm (check VM hostnames from 01_prepare.sh)" >&2
    exit 1
  fi
done

# 2) Keep all managers in active availability (do not drain, so global exporters run on them)
for m in $MANAGERS; do
  avail="$(docker node inspect --format '{{.Spec.Availability}}' "$m")"
  if [ "$avail" != "active" ]; then
    say "setting $m availability to active (was $avail)"
    docker node update --availability active "$m" > /dev/null
  else
    say "$m availability is active"
  fi
done

# 3) Label the observability host (worker-02) with obs=true
current_label="$(docker node inspect --format '{{with index .Spec.Labels "obs"}}{{.}}{{end}}' "$OBS_NODE")"
if [ "$current_label" = "true" ]; then
  say "$OBS_NODE already has label obs=true"
else
  say "applying label obs=true to $OBS_NODE"
  docker node update --label-add obs=true "$OBS_NODE" > /dev/null
fi

# 4) Create MTU-tuned attachable overlay networks
for net in $OVERLAY_NETS; do
  if docker network inspect "$net" > /dev/null 2>&1; then
    driver="$(docker network inspect --format '{{.Driver}}' "$net")"
    [ "$driver" = "overlay" ] || { echo "   ! network '$net' exists with driver '$driver', expected 'overlay'" >&2; exit 1; }
    mtu="$(docker network inspect --format '{{with index .Options "com.docker.network.driver.mtu"}}{{.}}{{end}}' "$net")"
    if [ "$mtu" != "$OVERLAY_MTU" ]; then
      echo "   ! WARN: overlay network '$net' already exists with MTU '${mtu:-default}' (requested '$OVERLAY_MTU'). Remove and recreate it if you need the new MTU." >&2
    else
      say "overlay network '$net' already exists (MTU $mtu)"
    fi
  else
    say "creating overlay network '$net' (MTU $OVERLAY_MTU)"
    docker network create \
      --driver overlay \
      --attachable \
      --opt "com.docker.network.driver.mtu=${OVERLAY_MTU}" \
      "$net" > /dev/null
  fi
done

echo ""
docker node ls
REMOTE_CFG

# =====================================================================
# Execution
# =====================================================================

# Step 1: Initialize Swarm on manager-01
log "Initializing Docker Swarm on manager-01 ($M1_IP)"
copy_to manager-01 "$L_INIT" "$R_INIT"
run_on manager-01 "sudo -n bash $R_INIT '$M1_IP' '$SWARM_ADDR_POOL' && rm -f $R_INIT"

# Step 2: Fetch join tokens from manager-01
log "Fetching manager and worker join tokens from manager-01"
MGR_TOKEN="$(run_on manager-01 "sudo -n docker swarm join-token -q manager")"
WRK_TOKEN="$(run_on manager-01 "sudo -n docker swarm join-token -q worker")"
[ -n "$MGR_TOKEN" ] && [ -n "$WRK_TOKEN" ] || die "failed to retrieve Swarm join tokens from manager-01"

# Step 3: Join remaining managers (manager-02, manager-03) and both workers
for m in $MANAGERS; do
  [ "$m" = "manager-01" ] && continue
  ip="$(node_ip "$m")"
  log "Joining $m ($ip) as Swarm manager"
  copy_to "$m" "$L_JOIN" "$R_JOIN"
  run_on "$m" "sudo -n bash $R_JOIN manager '$ip' '$M1_IP' '$MGR_TOKEN' && rm -f $R_JOIN"
done

for w in $WORKERS; do
  ip="$(node_ip "$w")"
  log "Joining $w ($ip) as Swarm worker"
  copy_to "$w" "$L_JOIN" "$R_JOIN"
  run_on "$w" "sudo -n bash $R_JOIN worker '$ip' '$M1_IP' '$WRK_TOKEN' && rm -f $R_JOIN"
done

# Step 4: Verify quorum, keep managers active, label worker-02, and create overlay networks
log "Configuring Swarm labels and overlay networks on manager-01"
copy_to manager-01 "$L_CFG" "$R_CFG"
run_on manager-01 "sudo -n bash $R_CFG '$ALL_NODES' '$MANAGERS' '$OBS_NODE' '$OVERLAY_MTU' '$OVERLAY_NETS' && rm -f $R_CFG"

log "Docker Swarm setup complete!"
log "Next: run 'bash tests/check.sh cluster' (once added) and proceed to scripts/04_harbor.sh"