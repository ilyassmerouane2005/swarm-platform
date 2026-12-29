# Runbook

How to build, run, back up, restore and repair the platform. Every command says **where** it runs.
The design and the reasons behind it are in `docs/design.md`; the measured results are in `docs/report.md`.

Secrets are never written here, in git or in the team chat: they live only in the git-ignored
`.env` on manager-01 (`.env.example` lists the names).

---

## 1. The machines

| VM | Tailscale IP | Owner's computer | Role |
|----|--------------|------------------|------|
| manager-01 | 100.88.94.28 | Student 1 | Swarm manager, Harbor, GlusterFS brick, runs every script |
| manager-02 | 100.92.140.101 | Student 2 (Ali) | Swarm manager, GlusterFS brick |
| manager-03 | 100.91.11.112 | Student 3 (Hicham) | Swarm manager, GlusterFS brick, monitoring node (`obs=true`): Prometheus, Alertmanager, Coroot, PressOn web |
| worker-01 | 100.69.144.120 | Student 4 (Dirar), WSL2 | Swarm worker: PressOn API and database (local disk `/var/lib/presson-db`, label `pilot_db=true`) |
| worker-02 | 100.116.154.60 | Student 1 | Swarm worker (drained while Student 1's laptop is in "turtle mode") |
| restore-01 | none (NAT, SSH on 127.0.0.1:2223 of its host) | Student 3 | temporary, only for the Harbor restore test S5 |

The VMs reach each other only through Tailscale. Between our homes, traffic goes through the
DERP relay "mad" (Madrid): 100-350 ms, a few hundred KB/s, and short outages happen.

---

## 2. Build order (once)

Run everything **on manager-01**, in `~/swarm-platform`, after `git pull`. Each script is safe to run again.

| Stage | Command | Check after it |
|-------|---------|----------------|
| 0 | `bash scripts/00_hosts.sh` (the 5 names in every `/etc/hosts`, from `nodes.env`) | `bash tests/check.sh preflight` |
| 1 | `bash scripts/01_prepare.sh` (packages, chrony, Docker, ufw, SSH hardening) | `bash tests/check.sh preflight` |
| 2 | `bash scripts/02_gluster.sh` (replica-3 volume `gv_apps`, worker mounts) | `bash tests/check.sh gluster` |
| 3 | `bash scripts/03_swarm.sh` (3 managers, 2 workers, overlay networks) | `bash tests/check.sh cluster` |
| 4 | `bash scripts/04_harbor.sh` (Harbor, CA, project `platform`, robot account) | `bash tests/check.sh harbor` |
| 5 | `bash scripts/05_observability.sh` (Prometheus, alerts, Coroot; `OBS_NODE=manager-03` in `.env`) | `bash tests/check.sh metrics`, then `coroot` |
| 6 | `bash scripts/06_pilot.sh` (PressOn) | `bash tests/check.sh update` |

`bash tests/check.sh all` runs every check. Before stage 4, `.env` needs `HARBOR_ADMIN_PASSWORD`.

VM creation is manual (VirtualBox, Ubuntu 24.04 server, sizes in `docs/design.md` section 2.1):
one NAT network card, Tailscale installed inside the VM as a service, and the second 10 GB disk on the 3 managers.

---

## 3. Daily operation

**Start the platform.** Start the VMs (any order; the managers first is best), then on manager-01:

```bash
bash tests/check.sh cluster          # Swarm, nodes, services
bash scripts/chaos.sh status         # one screen: Swarm, PressOn, GlusterFS, alerts
```

- worker-02 does not mount GlusterFS by itself at boot (its fstab line has no `x-systemd.automount`): on worker-02, `sudo mount -a`.
- worker-01 (WSL2) starts when Dirar opens its distro (`wsl -d <distro>`); keep that window open.

**Stop the platform.** On each VM `sudo poweroff` (or VirtualBox "ACPI shutdown"). Never pause, save
the state or let the host computer sleep: the clock jump breaks Raft and TLS. If it happened: `sudo chronyc makestep` on every VM.

**Useful addresses** (from a tailnet device): PressOn `http://100.91.11.112:8000`, Prometheus `:9090`,
Alertmanager `:9093`, Coroot `:8080` (all on manager-03), Harbor `https://registry.lab.local` (manager-01).

**Deploy a new version of the API** (rolling, no downtime):

```bash
# on manager-01
sudo docker service update --with-registry-auth --image registry.lab.local/platform/presson-api:1.1 pilot_api
```

---

## 4. Backup

`scripts/backup.sh run` (**on manager-01**) saves, in `/var/backups/swarm-platform/backup_<date>/`:
the Harbor database (`pg_dump`), Harbor's images, keys, installer and `harbor.yml`, its CA and certificate,
the Swarm state (`/var/lib/docker/swarm`) and the files of the GlusterFS volume. About 240 MB, under a minute.
Checksums are in `SHA256SUMS`; `bash scripts/backup.sh verify <folder>` checks them anywhere.

The backup holds secrets (passwords in `harbor.yml`, the CA key): mode 700, never in git or a chat.

**Copy it off the VMs** (it only counts outside them). Our backup computer is Student 3's laptop:

```bash
# on manager-03 (pulls from manager-01; 8192 kbit/s = 1 MB/s at most)
scp -r -l 8192 ilyas@manager-01:/var/backups/swarm-platform/backup_<date> /tmp/
```
```powershell
# on Student 3's Windows laptop
scp -r -P 2222 hicham@127.0.0.1:/tmp/backup_<date> "$env:USERPROFILE\Documents\swarm-backups\"
```

Or in one step from manager-01: `BACKUP_DEST=user@host:/path bash scripts/backup.sh run`.

Always limit the speed: a full-speed upload from Student 1's laptop (manager-01 and worker-02 share
its home connection) delays manager-01's Raft heartbeats, and the Swarm loses its leader.

