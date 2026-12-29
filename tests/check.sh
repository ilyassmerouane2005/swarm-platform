#!/usr/bin/env bash
# check.sh - verification checks for the platform. One file, one subcommand per stage.
#
# Usage (run from the operator machine, which must be in the tailnet):
#   bash tests/check.sh preflight [--quick]   stage 0-1: are the 5 VMs ready?
#   bash tests/check.sh gluster               stage 2: GlusterFS replica-3 + worker mounts
#   bash tests/check.sh cluster               stage 3: Docker Swarm quorum, labels, overlay nets
#   bash tests/check.sh harbor                stage 4: Harbor registry, CA trust, robot pulls
#   bash tests/check.sh metrics               stage 5: Prometheus targets, alert rules, Alertmanager
#   bash tests/check.sh coroot                stage 5: Coroot stack + node-agent on every VM
#   bash tests/check.sh update                stage 6: PressOn end to end, scale, rolling update with 0 failed requests
#   bash tests/check.sh all
#
#   VERBOSE=1 bash tests/check.sh preflight   show every pair / port, not just problems
#   --quick                                   skip the VXLAN overlay test (about 1 minute)
#
# Exit code: 0 = green (warnings allowed), 1 = at least one FAIL.
# Needs: your SSH key on every VM and passwordless sudo on every VM.

source "$(dirname "$0")/../scripts/lib.sh"
require_file "$NODES_FILE"
set +e   # a check must keep going after a failure (lib.sh turned errexit on)

VERBOSE="${VERBOSE:-0}"
OBS_NODE="${OBS_NODE:-worker-02}"
OVERLAY_NETS="${OVERLAY_NETS:-app-net obs-net}"
WORK="$(mktemp -d /tmp/swarm_check.XXXXXX)" || die "cannot create a temp folder in /tmp (disk full? run: df -h / /tmp)"

# ---------- Result helpers ----------
if [ -t 1 ]; then G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; N=$'\033[0m'; else G=""; R=""; Y=""; N=""; fi
PASS=0; FAIL=0; WARN=0
reset_counts() { PASS=0; FAIL=0; WARN=0; }
ok()      { echo "  ${G}PASS${N} $*"; PASS=$((PASS + 1)); }
bad()     { echo "  ${R}FAIL${N} $*"; FAIL=$((FAIL + 1)); }
wn()      { echo "  ${Y}WARN${N} $*"; WARN=$((WARN + 1)); }
info()    { echo "       $*"; }
detail()  { if [ "$VERBOSE" = "1" ]; then echo "       $*"; fi; }
section() { echo; echo "== $* =="; }

summary() {
  echo
  echo "Result: $PASS passed, $WARN warnings, $FAIL failed"
  if [ "$FAIL" -gt 0 ]; then
    echo "${R}RED${N}: fix the FAIL lines, then run this check again before starting the next stage."
    return 1
  fi
  if [ "$WARN" -gt 0 ]; then echo "${G}GREEN${N} (read the WARN lines)"; else echo "${G}GREEN${N}"; fi
  return 0
}

