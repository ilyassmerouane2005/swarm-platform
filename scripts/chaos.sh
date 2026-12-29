#!/usr/bin/env bash
# chaos.sh - failure tests S1-S4 of docs/design.md (section 7), adapted to PressOn.
#
# Each scenario breaks one thing on purpose, measures how the platform reacts
# and ends with a "for the report" line. Run ONE scenario at a time, and run
# "bash tests/check.sh cluster" (green) between two scenarios.
#
# Usage (ON manager-01, from the repo folder):
#   bash scripts/chaos.sh status                   health + leftovers, before/after a scenario
#   bash scripts/chaos.sh load start [SECONDS]     traffic in the background: 5 API requests/s
#                                                  as the demo account (stops alone after 1800 s)
#   bash scripts/chaos.sh load stop                stops it: failed/total requests, longest outage
#   bash scripts/chaos.sh manager [NODE]           S1 (H1): hard power-off of a manager (not manager-01)
#   bash scripts/chaos.sh worker [NODE]            S2 (H4): hard power-off of a worker (default worker-01)
#   bash scripts/chaos.sh storage [NODE]           S3 (H2): power-off of a GlusterFS server while
#                                                  worker-01 writes a file every 0.5 s (default manager-02)
#   bash scripts/chaos.sh cpu [NODE] [SECONDS]     S4 (H5): all CPUs of a worker busy (default worker-01,
#                                                  300 s): the HighCpu alert must fire
#   bash scripts/chaos.sh latency [MS] [SECONDS] [SERVICE]
#                                                  S4 (H5): every packet sent by pilot_db waits MS ms
#                                                  (default 200 ms for 180 s): the API slows down,
#                                                  Coroot shows where
#
# Power-offs: the design asks for a HARD power-off, not "sudo poweroff". This
# script cannot reach the laptops, so it prints the command for the VM's owner
# and measures from the moment the VM stops answering. Optional in nodes.env:
#   manager-02_VM=manager-2    the VM's name in VirtualBox (default: the node name)
#   manager-02_OWNER=Ali       who runs the command
# worker-01 runs in WSL2: its command is "wsl --terminate <distro>".
#
# cpu and latency undo themselves at the end, also after Ctrl+C or a lost SSH
# link (the target VM has its own timer). Every scenario run is saved in
# /tmp/chaos_<scenario>_<date>.log on manager-01, for docs/report.md.
#
# Optional in .env: CHAOS_FORCE=1 runs the cases the script refuses (cpu on a
# manager, a worker power-off when no other worker can take its tasks),
# CHAOS_WRITER (the node that writes in "storage", default worker-01).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"
set +e   # the scenarios run commands that fail on purpose (lib.sh turned errexit on)

OBS_NODE="${OBS_NODE:-worker-02}"
OBS_IP="$(node_ip "$OBS_NODE")"
SITE="http://$OBS_IP:8000"
API_URL="$SITE/api/users/profile"
PROM="http://$OBS_IP:9090"
STACK="pilot"
VOLUME="gv_apps"
DEMO_EMAIL="${PILOT_DEMO_EMAIL:-demo@lab.local}"
FORCE="${CHAOS_FORCE:-0}"
STATE_DIR="/tmp/chaos"   # files kept between "load start" and "load stop"
LOG=""
T_OFF=0; T_BACK=0; T_READY=0

# ---------- Small helpers ----------
D()   { sudo -n docker "$@"; }
on()  { run_on "$@" < /dev/null; }      # ssh must never read this script's input
now() { date +%s; }
at()  { date -d "@$1" +%T; }            # at EPOCH -> 14:05:09
ago() { echo $(( $(now) - $1 )); }      # ago EPOCH -> seconds since then

FAILS=0
REPORT=""
section() { echo; echo "== $* =="; }
pass()    { echo "  PASS $*"; }
fail()    { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
info()    { echo "       $*"; }
report()  { REPORT="$REPORT $*"; }

finish() {
  echo
  echo "for the report:$REPORT"
  echo "log of this run: $LOG"
  if [ "$FAILS" -gt 0 ]; then
    echo "Result: $FAILS check(s) failed (a failed hypothesis is a result too: explain it in docs/report.md)"
    return 1
  fi
  echo "Result: every check passed"
  echo "Before the next scenario: bash tests/check.sh cluster (must be green)"
}

# Commands to run when the script ends (normal end, error, Ctrl+C)
ON_EXIT=""
on_exit() { ON_EXIT="$1; $ON_EXIT"; }
cleanup() {
  if [ -n "$ON_EXIT" ]; then eval "$ON_EXIT" > /dev/null 2>&1; fi
  ON_EXIT=""
}
trap cleanup EXIT
trap 'echo; warn "interrupted: undoing what this run changed"; exit 130' INT TERM

# need_num VALUE MIN MAX NAME -> stops unless VALUE is a whole number in [MIN, MAX]
need_num() {
  case "$1" in ''|*[!0-9]*) die "$4 must be a whole number, not '$1'" ;; esac
  { [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; } || die "$4 must be between $2 and $3"
}

# wait_for MAX_SECONDS COMMAND... -> runs COMMAND every 2 s until it succeeds (0) or MAX passes (1)
wait_for() {
  local max="$1" t0
  shift
  t0=$(now)
  until "$@"; do
    [ "$(ago "$t0")" -ge "$max" ] && return 1
    sleep 2
  done
}

# ---------- Swarm ----------
# node_state NODE -> "Ready Active Leader" (status, availability, manager status)
node_state() {
  D node ls --format '{{.Hostname}} {{.Status}} {{.Availability}} {{.ManagerStatus}}' 2> /dev/null \
    | awk -v n="$1" '$1 == n { $1 = ""; sub(/^ /, ""); print }'
}
leader()     { D node ls --format '{{.Hostname}} {{.ManagerStatus}}' 2> /dev/null | awk '$2 == "Leader" { print $1 }'; }
has_leader() { [ -n "$(leader)" ]; }
is_ready()   { case "$(node_state "$1")" in Ready*) return 0 ;; esac; return 1; }
is_down()    { case "$(node_state "$1")" in Down*|Unknown*|Disconnected*) return 0 ;; esac; return 1; }
manager_ok() { case "$(node_state "$1")" in "Ready "*Reachable|"Ready "*Leader) return 0 ;; esac; return 1; }
answers()    { timeout 3 bash -c "</dev/tcp/$(node_ip "$1")/22" 2> /dev/null; }   # SSH port answers

