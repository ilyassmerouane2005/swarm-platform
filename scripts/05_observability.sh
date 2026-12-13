#!/usr/bin/env bash
# 05_observability.sh - monitoring for the whole platform (stage 5).
#
# What it does, in order:
#   1. Checks: runs ON manager-01, config files exist, worker-02 has obs=true,
#      obs-net exists, Docker metrics (port 9323) answer on every VM.
#   2. Firewall: opens the monitoring ports on tailscale0 (all VMs: 9100, 9323;
#      worker-02: 9090 Prometheus, 9093 Alertmanager, 8080 Coroot).
#   3. Deploys the Swarm stack "obs" (stacks/observability.yml):
#      Prometheus + Alertmanager on worker-02, node-exporter on every VM.
#   4. Waits until every "obs" service runs and Prometheus is healthy.
#   5. Deploys the Swarm stack "coroot" (stacks/coroot.yml) on worker-02.
#   6. Waits until Coroot's web page answers.
#   7. Starts coroot-node-agent with "docker run" on all 5 VMs. It needs
#      --privileged and --pid host (eBPF), which Swarm services cannot have.
#   8. Shows how many Prometheus targets are up.
#
# Safe to run again: "docker stack deploy" only changes what changed, and the
# node-agent is recreated only when its settings changed.
#
# Usage (ON manager-01, from the repo folder):
#   bash scripts/05_observability.sh
#
# Requirements: stages 0-4 done (check.sh cluster green).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

CONFIG_DIR="$ROOT_DIR/config"
OBS_STACK_FILE="$ROOT_DIR/stacks/observability.yml"
COROOT_STACK_FILE="$ROOT_DIR/stacks/coroot.yml"
# The monitoring node (label obs=true). Default worker-02; set OBS_NODE=worker-01
# in .env to move Prometheus, Alertmanager and Coroot to another VM.
OBS_NODE="${OBS_NODE:-worker-02}"
AGENT_IMAGE="ghcr.io/coroot/coroot-node-agent:latest"
AGENT_NAME="coroot-node-agent"

for f in prometheus.yml alerts.yml alertmanager.yml; do
  require_file "$CONFIG_DIR/$f"
done
require_file "$OBS_STACK_FILE"
require_file "$COROOT_STACK_FILE"

# Lists "name current/desired" for every service of a stack
stack_status() {
  sudo -n docker service ls --filter "label=com.docker.stack.namespace=$1" --format '{{.Name}} {{.Replicas}}'
}

# Succeeds when every service of the stack has all its tasks running
stack_ready() {
  local out
  out="$(stack_status "$1")"
  [ -n "$out" ] || return 1
  ! awk '{ split($2, r, "/"); sub(/ .*/, "", r[2]); if (r[1] != r[2] || r[2] == 0) bad = 1 } END { exit !bad }' <<< "$out"
}