OVERLAY_ACTIVE=0
REACH=()
cleanup() {
  if [ "$OVERLAY_ACTIVE" = "1" ]; then
    local n
    for n in "${REACH[@]}"; do run_on "$n" "sudo -n ip link del pfvx0 2>/dev/null; true" >/dev/null 2>&1; done
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'echo; echo "interrupted"; exit 130' INT TERM

# =====================================================================
# Scripts that run ON the VMs (sent over SSH, nothing is installed there)
# =====================================================================

# Facts about one VM. args: name=ip ... (all nodes) -> lines "KEY value"
cat > "$WORK/facts.sh" << 'EOF'
#!/usr/bin/env bash
for kv in "$@"; do
  n="${kv%%=*}"
  echo "RESOLVE_$n $(getent hosts "$n" | awk '{print $1; exit}')"
done
echo "HOSTNAME $(hostname)"
echo "EPOCH $(date +%s)"
if sudo -n true 2>/dev/null; then echo "SUDO yes"; else echo "SUDO no"; fi
echo "TSIP $(sudo -n tailscale ip -4 2>/dev/null | head -n1)"
if sudo -n tailscale status > /dev/null 2>&1; then echo "TSUP yes"; else echo "TSUP no"; fi
echo "TSBOOT $(systemctl is-enabled tailscaled 2>/dev/null)"
echo "CHRONY $(chronyc tracking 2>/dev/null | awk -F' *: *' '/Leap status/{print $2}')"
echo "DISKS $(lsblk -dn -o TYPE 2>/dev/null | grep -c '^disk$')"
if [ -e /sys/kernel/btf/vmlinux ]; then echo "BTF yes"; else echo "BTF no"; fi
echo "UFW $(sudo -n ufw status 2>/dev/null | head -n1)"
echo "DOCKER $(docker --version 2>/dev/null | sed -E 's/Docker version ([^,]+),.*/\1/')"
echo "KERNEL $(uname -r)"
if command -v python3 > /dev/null; then echo "PYTHON yes"; else echo "PYTHON no"; fi
EOF

# TCP test from this VM to the others. args: name=ip ... (targets)
# open = something answers, closed = nobody listens yet but the path is open,
# blocked = packets dropped (firewall / tailnet ACL), error = other problem.
cat > "$WORK/tcp.sh" << 'EOF'
#!/usr/bin/env bash
PORTS="22 2377 7946 24007 24008 49152 443 9100 9323 8080 9090 9093"
tmp="$(mktemp -d)"
probe() {
  out="$(timeout 8 bash -c "exec 3<>/dev/tcp/$2/$3" 2>&1)"; rc=$?
  if   [ $rc -eq 0 ];   then s=open
  elif [ $rc -eq 124 ]; then s=blocked
  elif echo "$out" | grep -qi 'refused'; then s=closed
  else s=error; fi
  echo "TCP $1 $3 $s" > "$tmp/$1.$3"
}
for kv in "$@"; do
  n="${kv%%=*}"; ip="${kv#*=}"
  for p in $PORTS; do probe "$n" "$ip" "$p" & done
done
wait
cat "$tmp"/* 2>/dev/null
rm -rf "$tmp"
EOF

# Path quality from this VM to the others: Tailscale path (direct/relay, latency)
# and "do not fragment" pings. args: name=ip ... (targets)
cat > "$WORK/path.sh" << 'EOF'
#!/usr/bin/env bash
mtu="$(cat /sys/class/net/tailscale0/mtu 2>/dev/null || echo 1280)"
full=$((mtu - 28))
tmp="$(mktemp -d)"
one() {
  n="$1"; ip="$2"
  line="$(sudo -n tailscale ping -c 3 --timeout 3s "$ip" 2>&1 | grep pong | tail -n 1)"
  if [ -z "$line" ]; then mode=none; ms=-
  else
    case "$line" in *DERP*) mode=relay ;; *) mode=direct ;; esac
    ms="$(echo "$line" | sed -E 's/.* in ([0-9.]+[a-z]+).*/\1/')"
  fi
  if ping -c 2 -W 2 -M do -s 1200  "$ip" > /dev/null 2>&1; then a=yes; else a=no; fi
  if ping -c 2 -W 2 -M do -s "$full" "$ip" > /dev/null 2>&1; then b=yes; else b=no; fi
  echo "PATH $n $mode $ms $a $b" > "$tmp/$n"
}
for kv in "$@"; do one "${kv%%=*}" "${kv#*=}" & done
wait
echo "MTU $mtu"
cat "$tmp"/* 2>/dev/null
rm -rf "$tmp"
EOF

# UDP helper (python3): "listen SECONDS" or "send TAG IP..." on UDP 4789 and 7946
cat > "$WORK/udp.py" << 'EOF'
import socket, sys, time, select
PORTS = (4789, 7946)
if sys.argv[1] == "listen":
    end = time.time() + float(sys.argv[2])
    socks = []
    for p in PORTS:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.bind(("0.0.0.0", p))
            socks.append(s)
        except OSError as e:
            print("BINDFAIL %d %s" % (p, e), flush=True)
    print("READY", flush=True)
    while time.time() < end and socks:
        r, _, _ = select.select(socks, [], [], 0.5)
        for s in r:
            data, _addr = s.recvfrom(4096)
            print("GOT %d %s" % (s.getsockname()[1], data.decode(errors="replace")), flush=True)
else:
    tag = sys.argv[2]
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for _ in range(3):
        for ip in sys.argv[3:]:
            for p in PORTS:
                s.sendto(tag.encode(), (ip, p))
        time.sleep(0.2)
EOF

# =====================================================================
# preflight (stage 0-1)
# =====================================================================
R_UDP="/tmp/swarm_pf_udp.remote.py"
UOUT="/tmp/swarm_pf_udp.out"
UPID="/tmp/swarm_pf_udp.pid"
declare -A F   # facts: F["node.KEY"]=value

pf_nodes() {
  section "1. Nodes in nodes.env"
  local n missing=0
  for n in $ALL_NODES; do
    if node_ready "$n"; then
      detail "$n  $(node_ip "$n")  login: $(node_user "$n")  owner: $(node_owner "$n")"
    else
      bad "$n has no real Tailscale IP in nodes.env (placeholder or missing)"
      missing=1
    fi
  done
  if [ "$missing" = "0" ]; then ok "all 5 nodes have a Tailscale IP"; fi
}

pf_facts() {
  section "2. Each VM: SSH, sudo, Tailscale, clock, disk, eBPF, firewall, names"
  local n all_args="" t0 t1 out skew exp name got
  for n in $ALL_NODES; do
    if node_ready "$n"; then all_args="$all_args $n=$(node_ip "$n")"; fi
  done
  if node_ready manager-01; then all_args="$all_args registry.$DOMAIN=$(node_ip manager-01)"; fi

  for n in $ALL_NODES; do
    node_ready "$n" || continue
    echo "-- $n ($(node_user "$n")@$(node_ip "$n"))"
    t0=$(date +%s)
    if ! out="$(run_on "$n" "bash -s --$all_args" < "$WORK/facts.sh" 2> "$WORK/err.$n")"; then
      bad "$n: cannot run commands over SSH: $(head -n1 "$WORK/err.$n")"
      info "check: Tailscale up on $n? your SSH key in its ~/.ssh/authorized_keys? right user in nodes.env/.env?"
      continue
    fi
    t1=$(date +%s)
    REACH+=("$n")
    local key val
    while read -r key val; do
      if [ -n "$key" ]; then F["$n.$key"]="$val"; fi
    done <<< "$out"
    ok "$n: SSH works"

    if [ "${F[$n.SUDO]:-no}" = "yes" ]; then ok "$n: passwordless sudo"
    else bad "$n: sudo asks for a password (run: echo \"\$USER ALL=(ALL) NOPASSWD:ALL\" | sudo tee /etc/sudoers.d/90-\$USER)"; fi

    if [ "${F[$n.HOSTNAME]:-}" = "$n" ]; then ok "$n: hostname is correct"
    else bad "$n: hostname is '${F[$n.HOSTNAME]:-?}' (sudo hostnamectl set-hostname $n)"; fi

    if [ "${F[$n.TSUP]:-no}" = "yes" ]; then ok "$n: Tailscale connected"
    else bad "$n: Tailscale is not connected"; fi
    if [ "${F[$n.TSIP]:-}" = "$(node_ip "$n")" ]; then ok "$n: Tailscale IP matches nodes.env"
    else bad "$n: Tailscale IP is '${F[$n.TSIP]:-?}', nodes.env says '$(node_ip "$n")'"; fi
    if [ "${F[$n.TSBOOT]:-}" = "enabled" ]; then ok "$n: tailscaled starts at boot"
    else wn "$n: tailscaled is not enabled at boot (sudo systemctl enable --now tailscaled)"; fi

    if [ "${F[$n.CHRONY]:-}" = "Normal" ]; then ok "$n: clock synchronised (chrony)"
    else bad "$n: chrony is not synchronised (state: '${F[$n.CHRONY]:-none}'): wait a minute or run 01_prepare.sh"; fi
    skew=$(( ${F[$n.EPOCH]:-0} - (t0 + t1) / 2 ))
    if [ "$skew" -lt 0 ]; then skew=$(( -skew )); fi
    if [ "$skew" -le 5 ]; then detail "$n: clock differs from this machine by ${skew}s"
    else wn "$n: clock differs from this machine by ${skew}s (check chrony on both)"; fi

    case "$n" in
      manager-*)
        if [ "${F[$n.DISKS]:-0}" -ge 2 ]; then ok "$n: second disk present (Gluster brick)"
        else bad "$n: no second disk (needed for the Gluster brick)"; fi ;;
    esac

    if [ "${F[$n.BTF]:-no}" = "yes" ]; then ok "$n: eBPF prerequisite (BTF) present"
    else wn "$n: /sys/kernel/btf/vmlinux missing: Coroot may not work"; fi

    if [ "${F[$n.UFW]:-}" = "Status: active" ]; then ok "$n: ufw active"
    else bad "$n: ufw is not active (run 01_prepare.sh)"; fi

    if [ -n "${F[$n.DOCKER]:-}" ]; then ok "$n: Docker ${F[$n.DOCKER]} installed"
    else bad "$n: Docker not installed (run 01_prepare.sh)"; fi

    local wrong=""
    for name in $ALL_NODES "registry.$DOMAIN"; do
      if [ "$name" = "registry.$DOMAIN" ]; then exp="$(node_ip manager-01)"; else exp="$(node_ip "$name")"; fi
      got="${F[$n.RESOLVE_$name]:-}"
      if [ "$got" = "$exp" ]; then detail "$n: $name -> $got"
      else wrong="$wrong $name(${got:-nothing})"; fi
    done
    if [ -z "$wrong" ]; then ok "$n: all 5 names and registry.$DOMAIN resolve to the Tailscale IPs"
    else bad "$n: wrong name resolution:$wrong -> run 'bash scripts/00_hosts.sh --local' on $n"; fi
  done

  # same Docker version everywhere?
  local versions
  versions="$(for n in "${REACH[@]}"; do echo "${F[$n.DOCKER]:-}"; done | sort -u | grep -v '^$' | tr '\n' ' ')"
  if [ "$(echo "$versions" | wc -w)" -gt 1 ]; then wn "different Docker versions on the nodes: $versions(set DOCKER_VERSION in .env later)"; fi
}

pf_tcp() {
  section "3. TCP ports between all pairs (12 ports each)"
  local src dst args out tag port st total=12 bad_pairs=0 key
  declare -A BLOCKED
  for src in "${REACH[@]}"; do
    args=""
    for dst in "${REACH[@]}"; do
      if [ "$dst" != "$src" ]; then args="$args $dst=$(node_ip "$dst")"; fi
    done
    if ! out="$(run_on "$src" "bash -s --$args" < "$WORK/tcp.sh" 2>/dev/null)"; then
      bad "$src: could not run the port test"; continue
    fi
    while read -r tag dst port st; do
      if [ "$tag" != "TCP" ]; then continue; fi
      case "$st" in
        open|closed) ;;
        *) BLOCKED["$src>$dst"]="${BLOCKED["$src>$dst"]:-}$port($st) " ;;
      esac
    done <<< "$out"
  done
  for key in "${!BLOCKED[@]}"; do
    if [ "$(echo "${BLOCKED[$key]}" | wc -w)" -ge "$total" ]; then
      bad "${key/>/ -> }: ALL $total ports blocked (Tailscale down on one side? tailnet ACL? ufw not on tailscale0?)"
    else
      bad "${key/>/ -> }: ports not reachable: ${BLOCKED[$key]}"
    fi
    bad_pairs=$((bad_pairs + 1))
  done
  if [ "$bad_pairs" -eq 0 ]; then
    ok "every node reaches every other node on all $total TCP ports"
    detail "(a port with nobody listening yet is fine: only a blocked path is a failure)"
  else
    info "blocked = firewall or Tailscale ACL drops it. Check 'sudo ufw status' and the tailnet ACLs."
  fi
}

pf_udp() {
  section "4. UDP 4789 (VXLAN) and 7946 (Swarm discovery) between all pairs"
  local n dst src out ips lines port failed=0 skipped=0
  for n in "${REACH[@]}"; do
    if [ "${F[$n.PYTHON]:-no}" != "yes" ]; then bad "$n: python3 missing: cannot run the UDP test"; return; fi
    if ! copy_to "$n" "$WORK/udp.py" "$R_UDP"; then bad "$n: could not copy the UDP helper"; return; fi
  done
  declare -A LSTN
  for dst in "${REACH[@]}"; do
    LSTN[$dst]="$(run_on "$dst" "rm -f $UOUT; setsid nohup python3 $R_UDP listen 90 > $UOUT 2>&1 < /dev/null & echo \$! > $UPID; for i in \$(seq 1 25); do grep -q READY $UOUT 2>/dev/null && break; sleep 0.2; done; cat $UOUT" 2>&1)"
    if grep -q BINDFAIL <<< "${LSTN[$dst]}"; then
      wn "$dst: UDP 4789/7946 already in use (Swarm running?): UDP test skipped for this node"
      skipped=1
    fi
  done
  for src in "${REACH[@]}"; do
    ips=""
    for dst in "${REACH[@]}"; do
      if [ "$dst" != "$src" ]; then ips="$ips $(node_ip "$dst")"; fi
    done
    run_on "$src" "python3 $R_UDP send $src$ips" > /dev/null 2>&1
  done
  sleep 1
  for dst in "${REACH[@]}"; do
    out="$(run_on "$dst" "cat $UOUT; kill \$(cat $UPID) 2>/dev/null; true" 2>&1)"
    if grep -q BINDFAIL <<< "${LSTN[$dst]}"; then continue; fi
    for src in "${REACH[@]}"; do
      if [ "$src" = "$dst" ]; then continue; fi
      for port in 4789 7946; do
        if ! grep -qx "GOT $port $src" <<< "$out"; then
          bad "$src -> $dst: UDP $port did not arrive (ufw rule on tailscale0? tailnet ACL?)"
          failed=1
        fi
      done
    done
  done
  if [ "$failed" = "0" ] && [ "$skipped" = "0" ]; then ok "UDP 4789 and 7946 arrive between every pair"; fi
}

pf_path() {
  section "5. Tailscale path quality and packet size (MTU)"
  local src dst args out tag mtu mode ms a b p direct=0 relay=0 none=0 pairs=0 problems=0
  for src in "${REACH[@]}"; do
    args=""
    for dst in "${REACH[@]}"; do
      if [ "$dst" != "$src" ]; then args="$args $dst=$(node_ip "$dst")"; fi
    done
    if ! out="$(run_on "$src" "bash -s --$args" < "$WORK/path.sh" 2>/dev/null)"; then
      bad "$src: could not run the path test"; problems=$((problems + 1)); continue
    fi
    mtu=1280
    while read -r tag dst mode ms a b; do
      if [ "$tag" = "MTU" ]; then mtu="$dst"; continue; fi
      if [ "$tag" != "PATH" ]; then continue; fi
      pairs=$((pairs + 1))
      p="$src -> $dst"
      detail "$p: $mode $ms, DF 1200: $a, DF $((mtu - 28)): $b"
      case "$mode" in
        direct) direct=$((direct + 1)) ;;
        relay)  relay=$((relay + 1)); wn "$p goes through a Tailscale relay (DERP, $ms): slower, may hurt Gluster/Swarm" ;;
        *)      none=$((none + 1)) ;;
      esac
      if [ "$a" != "yes" ]; then
        bad "$p: a 1228-byte packet (do-not-fragment) does not get through: overlay MTU 1200 will fail"
        problems=$((problems + 1))
      elif [ "$b" != "yes" ]; then
        wn "$p: full-size packet (Tailscale MTU $mtu) does not get through"
      elif [ "$mode" = "none" ]; then
        wn "$p: packets pass but 'tailscale ping' gave no answer"
      fi
    done <<< "$out"
  done
  info "paths: $direct direct, $relay via relay, $none without Tailscale answer (of $pairs)"
  if [ "$pairs" -gt 0 ] && [ "$problems" -eq 0 ]; then ok "packets of 1228 bytes (do-not-fragment) pass on all $pairs paths"; fi
  info "record these conditions in docs/report.md (Tailscale MTU, direct/relay, latency)"
}

pf_overlay() {
  section "6. VXLAN overlay smoke test over Tailscale (MTU 1200, no Swarm needed)"
  local i j a b ia ib res err n=${#REACH[@]} tested=0 failed=0
  if [ "$n" -lt 2 ]; then wn "fewer than 2 reachable nodes: overlay test skipped"; return; fi
  OVERLAY_ACTIVE=1
  for ((i = 0; i < n; i++)); do
    for ((j = i + 1; j < n; j++)); do
      a="${REACH[$i]}"; b="${REACH[$j]}"; ia="$(node_ip "$a")"; ib="$(node_ip "$b")"
      # B: create its end of a temporary VXLAN tunnel
      run_on "$b" "sudo -n ip link del pfvx0 2>/dev/null; sudo -n ip link add pfvx0 type vxlan id 4242 local $ib remote $ia dstport 4789 && sudo -n ip addr add 10.77.0.2/30 dev pfvx0 && sudo -n ip link set pfvx0 mtu 1200 up" > "$WORK/vx.$b" 2>&1
      # A: create its end, ping through the tunnel with a 1172-byte do-not-fragment payload, remove the tunnel
      res="$(run_on "$a" "sudo -n ip link del pfvx0 2>/dev/null; sudo -n ip link add pfvx0 type vxlan id 4242 local $ia remote $ib dstport 4789 && sudo -n ip addr add 10.77.0.1/30 dev pfvx0 && sudo -n ip link set pfvx0 mtu 1200 up && sleep 1 && ping -c 3 -W 2 -M do -s 1172 10.77.0.2 > /dev/null 2>&1 && echo VX_OK || echo VX_FAIL; sudo -n ip link del pfvx0 2>/dev/null; true" 2>&1)"
      run_on "$b" "sudo -n ip link del pfvx0 2>/dev/null; true" > /dev/null 2>&1
      tested=$((tested + 1))
      if grep -q VX_OK <<< "$res"; then
        detail "$a <-> $b: VXLAN over Tailscale OK"
      else
        failed=$((failed + 1))
        err="$(printf '%s\n%s\n' "$res" "$(cat "$WORK/vx.$b")" | grep -v 'VX_FAIL' | grep -v '^$' | head -n1 | cut -c1-120)"
        bad "$a <-> $b: VXLAN over Tailscale failed at MTU 1200 ${err:+($err)}"
      fi
    done
  done
  OVERLAY_ACTIVE=0
  if [ "$failed" -eq 0 ]; then ok "VXLAN with MTU 1200 works between all $tested pairs"; fi
}

preflight() {
  reset_counts
  REACH=()
  local quick=0
  if [ "${1:-}" = "--quick" ]; then quick=1; fi
  echo "preflight on $(date '+%F %T') from $(hostname)"
  pf_nodes
  pf_facts
  if [ "${#REACH[@]}" -ge 2 ]; then
    pf_tcp
    pf_udp
    pf_path
    if [ "$quick" = "0" ]; then pf_overlay; else info "(--quick: overlay test skipped)"; fi
  else
    bad "fewer than 2 VMs reachable over SSH: network tests skipped"
  fi
  summary
}

# =====================================================================
# gluster (stage 2)
# =====================================================================
check_gluster() {
  reset_counts
  echo "gluster check on $(date '+%F %T') from $(hostname)"

  local m w n fs wfs peers vinfo vstatus auth_line missing_ip ip online heal_out heal_entries got brick_missing
  local test_token="check-gluster-$(date +%s)"
  local test_file="/mnt/gv_apps/.check_gluster_test"

  section "1. Managers: glusterd, XFS brick mount, fstab, and brick subdirectory"
  for m in $(nodes_by_role manager); do
    if ! node_ready "$m"; then bad "$m has no real Tailscale IP in nodes.env"; continue; fi

    if run_on "$m" "systemctl is-active --quiet glusterd" 2>/dev/null; then
      ok "$m: glusterd is active"
    else
      bad "$m: glusterd is not active (run 02_gluster.sh)"
    fi

    fs="$(run_on "$m" "mountpoint -q /data/brick1 && findmnt -no FSTYPE /data/brick1" 2>/dev/null)"
    if [ "$fs" = "xfs" ]; then
      ok "$m: /data/brick1 mounted as xfs"
    else
      bad "$m: /data/brick1 not mounted as xfs (got '${fs:-unmounted}')"
    fi

    if run_on "$m" "grep -q '[[:space:]]/data/brick1[[:space:]]' /etc/fstab" 2>/dev/null; then
      ok "$m: /data/brick1 present in /etc/fstab"
    else
      bad "$m: /data/brick1 missing from /etc/fstab"
    fi

    if run_on "$m" "sudo -n test -d /data/brick1/gv_apps" 2>/dev/null; then
      ok "$m: brick directory /data/brick1/gv_apps exists"
    else
      bad "$m: brick directory /data/brick1/gv_apps missing"
    fi
  done

  section "2. Trusted storage pool and volume gv_apps (from manager-01)"
  peers="$(run_on manager-01 "sudo -n gluster peer status" 2>/dev/null | grep -c 'Peer in Cluster (Connected)')"
  if [ "${peers:-0}" -ge 2 ]; then
    ok "manager-01 sees $peers connected peers (3-node trusted pool)"
  else
    bad "expected 2 connected Gluster peers on manager-01, found '${peers:-0}'"
  fi

  vinfo="$(run_on manager-01 "sudo -n gluster volume info gv_apps" 2>/dev/null)"
  if grep -q 'Status: Started' <<< "$vinfo"; then
    ok "volume gv_apps is Started"
  else
    bad "volume gv_apps is missing or not Started"
  fi

  if grep -qE 'Type: Replicate' <<< "$vinfo" && grep -qE 'Number of Bricks:.*= 3' <<< "$vinfo"; then
    ok "volume gv_apps is replica-3"
  else
    bad "volume gv_apps is not configured as replica-3"
  fi

  auth_line="$(awk -F': ' '/auth\.allow/{print $2}' <<< "$vinfo" | tr -d ' \r')"
  missing_ip=""
  for n in $ALL_NODES; do
    ip="$(node_ip "$n")"
    if ! grep -q ",$ip," <<< ",$auth_line,"; then
      missing_ip="$missing_ip $n($ip)"
    fi
  done
  if [ -z "$missing_ip" ]; then
    ok "auth.allow includes all 5 cluster Tailscale IPs"
  else
    bad "auth.allow missing IPs:$missing_ip (current: '${auth_line:-none}')"
  fi

  vstatus="$(run_on manager-01 "sudo -n gluster volume status gv_apps" 2>/dev/null)"
  online="$(awk '/^Brick/ && $(NF-1) == "Y"' <<< "$vstatus" | wc -l)"
  if [ "${online:-0}" -eq 3 ]; then
    ok "all 3 bricks report Online: Y"
  else
    bad "expected 3 online bricks, found '${online:-0}'"
  fi

  if heal_out="$(run_on manager-01 "sudo -n gluster volume heal gv_apps info" 2>/dev/null)"; then
    heal_entries="$(awk '/Number of entries:/{sum += $4} END{print sum + 0}' <<< "$heal_out")"
    if [ "${heal_entries:-0}" -eq 0 ]; then
      ok "no pending heal entries on gv_apps (0 entries)"
    else
      wn "gv_apps currently has $heal_entries entries waiting to heal"
    fi
  else
    bad "could not query 'gluster volume heal gv_apps info' on manager-01"
  fi

  section "3. Workers: FUSE mount and _netdev fstab entry"
  for w in $(nodes_by_role worker); do
    if ! node_ready "$w"; then bad "$w has no real Tailscale IP in nodes.env"; continue; fi

    # Open the folder first: with x-systemd.automount it is an 'autofs' placeholder until
    # first use. findmnt then lists autofs + fuse.glusterfs: the last line is the real mount.
    wfs="$(run_on "$w" "timeout 20 ls /mnt/gv_apps > /dev/null 2>&1; mountpoint -q /mnt/gv_apps && findmnt -no FSTYPE /mnt/gv_apps | tail -n 1" 2>/dev/null)"
    if [ "$wfs" = "fuse.glusterfs" ]; then
      ok "$w: /mnt/gv_apps mounted (fuse.glusterfs)"
    else
      bad "$w: /mnt/gv_apps not mounted as fuse.glusterfs (got '${wfs:-unmounted}')"
    fi

    if run_on "$w" "grep '[[:space:]]/mnt/gv_apps[[:space:]]' /etc/fstab | grep -q '_netdev' && grep '[[:space:]]/mnt/gv_apps[[:space:]]' /etc/fstab | grep -q 'backup-volfile-servers='" 2>/dev/null; then
      ok "$w: /etc/fstab has _netdev and backup-volfile-servers"
    else
      bad "$w: /etc/fstab entry for /mnt/gv_apps is missing _netdev or backup-volfile-servers"
    fi
  done

  section "4. Live replication test (worker-01 -> worker-02 + all 3 manager bricks)"
  if run_on worker-01 "echo '$test_token' | sudo -n tee '$test_file' > /dev/null" 2>/dev/null; then
    got="$(run_on worker-02 "cat '$test_file'" 2>/dev/null)"
    if [ "$got" = "$test_token" ]; then
      ok "file written on worker-01 read back identically on worker-02"
    else
      bad "replication mismatch: wrote '$test_token' on worker-01, read '${got:-nothing}' on worker-02"
    fi

    brick_missing=""
    for m in $(nodes_by_role manager); do
      if ! run_on "$m" "sudo -n test -f /data/brick1/gv_apps/.check_gluster_test" 2>/dev/null; then
        brick_missing="$brick_missing $m"
      fi
    done
    if [ -z "$brick_missing" ]; then
      ok "test file replicated to all 3 manager bricks"
    else
      bad "test file missing on manager brick(s):$brick_missing"
    fi

    run_on worker-02 "sudo -n rm -f '$test_file'" 2>/dev/null
  else
    bad "could not write test file to /mnt/gv_apps on worker-01"
  fi

  summary
}

# =====================================================================
# cluster (stage 3)
# =====================================================================
check_cluster() {
  reset_counts
  echo "cluster check on $(date '+%F %T') from $(hostname)"

  local mgr="" m n node_lines ready leaders reachable missing_nodes addr exp avail obs_val net drv att mtu subnet

  section "1. Swarm membership and 3-manager Raft quorum"
  for m in $(nodes_by_role manager); do
    node_ready "$m" || continue
    if node_lines="$(run_on "$m" "sudo -n docker node ls --format '{{.Hostname}}|{{.Status}}|{{.ManagerStatus}}'" 2>/dev/null)" && [ -n "$node_lines" ]; then
      mgr="$m"
      break
    fi
  done

  if [ -z "$mgr" ]; then
    bad "no Swarm manager answered 'docker node ls' (run 03_swarm.sh first)"
    summary
    return $?
  fi
  detail "queried Swarm state via $mgr"

  ready="$(awk -F'|' '$2 == "Ready" {c++} END{print c+0}' <<< "$node_lines")"
  leaders="$(awk -F'|' '$3 == "Leader" {c++} END{print c+0}' <<< "$node_lines")"
  reachable="$(awk -F'|' '$3 == "Reachable" {c++} END{print c+0}' <<< "$node_lines")"

  if [ "$ready" -eq 5 ]; then
    ok "all 5 Swarm nodes are Ready"
  else
    bad "expected 5 Ready Swarm nodes, found $ready"
  fi

  if [ "$leaders" -eq 1 ] && [ "$reachable" -eq 2 ]; then
    ok "Raft quorum healthy (1 Leader + 2 Reachable managers)"
  else
    bad "unexpected manager quorum: $leaders Leader, $reachable Reachable (expected 1 Leader + 2 Reachable)"
  fi

  missing_nodes=""
  for n in $ALL_NODES; do
    if ! awk -F'|' -v h="$n" '$1 == h {f=1} END{exit !f}' <<< "$node_lines"; then
      missing_nodes="$missing_nodes $n"
    fi
  done
  if [ -z "$missing_nodes" ]; then
    ok "all 5 expected hostnames are present in Swarm"
  else
    bad "missing Swarm nodes:$missing_nodes"
  fi

  section "2. Tailscale IP binding on every node"
  for n in $ALL_NODES; do
    if ! node_ready "$n"; then bad "$n has no real Tailscale IP in nodes.env"; continue; fi
    exp="$(node_ip "$n")"
    addr="$(run_on "$n" "sudo -n docker info --format '{{.Swarm.NodeAddr}}'" 2>/dev/null)"
    if [ "$addr" = "$exp" ]; then
      ok "$n: Swarm NodeAddr is Tailscale IP ($addr)"
    else
      bad "$n: Swarm NodeAddr is '${addr:-none}', expected Tailscale IP '$exp'"
    fi
  done

  section "3. Manager availability and observability node label"
  for m in $(nodes_by_role manager); do
    avail="$(run_on "$mgr" "sudo -n docker node inspect --format '{{.Spec.Availability}}' '$m'" 2>/dev/null)"
    if [ "$avail" = "active" ]; then
      ok "$m: availability is active"
    else
      bad "$m: availability is '${avail:-?}', expected active (do not drain managers)"
    fi
  done

  obs_val="$(run_on "$mgr" "sudo -n docker node inspect --format '{{with index .Spec.Labels \"obs\"}}{{.}}{{end}}' '$OBS_NODE'" 2>/dev/null)"
  if [ "$obs_val" = "true" ]; then
    ok "$OBS_NODE has label obs=true"
  else
    bad "$OBS_NODE is missing label obs=true (got '${obs_val:-none}')"
  fi

  section "4. Overlay networks ($OVERLAY_NETS) and MTU"
  for net in $OVERLAY_NETS; do
    drv="$(run_on "$mgr" "sudo -n docker network inspect --format '{{.Driver}}' '$net'" 2>/dev/null)"
    att="$(run_on "$mgr" "sudo -n docker network inspect --format '{{.Attachable}}' '$net'" 2>/dev/null)"
    mtu="$(run_on "$mgr" "sudo -n docker network inspect --format '{{with index .Options \"com.docker.network.driver.mtu\"}}{{.}}{{end}}' '$net'" 2>/dev/null)"
    subnet="$(run_on "$mgr" "sudo -n docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' '$net'" 2>/dev/null)"

    if [ "$drv" = "overlay" ] && [ "$att" = "true" ]; then
      ok "$net: overlay + attachable (subnet: ${subnet:-?})"
    else
      bad "$net: expected attachable overlay network (driver='${drv:-missing}', attachable='${att:-?}')"
      continue
    fi

    if [[ "$mtu" =~ ^[0-9]+$ ]] && [ "$mtu" -le 1200 ]; then
      ok "$net: MTU set to $mtu (safe over Tailscale)"
    else
      bad "$net: MTU is '${mtu:-default}', expected <= 1200"
    fi

    if grep -q '^10\.0\.2\.' <<< "$subnet"; then
      bad "$net: subnet $subnet collides with VirtualBox NAT (10.0.2.0/24)"
    fi
  done

  summary
}

# =====================================================================
# harbor (stage 4)
# =====================================================================
check_harbor() {
  reset_counts
  echo "harbor check on $(date '+%F %T') from $(hostname)"

  local reg="registry.$DOMAIN" img="registry.$DOMAIN/platform/hello-world:smoke"
  local out total sick health n pong m pw cfg scan

  section "1. Harbor on manager-01: containers and health"
  out="$(run_on manager-01 "sudo -n docker ps --filter label=com.docker.compose.project=harbor --format '{{.Names}}|{{.Status}}'" 2>/dev/null)"
  total="$(grep -c . <<< "$out")"
  if [ "$total" -ge 8 ]; then
    ok "manager-01: $total Harbor containers running"
  else
    bad "manager-01: only $total Harbor containers running, expected about 10 (run 04_harbor.sh, then: cd /opt/harbor/<version>/harbor && sudo docker compose ps)"
  fi
  sick="$(grep -Ei 'unhealthy|restarting' <<< "$out" | cut -d'|' -f1 | tr '\n' ' ')"
  if [ -z "$sick" ] && [ "$total" -gt 0 ]; then ok "no Harbor container is unhealthy or restarting"
  elif [ -n "$sick" ]; then bad "unhealthy or restarting Harbor containers: $sick"; fi

  health="$(run_on manager-01 "curl -fsS https://$reg/api/v2.0/health" 2>/dev/null \
            | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("none -"); sys.exit()
bad = [c["name"] for c in d.get("components", []) if c.get("status") != "healthy"]
names = [c["name"] for c in d.get("components", [])]
print(d.get("status", "none"), ",".join(bad) or "-", "trivy" if "trivy" in names else "notrivy")
' 2>/dev/null)"
  read -r st sickc trivy <<< "${health:-none - notrivy}"
  if [ "$st" = "healthy" ]; then ok "Harbor API reports healthy"
  else bad "Harbor API status is '${st}' (unhealthy components: ${sickc})"; fi
  if [ "$trivy" = "trivy" ]; then ok "Trivy scanner is installed"
  else bad "Trivy scanner is missing (04_harbor.sh runs install.sh --with-trivy)"; fi

  section "2. Every VM trusts the lab CA and reaches https://$reg"
  for n in $ALL_NODES; do
    node_ready "$n" || { bad "$n has no real Tailscale IP in nodes.env"; continue; }
    if ! run_on "$n" "test -s /etc/docker/certs.d/$reg/ca.crt" 2>/dev/null; then
      bad "$n: /etc/docker/certs.d/$reg/ca.crt missing (Docker will say 'x509: certificate signed by unknown authority')"
      continue
    fi
    pong="$(run_on "$n" "curl -fsS https://$reg/api/v2.0/ping" 2>/dev/null)"
    if [ "$pong" = "Pong" ]; then ok "$n: CA installed, HTTPS to $reg works"
    else bad "$n: CA installed but HTTPS to $reg fails (port 443 on manager-01? name in /etc/hosts? CA in system store?)"; fi
  done

  section "3. Project 'platform': robot pulls work, anonymous pulls are refused"
  for m in manager-02 manager-03; do
    if run_on "$m" "sudo -n docker pull -q $img > /dev/null" 2>/dev/null; then
      ok "$m: pulls $img with the robot account"
    else
      bad "$m: cannot pull $img (robot login missing? run 04_harbor.sh)"
    fi
  done
  if run_on worker-01 "sudo -n docker logout $reg > /dev/null 2>&1; sudo -n docker pull -q $img > /dev/null" 2>/dev/null; then
    wn "worker-01 pulled $img without logging in: is project 'platform' public?"
  else
    ok "worker-01 without login is refused (project is private; Swarm passes credentials with --with-registry-auth)"
  fi

  section "4. Trivy scan of the smoke image"
  pw="${HARBOR_ADMIN_PASSWORD:-}"
  if [ -z "$pw" ]; then
    wn "HARBOR_ADMIN_PASSWORD not in .env on this machine: scan check skipped"
  else
    cfg="$WORK/curl.admin"
    ( umask 077; pw="${pw//\\/\\\\}"; pw="${pw//\"/\\\"}"; printf 'user = "admin:%s"\n' "$pw" > "$cfg" )
    scan="$(curl -sS -K "$cfg" "https://$reg/api/v2.0/projects/platform/repositories/hello-world/artifacts?with_scan_overview=true" 2>/dev/null \
            | python3 -I -c '
import json, sys
try:
    arts = json.load(sys.stdin)
except Exception:
    print("none"); sys.exit()
states = []
for a in arts if isinstance(arts, list) else []:
    for v in (a.get("scan_overview") or {}).values():
        states.append(v.get("scan_status", "?"))
print(" ".join(states) or "none")
' 2>/dev/null)"
    rm -f "$cfg"
    case " $scan " in
      *" Success "*) ok "Trivy scanned the smoke image (scan on push works)" ;;
      *" Running "*|*" Pending "*|*" Queued "*) wn "Trivy scan still running ($scan): run this check again in a minute" ;;
      *) bad "no successful Trivy scan for platform/hello-world (status: ${scan:-none}). Trigger one in the web UI: Projects > platform > hello-world > Scan" ;;
    esac
  fi

  summary
}

# =====================================================================
# Later stages: add one function per stage here and call it from the case below
# =====================================================================
# Prints "name current/desired" for each service of a Swarm stack (asked on manager-01)
stack_services() {
  run_on manager-01 "sudo -n docker service ls --filter label=com.docker.stack.namespace=$1 --format '{{.Name}} {{.Replicas}}'" 2>/dev/null
}

# PASS/FAIL for each expected service of a stack: check_services STACK "svc:desired ..." [SCRIPT]
check_services() {
  local stack="$1" want="$2" script="${3:-05_observability.sh}" lines item svc des got
  lines="$(stack_services "$stack")"
  if [ -z "$lines" ]; then
    bad "stack '$stack' is not deployed (run $script)"
    return
  fi
  for item in $want; do
    svc="${stack}_${item%%:*}"; des="${item##*:}"
    got="$(awk -v s="$svc" '$1 == s { print $2 }' <<< "$lines")"
    if [ "$got" = "$des/$des" ]; then ok "$svc running ($got)"
    elif [ -z "$got" ]; then bad "$svc missing from stack '$stack'"
    else bad "$svc running ${got%% *} (expected $des/$des). Look at: sudo docker service ps $svc --no-trunc"; fi
  done
}

# =====================================================================
# metrics (stage 5): Prometheus, node-exporter, Alertmanager
# =====================================================================
check_metrics() {
  reset_counts
  echo "metrics check on $(date '+%F %T') from $(hostname)"
  local w2 prom am out down rules watchdog others
  w2="$(node_ip "$OBS_NODE")"
  prom="http://$w2:9090"
  am="http://$w2:9093"

  section "1. Swarm stack 'obs'"
  check_services obs "prometheus:1 alertmanager:1 node-exporter:5"

  section "2. Prometheus on $OBS_NODE"
  if curl -fsS -m 8 "$prom/-/healthy" > /dev/null 2>&1; then ok "Prometheus answers on $prom"
  else bad "Prometheus does not answer on $prom (sudo docker service logs obs_prometheus)"; fi

  out="$(curl -fsS -m 10 "$prom/api/v1/targets?state=active" 2>/dev/null | python3 -I -c '
import json, sys
try:
    ts = json.load(sys.stdin)["data"]["activeTargets"]
except Exception:
    sys.exit()
for t in ts:
    print(t["labels"]["job"], t["labels"]["instance"], t["health"])
' 2>/dev/null)"
  local job n count
  for job in node docker; do
    count="$(awk -v j="$job" '$1 == j && $3 == "up"' <<< "$out" | wc -l)"
    down="$(awk -v j="$job" '$1 == j && $3 != "up" { printf "%s ", $2 }' <<< "$out")"
    if [ "$count" -eq 5 ]; then ok "job '$job': 5/5 VMs scraped"
    else bad "job '$job': $count/5 up. Down: ${down:-none listed} (port $([ "$job" = node ] && echo 9100 || echo 9323) open on tailscale0?)"; fi
  done
  for job in prometheus alertmanager; do
    if awk -v j="$job" '$1 == j && $3 == "up"' <<< "$out" | grep -q .; then ok "job '$job' is up"
    else bad "job '$job' is not up"; fi
  done

  rules="$(curl -fsS -m 10 "$prom/api/v1/rules" 2>/dev/null | python3 -I -c '
import json, sys
try:
    gs = json.load(sys.stdin)["data"]["groups"]
except Exception:
    print(0); sys.exit()
print(sum(len(g["rules"]) for g in gs))
' 2>/dev/null)"
  if [ "${rules:-0}" -ge 5 ]; then ok "$rules alert rules loaded from alerts.yml"
  else bad "only ${rules:-0} alert rules loaded (alerts.yml mounted? sudo docker service logs obs_prometheus)"; fi

  section "3. Alerting chain: Prometheus -> Alertmanager"
  watchdog="$(curl -fsS -m 10 "$am/api/v2/alerts" 2>/dev/null | python3 -I -c '
import json, sys
try:
    alerts = json.load(sys.stdin)
except Exception:
    print("noanswer"); sys.exit()
names = [a["labels"].get("alertname") for a in alerts]
print("yes" if "Watchdog" in names else "no", " ".join(sorted(set(n for n in names if n != "Watchdog"))))
' 2>/dev/null)"
  case "$watchdog" in
    yes*) ok "Alertmanager received the Watchdog test alert (whole chain works)"
          others="${watchdog#yes}"; others="${others# }"
          if [ -n "$others" ]; then wn "other alerts firing now: $others"; fi ;;
    no*)  bad "Alertmanager answers but has no Watchdog alert yet (wait 1 minute, then check again)" ;;
    *)    bad "Alertmanager does not answer on $am" ;;
  esac

  summary
}

# =====================================================================
# coroot (stage 5): Coroot stack + node-agent on every VM
# =====================================================================
check_coroot() {
  reset_counts
  echo "coroot check on $(date '+%F %T') from $(hostname)"
  local w2 code n st restarts
  w2="$(node_ip "$OBS_NODE")"

  section "1. Swarm stack 'coroot'"
  check_services coroot "server:1 clickhouse:1 cluster-agent:1"

  section "2. Coroot web UI"
  code="$(curl -s -m 8 -o /dev/null -w '%{http_code}' "http://$w2:8080/" 2>/dev/null)"
  case "$code" in
    2??|3??) ok "Coroot answers on http://$OBS_NODE:8080 (HTTP $code)" ;;
    *)       bad "Coroot does not answer on http://$w2:8080 (HTTP ${code:-none}). Look at: sudo docker service logs coroot_server" ;;
  esac

  section "3. coroot-node-agent on every VM (docker run, privileged)"
  for n in $ALL_NODES; do
    node_ready "$n" || { bad "$n has no real Tailscale IP in nodes.env"; continue; }
    read -r st restarts <<< "$(run_on "$n" "sudo -n docker inspect -f '{{.State.Status}} {{.RestartCount}}' coroot-node-agent" 2>/dev/null)"
    if [ "$st" = "running" ] && [ "${restarts:-0}" -lt 3 ]; then
      ok "$n: node-agent running"
    elif [ "$st" = "running" ]; then
      wn "$n: node-agent running but restarted $restarts times (sudo docker logs coroot-node-agent)"
    else
      bad "$n: node-agent is '${st:-missing}' (run 05_observability.sh, then: sudo docker logs coroot-node-agent)"
    fi
  done
  info "Open http://$OBS_NODE:8080 from a VM: the 5 VMs must appear under Nodes."

  summary
}

# =====================================================================
# update (stage 6): PressOn end to end, scale, rolling update under load
# =====================================================================
PILOT_STACK="pilot"

# update_probe URL CURL_CONFIG OUT: one GET every 0.2 s until $WORK/probe.stop exists.
# Writes "HTTP_CODE SECONDS" per request in OUT (000 = no answer).
update_probe() {
  while [ ! -e "$WORK/probe.stop" ]; do
    curl -s -m 10 -o /dev/null -w '%{http_code} %{time_total}\n' -K "$2" "$1" >> "$3" 2>/dev/null
    sleep 0.2
  done
}

check_update() {
  reset_counts
  echo "update check on $(date '+%F %T') from $(hostname)"
  local ip site repo email token code where out img cur next state pid t0 t1 total failed slow
  ip="$(node_ip "$OBS_NODE")"
  site="http://$ip:8000"
  repo="registry.$DOMAIN/platform/presson-api"
  email="${PILOT_DEMO_EMAIL:-demo@lab.local}"

  section "1. Swarm stack '$PILOT_STACK'"
  check_services "$PILOT_STACK" "web:1 api:2 db:1" 06_pilot.sh
  where="$(run_on manager-01 "sudo -n docker service ps ${PILOT_STACK}_web ${PILOT_STACK}_api ${PILOT_STACK}_db --filter desired-state=running --format '{{.Name}}@{{.Node}}'" 2>/dev/null \
           | sed 's/\.[0-9]*@/@/' | sort | uniq -c | awk '{ printf "%s x%s  ", $2, $1 }')"
  info "running on: ${where:-unknown}"

  section "2. PressOn through nginx on $OBS_NODE:8000"
  if curl -fsS -m 8 "$site/" 2>/dev/null | grep -qE 'id="?app"?'; then ok "the site answers: $site"
  else bad "the site does not answer on $site (sudo docker service logs ${PILOT_STACK}_web)"; fi

  if [ -z "${PILOT_DEMO_PASSWORD:-}" ]; then
    bad "PILOT_DEMO_PASSWORD is not in .env (run scripts/06_pilot.sh first)"
    summary; return
  fi
  token="$(E="$email" P="$PILOT_DEMO_PASSWORD" python3 -I -c 'import json, os; print(json.dumps({"email": os.environ["E"], "password": os.environ["P"]}))' \
           | curl -s -m 15 -H 'Content-Type: application/json' --data-binary @- "$site/api/auth/login" 2>/dev/null \
           | python3 -I -c '
import json, sys
try:
    print(json.load(sys.stdin).get("token", ""))
except Exception:
    pass' 2>/dev/null)"
  if [ -n "$token" ]; then ok "demo account $email logs in (nginx -> api -> database)"
  else bad "login of $email failed (logs: sudo docker service logs ${PILOT_STACK}_api)"; summary; return; fi
  ( umask 077; printf 'header = "Authorization: Bearer %s"\n' "$token" > "$WORK/curl.auth" )
  code="$(curl -s -m 10 -o /dev/null -w '%{http_code}' -K "$WORK/curl.auth" "$site/api/users/profile" 2>/dev/null)"
  if [ "$code" = "200" ]; then ok "GET /api/users/profile answers 200 (the request used in part 4)"
  else bad "GET /api/users/profile answers HTTP ${code:-none} (expected 200)"; summary; return; fi

  section "3. Scale the API to 3 copies, then back to 2"
  if run_on manager-01 "timeout 180 sudo -n docker service scale --detach=false ${PILOT_STACK}_api=3 > /dev/null 2>&1"; then
    out="$(stack_services "$PILOT_STACK" | awk -v s="${PILOT_STACK}_api" '$1 == s { print $2 }')"
    if [ "$out" = "3/3" ]; then ok "scaled to 3 copies (3/3 running)"
    else bad "after scaling, ${PILOT_STACK}_api is ${out:-unknown} (expected 3/3)"; fi
  else
    bad "docker service scale ${PILOT_STACK}_api=3 did not finish within 3 minutes"
  fi
  if run_on manager-01 "timeout 180 sudo -n docker service scale --detach=false ${PILOT_STACK}_api=2 > /dev/null 2>&1"; then
    ok "back to 2 copies"
  else
    bad "could not scale back to 2 copies"
  fi

  section "4. Rolling update of ${PILOT_STACK}_api while requests run"
  img="$(run_on manager-01 "sudo -n docker service inspect ${PILOT_STACK}_api --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}'" 2>/dev/null)"
  img="${img%%@*}"; cur="${img##*:}"
  if [ "$cur" = "1.0" ]; then next="1.1"; else next="1.0"; fi
  info "version $cur -> $next, one copy at a time, new copy healthy before the old one stops"
  rm -f "$WORK/probe.stop"; : > "$WORK/probe.out"
  update_probe "$site/api/users/profile" "$WORK/curl.auth" "$WORK/probe.out" &
  pid=$!
  sleep 3
  t0=$(date +%s)
  run_on manager-01 "timeout 300 sudo -n docker service update --detach=false --quiet --with-registry-auth --image $repo:$next ${PILOT_STACK}_api > /dev/null 2>&1"
  t1=$(date +%s)
  sleep 5
  touch "$WORK/probe.stop"; wait "$pid" 2>/dev/null

  total="$(wc -l < "$WORK/probe.out")"
  failed="$(awk '$1 != "200"' "$WORK/probe.out" | wc -l)"
  slow="$(awk 'BEGIN { m = 0 } $2 > m { m = $2 } END { printf "%.2f", m }' "$WORK/probe.out")"
  state="$(run_on manager-01 "sudo -n docker service inspect ${PILOT_STACK}_api --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}} {{.Spec.TaskTemplate.ContainerSpec.Image}}'" 2>/dev/null)"
  img="${state#* }"; img="${img%%@*}"; state="${state%% *}"
  if [ "$state" = "completed" ] && [ "${img##*:}" = "$next" ]; then ok "update to $next completed in $((t1 - t0)) s"
  else bad "update not completed (state '${state:-none}', image ${img##*/}). Look at: sudo docker service ps ${PILOT_STACK}_api"; fi
  if [ "$total" -lt 10 ]; then
    bad "the probe sent only $total requests"
  elif [ "$failed" -eq 0 ]; then
    ok "$total requests during the update, 0 failed (slowest: $slow s)"
  else
    bad "$failed of $total requests failed during the update. Codes: $(awk '$1 != "200" { print $1 }' "$WORK/probe.out" | sort | uniq -c | awk '{ printf "%s x%s  ", $2, $1 }')"
  fi
  info "for the report: failed_requests=$failed total_requests=$total update_time=$((t1 - t0))s"

  summary
}

usage() { echo "usage: bash tests/check.sh preflight [--quick] | gluster | cluster | harbor | metrics | coroot | update | all"; }

case "${1:-}" in
  preflight) shift; preflight "$@"; rc=$? ;;
  cluster)   check_cluster; rc=$? ;;
  gluster)   check_gluster; rc=$? ;;
  harbor)    check_harbor;  rc=$? ;;
  metrics)   check_metrics; rc=$? ;;
  coroot)    check_coroot;  rc=$? ;;
  update)    check_update;  rc=$? ;;
  all)       rc=0
             preflight     || rc=1
             check_gluster || rc=1
             check_cluster || rc=1
             check_harbor  || rc=1
             check_metrics || rc=1
             check_coroot  || rc=1
             check_update  || rc=1 ;;
  *)         usage; rc=2 ;;
esac
exit "$rc"