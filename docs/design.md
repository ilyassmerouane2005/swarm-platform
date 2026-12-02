# The Self-Healing Shipyard : Ship, Store and Watch Containers
---

## 1. Goal and Guiding Question

### 1.1 Project Overview

We build a **shared platform on 5 local VMs** (running on one host machine, on a private virtual network) where applications are packaged as containers, scheduled automatically, keep their data when a machine dies, and can be watched and diagnosed from one place.

| Block | Role in one sentence |
|-------|----------------------|
| **Docker Swarm** | Decides which container runs where and restarts it on failure |
| **Harbor** | Private image registry with TLS and vulnerability scanning |
| **GlusterFS** | Replicates files over 3 servers so data survives a server loss |
| **Prometheus + Alertmanager** | Collects metrics (CPU, memory, disk, node up/down) and raises alerts |
| **Coroot** | Shows service dependencies, latency and errors via eBPF, with no code change |


### 1.2 The Problem This Project Solves

| Problem without the platform | Component | What we must demonstrate |
|------------------------------|-----------|--------------------------|
| Manual installs, manual restarts, inconsistent deployments | Docker Swarm | A stack file keeps N replicas running and supports rolling updates |
| Images from random sources, no access control, unknown vulnerabilities | Harbor | Only authorised nodes pull images over TLS; images are scanned |
| Data on one disk is lost with the server | GlusterFS | A replica-3 volume stays usable after losing one storage node |
| Nobody notices an overloaded or dead node | Prometheus + Alertmanager | Metrics and alerts that fire on real failures |
| An app is slow and nobody knows which dependency causes it | Coroot | A service map pointing to the slow service |

### 1.3 Guiding Question

**Can a small cluster built from Docker Swarm, Harbor, GlusterFS, Prometheus and Coroot deploy applications reliably, tolerate single-node failures and make incidents diagnosable, and what are its limits?**

### 1.4 Design Hypotheses

Single, authoritative list; Section 9 uses the same labels.

- **H1 (manager HA):** With 3 managers, losing 1 keeps the control plane working (new leader, `docker service update` works).
- **H2 (storage HA):** With a replica-3 volume, stopping 1 storage node does not interrupt reads or writes; after it returns, self-heal reaches 0 pending entries.
- **H3 (secure registry):** A node with the CA and a pull-only credential pulls images; a node without them is refused.
- **H4 (worker loss and updates):** If a worker stops, its tasks restart on the other worker; a rolling update causes no failed requests.
- **H5 (observability):** A dead node triggers `NodeDown`; Coroot shows the pilot dependency and the service where latency was injected.
- **H6 (recoverability):** Harbor can be restored from backup on a clean machine, with a measured restore time.

These are hypotheses, not predetermined results.

### 1.5 Scope

**In scope:** the five blocks, one small pilot application, one backup/restore test, failure scenarios S1–S5.

**Out of scope:** CI/CD, public ingress/TLS for apps, Grafana, multi-region, autoscaling, long-term retention policies, overlay encryption, Harbor/Prometheus HA.

### 1.6 Known Limitations

- **Colocated roles (5 VMs).** Each manager is also a GlusterFS server, and Harbor runs on `manager-01`. Losing `manager-01` removes a manager, a brick **and** Harbor at once. This merges failure domains.
- **One physical host.** All 5 VMs share the same CPU, RAM, disk and power. Losing or sleeping the host stops the whole cluster, so real hardware or zone failures cannot be tested. Node loss is simulated by powering off a VM.
- **Shared resources distort timings.** VMs compete for the host's CPU and disk I/O, and the virtual network has almost no latency. Results are indicative and not representative of a real cloud.
- **Reduced sizes.** VMs and bricks are much smaller than a production design (Section 2.1). Observability retention is shortened to fit.
- **Harbor and the observability stack are single instances.** Mitigated by backups, not HA.
- **GlusterFS is not a backup.**
- **Each failure scenario is run once**, so timings are indicative, not statistical.
- **No application ingress or TLS**: the pilot is exposed through Swarm's routing mesh on a plain port.

---

## 2. Platform Topology

### 2.1 Nodes (5 local VMs, one host, one private network)