# Waits up to $2 seconds for stack $1, printing progress every 30 s
wait_stack() {
  local stack="$1" max="$2" waited=0
  until stack_ready "$stack"; do
    if [ "$waited" -ge "$max" ]; then
      stack_status "$stack" | sed 's/^/      /'
      die "stack '$stack' is not fully running after $max s. Look at: sudo docker stack ps $stack --no-trunc"
    fi
    if [ $((waited % 30)) -eq 0 ] && [ "$waited" -gt 0 ]; then
      log "   still waiting ($waited s): $(stack_status "$stack" | tr '\n' ' ')"
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

# ---------- Step 1: checks ----------
log "Step 1/8: checking requirements"
[ "$(hostname)" = "manager-01" ] || die "run this script ON manager-01. This machine is '$(hostname)'."
for name in $ALL_NODES; do
  node_ready "$name" || die "$name has no real Tailscale IP in $NODES_FILE"
done
sudo -n docker node ls > /dev/null 2>&1 || die "manager-01 is not a Swarm manager (run 03_swarm.sh)"

label="$(sudo -n docker node inspect "$OBS_NODE" --format '{{ index .Spec.Labels "obs" }}' 2> /dev/null || true)"
[ "$label" = "true" ] || die "$OBS_NODE does not have the label obs=true (run 03_swarm.sh)"
sudo -n docker network inspect obs-net > /dev/null 2>&1 || die "overlay network obs-net is missing (run 03_swarm.sh)"

for n in $ALL_NODES; do
  if ! run_on "$n" "curl -fsS -m 5 http://127.0.0.1:9323/metrics > /dev/null" 2> /dev/null; then
    warn "$n: Docker metrics on port 9323 do not answer (metrics-addr in /etc/docker/daemon.json, set by 01_prepare.sh)"
  fi
  run_on "$n" "test -d /sys/kernel/tracing" 2> /dev/null \
    || warn "$n: /sys/kernel/tracing is missing: coroot-node-agent may not start there"
done
log "   OK"

# ---------- Step 2: firewall ----------
log "Step 2/8: opening monitoring ports on tailscale0"
for n in $ALL_NODES; do
  rules="sudo -n ufw allow in on tailscale0 to any port 9100 proto tcp > /dev/null && \
         sudo -n ufw allow in on tailscale0 to any port 9323 proto tcp > /dev/null"
  if [ "$n" = "$OBS_NODE" ]; then
    # 9323 and 9100 on docker_gwbridge: Prometheus (a container) reading worker-02's
    # own dockerd and own node-exporter. That traffic comes from the container bridge,
    # not from tailscale0, so the tailscale0 rules do not cover it.
    rules="$rules && \
         sudo -n ufw allow in on tailscale0 to any port 9090 proto tcp > /dev/null && \
         sudo -n ufw allow in on tailscale0 to any port 9093 proto tcp > /dev/null && \
         sudo -n ufw allow in on tailscale0 to any port 8080 proto tcp > /dev/null && \
         sudo -n ufw allow in on docker_gwbridge to any port 9323 proto tcp > /dev/null && \
         sudo -n ufw allow in on docker_gwbridge to any port 9100 proto tcp > /dev/null"
  fi
  run_on "$n" "$rules" || die "$n: could not add the firewall rules"
  log "   $n: done"
done

# ---------- Step 3: deploy stack "obs" ----------
log "Step 3/8: deploying stack 'obs' (Prometheus, Alertmanager, node-exporter)"
hash_of() { sha256sum "$1" | cut -c1-10; }
deploy_env=(
  "CONFIG_DIR=$CONFIG_DIR"
  "PROM_CFG=$(hash_of "$CONFIG_DIR/prometheus.yml")"
  "ALERTS_CFG=$(hash_of "$CONFIG_DIR/alerts.yml")"
  "AM_CFG=$(hash_of "$CONFIG_DIR/alertmanager.yml")"
  "MANAGER_01_IP=$(node_ip manager-01)"
  "MANAGER_02_IP=$(node_ip manager-02)"
  "MANAGER_03_IP=$(node_ip manager-03)"
  "WORKER_01_IP=$(node_ip worker-01)"
  "WORKER_02_IP=$(node_ip worker-02)"
)
# sudo removes the user's environment, so "env" passes the variables to docker
sudo -n env "${deploy_env[@]}" docker stack deploy --detach=true --prune -c "$OBS_STACK_FILE" obs

# ---------- Step 4: wait for "obs" ----------
log "Step 4/8: waiting for stack 'obs' (first time: image downloads, up to 10 minutes)"
wait_stack obs 600
W2_IP="$(node_ip "$OBS_NODE")"
healthy=0
for _ in $(seq 1 24); do
  if curl -fsS -m 5 "http://$W2_IP:9090/-/healthy" > /dev/null 2>&1; then healthy=1; break; fi
  sleep 5
done
[ "$healthy" = "1" ] || die "Prometheus does not answer on http://$W2_IP:9090 (sudo docker service logs obs_prometheus)"
log "   Prometheus is healthy: http://$OBS_NODE:9090"

# ---------- Step 5: deploy stack "coroot" ----------
log "Step 5/8: deploying stack 'coroot' (Coroot, ClickHouse, cluster-agent)"
sudo -n docker stack deploy --detach=true --prune -c "$COROOT_STACK_FILE" coroot

# ---------- Step 6: wait for Coroot ----------
log "Step 6/8: waiting for stack 'coroot' (up to 10 minutes)"
wait_stack coroot 600
up=0
for _ in $(seq 1 36); do
  code="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$W2_IP:8080/" 2> /dev/null || true)"
  case "$code" in 2??|3??) up=1; break ;; esac
  sleep 5
