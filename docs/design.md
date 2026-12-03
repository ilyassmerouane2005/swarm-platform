# The Self-Healing Shipyard : Ship, Store and Watch Containers
---

## 1. Goal and Guiding Question

### 1.1 Project Overview

We build a **shared platform on 5 Ubuntu VMs distributed across 4 students' computers**. Each student runs their assigned VM(s) locally. The VMs join one private Tailscale network so the same five-node platform can be integrated and tested remotely during development, then demonstrated when the team is together on one Wi-Fi network. Applications are packaged as containers, scheduled automatically, keep their data when a machine dies, and can be watched and diagnosed from one place.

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

- **Colocated roles (5 VMs across 4 physical computers).** One student runs two VMs: `manager-01` and `worker-02`. Losing that student's computer removes one manager, a Gluster brick, Harbor, one worker and the observability stack at the same time. The other two managers remain on separate computers, so manager quorum can survive this single-computer loss, but Harbor and monitoring become unavailable.
- **Four physical computers, not five independent failure domains.** The two VMs on the same computer share its CPU, RAM, disk, power and network connection. A VM-level failure test does not simulate a physical-computer failure.
- **Internet/VPN dependency during remote integration.** Tailscale connectivity, NAT conditions, host sleep and internet outages can interrupt cluster communication. A failure caused by the VPN or a student's home connection must not be reported as a Docker Swarm or GlusterFS failure.
- **Network performance varies.** Remote nodes communicate over the students' internet connections and Tailscale. Latency, bandwidth, packet loss and MTU differ from a low-latency data-centre network and can affect Swarm overlay traffic and GlusterFS. Record the conditions during tests.
- **Shared demonstration Wi-Fi is not required for cluster identity.** The VMs keep using their Tailscale addresses during the demonstration; joining the same Wi-Fi does not require reconfiguring Swarm or GlusterFS. The Wi-Fi is an additional path for host access, not the cluster's source of truth.
- **Reduced sizes.** VM and brick sizes are smaller than a production design. RAM is distributed across four host computers, but each computer must still have enough RAM for its own VM(s) plus its operating system. The computer hosting `manager-01` and `worker-02` has the largest allocation and should be selected accordingly.
- **Harbor and the observability stack are single instances.** Mitigated by backups, not HA.
- **GlusterFS is not a backup.**
- **Each failure scenario is run once**, so timings are indicative, not statistical.
- **No application ingress or TLS**: the pilot is exposed through Swarm's routing mesh on a plain port.
- **One shared tailnet is a prerequisite.** All five VMs must be enrolled in the team's Tailscale network with access controls that permit the required node-to-node traffic. Tailscale credentials and auth keys are secrets and must never be committed to Git.


---

## 2. Platform Topology

### 2.1 Nodes (5 VMs distributed across 4 computers)

Hypervisor: **VirtualBox**, with the VMs **created manually**. Each student creates only the VM(s) assigned to them on their own computer, following the sizes and disks in the table below and the manual steps in `docs/runbook.md`. Image: Ubuntu 24.04 LTS (x86_64). VMware or another hypervisor is acceptable if the VM power-control helpers are adapted. *Design change: the original plan used a Vagrant configuration (`infra/Vagrantfile`) to create the VMs reproducibly; it was dropped because the VMs were created by hand. The VM specifications are therefore documented in this section and in the runbook instead of being scripted.*

**Cluster network: Tailscale installed inside every VM.** The five VMs join one team Tailscale tailnet. Each VM receives its own stable Tailscale IPv4 address, recorded in `nodes.env` after enrollment. Swarm control traffic, Swarm node discovery, Swarm overlay data-path traffic, GlusterFS traffic, SSH administration and internal service access use these Tailscale addresses. Do not use VirtualBox host-only addresses, NAT addresses, or the students' changing home-LAN addresses as cluster addresses.