Hypervisor: **VirtualBox driven by Vagrant** (reproducible, static IPs, second disk per manager). Multipass or VMware are acceptable alternatives if `HYPERVISOR` in `nodes.env` and the `chaos.sh` power commands are adapted. Image: Ubuntu 24.04 LTS (x86_64).

Private network: VirtualBox **host-only** network `192.168.56.0/24` (cluster traffic, only reachable from the host). Each VM also has a **NAT** adapter for internet access (apt, Docker, image pulls).

| Hostname | Private IP | Swarm role | Also runs | Size | Disks |
|----------|-----------|-----------|-----------|------|-------|
| `manager-01` | 192.168.56.11 | Manager | **Harbor** (Docker Compose, outside Swarm), Gluster server | 2 vCPU / 4 GB | 20 GB root + 10 GB data (brick) |
| `manager-02` | 192.168.56.12 | Manager | Gluster server | 2 vCPU / 2 GB | 15 GB + 10 GB data |
| `manager-03` | 192.168.56.13 | Manager | Gluster server | 2 vCPU / 2 GB | 15 GB + 10 GB data |
| `worker-01` | 192.168.56.21 | Worker | Application tasks | 2 vCPU / 3 GB | 20 GB |
| `worker-02` | 192.168.56.22 | Worker, label `obs=true` | Application tasks + Prometheus, Alertmanager, Coroot, ClickHouse | 2 vCPU / 6 GB | 30 GB |

**Host requirements:** about **17 GB RAM for the VMs**, so a host with **24 GB or more** (32 GB is comfortable), 4+ physical cores and about 100 GB free SSD space (disks are dynamically allocated). Virtualization (VT-x/AMD-V) must be enabled in the BIOS.

**Lite profile (host with only 16 GB):** `manager-01` 3 GB, `worker-01` 2 GB, `worker-02` 4 GB (about 13 GB total); Prometheus retention 1 day. Coroot may be tight; record this as a deviation in `docs/report.md`.

**Restore-test VM (S5):** one temporary 6th VM `restore-01` (2 vCPU / 3 GB, 20 GB) is created only for the Harbor restore test and destroyed afterwards. On a small host, power off `worker-02` first.

**Host machine:** the VMs run on one team member's PC. Other members work on the scripts through git and review results by screen share or by SSH to the host.

### 2.2 Architecture

```mermaid
flowchart LR
  Dev["Host machine (admin)"] -->|"docker push (TLS)"| H["Harbor on manager-01"]
  subgraph Net["Host-only network 192.168.56.0/24"]
    subgraph Swarm["Docker Swarm"]
      M["manager-01..03"]
      W1["worker-01 (apps)"]
      W2["worker-02 (apps + Prometheus + Coroot)"]
    end
    subgraph Gluster["GlusterFS replica 3 (on the 3 managers)"]
      G["brick on each manager"]
    end
  end
  H -->|"pull over TLS"| W1
  H -->|"pull over TLS"| W2
  W1 -->|"mount /mnt/gv_apps"| Gluster
  W2 -->|"mount /mnt/gv_apps"| Gluster
  W2 -->|"scrapes metrics"| M
```

### 2.3 Firewall (`ufw` on each VM) and Name Resolution

There is no cloud firewall: the host-only network is reachable only from the host machine. Each VM runs `ufw` with default deny. All inter-node traffic and admin access use the host-only network (`192.168.56.0/24`). **UIs are opened from the host's browser directly** at the node IPs (no SSH tunnel needed); nothing is exposed outside the host.

| Port | Proto | Purpose |
|------|-------|---------|
| 22 | TCP | SSH (from `192.168.56.0/24`, i.e. the host) |
| 2377 | TCP | Swarm management (to managers) |
| 7946 | TCP+UDP | Swarm node discovery |
| 4789 | UDP | Swarm overlay (VXLAN) |
| 24007–24008, 49152+ | TCP | GlusterFS management and bricks |
| 443 | TCP | Harbor (nodes and host → `manager-01`) |
| 9100, 9323 | TCP | node-exporter, Docker engine metrics (Prometheus → all) |
| 8080 | TCP | Coroot (agents → Coroot; host) |
| 9090, 9093 | TCP | Prometheus, Alertmanager (host) |