# api_elsewhere NODE -> success when every pilot_api copy runs on another node
api_elsewhere() {
  local want have
  want="$(D service inspect "${STACK}_api" --format '{{.Spec.Mode.Replicated.Replicas}}' 2> /dev/null)"
  have="$(D service ps "${STACK}_api" --filter desired-state=running --format '{{.Node}} {{.CurrentState}}' 2> /dev/null \
          | awk -v n="$1" '$1 != n && $2 == "Running"' | wc -l)"
  [ -n "$want" ] && [ "$have" -ge "$want" ]
}

# ---------- GlusterFS (manager-01 is one of the servers) ----------
# brick_online NODE -> success when NODE's brick of the volume is online
brick_online() {
  local ip
  ip="$(node_ip "$1")"
  sudo -n gluster volume status "$VOLUME" detail 2> /dev/null \
    | awk '/^Brick +:/ { b = $NF } /^Online +:/ { print b, $NF }' \
    | awk -v a="$ip:" -v b="$1:" '(index($1, a) == 1 || index($1, b) == 1) && $2 == "Y" { f = 1 } END { exit !f }'
}
# heal_count -> pending self-heal entries, or "unknown" while a brick is unreachable
heal_count() {
  sudo -n gluster volume heal "$VOLUME" info 2> /dev/null \
    | awk '/^Number of entries:/ { if ($4 ~ /^[0-9]+$/) s += $4; else u = 1; seen = 1 }
           END { if (u || !seen) print "unknown"; else print s + 0 }'
}
heal_zero() { [ "$(heal_count)" = "0" ]; }

# ---------- Prometheus ----------
# alert_state NAME [INSTANCE] -> firing, pending, none (or unknown if Prometheus does not answer)
alert_state() {
  curl -s -m 8 "$PROM/api/v1/alerts" 2> /dev/null | A="$1" I="${2:-}" python3 -I -c '
import json, os, sys
try:
    alerts = json.load(sys.stdin)["data"]["alerts"]
except Exception:
    print("unknown"); sys.exit()
state = "none"
for a in alerts:
    l = a["labels"]
    if l.get("alertname") == os.environ["A"] and os.environ["I"] in ("", l.get("instance", "")):
        if a["state"] == "firing": state = "firing"
        elif state == "none": state = "pending"
print(state)'
}
alert_firing() { [ "$(alert_state "$1" "${2:-}")" = "firing" ]; }

# ---------- PressOn ----------
# probe [CURL_CONFIG] -> "HTTP_CODE SECONDS" for one API request through nginx (000 = no answer).
# Without a login the API answers 401 (that still proves nginx -> api works).
probe() {
  local r
  if [ -n "${1:-}" ]; then r="$(curl -s -m 10 -o /dev/null -w '%{http_code} %{time_total}' -K "$1" "$API_URL" 2> /dev/null)"
  else r="$(curl -s -m 10 -o /dev/null -w '%{http_code} %{time_total}' "$API_URL" 2> /dev/null)"; fi
  echo "${r:-000 10}"
}
# net_note "CODE SECONDS" -> a note when a request got no answer because manager-01 itself lost the
# network (all traffic goes through the Tailscale relay): that is not the failure being tested
net_note() {
  if [ "${1%% *}" = "000" ] && ! answers "$OBS_NODE"; then
    echo " (manager-01 cannot reach $OBS_NODE: network problem, not this test)"
  fi
}
# median FILE -> median of the last column; stats FILE [OK_CODES] -> one summary line
median() { awk '{ print $NF }' "$1" | sort -n | awk '{ v[NR] = $1 } END { if (NR) printf "%.3f", v[int((NR + 1) / 2)]; else print 0 }'; }
stats() {
  local f="$1" ok="${2:-200}" n failed max
  n=$(wc -l < "$f")
  [ "$n" -gt 0 ] || { echo "requests=0"; return; }
  failed=$(awk -v ok=" $ok " 'index(ok, " " $(NF-1) " ") == 0' "$f" | wc -l)
  max=$(awk '{ print $NF }' "$f" | sort -n | tail -n 1)
  echo "requests=$n failed=$failed median=$(median "$f")s max=${max}s"
}

