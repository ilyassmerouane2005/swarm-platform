#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

require_file "$NODES_FILE"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
W2_IP="$(node_ip worker-02)"

# Copy stack and configuration files to manager-01 and deploy Swarm stacks
log "1. Deploying observability stack (Prometheus, Alertmanager, exporters)..."
copy_to manager-01 "$ROOT_DIR/stacks/observability.yml" "/tmp/observability.yml"
copy_to manager-01 "$ROOT_DIR/stacks/coroot.yml" "/tmp/coroot.yml"
copy_to manager-01 "$ROOT_DIR/config/prometheus.yml" "/tmp/prometheus.yml"
copy_to manager-01 "$ROOT_DIR/config/alerts.yml" "/tmp/alerts.yml"
copy_to manager-01 "$ROOT_DIR/config/alertmanager.yml" "/tmp/alertmanager.yml"

run_on manager-01 "mkdir -p /tmp/pf_obs/stacks /tmp/pf_obs/config && \
  mv /tmp/observability.yml /tmp/coroot.yml /tmp/pf_obs/stacks/ && \
  mv /tmp/prometheus.yml /tmp/alerts.yml /tmp/alertmanager.yml /tmp/pf_obs/config/ && \
  sudo docker stack deploy -c /tmp/pf_obs/stacks/observability.yml observability && \
  sudo docker stack deploy -c /tmp/pf_obs/stacks/coroot.yml coroot"

# Poll Prometheus and Coroot readiness endpoints on worker-02
log "2. Waiting for Coroot and Prometheus on worker-02 ($W2_IP)..."
for i in $(seq 1 40); do
  if curl -fsS "http://$W2_IP:9090/-/ready" >/dev/null 2>&1 && curl -fsS "http://$W2_IP:8080/health" >/dev/null 2>&1; then
    break
  fi
  sleep 3
done

# Deploy privileged eBPF node agents outside Swarm across all 5 cluster hosts
log "3. Starting coroot-node-agent (outside Swarm) on all 5 nodes..."
for n in $ALL_NODES; do
  log "   -> Deploying coroot-node-agent on $n"
  run_on "$n" "sudo mountpoint -q /sys/kernel/debug || sudo mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
    sudo docker rm -f coroot-node-agent >/dev/null 2>&1 || true
    sudo docker run -d --name coroot-node-agent \
      --restart=always \
      --privileged \
      --pid host \
      -v /sys/kernel/debug:/sys/kernel/debug:rw \
      -v /sys/fs/cgroup:/sys/fs/cgroup:ro \
      -v /var/run/docker.sock:/var/run/docker.sock:ro \
      ghcr.io/coroot/coroot-node-agent:latest \
      --collector-endpoint=http://$W2_IP:8080 \
      --metrics-endpoint=http://$W2_IP:9090/api/v1/write \
      --cgroupfs-root=/sys/fs/cgroup"
done

log "Observability & Coroot deployment complete!"
log "  - Prometheus:   http://$W2_IP:9090"
log "  - Alertmanager: http://$W2_IP:9093"
log "  - Coroot UI:    http://$W2_IP:8080"