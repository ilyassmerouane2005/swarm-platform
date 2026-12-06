#!/usr/bin/env bash
# 00_hosts.sh - lets the machines find each other by name.
# It adds a small block of lines to /etc/hosts. You can run it again at any
# time: the old block is removed before the new one is added.
# On a cluster VM it also removes the "127.0.1.1 <own name>" line that Ubuntu
# creates, so the VM's own name resolves to its Tailscale IP (Gluster needs this).
#
# Usage:
#   bash scripts/00_hosts.sh --local   run ON a VM: updates only this machine
#   bash scripts/00_hosts.sh           run from an admin machine (Linux, macOS or
#                                      a VM): updates every ready VM over SSH
#                                      and then this machine too
#   SKIP_LOCAL=1 bash scripts/00_hosts.sh   same, but leave this machine alone
#                                      (use it on Windows: add the printed block
#                                      to C:\Windows\System32\drivers\etc\hosts by hand)
#
# Remote requirements: your SSH key on every VM, and passwordless sudo
# (see docs/runbook.md).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

MODE="${1:-}"
case "$MODE" in
  ""|--local) ;;
  *) die "unknown option '$MODE' (use --local or nothing)" ;;
esac

BLOCK_FILE="/tmp/swarm_hosts_block"
APPLY_FILE="/tmp/swarm_hosts_apply.sh"
# Different names on the VMs, so running this script ON a VM never copies a file onto itself
R_BLOCK="/tmp/swarm_hosts_block.remote"
R_APPLY="/tmp/swarm_hosts_apply.remote.sh"

# ---------- Step 1: write the block and the script that applies it ----------
ready=0
{
  echo "# BEGIN swarm-platform"
  for name in $ALL_NODES; do
    if node_ready "$name"; then
      echo "$(node_ip "$name") $name"
      ready=$((ready + 1))
    fi
  done
  if node_ready manager-01; then
    echo "$(node_ip manager-01) registry.$DOMAIN"
  fi
  echo "# END swarm-platform"
} > "$BLOCK_FILE"

[ "$ready" -gt 0 ] || die "no node has a real Tailscale IP in $NODES_FILE yet"

cat > "$APPLY_FILE" << 'APPLY'
#!/usr/bin/env bash
# Runs as root on the machine whose hosts file must be updated.
# usage: swarm_hosts_apply.sh BLOCK_FILE
set -eu
BLOCK="$1"
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
BEGIN="# BEGIN swarm-platform"
END="# END swarm-platform"
[ -s "$BLOCK" ] || { echo "block file missing: $BLOCK" >&2; exit 1; }

# A broken block (BEGIN without END) would make us delete the rest of the file
nb=$(grep -c -x -F "$BEGIN" "$HOSTS_FILE" || true)
ne=$(grep -c -x -F "$END" "$HOSTS_FILE" || true)
if [ "$nb" != "$ne" ]; then
  echo "$HOSTS_FILE has an unbalanced swarm-platform block: fix it by hand first" >&2
  exit 1
fi

me="$(hostname)"
# Is this machine one of the cluster nodes listed in the block?
drop_self=0
if awk -v h="$me" '{ for (i = 2; i <= NF; i++) if ($i == h) f = 1 } END { exit !f }' "$BLOCK"; then
  drop_self=1
fi

tmp="$(mktemp /tmp/hosts.XXXXXX)"
awk -v b="$BEGIN" -v e="$END" -v h="$me" -v d="$drop_self" '
  $0 == b { skip = 1; next }
  $0 == e { skip = 0; next }
  skip    { next }
  d == 1 && $1 == "127.0.1.1" { for (i = 2; i <= NF; i++) if ($i == h) next }
  { print }
' "$HOSTS_FILE" > "$tmp"
cat "$BLOCK" >> "$tmp"

[ -e "$HOSTS_FILE.bak-swarm" ] || cp "$HOSTS_FILE" "$HOSTS_FILE.bak-swarm"
cat "$tmp" > "$HOSTS_FILE"      # cat > keeps the file's owner and permissions
rm -f "$tmp"
APPLY

log "This block will be added:"
cat "$BLOCK_FILE"

# ---------- Step 2: apply it on every ready VM over SSH (not in --local mode) ----------
failed=0
if [ "$MODE" != "--local" ]; then
  for name in $ALL_NODES; do
    if ! node_ready "$name"; then
      warn "skipping $name (no real IP yet)"
      continue
    fi
    if copy_to "$name" "$BLOCK_FILE" "$R_BLOCK" \
       && copy_to "$name" "$APPLY_FILE" "$R_APPLY" \
       && run_on "$name" "sudo -n bash $R_APPLY $R_BLOCK && rm -f $R_APPLY $R_BLOCK"; then
      log "$name updated"
    else
      warn "$name failed. Check: Tailscale up? your SSH key installed? passwordless sudo? correct IP/user in nodes.env?"
      failed=$((failed + 1))
    fi
  done
fi

# ---------- Step 3: apply it on this machine ----------
if [ "${SKIP_LOCAL:-0}" != "1" ]; then
  sudo bash "$APPLY_FILE" "$BLOCK_FILE"
  log "this machine updated"
else
  log "SKIP_LOCAL=1: this machine was not changed"
fi

if [ "$failed" -gt 0 ]; then
  warn "$failed machine(s) failed: fix them and run this script again"
  exit 1
fi
log "Done. Test with: ping -c1 registry.$DOMAIN"