# login FILE -> logs in as the demo account and writes a curl config with the token in FILE
login() {
  local token
  [ -n "${PILOT_DEMO_PASSWORD:-}" ] || die "PILOT_DEMO_PASSWORD is not in .env (run scripts/06_pilot.sh first)"
  token="$(E="$DEMO_EMAIL" P="$PILOT_DEMO_PASSWORD" python3 -I -c 'import json, os; print(json.dumps({"email": os.environ["E"], "password": os.environ["P"]}))' \
           | curl -s -m 15 -H 'Content-Type: application/json' --data-binary @- "$SITE/api/auth/login" 2> /dev/null \
           | python3 -I -c '
import json, sys
try:
    print(json.load(sys.stdin).get("token", ""))
except Exception:
    pass' 2> /dev/null)"
  [ -n "$token" ] || die "login of $DEMO_EMAIL failed: is PressOn up? (bash tests/check.sh update, part 2)"
  ( umask 077; printf 'header = "Authorization: Bearer %s"\n' "$token" > "$1" )
}

# ---------- Power-off / power-on by the VM's owner ----------
# power_cmds NODE -> sets OWNER, OFF_CMD and ON_CMD (run on the computer that runs the VM)
power_cmds() {
  local vm virt vbox='& "C:\Program Files\Oracle\VirtualBox\VBoxManage.exe"'
  vm="$(node_get "$1" VM)"; vm="${vm:-$1}"
  OWNER="$(node_owner "$1")"; OWNER="${OWNER:-the owner of $1}"
  virt="$(on "$1" "systemd-detect-virt" 2> /dev/null)"
  if [ "$virt" = "wsl" ]; then
    OFF_CMD="wsl --terminate $vm      (PowerShell; the distro name is in: wsl -l -v)"
    ON_CMD="wsl -d $vm      (and keep that window open)"
  else
    OFF_CMD="$vbox controlvm \"$vm\" poweroff      (PowerShell; Linux/macOS: VBoxManage controlvm \"$vm\" poweroff)"
    ON_CMD="$vbox startvm \"$vm\"      (or start it from the VirtualBox window)"
  fi
}

# wait_power_off NODE -> asks for the power-off, waits until the VM stops answering, sets T_OFF
wait_power_off() {
  local t0 miss=0 first=0
  echo
  echo "  >>> $OWNER: hard power-off of $1 NOW, on the computer that runs it:"
  echo "      $OFF_CMD"
  echo
  log "waiting until $1 stops answering (up to 15 minutes, Ctrl+C to cancel)"
  t0=$(now)
  while [ "$miss" -lt 2 ]; do   # 2 misses in a row: one lost packet over the relay is not a power-off
    if answers "$1"; then miss=0
    else [ "$miss" -eq 0 ] && first=$(now); miss=$((miss + 1)); fi
    [ "$(ago "$t0")" -ge 900 ] && die "$1 still answers after 15 minutes: nothing was tested"
    sleep 1
  done
  T_OFF=$first
  log "$(at "$T_OFF") $1 stopped answering: the clock starts now"
}

# wait_power_on NODE -> asks for the power-on, waits for Swarm Ready; sets T_BACK and T_READY
wait_power_on() {
  echo
  echo "  >>> $OWNER: power $1 back on:"
  echo "      $ON_CMD"
  echo
  log "waiting for $1 to come back (up to 30 minutes)"
  wait_for 1800 answers "$1" || die "$1 did not come back within 30 minutes"
  T_BACK=$(now)
  log "$(at "$T_BACK") $1 answers again"
  if wait_for 600 is_ready "$1"; then
    T_READY=$(now)
    pass "$1 is Ready in the Swarm again, $((T_READY - T_BACK)) s after it answered"
    report "ready_after_boot=$((T_READY - T_BACK))s"
  else
    fail "$1 answers but is not Ready after 10 minutes (sudo docker node ls; on $1: sudo systemctl status docker)"
  fi
}

# ---------- Traffic generator ----------
load_running() { [ -f "$STATE_DIR/load.pid" ] && kill -0 "$(cat "$STATE_DIR/load.pid")" 2> /dev/null; }
load_hint() {
  if load_running; then log "traffic generator running ($(wc -l < "$STATE_DIR/load.out") requests so far)"
  else warn "no traffic running. For failed-request numbers, start it first: bash scripts/chaos.sh load start"; fi
}
load_report() {
  local f="$STATE_DIR/load.out" first last longest
  [ -s "$f" ] || { info "no request recorded"; return; }
  first=$(head -n 1 "$f" | cut -d' ' -f1); last=$(tail -n 1 "$f" | cut -d' ' -f1)
  info "from $(at "$first") to $(at "$last"): $(stats "$f")"
  if awk '$2 != "200"' "$f" | grep -q .; then
    info "codes of the failed requests: $(awk '$2 != "200" { print $2 }' "$f" | sort | uniq -c | awk '{ printf "%s x%s  ", $2, $1 }')"
    # longest run of failed requests: seconds and start time
    longest="$(awk '{ if ($2 != "200") { if (!s) s = $1; e = $1 }
                      else if (s) { d = e - s + 1; if (d > m) { m = d; ms = s }; s = 0 } }
                    END { if (s) { d = e - s + 1; if (d > m) { m = d; ms = s } }; if (m) print m, ms }' "$f")"
    [ -n "$longest" ] && info "longest outage: about ${longest%% *} s, from $(at "${longest#* }")"
  fi
  echo "for the report: load $(stats "$f") from $(at "$first") to $(at "$last")"
}

