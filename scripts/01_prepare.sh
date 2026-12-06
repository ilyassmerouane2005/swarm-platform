#!/usr/bin/env bash
# 01_prepare.sh - prepares every ready VM for the cluster.
# On each VM it: installs packages, sets up chrony (clock), installs Docker,
# writes /etc/docker/daemon.json, configures the ufw firewall, hardens SSH,
# and checks hostname, Tailscale, the data disk (managers only), clock and
# eBPF support.
# Safe to run again: every step checks before it changes anything.
#
# Usage:
#   bash scripts/01_prepare.sh --local   run ON a VM: prepares only this machine
#                                        (its hostname must be manager-01, worker-02, ...)
#   bash scripts/01_prepare.sh           run from an admin machine: prepares every
#                                        ready VM over SSH
#
# Remote requirements: your SSH key on every VM, and passwordless sudo
# (see docs/runbook.md). Tailscale must already be installed and connected.
#
# How it works: the commands that must run ON the VM are written into a small
# file (REMOTE_SCRIPT). For each VM we copy that file there and run it with sudo.

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

REMOTE_SCRIPT="/tmp/swarm_prepare_remote.sh"
# Different name on the VMs, so running this script ON a VM never copies a file onto itself
R_REMOTE="/tmp/swarm_prepare_run.sh"

# ---------- Step 1: write the script that will run on the VMs ----------
cat > "$REMOTE_SCRIPT" << 'REMOTE'
#!/usr/bin/env bash
# usage: swarm_prepare_run.sh NAME [EXPECTED_TAILSCALE_IP] [DOCKER_VERSION]
set -eu
set -o pipefail
NAME="$1"                       # e.g. manager-01
EXPECTED_IP="${2:-}"            # IP from nodes.env (empty = skip that check)
DOCKER_VERSION="${3:-}"         # empty = latest
ROLE="${NAME%%-*}"              # manager or worker
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
say() { echo "   - $*"; }
# A fresh VM may still be running automatic updates: wait for the apt lock
APT="apt-get -o DPkg::Lock::Timeout=180"

# 1) Packages
say "installing packages"
$APT update -qq
$APT install -y -qq chrony ufw curl ca-certificates jq xfsprogs > /dev/null

# 2) Clock sync (clock drift breaks Raft and TLS)
say "enabling chrony"
systemctl enable --now chrony > /dev/null 2>&1

# 3) Docker
if command -v docker > /dev/null; then
  say "docker already installed"
else
  say "installing docker (needs internet)"
  curl -fsSL https://get.docker.com -o /tmp/get-docker.sh
  if [ -n "$DOCKER_VERSION" ]; then export VERSION="$DOCKER_VERSION"; fi
  if ! sh /tmp/get-docker.sh > /tmp/get-docker.log 2>&1; then
    tail -n 20 /tmp/get-docker.log
    echo "   ! docker install FAILED (log: /tmp/get-docker.log)"
    exit 1
  fi
  command -v docker > /dev/null || { echo "   ! docker install FAILED"; exit 1; }
fi
usermod -aG docker "${SUDO_USER:-root}" 2>/dev/null || true

# 4) Docker daemon.json (log rotation + engine metrics on port 9323)
# Do NOT add "live-restore": it does not work with Swarm.
# The metrics port listens on all interfaces but ufw only opens it on tailscale0.
mkdir -p /etc/docker
newjson="$(mktemp)"
cat > "$newjson" << 'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "metrics-addr": "0.0.0.0:9323"
}
JSON
if ! cmp -s "$newjson" /etc/docker/daemon.json; then
  say "writing daemon.json and restarting docker"
  cp "$newjson" /etc/docker/daemon.json
  systemctl restart docker
else
  say "daemon.json already up to date"
fi
rm -f "$newjson"
systemctl enable docker > /dev/null 2>&1
systemctl is-active --quiet docker || { echo "   ! docker is not running"; exit 1; }

# 5) Firewall: deny everything, then open the project ports on tailscale0 only
say "configuring ufw"
ufw default deny incoming > /dev/null
ufw default allow outgoing > /dev/null
# Allow SSH coming through a VirtualBox NAT port-forward from the host computer
# (harmless if you do not use a port-forward)
ufw allow from 10.0.2.2 to any port 22 proto tcp > /dev/null
# 49152:49251 = Gluster brick ports (one port per brick, we have one)
for rule in 22/tcp 2377/tcp 7946/tcp 7946/udp 4789/udp 24007:24008/tcp \
            49152:49251/tcp 443/tcp 9100/tcp 9323/tcp 8080/tcp 9090/tcp 9093/tcp; do
  port="${rule%/*}"; proto="${rule#*/}"
  ufw allow in on tailscale0 to any port "$port" proto "$proto" > /dev/null
