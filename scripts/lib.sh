#!/usr/bin/env bash
# lib.sh - shared toolbox. Other scripts load it with:
#   source "$(dirname "$0")/lib.sh"

# Stop the script if a command fails or a variable is not defined
set -eu

# ---------- Settings ----------
# Folder of the project (one level above scripts/)
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Files and defaults 
NODES_FILE="${NODES_FILE:-$ROOT_DIR/nodes.env}"
DOMAIN="lab.local"

# Load .env (secrets, DOMAIN) if the file exists
if [ -f "$ROOT_DIR/.env" ]; then
  . "$ROOT_DIR/.env"
fi

# The 5 machines of the project
ALL_NODES="manager-01 manager-02 manager-03 worker-01 worker-02"

# ---------- Messages ----------
log()  { echo "[INFO] $*"; }
warn() { echo "[WARN] $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

# ---------- Reading nodes.env ----------
# all_nodes -> prints the 5 names
all_nodes() {
  echo $ALL_NODES
}

# nodes_by_role manager -> prints manager-01 manager-02 manager-03
nodes_by_role() {
  for name in $ALL_NODES; do
    case "$name" in
      "$1"-*) echo "$name" ;;
    esac
  done
}

# node_ip manager-01 -> prints 100.88.94.28 (the part after "manager-01_IP=")
node_ip() {
  grep "^$1_IP=" "$NODES_FILE" | cut -d= -f2
}

# node_ready manager-02 -> success only if the IP is real
# (a Tailscale IP starts with 100. and placeholders like 100.x.y.z are refused)
node_ready() {
  ip="$(node_ip "$1")"
  [[ "$ip" == 100.* && "$ip" != *x* ]]
}

# ---------- Talking to the VMs (over SSH) ----------
# SSH_USER is only needed when a script talks to a VM over SSH
need_ssh_user() {
  [ -n "${SSH_USER:-}" ] || die "Set SSH_USER in .env (your login name on the VMs)"
}

# run_on worker-02 "docker ps" -> runs the command on that VM
run_on() {
  need_ssh_user
  name="$1"
  shift
  node_ready "$name" || die "$name has no real IP in nodes.env yet"
  ssh -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
      "$SSH_USER@$(node_ip "$name")" "$@"
}

# copy_to worker-02 ./file.txt /tmp/file.txt -> sends a file to that VM
copy_to() {
  need_ssh_user
  node_ready "$1" || die "$1 has no real IP in nodes.env yet"
  scp -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
      "$2" "$SSH_USER@$(node_ip "$1"):$3"
}

# each_node_do "sudo apt-get update" -> runs a command on every ready VM
each_node_do() {
  for name in $ALL_NODES; do
    if node_ready "$name"; then
      log "on $name"
      run_on "$name" "$@"
    else
      warn "skipping $name (no real IP yet)"
    fi
  done
}

# require_file ./something -> stop if the file is missing
require_file() {
  [ -f "$1" ] || die "missing file: $1"
}