chaos_load() {
  local secs i
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" || die "cannot create $STATE_DIR"
  case "${1:-status}" in
    start)
      secs="${2:-1800}"
      need_num "$secs" 10 7200 SECONDS
      load_running && die "already running (stop it with: bash scripts/chaos.sh load stop)"
      login "$STATE_DIR/curl.auth"
      rm -f "$STATE_DIR/load.stop"; : > "$STATE_DIR/load.out"
      setsid nohup bash -c '
        end=$(( $(date +%s) + $1 ))
        while [ ! -e "$2/load.stop" ] && [ "$(date +%s)" -lt "$end" ]; do
          r="$(curl -s -m 10 -o /dev/null -w "%{http_code} %{time_total}" -K "$2/curl.auth" "$3" 2> /dev/null)"
          echo "$(date +%s) ${r:-000 10}" >> "$2/load.out"
          sleep 0.2
        done' _ "$secs" "$STATE_DIR" "$API_URL" > /dev/null 2>&1 < /dev/null &
      echo $! > "$STATE_DIR/load.pid"
      sleep 2
      load_running || die "the traffic generator stopped at once (look at $STATE_DIR/load.out)"
      log "traffic generator started: GET /api/users/profile as $DEMO_EMAIL every 0.2 s, at most $secs s"
      log "numbers so far: bash scripts/chaos.sh load status    stop it: bash scripts/chaos.sh load stop"
      ;;
    stop)
      [ -f "$STATE_DIR/load.out" ] || die "no traffic generator was started"
      touch "$STATE_DIR/load.stop"
      for i in $(seq 1 12); do load_running || break; sleep 1; done
      load_running && kill "$(cat "$STATE_DIR/load.pid")" 2> /dev/null
      log "traffic generator stopped"
      load_report
      rm -f "$STATE_DIR/curl.auth" "$STATE_DIR/load.pid"
      ;;
    status)
      if load_running; then log "traffic generator running"; else log "traffic generator not running"; fi
      load_report
      ;;
    *) die "usage: bash scripts/chaos.sh load start [SECONDS] | stop | status" ;;
  esac
}

# ---------- status ----------
chaos_status() {
  local m r
  section "Swarm"
  D node ls --format '{{.Hostname}} {{.Status}} {{.Availability}} {{.ManagerStatus}}' 2> /dev/null | sed 's/^/       /' \
    || info "docker node ls fails: no leader?"
  section "PressOn"
  D service ls --filter "label=com.docker.stack.namespace=$STACK" --format '{{.Name}} {{.Replicas}}' 2> /dev/null | sed 's/^/       /'
  r="$(probe)"; info "API through nginx: HTTP ${r%% *} in ${r#* } s (401 without a login = OK)"
  section "GlusterFS volume $VOLUME"
  for m in $(nodes_by_role manager); do
    if brick_online "$m"; then info "$m brick online"; else info "$m brick OFFLINE"; fi
  done
  info "pending heal entries: $(heal_count)"
  section "Alerts firing (Watchdog is always there)"
  curl -s -m 8 "$PROM/api/v1/alerts" 2> /dev/null | python3 -I -c '
import json, sys
try:
    for a in json.load(sys.stdin)["data"]["alerts"]:
        print("       %-8s %s %s" % (a["state"], a["labels"].get("alertname"), a["labels"].get("instance", "")))
except Exception:
    print("       Prometheus does not answer")'
  section "Chaos leftovers"
  if load_running; then info "traffic generator running (bash scripts/chaos.sh load stop)"; else info "no traffic generator"; fi
}

# ---------- S1: manager ----------
chaos_manager() {
  local n="${1:-}" l m t was_leader=no r
  l="$(leader)"
  [ -n "$l" ] || die "the Swarm has no leader right now: fix that first (sudo docker node ls)"
  for m in $(nodes_by_role manager); do
    is_ready "$m" || die "$m is not Ready: with a manager already missing, losing another one stops the Swarm (quorum: 2 of 3)"
  done
  if [ -z "$n" ]; then
    if [ "$l" != "manager-01" ]; then n="$l"; else n="manager-02"; fi
  fi
  case "$n" in
    manager-02|manager-03) ;;
    manager-01) die "not manager-01: this script runs there, and it holds Harbor and serves the GlusterFS mounts" ;;
    *) die "$n is not a manager: use manager-02 or manager-03" ;;
  esac
  [ "$n" = "$l" ] && was_leader=yes
  section "S1 (H1): hard power-off of manager $n (leader now: $l)"
  [ "$n" = "$OBS_NODE" ] && warn "$n also runs Prometheus, Coroot and the PressOn web: the site is down and NodeDown cannot fire during this test"
  load_hint
  power_cmds "$n"
  wait_power_off "$n"
  report "S1 node=$n was_leader=$was_leader"

  if wait_for 180 has_leader; then
    t=$(ago "$T_OFF")
    pass "the Swarm has a leader $t s after the power-off: $(leader)"
    report "leader=$(leader) leader_after=${t}s"
  else
    fail "no leader 180 s after the power-off (2 managers left should be enough)"
    report "leader=none"
  fi

  # A label on a service is a change the managers must agree on (Raft), and restarts no container
  t=$(now)
  if timeout 60 sudo -n docker service update --detach=true --label-add "chaos.s1=$(date +%s)" "${STACK}_web" > /dev/null 2>&1; then
    pass "docker service update works without $n ($(ago "$t") s)"
    report "service_update=ok"
  else
    fail "docker service update failed or took more than 60 s"
    report "service_update=failed"
  fi

  if wait_for 120 is_down "$n"; then
    pass "the Swarm marks $n Down, $(ago "$T_OFF") s after the power-off"
    report "swarm_down_after=$(ago "$T_OFF")s"
  else
    fail "$n is still '$(node_state "$n")' 2 minutes after the power-off"
  fi

  if [ "$n" = "$OBS_NODE" ]; then
    info "NodeDown: not tested (Prometheus runs on $n)"
  elif wait_for 300 alert_firing NodeDown "$n"; then
    pass "alert NodeDown fires for $n, $(ago "$T_OFF") s after the power-off"
    report "nodedown_after=$(ago "$T_OFF")s"
  else
    fail "NodeDown is not firing for $n 5 minutes after the power-off ($PROM/alerts)"
  fi

  r="$(probe)"
  if [ "${r%% *}" = "401" ]; then pass "PressOn still answers through nginx (HTTP 401 without a login)"
  elif [ "$n" = "$OBS_NODE" ]; then info "PressOn: HTTP ${r%% *} (expected: its web runs on $n)"
  else fail "PressOn answers HTTP ${r%% *} while $n is off"; fi

  wait_power_on "$n"
  if wait_for 300 manager_ok "$n"; then pass "$n is a manager again ($(node_state "$n"))"
  else fail "$n is '$(node_state "$n")', not a Reachable manager"; fi
  sudo -n docker service update --detach=true --label-rm chaos.s1 "${STACK}_web" > /dev/null 2>&1
  finish
}