Each VM also has a VirtualBox NAT adapter for outbound internet access (apt, Docker packages and image downloads). The NAT adapter is not used as the advertised cluster address. Tailscale must start automatically at boot and reconnect before cluster services are expected to operate.

| Hostname | Tailscale IP | Swarm role | Also runs | Size | Disks | Assigned computer |
|----------|--------------|-----------|-----------|------|-------|-------------------|
| `manager-01` | assigned after enrollment | Manager | **Harbor** (Docker Compose, outside Swarm), Gluster server | 2 vCPU / 4 GB | 20 GB root + 10 GB data (brick) | Student 1 |
| `manager-02` | assigned after enrollment | Manager | Gluster server | 2 vCPU / 2 GB | 15 GB + 10 GB data | Student 2 |
| `manager-03` | assigned after enrollment | Manager | Gluster server | 2 vCPU / 2 GB | 15 GB + 10 GB data | Student 3 |
| `worker-01` | assigned after enrollment | Worker | Application tasks | 2 vCPU / 3 GB | 20 GB | Student 4 |
| `worker-02` | assigned after enrollment | Worker, label `obs=true` | Application tasks + Prometheus, Alertmanager, Coroot, ClickHouse | 2 vCPU / 6 GB | 30 GB | Student 1 |

**Placement rationale:** Student 1 hosts `manager-01` and `worker-02` because losing that computer removes only one of the three managers; `manager-02` and `manager-03` remain on separate computers and retain a Raft majority. This does mean Harbor and the observability stack are lost together with Student 1's computer. The team should assign these two VMs to the computer with the most available RAM. The planned allocation on that computer is 10 GB for VMs, so 16 GB host RAM may be tight; use the reduced-memory profile if necessary and record the deviation.

**Aggregate VM RAM:** 17 GB across four computers, not 17 GB on one computer. This does not mean any computer can run the whole cluster alone. The host running two VMs needs enough RAM for both VMs plus its operating system; the other hosts need enough for their one VM plus the operating system. Virtualization (VT-x/AMD-V) must be enabled on all four computers. Disks are dynamically allocated, but allow sufficient free SSD space on each host.

**Lite profile:** if the computer running two VMs cannot comfortably allocate 10 GB, reduce `manager-01` to 3 GB and `worker-02` to 4 GB, and reduce the other VMs only after checking component requirements. Keep Prometheus retention at 1 day. Harbor with Trivy and Coroot may be memory-constrained; verify stability and record every change in `docs/report.md`. Do not silently claim the original resource profile was used.

**Restore-test VM (S5):** one temporary 6th VM `restore-01` (2 vCPU / 3 GB, 20 GB) is created on a computer with spare capacity only for the Harbor restore test and destroyed afterwards. If no computer has spare capacity, temporarily stop a non-essential VM and document that deviation.

**Team operation:** each student is responsible for starting, stopping and troubleshooting their own VM(s). One designated integration operator runs the cross-node deployment and verification commands from an admin computer. VM power-off for chaos tests is issued on the computer that owns the VM (or through a separately configured, authenticated host-control mechanism); a guest `shutdown` is not equivalent to a hard VM power-off.

### 2.2 Architecture

```mermaid
flowchart TB
  subgraph Team[Four student computers - separate networks during development]
    C1["Student 1 computer<br/>manager-01 + worker-02"]
    C2["Student 2 computer<br/>manager-02"]
    C3["Student 3 computer<br/>manager-03"]
    C4["Student 4 computer<br/>worker-01"]
  end
  subgraph Tailnet[Private Tailscale tailnet - stable VM addresses]
    M1["manager-01<br/>Harbor + Gluster brick"]
    M2["manager-02<br/>Gluster brick"]
    M3["manager-03<br/>Gluster brick"]
    W1["worker-01<br/>Applications"]
    W2["worker-02<br/>Prometheus + Alertmanager<br/>Coroot + ClickHouse"]
    M1 --- M2
    M2 --- M3
    M3 --- M1
    W1 --- M1
    W2 --- M1
    W1 --- W2
  end
  C1 --- M1
  C1 --- W2
  C2 --- M2
  C3 --- M3
  C4 --- W1
  M1 -->|TLS image pulls| W1
  M1 -->|TLS image pulls| W2
  W1 -->|Gluster mount| M1
  W2 -->|Gluster mount| M1
  W2 -->|scrapes metrics| M1
  W2 -->|scrapes metrics| M2
  W2 -->|scrapes metrics| M3
```