---

## 5. Restore

### 5.1 Harbor on a clean machine (tested: scenario S5)

1. A clean Ubuntu 24.04 VM with Internet access and passwordless sudo (`restore-01`: 2 vCPU, 3 GB, 20 GB).
   On Student 3's laptop it is created with `VBoxManage` and installed unattended (`restore-01/install.ps1`).
2. Copy the backup folder and `scripts/backup.sh` to it:
   ```powershell
   # on Student 3's laptop
   scp -P 2223 -r "$env:USERPROFILE\Documents\swarm-backups\backup_<date>" hicham@127.0.0.1:
   scp -P 2223 scripts\backup.sh hicham@127.0.0.1:
   ```
3. On the new VM:
   ```bash
   bash backup.sh restore-harbor ~/backup_<date>
   ```
   It checks the checksums, installs Docker, puts back the files, runs Harbor's `install.sh` with the
   same `harbor.yml`, loads the database dump, then checks: same number of repositories, every image
   pulls with a login (Docker verifies every layer), an anonymous pull is refused. It prints `restore_time`.
4. To make it the real Harbor: give the VM a Tailscale IP, issue a new certificate for that IP
   (or keep the name `registry.lab.local` and point every node's `/etc/hosts` to it), then on manager-01
   `bash tests/check.sh harbor`. The nodes' `docker login` stays valid: the robot account is in the database.

### 5.2 Swarm (documented, not executed)

Only if every manager is lost (with 1 of 3 left, see 6.1 first). On a manager, Docker stopped:

```bash
sudo systemctl stop docker
sudo rm -rf /var/lib/docker/swarm
sudo tar -C /var/lib/docker -xzf swarm.tar.gz
sudo systemctl start docker
sudo docker swarm init --force-new-cluster --advertise-addr <its Tailscale IP>
```

Then join the other managers and workers again (`docker swarm join-token manager|worker`).
The backup is copied live; Raft reads it like the state after a power cut.

### 5.3 GlusterFS data (documented, not executed)

Create the volume again (`scripts/02_gluster.sh`), mount it, then extract through the mount, never into a brick:

```bash
sudo mount -t glusterfs localhost:/gv_apps /mnt/restore
sudo tar -C /mnt/restore -xzf gluster.tar.gz
```

---

## 6. Failure fixes

### 6.1 The Swarm has no leader

`Error response from daemon: The swarm does not have a leader`. Usually a network problem, not a crash:

1. `sudo docker node ls` on another manager, `tailscale status` and `tailscale ping <node>` on each manager.
2. A manager whose laptop sleeps, is overloaded ("turtle mode") or lost its Internet: fix the host. The Swarm elects a leader by itself once 2 of 3 managers talk again (seen several times: within 1-2 minutes).
3. Stop anything heavy going through the relay (image pulls, backups at full speed).
4. Only if 2 managers are gone for good: `docker swarm init --force-new-cluster` on the last one. Never casually: it throws the others out.

### 6.2 A node is Down

- Check the VM runs and Tailscale is up (`tailscale status` inside it). WSL2: the distro must be open.
- After it is back, its tasks do not move back by themselves: `sudo docker service update --force <service>` (rolling).
- worker-02 after a boot: `sudo mount -a` (GlusterFS).
- After a node restarts, run `sudo docker restart coroot-node-agent` on it: the agent can start before
  the Swarm containers and then never see them (Coroot shows no `api`/`db`; seen on worker-01, WSL2).

### 6.3 GlusterFS

```bash
sudo gluster volume status gv_apps          # every brick Online = Y
sudo gluster volume heal gv_apps info       # pending entries; 0 = in sync
```

After a server comes back, self-heal copies what it missed. Through the relay it is slow
(S3: 125 files in about 14 minutes). Wait for 0 before stopping another server. Never write into `/data/brick1` directly.

### 6.4 Harbor

```bash
cd /opt/harbor/v2.11.1/harbor && sudo docker compose ps     # on manager-01
curl -s https://registry.lab.local/api/v2.0/health
```

A node cannot pull: `docker login registry.lab.local` with the robot account (in `.env`), and check the
CA is in `/etc/docker/certs.d/registry.lab.local/ca.crt`. Restore from backup: section 5.1.

### 6.5 PressOn answers 502

nginx cannot reach the API. `sudo docker service ps pilot_api pilot_db`: the database runs only on worker-01's
own disk, so PressOn is down while worker-01 is (scenario S2). Bring worker-01 back; the services recover alone.

### 6.6 Alerts

Prometheus `http://100.91.11.112:9090/alerts`. `NodeDown worker-02` is expected while worker-02 is drained or off.
`Watchdog` is always firing on purpose (it proves the alert chain works).

### 6.7 Failure tests

`bash scripts/chaos.sh` (on manager-01) runs scenarios S1-S4 and prints the exact power-off command for the
VM's owner. Between scenarios: `bash scripts/chaos.sh status` must be clean (heal 0, all Ready).