# ---------- S2: worker ----------
chaos_worker() {
  local n="${1:-worker-01}" w others=0 db_here=no t r
  case "$n" in worker-01|worker-02) ;; *) die "$n is not a worker: use worker-01 or worker-02" ;; esac
  has_leader || die "the Swarm has no leader right now: fix that first (sudo docker node ls)"
  is_ready "$n" || die "$n is not Ready: nothing to power off"
  for w in $(nodes_by_role worker); do
    [ "$w" = "$n" ] && continue
    case "$(node_state "$w")" in "Ready Active"*) others=$((others + 1)) ;; esac
  done
  [ "$(D node inspect "$n" --format '{{index .Spec.Labels "pilot_db"}}' 2> /dev/null)" = "true" ] && db_here=yes
  section "S2 (H4): hard power-off of worker $n"
  if [ "$others" -eq 0 ]; then
    [ "$FORCE" = "1" ] || die "no other Ready+Active worker: pilot_api could not move and PressOn would stop. First: sudo docker node update --availability active <other worker> (CHAOS_FORCE=1 runs it anyway)"
    warn "no other Ready+Active worker: pilot_api cannot move (CHAOS_FORCE=1)"
  fi
  if [ "$db_here" = "yes" ]; then
    warn "pilot_db keeps its files on $n's own disk (PILOT_DB_STORAGE=local): it cannot move, so"
    warn "logins and API calls that need the database fail until $n is back. That is the price of"
    warn "local storage (GlusterFS was too slow over the Tailscale relay, see 06_pilot.sh)."
  fi
  load_hint
  power_cmds "$n"
  wait_power_off "$n"
  report "S2 node=$n db_on_node=$db_here"

  if wait_for 180 is_down "$n"; then
    pass "the Swarm marks $n Down, $(ago "$T_OFF") s after the power-off"
    report "swarm_down_after=$(ago "$T_OFF")s"
  else
    fail "$n is still '$(node_state "$n")' 3 minutes after the power-off"
  fi

  if wait_for 300 api_elsewhere "$n"; then
    t=$(ago "$T_OFF")
    pass "every pilot_api copy runs on another worker, $t s after the power-off"
    report "api_moved_after=${t}s"
  else
    fail "pilot_api did not move within 5 minutes (sudo docker service ps ${STACK}_api)"
    report "api_moved=no"
  fi

  if wait_for 300 alert_firing NodeDown "$n"; then
    pass "alert NodeDown fires for $n, $(ago "$T_OFF") s after the power-off"
    report "nodedown_after=$(ago "$T_OFF")s"
  else
    fail "NodeDown is not firing for $n 5 minutes after the power-off ($PROM/alerts)"
  fi
  r="$(probe)"
  info "API right now: HTTP ${r%% *} (401 = the API answers; calls that need pilot_db wait for it)"

  wait_power_on "$n"
  info "Swarm does not move tasks back by itself. To spread pilot_api again (rolling, no downtime):"
  info "sudo docker service update --force ${STACK}_api"
  finish
}

