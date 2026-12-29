# Report: failure and validation scenarios

Results of the five scenarios of `docs/design.md` section 7, run on **2026-12-14** on the five VMs
(plus `restore-01` for S5). All times are UTC, as on the VMs. Each scenario was run once with
`scripts/chaos.sh` or `scripts/backup.sh`, from manager-01; the raw logs are `/tmp/chaos_*.log` and
`/tmp/restore_harbor_*.log` on the VMs. How to run everything again: `docs/runbook.md`.

## 1. Conditions of the test

| Item | Value |
|------|-------|
| Managers | manager-01 (Student 1's laptop), manager-02 (Ali), manager-03 (Hicham, monitoring node) |
| Workers | worker-01 (Dirar, WSL2); **worker-02 drained** all day (see 5.1) |
| Network | Tailscale, every link through the DERP relay "mad" (Madrid): 100-350 ms, about 300 KB/s for a bulk copy |
| Pilot application | PressOn: `pilot_web` (nginx, manager-03), `pilot_api` x2 and `pilot_db` (MariaDB on worker-01's local disk) |
| Load | `chaos.sh load`: `GET /api/users/profile` as the demo user every 0.2 s, through nginx |
| Host limits | Student 1's laptop runs 2 VMs and was in "turtle mode" (Windows power throttling, not yet fixed) |

A tailnet or home-Internet interruption is a **network-path failure** and is reported apart from the
planned VM failures (section 4), as the design asks.

## 2. Results at a glance

| ID | Hypothesis | Result | Key numbers |
|----|------------|--------|-------------|
| S1 | H1 manager HA | **Confirmed** | leader 6 s, `service update` OK, NodeDown 81 s, 0 failed requests |
| S2 | H4 worker loss | **Not confirmed** (known limit) | Down 15 s, NodeDown 87 s, API did not move, 457 s outage |
| S3 | H2 storage HA | **Confirmed** | 171 writes with a server off, 0 failed; heal to 0 in 852 s |
| S4 | H5 observability | **Confirmed** | HighCpu fired at 233 s; 200 ms DB delay seen by the API (+0.19 to +0.33 s median) |
| S5 | H6 recoverability, H3 | **Confirmed** | backup 236 MB in 53 s; restore on a clean VM in 478 s; 4/4 repositories, every pull OK, anonymous pull refused |
| stage 6 | H4 rolling update (stage 6, `check.sh update`) | **Confirmed** | 0 failed of 86 requests during `presson-api` 1.0 -> 1.1 |

Design targets: new leader < 60 s (6 s), tasks rescheduled < 90 s (not possible, S2), 0 failed requests
in the rolling update (0), heal at 0 < 10 min (14 min 12 s, over), NodeDown < 3 min (81-87 s).

## 3. Scenarios

### 3.1 S1: a manager powered off (H1)

`chaos.sh manager manager-02`. Ali powered manager-02 off with `VBoxManage controlvm ... poweroff` at
**18:27:27**, and on again at 18:29:35. manager-01 was the leader, so this tested the loss of a follower;
the loss of a leader happened unplanned three times the same day (section 4) and gave the same result.

| Check | Result |
|-------|--------|
| A leader exists after the power-off | manager-01, **6 s** |
| `docker service update` (a label on `pilot_web`) | worked at once |
| Swarm marks manager-02 Down | 11 s |
| `NodeDown` firing | **81 s** |
| PressOn through nginx | answered all along: **0 failed requests** while manager-02 was off |
| manager-02 back as Reachable manager | 2 s after its SSH answered |

**H1 confirmed.** Two managers of three keep the majority: the control plane does not notice the loss.

### 3.2 S2: a worker powered off (H4)

`CHAOS_FORCE=1 chaos.sh worker worker-01`. Dirar stopped the WSL2 distro (`wsl --terminate`) at
**19:58:53** and started it again at about 20:06:00. Load ran from 19:40:59 to 20:07:05.

| Check | Result |
|-------|--------|
| Swarm marks worker-01 Down | **15 s** |
| `pilot_api` restarts on another worker | **no** (no other active worker) |
| `NodeDown` | pending at 19:59:20 (27 s), **firing at 20:00:20 (87 s)**, resolved 20:06:30 |
| Requests | 1996 sent, **623 failed** (621 x 502, 2 x 504), all between 19:58:54 and 20:06:30 (457 s) |
| Recovery | worker-01 Ready 1 s after it answered; PressOn answered again without any action |

**H4 not confirmed, for two reasons that come from our setup, not from Swarm:**

1. The only other worker, worker-02, was drained: on Student 1's throttled laptop, even downloading the
   API image to it took the Swarm's leader away (section 4, 19:26). With no Ready+Active worker left,
   Swarm has nowhere to restart the API.
2. The database keeps its files on worker-01's own disk (`PILOT_DB_STORAGE=local`). On GlusterFS it could
   restart anywhere, but through the relay a forced write took 0.7 s and MariaDB's first start did not
   finish in 20 minutes (stage 6). So the database, and PressOn with it, is down while worker-01 is.

Detection and alerting worked (Down in 15 s, alert in 87 s), and so did recovery. With two healthy workers
on a fast network (database on GlusterFS, worker-02 active), Swarm would move the API copies within its
task-restart delay; we could not measure it here.

### 3.3 S3: a GlusterFS server powered off while writing (H2)

`chaos.sh storage manager-02`. A writer on worker-01 created one small file every 0.5 s in `/mnt/gv_apps`.
manager-02 (one of the three bricks) was powered off at **18:41:52** and back at 18:47:50.

| Check | Result |
|-------|--------|
| Writes while manager-02 was off | **171, 0 failed**, slowest 3.91 s |
| Writes during the whole run | 533, 1 failed (outside the power-off window) |
| Brick online again | 2 s after the VM answered |
| Self-heal to 0 pending entries | **852 s** (finished 19:02:11) |

**H2 confirmed.** The volume kept working with 2 of 3 bricks, without the 42 s pause
(`network.ping-timeout`) we expected: the client saw the connection drop at once.
The heal took 14 min 12 s, over the 10-minute target: about 125 missed files, each needing several round
trips through the relay (15-20 files per minute). On a LAN this takes seconds; **recovery time depends on
network latency**, not on data size here.

### 3.4 S4: overload and injected latency (H5)

**CPU** (`chaos.sh cpu worker-01 300`, 17:28:58): every CPU of worker-01 busy for 300 s.

| Check | Result |
|-------|--------|
| `HighCpu` (CPU > 85 % for 2 min) | pending after ~125 s, **firing after ~233 s** |
| API median | 0.905 s before, 1.251 s during (3 of 12 requests over 10 s) |
| Load stopped by itself | yes |

**Latency** (`chaos.sh latency 200 30 pilot_db`, 17:50:40): `tc netem` delays every packet of the
database container by 200 ms; a timer on worker-01 removes it even if the test dies.

| Check | Result |
|-------|--------|
| API median (logged-in request that reads the database) | 0.851 s before, **1.036 s during**, 0.657 s after |
| Delay removed | yes, 0 netem rules left |
| Coroot | the dependency `web -> api -> pilot_db:3306` appears on its service map without any instrumentation in PressOn |

A first 180 s run (17:43:44) gave the same slowdown (0.700 -> 1.029 s) but its "after" samples were spoiled
by a relay outage at 17:46:53 on two laptops; the script now tells the two apart.

**H5 confirmed**: `NodeDown` fired in S1 (81 s) and S2 (87 s), `HighCpu` in S4, and the injected latency
is visible both in the API timings and in Coroot. Coroot ran with 3 of 5 node agents
(not on manager-01 and worker-02, Student 1's laptop).

**What Coroot found by itself** (21:10-21:20, normal traffic, no test running):

| Application | Latency | Network round trip to its upstream |
|-------------|---------|------------------------------------|
| `web` (nginx, manager-03) | **473 ms** (over the 500 ms target for 24 % of requests) | **102 ms** (relay to worker-01) |
| `api` (Node.js, worker-01) | 249 ms (its own work, database calls included) | - |

So of the time a user waits, about half is PressOn itself and half is the relay. Coroot opened a
critical **"High latency"** incident on `web` at 21:11:32: the latency error budget (99 % of requests
under 500 ms) was burning 6.4 times too fast over 6 hours; the failure tests of the day add to it.
It also listed 14 resolved incidents, one per disturbance of the day.

One trap: after worker-01 restarted (S2), its Coroot agent started before the PressOn containers and
never saw them, so `api` and `db` were missing from Coroot until `docker restart coroot-node-agent`
on worker-01 (runbook 6.2).

### 3.5 S5: restore Harbor on a clean machine (H6, H3)

**Backup** (`backup.sh run` on manager-01, 20:07:33): Harbor database dump 452 KB, Harbor files 209 MB
(images, keys, config, certificate), Swarm state 26 MB, GlusterFS files 1.2 MB; **236 MB in 53 s**, while
everything kept running. Copied off the VMs to Student 3's laptop (manager-01 -> manager-03 limited to
1 MB/s: 830 s at about 290 KB/s, 0 leader elections; then to Windows in 10 s); every checksum matched.

**Restore** on `restore-01` (new VM on Student 3's laptop, Ubuntu 24.04.3 installed unattended,
2 vCPU, 3 GB, 20 GB, home Internet through VirtualBox NAT): `bash backup.sh restore-harbor ~/backup_20261214_200733`,
started at **20:48:56**.

| Step | Time |
|------|------|
| Checksums of the 4 files | OK, 1 s |
| Install Docker (get.docker.com) | about 115 s |
| Put back images, keys, `harbor.yml`, CA and certificate (213 MB) | 10 s |
| Harbor `install.sh --with-trivy` (downloads Harbor's 10 images), healthy with an empty database | 200 s |
| Load the database dump (0 `pg_restore` errors), Harbor healthy again | 50 s |
| Pull one tagged image of each of the 4 repositories with a login | 101 s |
| **Total `restore_time`** | **478 s (8 min)** |

| Check | Result |
|-------|--------|
| Repositories in project `platform` | **4 of 4** (presson-api, presson-web, presson-db, hello-world) |
| Logged-in pulls (Docker checks every layer's digest) | presson-db:1.0, presson-web:1.0, presson-api:1.1, hello-world:smoke: all OK |
| Anonymous pull (H3) | refused: `pull access denied ... authorization failed: no basic auth credentials` |
| Harbor containers | 10 of 10 healthy |

**H6 confirmed**: Harbor, with its users, robot account, projects and images, came back on a machine that
had never run it, in 8 minutes, from a 236 MB backup. **H3 holds after the restore**: the project stays
private. Two thirds of the time is downloading Docker and Harbor's images from the Internet; an offline
Harbor installer in the backup would shorten it. Not done here: pointing the cluster at the new Harbor
(new Tailscale IP and certificate, runbook 5.1 step 4); the Swarm and GlusterFS restores are documented
(runbook 5.2, 5.3) but not executed, as the design allows.

## 4. Unplanned failures (network path and hosts)

They were not scenarios, but they tested H1, H2 and H5 for real.

| Time | What happened | Effect | Cause |
|------|---------------|--------|-------|
| 17:32-17:38 | manager-01 lost the relay (Tailscale `derp` reconnect at 17:38:26) | Swarm without leader for a short time, then manager-03 elected (term 876). PressOn served all along. | home Internet / relay of Student 1 |
| 17:46:53 | relay blip on two laptops | slow requests for a few seconds | relay |
| from ~17:56, about 20 min | manager-02 offline (at 18:12 Tailscale said "last seen 16m ago"; Swarm Down from 18:06) | Swarm kept a leader with 2/3, GlusterFS served with 2/3 bricks, `NodeDown` and `DockerEngineDown` fired; self-heal reached 0 after its return | Ali's laptop (sleep or Internet) |
| 18:30:25-18:32:22 | worker-01 offline | **173 failed requests** (502): the API and database live there | Dirar's network / relay |
| 19:26-19:30 | `docker service update --force pilot_api` started an image pull to worker-02 | the download filled Student 1's uplink: manager-01's heartbeats came late, **7 elections in 15 min**, the CLI got `DeadlineExceeded`; worker-02 stopped answering at 19:29:52, the pull failed (`failed to copy: read tcp`). Rolled back; worker-02 drained again | worker-02 and Harbor (manager-01) share one throttled laptop; their traffic goes through Madrid and back |

Leader elections started by manager-01 per hour: 3 (16 h), **38 (17 h)**, 12 (18 h), 9 (19 h): every
burst matches a network event above, none a CPU problem (manager-01's load was 0.45 during the 19:26 one).

## 5. Limits and lessons

1. **Two VMs on one throttled laptop.** manager-01 (with Harbor) and worker-02 share Student 1's computer and
   home connection. Any big transfer from or to it (image pull, backup at full speed) delays manager-01's Raft
   heartbeats. A registry should not share a host and an uplink with a worker, and a manager should not
   share them with anything heavy.
2. **The relay is the bottleneck.** Without direct Tailscale connections (NAT at home), every packet goes
   through Madrid. Raft tolerates it while traffic is light; GlusterFS works but heals slowly (S3) and is too
   slow for a database (stage 6). `backup.sh` limits its copy to 1 MB/s for this reason (0 elections).
3. **Database on one worker's disk** gives fast writes but makes worker-01 a single point of failure (S2).
   On a LAN, `PILOT_DB_STORAGE=gluster` removes it.
4. **WSL2 as a worker** works, but its distro name differs from the VM name, and terminating it from Windows
   is the only "hard power-off": the first `wsl --terminate worker-01` silently did nothing.
5. **Single instances**: Harbor and the monitoring stack are not replicated; they rely on the backup (S5)
   and on `git` for configuration.

## 6. Conclusion

The platform does what the design promised wherever the network allows it: the Swarm keeps working with one
manager lost (H1), GlusterFS keeps serving with one server lost (H2), private images pull only with the right
credentials (H3), alerts fire for every lost node and for overload (H5), rolling updates lose no request (H4),
and Harbor comes back from a backup on a new machine in 8 minutes (H6). Worker failover (H4, S2) could not be
shown because only one worker could run the application, and the database lives on its disk.
Most incidents of the day came from home networks and an overloaded laptop, not from the platform:
the most useful next step is a host for manager-01 and worker-02 that is not throttled, and direct
(non-relayed) Tailscale links.
