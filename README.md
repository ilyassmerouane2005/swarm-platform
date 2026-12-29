# Swarm Platform

A containerisation and observability platform on 5 VMs: Docker Swarm, Harbor, GlusterFS, Prometheus and Coroot, connected over Tailscale.

## Architecture

| VM | Role | Runs |
|----|------|------|
| manager-01 | Swarm manager | Harbor (Docker Compose), Gluster brick |
| manager-02 | Swarm manager | Gluster brick |
| manager-03 | Swarm manager | Gluster brick, Prometheus, Alertmanager, Coroot, PressOn web |
| worker-01 | Swarm worker | PressOn API and database |
| worker-02 | Swarm worker | Extra capacity (drained during the tests) |

The pilot application is [PressOn](https://github.com/Diraribnsalah/PressOn): nginx/Vue, a Node.js API and MariaDB.

## Requirements

- 5 Ubuntu 24.04 VMs in one Tailscale network
- A second disk on each of the 3 managers for GlusterFS
- A `.env` file (copy `.env.example` and set your own values; never commit it)
- Your IPs and users in `nodes.env`

## Build

Run on manager-01, from the repository folder, in this order:

| Script | Purpose | Check |
|--------|---------|-------|
| `scripts/00_hosts.sh` | Host names | `preflight` |
| `scripts/01_prepare.sh` | Docker, chrony, ufw, SSH | `preflight` |
| `scripts/02_gluster.sh` | Replica-3 volume | `gluster` |
| `scripts/03_swarm.sh` | Swarm cluster | `cluster` |
| `scripts/04_harbor.sh` | Private registry | `harbor` |
| `scripts/05_observability.sh` | Monitoring | `metrics`, `coroot` |
| `scripts/06_pilot.sh` | PressOn | `update` |

Run a script with `bash <script>`, then its check with `bash tests/check.sh <check>`.

## Operate

- Status: `bash scripts/chaos.sh status`
- Failure tests: `bash scripts/chaos.sh`
- Backup: `bash scripts/backup.sh run`

PressOn is on port 8000, Coroot 8080, Prometheus 9090 and Alertmanager 9093 (all on manager-03).

## Known limits

- Worker failover was not demonstrated: only one worker was active and the database is on its local disk.
- Harbor and monitoring are single instances.
- No application TLS or overlay encryption.
- Only the Harbor restore was tested.

## Documentation

- [Design](docs/design.md)
- [Runbook](docs/runbook.md)
- [Test report](docs/report.md)