The diagram represents logical connectivity, not a single physical LAN. During remote development, the computers may be on different home or campus networks. Tailscale provides the private connectivity between the VMs. During the teacher demonstration, all computers may join the same Wi-Fi, but the VMs continue using their Tailscale addresses so the cluster configuration does not change between remote work and demonstration.

### 2.3 Firewall (`ufw` on each VM) and Name Resolution

Each VM runs `ufw` with default deny. Tailscale provides the private network path between the five VMs. Firewall rules must permit the required traffic on the Tailscale interface (or from the team's tailnet addresses), while avoiding unnecessary exposure on the public/NAT interface. Configure the team's Tailscale ACLs to allow only the required node-to-node and admin access.

**All cluster endpoints use Tailscale IPs.** UIs can be opened from an enrolled team computer using the VM's Tailscale IP and published port. Do not assume that a VirtualBox host-only address is reachable from another student's computer. The same Tailscale path is used at home and during the demonstration.

| Port | Proto | Purpose |
|------|-------|---------|
| 22 | TCP | SSH administration (from authorised team devices in the tailnet) |
| 2377 | TCP | Swarm management (between Swarm nodes; managers) |
| 7946 | TCP+UDP | Swarm node discovery (between all Swarm nodes) |
| 4789 | UDP | Swarm overlay (VXLAN data path; between all Swarm nodes) |
| 24007–24008, 49152+ | TCP | GlusterFS management and brick traffic (between Gluster nodes and clients) |
| 443 | TCP | Harbor (authorised team devices and nodes → `manager-01`) |
| 9100, 9323 | TCP | node-exporter and Docker engine metrics (Prometheus → all nodes) |
| 8080 | TCP | Coroot (agents and authorised team browsers → Coroot) |
| 9090, 9093 | TCP | Prometheus and Alertmanager (authorised team browsers) |

**Name resolution:** use Tailscale MagicDNS names if they are enabled and resolve consistently on every VM. For the project-specific registry name, `DOMAIN` is `lab.local`, and `registry.lab.local` resolves to the Tailscale IP of `manager-01`. If using `/etc/hosts` instead of MagicDNS, `00_hosts.sh` writes the same mapping on all five VMs and on each team host. The registry certificate must include `registry.lab.local` in its SAN; include the manager-01 Tailscale IP as an IP SAN if clients access it by IP. Do not hard-code the old `192.168.56.x` addresses.


### 2.4 Remote Integration and Demonstration Network

- Create one team Tailscale tailnet. Enrol **each VM**, not just each laptop, so every VM has its own stable tailnet address and can communicate directly with the other four VMs even when the students are on different Wi-Fi networks.
- Keep Tailscale running inside each VM as a system service. Use a controlled enrolment process and least-privilege ACLs. Prefer short-lived, tagged or otherwise restricted auth keys where supported; never place auth keys, node keys or credentials in Git, `nodes.env`, screenshots or the report.
- Store each VM's Tailscale IP and owner mapping in a local, uncommitted team configuration or a documented `nodes.env` template. Commit only placeholders/examples. The actual Tailscale addresses are not passwords, but keep the tailnet membership and ACLs restricted to the team.
- Before installing GlusterFS or initializing Swarm, verify bidirectional reachability between all five VMs, TCP 2377, TCP/UDP 7946, UDP 4789, the required GlusterFS TCP ports, SSH and Harbor HTTPS. Also verify the effective MTU and that large packets do not fragment or disappear. Docker overlay VXLAN over Tailscale is a critical integration risk and must be proven with a small test overlay network before proceeding.
- Use the same Tailscale addresses during remote development and the teacher demonstration. When the team later joins one Wi-Fi network, do not change Swarm advertise addresses, Gluster peer addresses, Harbor certificate identity or `/etc/hosts` mappings just because the local LAN is available.
- The admin laptop must itself be enrolled in the tailnet to access the node UIs and SSH endpoints. If the teacher's computer is not enrolled, demonstrate from a team member's enrolled laptop or provide screenshots/recorded evidence; do not expose management ports publicly just for the demonstration.
- If Tailscale cannot carry reliable Swarm VXLAN or Gluster traffic on the available networks, stop and resolve that networking design before building the platform. Do not proceed with a cluster that only works on one student's local machine.

---

## 3. Components and Design Decisions

### 3.1 Docker Swarm
- 3 managers + 2 workers: Raft needs a majority, so 3 managers tolerate 1 failure
- Every VM has a NAT adapter for outbound internet and Tailscale for private node-to-node connectivity. `docker swarm init/join` **must use** `--advertise-addr` set to that VM's Tailscale IP; configure `--data-path-addr` to the Tailscale IP as well so overlay data traffic uses the intended interface. Never advertise the VirtualBox NAT address (often `10.0.2.15`) or a local-only host address. Verify Swarm VXLAN traffic (UDP 4789) across the tailnet before deploying applications. Because this is nested networking (VXLAN carried through Tailscale), validate MTU and packet delivery early. Start by testing a Docker overlay network with an MTU around 1200 bytes, then confirm actual end-to-end packet delivery; adjust only from measured results. If overlay traffic is unreliable, troubleshoot MTU/firewall before proceeding.
- Managers stay `active`, **not** `drain`: a drained node runs no tasks, including global monitoring services. Apps are kept off managers with `node.role == worker`.
- Label `obs=true` on `worker-02` pins the stateful observability services to their local disk.
- Deploy with `docker stack deploy --with-registry-auth`, otherwise workers cannot pull from Harbor.
- Priority services get small CPU/memory `reservations` (sized for the reduced VMs) so one worker alone can host them.
- Updates: `order: start-first`, health check, `failure_action: rollback`.

### 3.2 Harbor (outside Swarm)
- Installed with Harbor's Docker Compose installer on `manager-01` (no official Swarm stack; also avoids the "registry must exist before Swarm can pull" loop). It needs about 3 GB RAM with Trivy, which is why `manager-01` has 4 GB.
- TLS: internal CA signs `registry.lab.local` (with the `manager-01` Tailscale IP also in the certificate SAN if the registry is accessed by IP); the CA is copied to `/etc/docker/certs.d/registry.lab.local/ca.crt` on every node.
- One private project `platform` with scan-on-push (Trivy); robot account `swarm-pull` (pull-only) for the cluster. Change the default admin password immediately.
- Harbor data on local disk, **not** on GlusterFS.

### 3.3 GlusterFS
- Volume `gv_apps`, replica 3, one 10 GB brick per manager at `/data/brick1/gv_apps` (a **subdirectory** of the XFS mount, never the mount point itself). The second virtual disk is formatted as XFS by `02_gluster.sh`.
- Gluster peers and the volume use the Tailscale IPs or stable tailnet names, never the NAT or changing home-LAN addresses.
- `auth.allow` limited to the Tailscale IPs of the authorised cluster nodes.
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

- SSH keys only (password login disabled, and only the team's public keys installed on each VM), root login disabled, SSH and management access restricted to authorised tailnet devices, `chrony` on all nodes (clock drift breaks Raft and TLS). Tailscale ACLs and `ufw` rules must follow least privilege.
- **Never suspend, pause or snapshot-restore running VMs, and avoid host sleep** while the cluster is up: clock jumps break Raft and TLS. If it happens, run `chronyc makestep` on every node. Stop VMs cleanly with a guest shutdown (`sudo poweroff`) or the hypervisor's ACPI shutdown, never by pausing or saving state.
- `.env` and `secrets/` are git-ignored; the repo holds only `.env.example`. Application secrets use Docker secrets.
- **Backups (one script):** Swarm state (`/var/lib/docker/swarm` on one manager), Harbor (PostgreSQL dump + data directory + config) and the Gluster data (archived from the mount), copied to a designated team backup computer or external storage outside the VMs (for example, over SSH/SCP via Tailscale), so losing one VM does not destroy the backup. Prometheus configuration is in git, so its data is not backed up.
- Backups count only after the **restore test of Harbor** (H6); Swarm and Gluster restore steps are documented but not executed if time is short.
- VM creation and local disks are **manual** and documented in `docs/runbook.md` (sizes from section 2.1, Ubuntu 24.04 installation, the second data disk on the three managers, the NAT adapter); Tailscale enrolment, name resolution and SSH setup are documented there too and automated where safe (`00_hosts.sh`, `01_prepare.sh`). The manual steps (installing VirtualBox and Tailscale, enabling virtualization, creating each VM and its data disk, enrolling each VM and adding SSH keys) are documented. Scripts 01–06 start only after all 5 VMs are reachable over the tailnet.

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

"Stop a node" means a hard power-off of the VM using `VBoxManage controlvm <vm-name> poweroff` on the computer that owns it. Because VMs are distributed, the owning student must execute the command, or the team must configure and secure a separate host-control mechanism. `chaos.sh` should identify the VM owner and print the exact local command when it cannot safely control that host. A guest-level `sudo poweroff` is a graceful shutdown and must not be described as a hard crash simulation.

| ID | Scenario | Hypothesis | Command |
|----|----------|------------|---------|
| S1 | Power off a manager that is **not** `manager-01` and is the leader if possible; try `docker service update` | H1 | `scripts/chaos.sh manager` |
| S2 | Power off `worker-01` under load; later perform a rolling update of `pilot-app` | H4 | `scripts/chaos.sh worker`, `tests/check.sh update` |
| S3 | Power off one Gluster server (a manager) while writing, then restart it; check heal | H2 | `scripts/chaos.sh storage` |
| S4 | Stop an exporter / overload a node; inject latency in `pilot-app` | H5 | `scripts/chaos.sh cpu`, `scripts/chaos.sh latency` |
| S5 | Restore Harbor from backup on the clean VM `restore-01` (also covers H3 pull checks after restore) | H6, H3 | `scripts/backup.sh`, `docs/runbook.md` |


**Targets (to confirm, not guarantees):** new leader within 60 s; rescheduled tasks within 90 s; 0 failed requests in the rolling update; `heal info` at 0 within 10 min; `NodeDown` visible within 3 min. Record each VM host computer's CPU/RAM load, internet/VPN connectivity, Tailscale status and approximate network latency during each scenario. A tailnet or home-internet interruption is a network-path failure and must be distinguished from a VM or platform-component failure.

---

## 8. Step-by-Step Pipeline

### 8.1 Repository Structure 

```
swarm-platform/
├── README.md                  # Goal, diagram, quick start, how to run checks
├── .gitignore                 # .env, secrets/, backups/, *.key, *.pem
├── .env.example               # DOMAIN=lab.local, pinned versions, Harbor password placeholder
├── nodes.env                  # Hostname, Tailscale IP, role, owner, VM name, HYPERVISOR
│
├── scripts/                   # Numbered = run in order; each idempotent
│   ├── lib.sh                 # Logging, Tailscale-IP SSH helper, nodes.env loader, idempotency and owner-aware VM helpers
│   ├── 00_hosts.sh            # Hostname/registry resolution on 5 VMs and team hosts; team SSH keys
│   ├── 01_prepare.sh          # Preflight, Tailscale, packages, chrony, Docker, daemon.json, ufw
│   ├── 02_gluster.sh          # Format bricks, create gv_apps, mount on workers
│   ├── 03_swarm.sh            # Init/join using Tailscale IPs, labels, overlay networks
│   ├── 04_harbor.sh           # CA + cert, install Harbor, distribute CA, project + robot, login
│   ├── 05_observability.sh    # Deploy observability + coroot stacks, Coroot agents on 5 hosts
│   ├── 06_pilot.sh            # Build, push to Harbor, deploy pilot stack
│   ├── backup.sh              # Swarm state, Harbor, Gluster data -> designated team backup computer/storage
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
 **0–1** Install VirtualBox on four computers, create each owner's VM(s) manually (see runbook), enroll VMs in Tailscale, configure name resolution and prepare nodes | 1–2 | `docs/runbook.md`, `.env.example`, `nodes.env`, `lib.sh`, `00_hosts.sh`, `01_prepare.sh` | Each owner can start their VM(s); all five VMs are reachable by Tailscale IP; `check.sh preflight` passes across the tailnet |
 **2–3** GlusterFS and Swarm | 3–4 | `02_gluster.sh`, `03_swarm.sh` | `check.sh cluster` and `check.sh gluster` green |
 **4** Harbor with TLS, project, robot, pull test | 5 | `04_harbor.sh`, `config/harbor.yml.tpl` | `check.sh harbor` green |
 **5** Prometheus, Alertmanager, Coroot, agents | 6 | `stacks/observability.yml`, `stacks/coroot.yml`, `config/*`, `05_observability.sh` | `check.sh metrics` and `check.sh coroot` green |
 **6** Pilot app end to end | 7 | `apps/pilot/*`, `stacks/pilot.yml`, `06_pilot.sh` | `check.sh update` green |
 **7** Backup, scenarios S1–S5 | 7 | `backup.sh`, `chaos.sh`, `check.sh`, `docs/report.md` | Results for S1–S5 recorded |
 

**Rules:** do not start a stage on a red check; scripts read all addresses from `nodes.env`; commit after each stage.

### 8.3 Verification Checks

| Check | Pass condition |
|-------|----------------|
| `tests/check.sh preflight` | 5 VMs reachable by SSH over Tailscale; each can reach the other four on required ports; Tailscale is connected; second disk present on managers; clocks in sync; eBPF prerequisites met; overlay-path/MTU smoke test passes |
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
| Targets `down` for global services | Required tailnet ACL/firewall ports blocked, Tailscale disconnected, or Swarm advertising the NAT rather than Tailscale IP |
| Nodes join but cannot talk | Incorrect Tailscale IP in Swarm advertise/data-path settings, tailnet ACLs, UDP 4789/7946 blocked, or MTU/encapsulation issue |
| Managers flapping or no leader | Clock drift (host sleep, VM pause), Tailscale/network instability, tailnet ACLs or 2377/tcp blocked |
| Gluster mount hangs at boot | `_netdev` missing in `/etc/fstab` |
| Gluster brick will not start | Brick path is the mount point instead of a subdirectory |
| Coroot shows no services | Agent not run with `--privileged --pid host`, wrong endpoint, kernel prerequisites |
| Coroot has no history | Prometheus missing `--web.enable-remote-write-receiver` |
| Coroot UI or cAdvisor unreachable | Port 8080 conflict (cAdvisor published on a host) |
| Rolling update drops requests | No health check, or `order: stop-first` |
| VM killed or services restarting randomly | Out of memory on a small VM or on the host; check `dmesg` for OOM, lower reservations or use the lite profile |
| Disk full on `worker-02` | Retention too high for Prometheus or ClickHouse for the 30 GB disk |
| Everything slow during scenarios | One VM host overloaded, home internet/VPN latency or packet loss; record host load and Tailscale/network conditions |

---