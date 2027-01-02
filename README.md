# Swarm Platform

[![Ubuntu](https://img.shields.io/badge/OS-Ubuntu%2024.04-E95420?logo=ubuntu&logoColor=white)](https://ubuntu.com/)
[![Docker Swarm](https://img.shields.io/badge/Orchestration-Docker%20Swarm-2496ED?logo=docker&logoColor=white)](https://docs.docker.com/engine/swarm/)
[![Harbor](https://img.shields.io/badge/Registry-Harbor-60B932?logo=harbor&logoColor=white)](https://goharbor.io/)
[![GlusterFS](https://img.shields.io/badge/Storage-GlusterFS%20Replica--3-000000)](https://www.gluster.org/)
[![Observability](https://img.shields.io/badge/Observability-Prometheus%20%7C%20Coroot-E6522C?logo=prometheus&logoColor=white)](https://prometheus.io/)
[![Tailscale](https://img.shields.io/badge/Network-Tailscale%20Mesh-242424?logo=tailscale&logoColor=white)](https://tailscale.com/)

An automated container orchestration, distributed storage, and full-stack observability platform deployed across a 5-node Ubuntu 24.04 cluster over a Tailscale mesh network.

The platform combines **Docker Swarm** for container scheduling, **Harbor** as a private container registry, **GlusterFS** for replicated shared storage, and **Prometheus + Alertmanager + Coroot** for metrics, alerting, and eBPF-based observability—validated against chaos testing using the [PressOn](https://github.com/Diraribnsalah/PressOn) pilot application.

---

## Architecture

All five virtual machines communicate over a private **Tailscale** overlay network. Three manager nodes maintain Swarm Raft quorum and host a Replica-3 GlusterFS storage pool, while dedicated worker nodes run application workloads.

```text
                       Tailscale Private Mesh
  ┌──────────────────────────────────────────────────────────────┐
  │                       Control Plane                          │
  │  manager-01 ───────► Harbor (Compose) + GlusterFS Brick 1    │
  │  manager-02 ───────► GlusterFS Brick 2                       │
  │  manager-03 ───────► GlusterFS Brick 3 + Prometheus          │
  │                      Alertmanager + Coroot + PressOn (Web)   │
  ├──────────────────────────────────────────────────────────────┤
  │                       Data Plane                             │
  │  worker-01  ───────► PressOn API (Node.js) + MariaDB (local) │
  │  worker-02  ───────► Standby worker (drained during tests)   │
  └──────────────────────────────────────────────────────────────┘
```

### Cluster Topology

| Node | Swarm Role | Services & Components |
| :--- | :--- | :--- |
| `manager-01` | Manager (Leader / Deployment Host) | Harbor (Docker Compose), GlusterFS brick |
| `manager-02` | Manager | GlusterFS brick |
| `manager-03` | Manager | GlusterFS brick, Prometheus, Alertmanager, Coroot, PressOn Web |
| `worker-01` | Worker | PressOn API, MariaDB |
| `worker-02` | Worker | Extra capacity (`drain` mode during test campaigns) |

### Pilot Application

- **[PressOn](https://github.com/Diraribnsalah/PressOn):** Multi-tier team management application consisting of a **Vue.js** frontend served by **Nginx**, a **Node.js** API, and a **MariaDB** database.

---

## Prerequisites

Before bootstrapping the cluster, ensure the following requirements are met:

- **Compute & Network:** 5 Ubuntu 24.04 VMs joined to the same Tailscale network.
- **Storage:** A dedicated second block device attached to each of the 3 manager nodes (`manager-01` to `manager-03`) for the GlusterFS Replica-3 volume.
- **Configuration Files:**
  - Create `.env` from the provided template (`cp .env.example .env`) and populate your secrets and parameters. **Never commit `.env` to version control.**
  - Define node IP addresses and SSH users in `nodes.env`.

---

## Deployment & Verification

Execute all provisioning scripts **from the repository root on `manager-01`** in the exact sequence below. Validate each stage immediately using `tests/check.sh`.

```bash
# General execution pattern
bash <script>
bash tests/check.sh <check>
```

| Step | Script | Purpose | Verification Command |
| :---: | :--- | :--- | :--- |
| 1 | `scripts/00_hosts.sh` | Configure hostnames and `/etc/hosts` entries | `bash tests/check.sh preflight` |
| 2 | `scripts/01_prepare.sh` | Install and harden Docker, `chrony`, `ufw`, and SSH | `bash tests/check.sh preflight` |
| 3 | `scripts/02_gluster.sh` | Initialize the GlusterFS Replica-3 distributed volume | `bash tests/check.sh gluster` |
| 4 | `scripts/03_swarm.sh` | Bootstrap the 3-manager, 2-worker Docker Swarm cluster | `bash tests/check.sh cluster` |
| 5 | `scripts/04_harbor.sh` | Deploy the Harbor private container registry | `bash tests/check.sh harbor` |
| 6 | `scripts/05_observability.sh` | Deploy Prometheus, Alertmanager, and Coroot | `bash tests/check.sh metrics` & `coroot` |
| 7 | `scripts/06_pilot.sh` | Deploy the PressOn pilot stack and verify rolling updates | `bash tests/check.sh update` |

---

## Operations

### Day-2 Commands

| Task | Command |
| :--- | :--- |
| Check platform and cluster status | `bash scripts/chaos.sh status` |
| Run automated failure / chaos tests | `bash scripts/chaos.sh` |
| Trigger platform backup | `bash scripts/backup.sh run` |

### Service Endpoints

All web interfaces are exposed on **`manager-03`**:

| Service | Port | URL |
| :--- | :---: | :--- |
| **PressOn** (Pilot App) | `8000` | `http://<manager-03-ip>:8000` |
| **Coroot** (eBPF Observability) | `8080` | `http://<manager-03-ip>:8080` |
| **Prometheus** (Metrics) | `9090` | `http://<manager-03-ip>:9090` |
| **Alertmanager** (Alerts) | `9093` | `http://<manager-03-ip>:9093` |

---

## Known Limitations & Trade-offs

This platform is a lab/proof-of-concept implementation with the following documented boundaries:

- **No Automatic Worker Failover:** Failover across worker nodes was not demonstrated because `worker-02` remained drained during testing and MariaDB is pinned to `worker-01`'s local disk.
- **Single-Instance Infrastructure Services:** Harbor and the observability stack (Prometheus, Alertmanager, Coroot) run as single instances without high availability.
- **Transport Security:** Neither application-level TLS nor Docker Swarm overlay network encryption (`--opt encrypted`) is enabled (inter-node traffic relies on Tailscale's WireGuard encryption).
- **Partial Disaster Recovery Validation:** Automated backup restoration was verified exclusively for the Harbor registry.

---

## Documentation

- **[Architecture & Design](docs/design.md)** — Infrastructure choices, network layout, and component interactions.
- **[Operations Runbook](docs/runbook.md)** — Routine maintenance, troubleshooting, and recovery procedures.
- **[Chaos & Validation Report](docs/report.md)** — Test methodology, fault-injection metrics, and findings.