# ---------- S3: storage ----------
# The writer: one small file every 0.5 s, one log line per write "EPOCH ok|fail SECONDS"
write_writer() {
  cat > "$STATE_DIR/writer.sh" <<'EOF'
#!/bin/bash
# chaos.sh storage: writes one small file every 0.5 s on GlusterFS (stops after 1 hour)
dir=/mnt/gv_apps/chaos; log=/tmp/chaos_writer.log; stop=/tmp/chaos_writer.stop
mkdir -p "$dir"; : > "$log"; rm -f "$stop"
end=$(( $(date +%s) + 3600 )); i=0
while [ ! -e "$stop" ] && [ "$(date +%s)" -lt "$end" ]; do
  i=$((i + 1)); a=$(date +%s.%N)
  if timeout 10 sh -c "echo $i > $dir/f$i"; then r=ok; else r=fail; fi
  b=$(date +%s.%N)
  echo "$(date +%s) $r $(awk -v a="$a" -v b="$b" 'BEGIN { printf "%.2f", b - a }')" >> "$log"
  sleep 0.5
done
EOF
}
# writer_stats NODE FROM [TO] -> "writes failed slowest" between two times
writer_stats() {
  on "$1" "awk -v a=$2 -v b=${3:-9999999999} '\$1 >= a && \$1 <= b { n++; if (\$2 != \"ok\") f++; if (\$3 > m) m = \$3 } END { printf \"%d %d %.2f\", n, f, m }' /tmp/chaos_writer.log"
}

chaos_storage() {
  local n="${1:-manager-02}" w="${CHAOS_WRITER:-worker-01}" m h t i s cnt failed slow rc
  case "$n" in
    manager-02|manager-03) ;;
    manager-01) die "not manager-01: the workers mount the volume from it and this script runs there" ;;
    *) die "$n is not a GlusterFS server: use manager-02 or manager-03" ;;
  esac
  for m in $(nodes_by_role manager); do
    brick_online "$m" || die "the brick of $m is offline already: fix it first (sudo gluster volume status $VOLUME)"
  done
  h="$(heal_count)"
  [ "$h" = "0" ] || die "heal info shows '$h' pending entries: wait for 0 first (sudo gluster volume heal $VOLUME info)"
  on "$w" "ls /mnt/gv_apps > /dev/null 2>&1; mountpoint -q /mnt/gv_apps"; rc=$?
  [ "$rc" -eq 255 ] && die "cannot reach $w over SSH right now (Tailscale relay?): try again in a minute"
  [ "$rc" -eq 0 ] || die "$w has no /mnt/gv_apps mounted"

  section "S3 (H2): hard power-off of GlusterFS server $n while $w writes"
  [ "$n" = "$OBS_NODE" ] && warn "$n also runs Prometheus, Coroot and the PressOn web: they are down during the test"
  write_writer
  copy_to "$w" "$STATE_DIR/writer.sh" /tmp/chaos_writer.sh < /dev/null || die "could not copy the writer to $w"
  on "$w" "sudo -n nohup setsid bash /tmp/chaos_writer.sh > /dev/null 2>&1 < /dev/null &" || die "could not start the writer on $w"
  on_exit "on $w 'sudo -n touch /tmp/chaos_writer.stop'"
  log "writer started on $w: one file every 0.5 s in /mnt/gv_apps/chaos (log: $w:/tmp/chaos_writer.log)"
  sleep 10
  read -r cnt failed slow <<< "$(writer_stats "$w" 0)"
  info "before the power-off: $cnt writes, $failed failed, slowest $slow s"

  power_cmds "$n"
  wait_power_off "$n"
  report "S3 node=$n writer=$w"
  log "keep $n off for at least 1 minute: the writer keeps going"
  for i in 1 2 3 4 5 6; do
    sleep 10
    read -r cnt failed slow <<< "$(writer_stats "$w" "$T_OFF")"
    info "+$(ago "$T_OFF") s: $cnt writes since the power-off, $failed failed, slowest $slow s"
  done

  wait_power_on "$n"
  if wait_for 300 brick_online "$n"; then pass "the brick of $n is online again, $(ago "$T_BACK") s after the VM answered"
  else fail "the brick of $n is still offline 5 minutes after the VM answered (on $n: sudo systemctl status glusterd)"; fi
  t=$(now)
  if wait_for 900 heal_zero; then
    pass "self-heal done: 0 pending entries, $(ago "$t") s after the brick came back"
    report "heal_after=$(ago "$t")s"
  else
    fail "heal info is at '$(heal_count)' entries, not 0, after 15 minutes (sudo gluster volume heal $VOLUME info)"
    report "heal=not_zero"
  fi

  on "$w" "sudo -n touch /tmp/chaos_writer.stop"
  sleep 2
  read -r cnt failed slow <<< "$(writer_stats "$w" "$T_OFF" "$T_BACK")"
  if [ "${cnt:-0}" -eq 0 ]; then
    fail "no write was recorded while $n was off (look at $w:/tmp/chaos_writer.log)"
  elif [ "$failed" -eq 0 ]; then
    pass "$cnt writes while $n was off, 0 failed (slowest $slow s)"
  else
    fail "$failed of $cnt writes failed while $n was off (slowest $slow s; a write fails after 10 s)"
    info "GlusterFS waits network.ping-timeout (42 s by default) before it gives up on a dead server:"
    info "writes hang that long, then go on with the 2 other bricks"
  fi
  report "writes_while_off=$cnt failed=$failed slowest=${slow}s"
  read -r cnt failed slow <<< "$(writer_stats "$w" 0)"
  info "whole run: $cnt writes, $failed failed"
  on "$w" "sudo -n rm -rf /mnt/gv_apps/chaos /tmp/chaos_writer.stop /tmp/chaos_writer.sh"
  finish
}