done
ufw --force enable > /dev/null

# 6) SSH hardening: no root login, no passwords (keys only)
# Only done if the login user already has an SSH public key installed, otherwise
# turning passwords off would lock you out of the VM.
login_user="${SUDO_USER:-}"
login_home="$(getent passwd "$login_user" 2>/dev/null | cut -d: -f6 || true)"
if [ -n "$login_home" ] && grep -qE '^(ssh-|ecdsa-|sk-)' "$login_home/.ssh/authorized_keys" 2>/dev/null; then
  # File name starts with 00 so it is read before the cloud-init file.
  # KbdInteractiveAuthentication must be off too, otherwise PAM can still ask for a password.
  cat > /etc/ssh/sshd_config.d/00-hardening.conf << 'SSH'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
SSH
  if sshd -t; then
    say "hardening ssh"
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
  else
    rm -f /etc/ssh/sshd_config.d/00-hardening.conf
    echo "   ! sshd config test failed, hardening removed"
  fi
else
  echo "   ! SKIPPED ssh hardening: no public key in ~/.ssh/authorized_keys for '$login_user' (add your key, then run again)"
fi

# ---------- Checks (they only warn, they never stop the script) ----------
echo "   Checks:"
# Hostname (Swarm names its nodes after the hostname)
if [ "$(hostname)" = "$NAME" ]; then echo "   OK   hostname is $NAME"
else echo "   WARN hostname is '$(hostname)', expected '$NAME' (sudo hostnamectl set-hostname $NAME)"; fi

# Tailscale connected, started at boot, and the IP matches nodes.env
if tailscale status > /dev/null 2>&1; then
  echo "   OK   tailscale is connected"
  ts_ip="$(tailscale ip -4 2>/dev/null | head -n1 || true)"
  if [ -z "$EXPECTED_IP" ]; then echo "   --   no IP in nodes.env to compare with (tailscale IP: ${ts_ip:-?})"
  elif [ "$ts_ip" = "$EXPECTED_IP" ]; then echo "   OK   tailscale IP $ts_ip matches nodes.env"
  else echo "   WARN tailscale IP is '${ts_ip:-?}' but nodes.env says '$EXPECTED_IP'"; fi
else
  echo "   WARN tailscale is not connected"
fi
if systemctl is-enabled --quiet tailscaled 2>/dev/null; then echo "   OK   tailscaled starts at boot"
else echo "   WARN tailscaled is not enabled at boot (sudo systemctl enable --now tailscaled)"; fi

# Data disk (managers need a second disk for the Gluster brick)
if [ "$ROLE" = "manager" ]; then
  disks=$(lsblk -dn -o TYPE | grep -c '^disk$' || true)
  if [ "$disks" -ge 2 ]; then echo "   OK   second disk found"
  else echo "   WARN no second disk found (needed for the Gluster brick)"; fi
fi

# Clock
clock="$(chronyc tracking 2>/dev/null || true)"
if grep -q 'Leap status.*Normal' <<< "$clock"; then echo "   OK   chrony is synchronised"
elif [ -n "$clock" ]; then echo "   WARN chrony is running but not synchronised yet (wait a minute, run again)"
else echo "   WARN chrony is not answering"; fi

# Firewall and SSH state
if ufw status | grep -q 'Status: active'; then echo "   OK   ufw is active"
else echo "   WARN ufw is not active"; fi
echo "   ssh: $(sshd -T 2>/dev/null | grep -iE '^(passwordauthentication|permitrootlogin) ' | tr '\n' ' ')"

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
  expected=""
  if node_ready "$me"; then expected="$(node_ip "$me")"; fi
  log "Preparing this machine ($me)"
  sudo bash "$REMOTE_SCRIPT" "$me" "$expected" "$DOCKER_VERSION"
  log "Finished. Read the Checks above and look for WARN lines."
  exit 0
fi

# ---------- Step 2: run it on every VM that is ready (over SSH) ----------
failed=0
for name in $ALL_NODES; do
  if ! node_ready "$name"; then
    warn "skipping $name (no real IP yet)"
    continue
  fi
  log "Preparing $name"
  if copy_to "$name" "$REMOTE_SCRIPT" "$R_REMOTE" \
     && run_on "$name" "sudo -n bash $R_REMOTE $name $(node_ip "$name") '$DOCKER_VERSION' && rm -f $R_REMOTE"; then
    log "$name done"
  else
    warn "$name failed. Check: Tailscale up? SSH key installed? passwordless sudo? correct IP/user in nodes.env?"
    failed=$((failed + 1))
  fi
done

if [ "$failed" -gt 0 ]; then
  warn "$failed VM(s) failed: fix them and run this script again"
  exit 1
fi
log "Finished. Read the WARN lines above, then: tests/check.sh preflight"