**Name resolution:** there is no DNS server. `DOMAIN` is `lab.local`, and `registry.lab.local` → `192.168.56.11`. `00_hosts.sh` writes the same `/etc/hosts` block on all 5 VMs and on the host machine.

---

## 3. Components and Design Decisions

### 3.1 Docker Swarm
- 3 managers + 2 workers: Raft needs a majority, so 3 managers tolerate 1 failure
- Every VM has two NICs (NAT + host-only). `docker swarm init/join` **must use** `--advertise-addr` and `--listen-addr` set to the host-only IP, otherwise nodes advertise the NAT address (`10.0.2.15`, identical on every VM) and the cluster breaks.
- Managers stay `active`, **not** `drain`: a drained node runs no tasks, including global monitoring services. Apps are kept off managers with `node.role == worker`.
- Label `obs=true` on `worker-02` pins the stateful observability services to their local disk.
- Deploy with `docker stack deploy --with-registry-auth`, otherwise workers cannot pull from Harbor.
- Priority services get small CPU/memory `reservations` (sized for the reduced VMs) so one worker alone can host them.
- Updates: `order: start-first`, health check, `failure_action: rollback`.

### 3.2 Harbor (outside Swarm)
- Installed with Harbor's Docker Compose installer on `manager-01` (no official Swarm stack; also avoids the "registry must exist before Swarm can pull" loop). It needs about 3 GB RAM with Trivy, which is why `manager-01` has 4 GB.
- TLS: internal CA signs `registry.lab.local` (with the IP `192.168.56.11` also in the certificate SAN); the CA is copied to `/etc/docker/certs.d/registry.lab.local/ca.crt` on every node.
- One private project `platform` with scan-on-push (Trivy); robot account `swarm-pull` (pull-only) for the cluster. Change the default admin password immediately.
- Harbor data on local disk, **not** on GlusterFS.

### 3.3 GlusterFS
- Volume `gv_apps`, replica 3, one 10 GB brick per manager at `/data/brick1/gv_apps` (a **subdirectory** of the XFS mount, never the mount point itself). The second virtual disk is formatted as XFS by `02_gluster.sh`.
- Gluster peers and the volume use the host-only IPs or `/etc/hosts` names, never the NAT address.
- `auth.allow` limited to node private IPs.
- Workers mount it at `/mnt/gv_apps` through `/etc/fstab` with `_netdev` and `backup-volfile-servers`; services use a bind mount.
- After any storage outage, `gluster volume heal gv_apps info` must show 0 entries.

### 3.4 Prometheus and Alertmanager
- One Prometheus on `obs=true`, started with `--web.enable-remote-write-receiver` (required by Coroot) and a **short retention** (`--storage.tsdb.retention.time=2d`, 1d on the lite profile) to fit the 30 GB disk.
- Targets: `node-exporter` and `cadvisor` (global services, found by DNS on `tasks.<service>`), Docker engine metrics (port 9323), the pilot app `/metrics`, Harbor if enabled.
- Five alert rules: `Watchdog` (always fires, proves the pipeline), `NodeDown`, `HighCpu`, `HighMemory`, `DiskFillingUp`.
- Alertmanager: alerts are visible in its UI