# ---------- S4: cpu ----------
chaos_cpu() {
  local n="${1:-worker-01}" secs="${2:-300}" t0 pend=0 fire=0 st r left ld
  need_num "$secs" 60 1800 SECONDS
  case "$n" in
    worker-01|worker-02) ;;
    manager-01|manager-02|manager-03)
      [ "$FORCE" = "1" ] || die "not on a manager: in our tests a manager at 100% CPU lost the Raft leader (CHAOS_FORCE=1 runs it anyway)" ;;
    *) die "unknown node $n" ;;
  esac
  is_ready "$n" || die "$n is not Ready"
  [ "$(alert_state HighCpu "$n")" = "none" ] || die "HighCpu is already pending or firing for $n: wait until it clears"
  section "S4a (H5): every CPU of $n busy for $secs s"
  info "alert HighCpu (config/alerts.yml): average CPU above 85% for 2 minutes"
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
  : > "$STATE_DIR/cpu_before"
  for i in 1 2 3 4 5; do probe >> "$STATE_DIR/cpu_before"; sleep 1; done

  # one endless loop per CPU, each stopped by "timeout"; ": chaos-burn" marks them for pkill
  on "$n" "nohup setsid sh -c 'i=0; c=\$(nproc); while [ \$i -lt \$c ]; do i=\$((i + 1)); timeout $secs sh -c \": chaos-burn; while :; do :; done\" & done; wait' > /dev/null 2>&1 < /dev/null &" \
    || die "could not start the CPU load on $n"
  t0=$(now)
  on_exit "on $n \"pkill -f 'chaos[-]burn'; true\""
  log "$(at "$t0") CPU load started on $n ($(on "$n" nproc) CPUs); it stops by itself after $secs s"
  : > "$STATE_DIR/cpu_during"
  while [ "$(ago "$t0")" -lt "$secs" ]; do
    sleep 15
    r="$(probe)"; echo "$r" >> "$STATE_DIR/cpu_during"
    st="$(alert_state HighCpu "$n")"
    if [ "$st" = "pending" ] && [ "$pend" -eq 0 ]; then pend=$(ago "$t0"); fi
    if [ "$st" = "firing" ] && [ "$fire" -eq 0 ]; then fire=$(ago "$t0"); [ "$pend" -eq 0 ] && pend=$fire; fi
    ld="$(on "$n" "cut -d' ' -f1 /proc/loadavg")" || ld="? (no SSH answer)"
    info "+$(ago "$t0") s: load $ld, HighCpu $st, API ${r#* } s (HTTP ${r%% *})$(net_note "$r")"
  done
  sleep 5
  # "; true": pgrep exits 1 when it finds nothing, so a failure here can only be SSH
  if ! left="$(on "$n" "pgrep -fc 'chaos[-]burn'; true")"; then
    fail "cannot reach $n over SSH to check that the CPU load stopped (each loop has its own $secs s timeout)"
  elif [ "$left" = "0" ]; then
    pass "the CPU load stopped by itself"
  else
    on "$n" "pkill -f 'chaos[-]burn'; true"
    warn "$left busy loops were still running on $n: stopped now"
  fi

  if [ "$fire" -gt 0 ]; then
    pass "HighCpu went pending after about $pend s and fired after about $fire s"
    report "S4cpu node=$n highcpu_pending_after=${pend}s highcpu_firing_after=${fire}s"
  else
    fail "HighCpu did not fire within $secs s (state now: $(alert_state HighCpu "$n"); $PROM/alerts)"
    report "S4cpu node=$n highcpu=not_fired"
  fi
  info "API before: $(stats "$STATE_DIR/cpu_before" 401)"
  info "API during: $(stats "$STATE_DIR/cpu_during" 401)"
  report "api_median_before=$(median "$STATE_DIR/cpu_before")s api_median_during=$(median "$STATE_DIR/cpu_during")s"
  info "HighCpu goes back to inactive about 2 minutes after the load stops"
  finish
}

# ---------- S4: latency ----------
# netem.sh add|del PID MS: delay on every network interface of one container (its network namespace)
write_netem() {
  cat > "$STATE_DIR/netem.sh" <<'EOF'
#!/bin/sh
# chaos.sh latency: add or remove a netem delay on every interface of one container
act="$1"; pid="$2"; ms="${3:-0}"
for d in $(nsenter -t "$pid" -n ip -o link show | awk -F': ' '{ print $2 }' | cut -d@ -f1); do
  [ "$d" = "lo" ] && continue
  if [ "$act" = "add" ]; then
    nsenter -t "$pid" -n tc qdisc replace dev "$d" root netem delay "${ms}ms" || exit 1
  else
    nsenter -t "$pid" -n tc qdisc del dev "$d" root 2> /dev/null
  fi
done
exit 0
EOF
}

# netem_gone NODE PID -> removes the delay and succeeds when no netem rule is left in that container
netem_gone() {
  on "$1" "sudo -n sh /tmp/chaos_netem.sh del $2; sudo -n nsenter -t $2 -n tc qdisc show | grep -c netem; true" \
    | tail -n 1 | grep -qx 0
}

