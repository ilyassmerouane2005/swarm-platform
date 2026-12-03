#!/usr/bin/env bash
# 01_prepare.sh - prepares every ready VM for the cluster.
# On each VM it: installs packages, sets up chrony (clock), installs Docker,
# writes /etc/docker/daemon.json, configures the ufw firewall, hardens SSH,
# and checks the data disk (managers only), Tailscale and eBPF support.
# Safe to run again: every step checks before it changes anything.
#
# Usage:
#   bash scripts/01_prepare.sh --local   run ON a VM: prepares only this machine
#                                        (its hostname must be manager-01, worker-02, ...)
#   bash scripts/01_prepare.sh           run from an admin machine: prepares every
#                                        ready VM over SSH
#
# How it works: the commands that must run ON the VM are written into a small
# file (REMOTE_SCRIPT). For each VM we copy that file there and run it with sudo.

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

REMOTE_SCRIPT="/tmp/swarm_prepare_remote.sh"

# ---------- Step 1: write the script that will run on the VMs ----------
cat > "$REMOTE_SCRIPT" << 'REMOTE'
#!/usr/bin/env bash
set -eu
ROLE="$1"          # manager or worker
export DEBIAN_FRONTEND=noninteractive
say() { echo "   - $*"; }

# 1) Packages
say "installing packages"
apt-get update -qq
apt-get install -y -qq chrony ufw curl ca-certificates jq xfsprogs > /dev/null

# 2) Clock sync (clock drift breaks Raft and TLS)
say "enabling chrony"
systemctl enable --now chrony > /dev/null 2>&1

# 3) Docker
if command -v docker > /dev/null; then
  say "docker already installed"
else
  say "installing docker (needs internet)"
  curl -fsSL https://get.docker.com | sh > /dev/null 2>&1
fi
usermod -aG docker "${SUDO_USER:-root}" 2>/dev/null || true

# 4) Docker daemon.json (log rotation + engine metrics on port 9323)
# Do NOT add "live-restore": it does not work with Swarm.
mkdir -p /etc/docker
cat > /tmp/daemon.json.new << 'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "metrics-addr": "0.0.0.0:9323"
}
JSON
if ! cmp -s /tmp/daemon.json.new /etc/docker/daemon.json; then
  say "writing daemon.json and restarting docker"
  cp /tmp/daemon.json.new /etc/docker/daemon.json
  systemctl restart docker
else
  say "daemon.json already up to date"
fi
systemctl enable docker > /dev/null 2>&1

# 5) Firewall: deny everything, then open the project ports on tailscale0 only
say "configuring ufw"
ufw default deny incoming > /dev/null
ufw default allow outgoing > /dev/null
# Allow SSH coming through the VirtualBox NAT port-forward from the host computer
ufw allow from 10.0.2.2 to any port 22 proto tcp > /dev/null
for rule in 22/tcp 2377/tcp 7946/tcp 7946/udp 4789/udp 24007:24008/tcp \
            49152:60999/tcp 443/tcp 9100/tcp 9323/tcp 8080/tcp 9090/tcp 9093/tcp; do
  port="${rule%/*}"; proto="${rule#*/}"
  ufw allow in on tailscale0 to any port "$port" proto "$proto" > /dev/null
done
ufw --force enable > /dev/null

# 6) SSH hardening: no root login, no passwords (keys only)
# Only done if the login user already has an SSH key installed, otherwise
# turning passwords off would lock you out of the VM.
login_user="${SUDO_USER:-}"
login_home="$(getent passwd "$login_user" 2>/dev/null | cut -d: -f6 || true)"
if [ -n "$login_home" ] && [ -s "$login_home/.ssh/authorized_keys" ]; then
  # File name starts with 00 so it is read before the cloud-init file.
  cat > /etc/ssh/sshd_config.d/00-hardening.conf << 'SSH'
PermitRootLogin no
PasswordAuthentication no
SSH
  if sshd -t; then
    say "hardening ssh"
    systemctl reload ssh
  else
    rm -f /etc/ssh/sshd_config.d/00-hardening.conf
    echo "   ! sshd config test failed, hardening removed"
  fi
else
  echo "   ! SKIPPED ssh hardening: no key in ~/.ssh/authorized_keys for '$login_user' (add your key, then run again)"
fi

# ---------- Checks (they only warn, they never stop the script) ----------
echo "   Checks:"
# Tailscale connected?
if tailscale status > /dev/null 2>&1; then echo "   OK   tailscale is connected"
else echo "   WARN tailscale is not connected"; fi

# Data disk (managers need a second disk for the Gluster brick)
if [ "$ROLE" = "manager" ]; then
  disks=$(lsblk -dn -o TYPE | grep -c '^disk$')
  if [ "$disks" -ge 2 ]; then echo "   OK   second disk found"
  else echo "   WARN no second disk found (needed for the Gluster brick)"; fi
fi

# Clock
if chronyc tracking > /dev/null 2>&1; then echo "   OK   chrony is running"
else echo "   WARN chrony is not answering"; fi

# eBPF prerequisites (for Coroot)
if [ -e /sys/kernel/btf/vmlinux ]; then echo "   OK   kernel BTF present (eBPF)"
else echo "   WARN /sys/kernel/btf/vmlinux missing (eBPF may not work)"; fi
echo "   kernel: $(uname -r)"
REMOTE

# ---------- Local mode: run it on THIS machine and stop ----------
if [ "${1:-}" = "--local" ]; then
  me="$(hostname)"
  case " $ALL_NODES " in
    *" $me "*) ;;
    *) die "this machine is called '$me', expected one of: $ALL_NODES (rename it: sudo hostnamectl set-hostname manager-01)" ;;
  esac
  log "Preparing this machine ($me)"
  sudo bash "$REMOTE_SCRIPT" "${me%%-*}"
  log "Finished. Read the Checks above and look for WARN lines."
  exit 0
fi

# ---------- Step 2: run it on every VM that is ready (over SSH) ----------
for name in $ALL_NODES; do
  if ! node_ready "$name"; then
    warn "skipping $name (no real IP yet)"
    continue
  fi
  role="${name%%-*}"
  log "Preparing $name ($role)"
  if copy_to "$name" "$REMOTE_SCRIPT" "$REMOTE_SCRIPT" && run_on "$name" "sudo bash $REMOTE_SCRIPT $role"; then
    log "$name done"
  else
    warn "$name failed or is not reachable over SSH"
  fi
done

log "Finished. Next: run the network checks, then tests/check.sh preflight"