### 3.5 Coroot
- Coroot server and ClickHouse run as Swarm services (adapted from Coroot's official Swarm stack to use the shared Prometheus), pinned to `obs=true`, with memory limits suited to 6 GB.
- **The node agent runs outside Swarm** with `docker run --privileged --pid host ...` on all 5 hosts, because Swarm services cannot run privileged containers.
- Prerequisites (kernel/eBPF support, tracing paths) are checked in the first script. The Ubuntu 24.04 VM kernel supports eBPF; VirtualBox does not need nested virtualization for this.
- Pilot must show: `pilot-app → pilot-redis`, latency and errors per service.

---

## 4. Operating Cycle

1. Build an image and push it to `registry.lab.local/platform/<app>:<tag>` over TLS.
2. Harbor scans it.
3. A manager runs `docker stack deploy --with-registry-auth -c stacks/<stack>.yml <name>`.
4. Swarm schedules tasks on workers; workers pull from Harbor.
5. Persistent files go to `/mnt/gv_apps/<app>`, replicated on 3 servers.
6. Prometheus scrapes metrics; Alertmanager shows alerts.
7. Coroot agents send service telemetry; Coroot builds the service map.

---

## 5. Security, Secrets and Backups

- SSH keys only (the default Vagrant key is replaced by the team's keys at first boot), root login disabled, VMs reachable only from the host-only network, `chrony` on all nodes (clock drift breaks Raft and TLS).
- **Never suspend, pause or snapshot-restore running VMs, and avoid host sleep** while the cluster is up: clock jumps break Raft and TLS. If it happens, run `chronyc makestep` on every node. Use `vagrant halt` / `vagrant up` for clean stops.
- `.env` and `secrets/` are git-ignored; the repo holds only `.env.example`. Application secrets use Docker secrets.
- **Backups (one script):** Swarm state (`/var/lib/docker/swarm` on one manager), Harbor (PostgreSQL dump + data directory + config) and the Gluster data (archived from the mount), copied to the host machine (outside the VMs, so a VM loss does not destroy them). Prometheus configuration is in git, so its data is not backed up.
- Backups count only after the **restore test of Harbor** (H6); Swarm and Gluster restore steps are documented but not executed if time is short.
- VM creation, network, disks and `/etc/hosts` are now **scripted** by `infra/Vagrantfile` and `00_hosts.sh`; the only manual steps (installing VirtualBox/Vagrant, enabling virtualization, adding SSH keys) are noted in `docs/runbook.md`. Scripts 01–06 start from "5 reachable VMs".

---

## 6. The Pilot Application

Two services are enough to exercise every block:

| Service | Image | Role | Exercises |
|---------|-------|------|-----------|
| `pilot-app` | built from `apps/pilot/`, pushed to Harbor | Small HTTP app: `/work?delay=` (artificial latency), `/write` and `/read` on `/data` (Gluster bind mount), `/metrics`; increments a counter in Redis | Harbor pull, replicas, rolling update, Gluster persistence, Prometheus, Coroot latency |
| `pilot-redis` | official Redis, mirrored into Harbor | In-memory counter | Service dependency on the Coroot map |

`scripts/chaos.sh load` sends steady traffic so "no failed request" and "latency increased" are measurable.

---

## 7. Failure and Validation Scenarios (5)

Run one at a time with the load running. Return to healthy (`tests/check.sh cluster` green) between scenarios. Each is run **once**; timestamps and screenshots go in `docs/report.md`.

"Stop a node" means a hard power-off from the host (`vagrant halt -f <node>`, driven by `chaos.sh` through the `HYPERVISOR` setting in `nodes.env`), which simulates a crashed machine.

| ID | Scenario | Hypothesis | Command |
|----|----------|------------|---------|
| S1 | Power off a manager that is **not** `manager-01` and is the leader if possible; try `docker service update` | H1 | `scripts/chaos.sh manager` |
| S2 | Power off `worker-01` under load; later perform a rolling update of `pilot-app` | H4 | `scripts/chaos.sh worker`, `tests/check.sh update` |
| S3 | Power off one Gluster server (a manager) while writing, then restart it; check heal | H2 | `scripts/chaos.sh storage` |
| S4 | Stop an exporter / overload a node; inject latency in `pilot-app` | H5 | `scripts/chaos.sh cpu`, `scripts/chaos.sh latency` |
| S5 | Restore Harbor from backup on the clean VM `restore-01` (also covers H3 pull checks after restore) | H6, H3 | `scripts/backup.sh`, `docs/runbook.md` |


**Targets (to confirm, not guarantees):** new leader within 60 s; rescheduled tasks within 90 s; 0 failed requests in the rolling update; `heal info` at 0 within 10 min; `NodeDown` visible within 3 min. Because everything shares one host, record the host load during each scenario.

---

## 8. Step-by-Step Pipeline

### 8.1 Repository Structure 

```
swarm-platform/
├── README.md                  # Goal, diagram, quick start, how to run checks
├── .gitignore                 # .env, secrets/, backups/, *.key, *.pem, .vagrant/
├── .env.example               # DOMAIN=lab.local, pinned versions, Harbor password placeholder
├── nodes.env                  # Hostname, private IP, role of the 5 nodes, HYPERVISOR
│
├── infra/
│   └── Vagrantfile            # 5 VMs: static host-only IPs, NAT, 2nd disk on managers
│
├── scripts/                   # Numbered = run in order; each idempotent
│   ├── lib.sh                 # Logging, ssh helper, load nodes.env, "do once" helper, VM power helper
│   ├── 00_hosts.sh            # /etc/hosts block on host + 5 VMs, team SSH keys
│   ├── 01_prepare.sh          # Preflight, packages, chrony, Docker, daemon.json, ufw
│   ├── 02_gluster.sh          # Format bricks, create gv_apps, mount on workers
│   ├── 03_swarm.sh            # Init, join (host-only IPs), labels, overlay networks
│   ├── 04_harbor.sh           # CA + cert, install Harbor, distribute CA, project + robot, login
│   ├── 05_observability.sh    # Deploy observability + coroot stacks, Coroot agents on 5 hosts
│   ├── 06_pilot.sh            # Build, push to Harbor, deploy pilot stack
│   ├── backup.sh              # Swarm state, Harbor, Gluster data -> host machine
│   └── chaos.sh               # Subcommands: load | manager | worker | storage | cpu | latency
│
├── stacks/                    # Docker stack files
│   ├── observability.yml      # prometheus, alertmanager, node-exporter, cadvisor
│   ├── coroot.yml             # coroot, clickhouse (shared Prometheus)
│   └── pilot.yml              # pilot-app, pilot-redis
│
├── config/
│   ├── harbor.yml.tpl         # Hostname, TLS paths, data dir, Trivy
│   ├── prometheus.yml         # Scrape jobs
│   ├── alerts.yml             # Watchdog, NodeDown, HighCpu, HighMemory, DiskFillingUp
│   └── alertmanager.yml       # Minimal routing
│
├── apps/pilot/                # Dockerfile + the small HTTP app
│
├── tests/
│   └── check.sh               # Subcommands: cluster | gluster | harbor | metrics | coroot | update | all
│
└── docs/
    ├── design.md              # The Architecture of the project
    ├── runbook.md             # Host setup, install order, operate, backup/restore, failure fixes
    └── report.md              # Scenario results (timings, screenshots), limits, conclusion
```

### 8.2 Pipeline Stages

| Stage | PDF step | Main files | Done when |
-------|----------|------------|-----------|
 **0–1** Install VirtualBox + Vagrant, create the 5 VMs, hosts file, prepare nodes | 1–2 | `docs/runbook.md`, `.env.example`, `nodes.env`, `infra/Vagrantfile`, `lib.sh`, `00_hosts.sh`, `01_prepare.sh` | `vagrant up` gives 5 reachable VMs; `check.sh` preflight passes on 5 nodes |
 **2–3** GlusterFS and Swarm | 3–4 | `02_gluster.sh`, `03_swarm.sh` | `check.sh cluster` and `check.sh gluster` green |
 **4** Harbor with TLS, project, robot, pull test | 5 | `04_harbor.sh`, `config/harbor.yml.tpl` | `check.sh harbor` green |
 **5** Prometheus, Alertmanager, Coroot, agents | 6 | `stacks/observability.yml`, `stacks/coroot.yml`, `config/*`, `05_observability.sh` | `check.sh metrics` and `check.sh coroot` green |
 **6** Pilot app end to end | 7 | `apps/pilot/*`, `stacks/pilot.yml`, `06_pilot.sh` | `check.sh update` green |
 **7** Backup, scenarios S1–S5 | 7 | `backup.sh`, `chaos.sh`, `check.sh`, `docs/report.md` | Results for S1–S5 recorded |
 

**Rules:** do not start a stage on a red check; scripts read all addresses from `nodes.env`; commit after each stage.

### 8.3 Verification Checks

| Check | Pass condition |
|-------|----------------|
| `tests/check.sh preflight` | 5 VMs reachable by SSH on host-only IPs; each pings the others; second disk present on managers; clocks in sync; eBPF prerequisites met |
| `tests/check.sh cluster` | 5 nodes `Ready`; 3 managers (1 leader); label `obs=true` set |
| `tests/check.sh gluster` | `gv_apps` has 3 bricks started; file written on `worker-01` readable on `worker-02` |
| `tests/check.sh harbor` | Authorised node pulls over TLS; node without CA refused; scan result visible |
| `tests/check.sh metrics` | All expected targets `up`; `Watchdog` shown in Alertmanager; a test alert fires |
| `tests/check.sh coroot` | Agent on 5 hosts; `pilot-app → pilot-redis` visible |
| `tests/check.sh update` | Deploy, scale, rolling update with 0 failed requests |

---

## 9. Tests, Metrics and Expected Results

### 9.1 Acceptance Criteria (PDF section 8) to Checks

| # | PDF criterion | Check | Evidence |
|---|---------------|-------|----------|
| A1 | Nodes integrated, state verifiable | `check.sh cluster` | `docker node ls` output |
| A2 | Pilot services deployed and updated from Swarm | `check.sh update`, S2 | Update log, 0 failed requests |
| A3 | Authorised nodes pull from Harbor over TLS | `check.sh harbor`, S5 | Pull and refusal logs |
| A4 | Gluster reachable, replication tests conclusive | `check.sh gluster`, S3 | `gluster volume info`, `heal info` |
| A5 | Prometheus collects metrics and fires test alerts | `check.sh metrics`, S4 | Targets page, alert screenshot |
| A6 | Coroot shows data for pilot apps | `check.sh coroot`, S4 | Service-map screenshot |
| A7 | Backup/restore tested and documented | S5, `docs/runbook.md` | Restore log with measured time |

### 9.2 Metrics Recorded (in `docs/report.md`)

`leader_election_time` (S1), `reschedule_time` and `failed_requests` (S2), `heal_time` (S3), `alert_delay` (S4), `restore_time` (S5), plus Prometheus and ClickHouse disk growth per day and **host CPU/RAM load** during each scenario.

### 9.3 Expected Results (hypotheses, not outcomes)

1. **H1:** a new leader appears within seconds and `docker service update` still works.
2. **H2:** the app keeps reading and writing during S3; heal entries return to 0.
3. **H3:** an unauthorised node gets an `x509` or `unauthorized` error.
4. **H4:** tasks move to `worker-02`; the rolling update has no failed requests thanks to `start-first` and health checks.
5. **H5:** `NodeDown` fires; Coroot highlights `pilot-app` as slow when latency is injected.
6. **H6:** Harbor is restored from backup and images are pullable again.

### 9.4 Diagnostic Sanity Checks

| Unexpected observation | Likely cause |
|------------------------|--------------|
| Pull fails: `x509: certificate signed by unknown authority` | CA missing in `/etc/docker/certs.d/registry.lab.local/` on that node |
| Pull fails: `unauthorized` | Deployed without `--with-registry-auth`, or robot lacks pull right |
| `registry.lab.local` not found | `/etc/hosts` block missing on that VM or on the host (`00_hosts.sh`) |
| Services stuck `Pending` | Missing node label or placement constraint; reservations too high for the small VMs |
| Targets `down` for global services | Ports 4789/udp or 7946 blocked, or Swarm advertising the NAT IP `10.0.2.15` |
| Nodes join but cannot talk / all show `10.0.2.15` | `--advertise-addr` / `--listen-addr` not set to the host-only IP |
| Managers flapping or no leader | Clock drift (host sleep, VM pause), 2377/tcp blocked |
| Gluster mount hangs at boot | `_netdev` missing in `/etc/fstab` |
| Gluster brick will not start | Brick path is the mount point instead of a subdirectory |
| Coroot shows no services | Agent not run with `--privileged --pid host`, wrong endpoint, kernel prerequisites |
| Coroot has no history | Prometheus missing `--web.enable-remote-write-receiver` |
| Coroot UI or cAdvisor unreachable | Port 8080 conflict (cAdvisor published on a host) |
| Rolling update drops requests | No health check, or `order: stop-first` |
| VM killed or services restarting randomly | Out of memory on a small VM or on the host; check `dmesg` for OOM, lower reservations or use the lite profile |
| Disk full on `worker-02` | Retention too high for Prometheus or ClickHouse for the 30 GB disk |
| Everything slow during scenarios | Host overloaded; close other apps, record host load |

---