chaos_latency() {
  local ms="${1:-200}" secs="${2:-180}" svc="${3:-${STACK}_db}" n pid t0 r i b d a
  need_num "$ms" 1 5000 MS
  need_num "$secs" 30 1800 SECONDS
  n="$(D service ps "$svc" --filter desired-state=running --format '{{.Node}} {{.CurrentState}}' 2> /dev/null | awk '$2 == "Running" { print $1; exit }')"
  [ -n "$n" ] || die "$svc has no running copy (sudo docker service ps $svc)"
  pid="$(on "$n" "sudo -n docker inspect -f '{{.State.Pid}}' \$(sudo -n docker ps -q --filter label=com.docker.swarm.service.name=$svc | head -n 1)")"
  case "$pid" in ''|*[!0-9]*|0) die "could not find the $svc container on $n" ;; esac
  section "S4b (H5): every packet sent by $svc (on $n) waits $ms ms, for $secs s"
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
  login "$STATE_DIR/lat.auth"
  on_exit "rm -f $STATE_DIR/lat.auth"
  : > "$STATE_DIR/lat_before"
  for i in $(seq 1 10); do probe "$STATE_DIR/lat.auth" >> "$STATE_DIR/lat_before"; sleep 1; done

  write_netem
  copy_to "$n" "$STATE_DIR/netem.sh" /tmp/chaos_netem.sh < /dev/null || die "could not copy netem.sh to $n"
  on "$n" "sudo -n sh /tmp/chaos_netem.sh add $pid $ms" \
    || die "tc netem failed on $n (kernel without sch_netem?). Another service: bash scripts/chaos.sh latency $ms $secs ${STACK}_web"
  t0=$(now)
  on_exit "on $n 'sudo -n sh /tmp/chaos_netem.sh del $pid'"
  # a timer on the target VM removes the delay even if this script or its SSH link dies
  on "$n" "sudo -n nohup setsid sh -c 'sleep $secs; sh /tmp/chaos_netem.sh del $pid' > /dev/null 2>&1 < /dev/null &"
  log "$(at "$t0") delay added; removed by itself after $secs s"
  info "Coroot: http://$OBS_IP:8080 -> Applications: $svc and the API that calls it turn slow"
  : > "$STATE_DIR/lat_during"
  i=0
  while [ "$(ago "$t0")" -lt "$secs" ]; do
    r="$(probe "$STATE_DIR/lat.auth")"; echo "$r" >> "$STATE_DIR/lat_during"
    i=$((i + 1))
    [ $((i % 10)) -eq 0 ] && info "+$(ago "$t0") s: API ${r#* } s (HTTP ${r%% *})$(net_note "$r")"
    sleep 2
  done
  # remove the delay, then check it directly (an SSH blip over the relay must not hide a leftover)
  if wait_for 120 netem_gone "$n" "$pid"; then
    pass "$(at "$(now)") delay removed: no netem rule left on $svc"
  else
    fail "could not confirm the delay was removed (the timer on $n removes it at $(at $((t0 + secs))) anyway)"
  fi
  sleep 3
  : > "$STATE_DIR/lat_after"
  for i in $(seq 1 10); do probe "$STATE_DIR/lat.auth" >> "$STATE_DIR/lat_after"; sleep 1; done

  info "API before: $(stats "$STATE_DIR/lat_before")"
  info "API during: $(stats "$STATE_DIR/lat_during")"
  info "API after:  $(stats "$STATE_DIR/lat_after")"
  b=$(median "$STATE_DIR/lat_before"); d=$(median "$STATE_DIR/lat_during"); a=$(median "$STATE_DIR/lat_after")
  if awk -v d="$d" -v b="$b" -v ms="$ms" 'BEGIN { exit !(d >= b + ms / 2000) }'; then
    pass "the API got slower: median $b s before, $d s during"
  else
    fail "no clear slowdown (median $b s before, $d s during): does GET /api/users/profile use the database?"
  fi
  if awk -v a="$a" -v b="$b" -v ms="$ms" 'BEGIN { exit !(a < b + ms / 2000) }'; then
    info "API back to normal after the removal (median $a s)"
  else
    warn "API still slow after the removal (median $a s) although no delay is left: the Tailscale relay"
    warn "is slow right now (tailscale ping <node>). Run the scenario again for clean numbers."
  fi
  report "S4latency service=$svc node=$n delay=${ms}ms api_median_before=${b}s during=${d}s after=${a}s failed_during=$(awk '$(NF-1) != "200"' "$STATE_DIR/lat_during" | wc -l)"
  on "$n" "rm -f /tmp/chaos_netem.sh"
  finish
}

# ---------- main ----------
usage() { sed -n '2,/^$/p' "$0" | sed -e 's/^# \{0,1\}//'; }

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
  status|load|manager|worker|storage|cpu|latency)
    [ "$(D info --format '{{.Swarm.ControlAvailable}}' 2> /dev/null)" = "true" ] \
      || die "run this ON manager-01 (a Swarm manager, with passwordless sudo)" ;;
  *) usage; exit 2 ;;
esac
case "$cmd" in
  manager|worker|storage|cpu|latency)
    mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
    # without a leader "docker service ps" fails and every answer below would be wrong
    has_leader || die "the Swarm has no leader right now: wait for one (sudo docker node ls), then run this again"
    LOG="/tmp/chaos_${cmd}_$(date +%Y%m%d_%H%M%S).log"
    exec > >(tee -a "$LOG") 2>&1
    echo "chaos.sh $cmd $* on $(date '+%F %T') from $(hostname)"
    ;;
esac
case "$cmd" in
  status)  chaos_status ;;
  load)    chaos_load "$@" ;;
  manager) chaos_manager "$@" ;;
  worker)  chaos_worker "$@" ;;
  storage) chaos_storage "$@" ;;
  cpu)     chaos_cpu "$@" ;;
  latency) chaos_latency "$@" ;;
esac