done
[ "$up" = "1" ] || die "Coroot does not answer on http://$W2_IP:8080 (sudo docker service logs coroot_server)"
log "   Coroot is up: http://$OBS_NODE:8080"

# ---------- Step 7: coroot-node-agent on every VM ----------
log "Step 7/8: starting $AGENT_NAME on all 5 VMs (docker run, privileged)"
ENDPOINT="http://$W2_IP:8080"
# Limits: without them the agent saturated the 2-CPU VMs (load 19 on manager-02,
# the managers lost the Raft leader). Half a CPU and 512 MB are enough for it.
AGENT_LIMITS="--cpus 0.5 --memory 512m"
# A label records the settings, so a change (new IP, new limits...) recreates the container
SETTINGS="$(printf '%s %s %s' "$AGENT_IMAGE" "$ENDPOINT" "$AGENT_LIMITS" | sha256sum | cut -c1-10)"
AGENT_RUN="sudo -n docker run -d --name $AGENT_NAME --restart always \
  $AGENT_LIMITS \
  --privileged --pid host --network host \
  --label swarm.platform.settings=$SETTINGS \
  -v /sys/kernel/tracing:/sys/kernel/tracing \
  -v /sys/kernel/debug:/sys/kernel/debug \
  -v /sys/fs/cgroup:/host/sys/fs/cgroup \
  -v coroot_node_agent_data:/data \
  $AGENT_IMAGE \
  --collector-endpoint=$ENDPOINT \
  --cgroupfs-root=/host/sys/fs/cgroup \
  --wal-dir=/data"

failed=0
for n in $ALL_NODES; do
  current="$(run_on "$n" "sudo -n docker inspect -f '{{.State.Running}} {{ index .Config.Labels \"swarm.platform.settings\" }}' $AGENT_NAME 2> /dev/null" 2> /dev/null || true)"
  if [ "$current" = "true $SETTINGS" ]; then
    log "   $n: already running"
    continue
  fi
  if run_on "$n" "sudo -n docker rm -f $AGENT_NAME > /dev/null 2>&1; $AGENT_RUN > /dev/null"; then
    log "   $n: started"
  else
    warn "$n: could not start $AGENT_NAME"
    failed=$((failed + 1))
  fi
done
[ "$failed" -eq 0 ] || die "$failed VM(s) without $AGENT_NAME: fix them and run this script again"

# ---------- Step 8: summary ----------
log "Step 8/8: Prometheus targets"
sleep 20   # let Prometheus scrape every target at least once
curl -fsS -m 10 "http://$W2_IP:9090/api/v1/targets?state=active" 2> /dev/null | python3 -I -c '
import json, sys
try:
    targets = json.load(sys.stdin)["data"]["activeTargets"]
except Exception:
    print("      could not read the targets"); sys.exit()
for t in sorted(targets, key=lambda t: (t["labels"]["job"], t["labels"]["instance"])):
    print("      %-6s %-13s %-12s %s" % (t["health"].upper(), t["labels"]["job"], t["labels"]["instance"], t.get("lastError", "")))
' || true

log "Done. Open from a VM's browser:"
log "   Prometheus    http://$OBS_NODE:9090   (Status > Targets, Alerts)"
log "   Alertmanager  http://$OBS_NODE:9093   (the Watchdog test alert must be there)"
log "   Coroot        http://$OBS_NODE:8080   (first visit: create the admin account)"
log "Next: run 'bash tests/check.sh metrics' and 'bash tests/check.sh coroot'"
