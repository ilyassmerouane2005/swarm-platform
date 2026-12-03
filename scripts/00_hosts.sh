#!/usr/bin/env bash
# 00_hosts.sh - lets the machines find each other by name.
# It adds a small block of lines to /etc/hosts on every ready VM
# and on this machine. You can run it again at any time: the old block
# is removed before the new one is added.

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

BEGIN="# BEGIN swarm-platform"
END="# END swarm-platform"
BLOCK_FILE="/tmp/swarm_hosts_block"

# Command that replaces the block in /etc/hosts (the same on every machine)
UPDATE_CMD="sudo sed -i '/$BEGIN/,/$END/d' /etc/hosts && sudo tee -a /etc/hosts < $BLOCK_FILE > /dev/null"

# ---------- Step 1: write the block into a temporary file ----------
{
  echo "$BEGIN"
  for name in $ALL_NODES; do
    if node_ready "$name"; then
      echo "$(node_ip "$name") $name"
    fi
  done
  if node_ready manager-01; then
    echo "$(node_ip manager-01) registry.$DOMAIN"
  fi
  echo "$END"
} > "$BLOCK_FILE"

log "This block will be added:"
cat "$BLOCK_FILE"

# ---------- Step 2: apply it on every VM that is ready ----------
for name in $ALL_NODES; do
  if ! node_ready "$name"; then
    warn "skipping $name (no real IP yet)"
    continue
  fi
  if copy_to "$name" "$BLOCK_FILE" "$BLOCK_FILE" && run_on "$name" "$UPDATE_CMD"; then
    log "$name updated"
  else
    warn "$name not reachable over SSH (is Tailscale up? is your SSH key installed?)"
  fi
done

# ---------- Step 3: apply it on this machine ----------
# Use SKIP_LOCAL=1 if you do not want to change your own /etc/hosts
if [ "${SKIP_LOCAL:-0}" != "1" ]; then
  bash -c "$UPDATE_CMD"
  log "this machine updated"
fi

log "Done. Test with: ping -c1 registry.$DOMAIN"