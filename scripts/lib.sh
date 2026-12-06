#!/usr/bin/env bash
# lib.sh - shared toolbox. Other scripts load it with:
#   source "$(dirname "$0")/lib.sh"

# Stop on errors, on undefined variables, and on failures inside pipes
set -eu
set -o pipefail

# ---------- Settings ----------
# Folder of the project (one level above scripts/)
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Files and defaults (.env can override them)
NODES_FILE="${NODES_FILE:-$ROOT_DIR/nodes.env}"
DOMAIN="${DOMAIN:-lab.local}"
SSH_USER="${SSH_USER:-}"            # default login name on the VMs
DOCKER_VERSION="${DOCKER_VERSION:-}" # empty = latest from get.docker.com

# Load .env (secrets, DOMAIN, SSH_USER, ...) if the file exists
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
# nodes.env has lines like:  manager-01_IP=100.88.94.28
#                            manager-01_USER=alice     (optional)
#                            manager-01_OWNER=Alice    (optional, documentation)

# all_nodes -> prints the 5 names
all_nodes() {
  echo $ALL_NODES
}

# nodes_by_role manager -> prints manager-01 manager-02 manager-03
nodes_by_role() {
  local name
  for name in $ALL_NODES; do
    case "$name" in
      "$1"-*) echo "$name" ;;
    esac
  done
}

# node_get manager-01 IP -> value of manager-01_IP (empty if missing).
# Tolerates Windows line endings (\r), quotes, spaces and trailing comments.
node_get() {
  { grep -m1 "^$1_$2=" "$NODES_FILE" || true; } \
    | cut -d= -f2- | sed 's/#.*$//' | tr -d '\r"'"'"' '
}

node_ip()    { node_get "$1" IP; }
node_owner() { node_get "$1" OWNER; }

# node_user manager-01 -> login name on that VM (its own _USER, else SSH_USER)
node_user() {
  local u
  u="$(node_get "$1" USER)"
  echo "${u:-$SSH_USER}"
}

# node_ready manager-02 -> success only if the IP is a real Tailscale IP
# (100.a.b.c; placeholders like 100.x.y.z are refused)
node_ready() {
  local ip
  ip="$(node_ip "$1")"
  [[ "$ip" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# ---------- Talking to the VMs (over SSH) ----------
# BatchMode: never wait for a password, fail fast if the key is not installed.
# (If your key has a passphrase, load it first with ssh-add.)
SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new)

# ssh_target worker-02 -> prints user@ip, or stops with a clear message
ssh_target() {
  local user
  node_ready "$1" || die "$1 has no real IP in nodes.env yet"
  user="$(node_user "$1")"
  [ -n "$user" ] || die "no login name for $1: set SSH_USER in .env or $1_USER in nodes.env"
  echo "$user@$(node_ip "$1")"
}

# run_on worker-02 "docker ps" -> runs the command on that VM
run_on() {
  local target
  target="$(ssh_target "$1")" || return 1
  shift
  ssh "${SSH_OPTS[@]}" "$target" "$@"
}

# copy_to worker-02 ./file.txt /tmp/file.txt -> sends a file to that VM
copy_to() {
  local target
  target="$(ssh_target "$1")" || return 1
  scp -q "${SSH_OPTS[@]}" "$2" "$target:$3"
}

# each_node_do "sudo -n apt-get update" -> runs a command on every ready VM
each_node_do() {
  local name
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