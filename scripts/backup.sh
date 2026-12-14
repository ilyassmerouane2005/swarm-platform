#!/usr/bin/env bash
# backup.sh - backup of the platform (docs/design.md section 5) and the Harbor restore test (S5, H6).
#
# Usage:
#   bash scripts/backup.sh run                  ON manager-01: new backup in /var/backups/swarm-platform
#   bash scripts/backup.sh list                 ON manager-01: the backups and their sizes
#   bash scripts/backup.sh verify DIR           anywhere: checks the SHA-256 of every file of a backup
#   bash scripts/backup.sh restore-harbor DIR   ON a clean Ubuntu 24.04 VM (restore-01): rebuilds Harbor
#
# What "run" saves, in one folder backup_YYYYmmdd_HHMMSS (mode 700, files 600):
#   harbor-db.dump       pg_dump of Harbor's database "registry", taken while Harbor runs
#   harbor-files.tar.gz  image storage and secret keys (/srv/harbor: registry, secret, job_logs,
#                        ca_download), installer and config (/opt/harbor/VERSION/harbor, with
#                        harbor.yml and its passwords), CA and certificate (/etc/harbor).
#                        Not saved: database/ (the dump is the consistent copy), redis/ (a cache),
#                        trivy-adapter/ (1.9 GB vulnerability database, Trivy downloads it again).
#   swarm.tar.gz         /var/lib/docker/swarm of manager-01, copied live: Raft treats it like the
#                        state after a power cut. Autolock is off, so there is no unlock key to keep.
#   gluster.tar.gz       the files of volume gv_apps, read through a temporary read-only mount
#   info.txt, SHA256SUMS what was saved, versions, sizes, timings; checksums of every file
#
# A backup counts only outside the VMs (design.md section 5):
#   BACKUP_DEST=user@host:/path bash scripts/backup.sh run    also sends it there with scp
#   or pull it from the backup computer (docs/runbook.md, "Backup").
# BACKUP_KBPS (default 1024 KB/s) limits that copy: over the Tailscale relay, a full-speed upload
#   from Student 1's laptop delays manager-01's Raft heartbeats and the Swarm loses its leader
#   (seen on 2026-12-14 with an image pull to worker-02).
#
# The backup holds secrets (passwords in harbor.yml, the CA key): never in git, never in a chat.

set -eu
set -o pipefail

BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/swarm-platform}"
KBPS="${BACKUP_KBPS:-1024}"
VOLUME="gv_apps"
DATA_DIR="/srv/harbor"
REGISTRY="registry.lab.local"
PROJECT="platform"

log()  { echo "[INFO] $(date +%T) $*"; }
warn() { echo "[WARN] $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }
pass() { echo "  PASS $*"; }
fail() { echo "  FAIL $*"; FAILS=$((FAILS + 1)); }
now()  { date +%s; }
size() { du -sh "$1" 2> /dev/null | cut -f1; }
FAILS=0

# ---------- run ----------
backup_run() {
  local t0 t dir stamp hdir mnt rc parts p
  [ "$(hostname)" = "manager-01" ] || die "run this ON manager-01 (Harbor and its data live there)"
  sudo -n true 2> /dev/null || die "passwordless sudo is needed"
  hdir="$(ls -d /opt/harbor/*/harbor 2> /dev/null | tail -n 1)"
  sudo -n test -f "$hdir/harbor.yml" || die "Harbor's harbor.yml not found under /opt/harbor/*/harbor"
  [ "$(sudo -n docker inspect -f '{{.State.Running}}' harbor-db 2> /dev/null)" = "true" ] \
    || die "harbor-db is not running: start Harbor first (cd $hdir && sudo docker compose up -d)"

  t0=$(now)
  stamp="$(date +%Y%m%d_%H%M%S)"
  dir="$BACKUP_ROOT/backup_$stamp"
  sudo -n install -d -m 755 "$BACKUP_ROOT"
  sudo -n install -d -m 700 -o "$(id -un)" -g "$(id -gn)" "$dir"
  mnt=""
  # on any failure: unmount, and remove the half-written backup
  trap 'rc=$?; [ -n "$mnt" ] && { sudo -n umount "$mnt" 2> /dev/null; rmdir "$mnt" 2> /dev/null; }; [ $rc -ne 0 ] && sudo -n rm -rf "$dir"; exit $rc' EXIT
  log "backup into $dir"
  {
    echo "date=$(date '+%F %T %Z')"
    echo "host=$(hostname)"
    echo "harbor_dir=$hdir"
    echo "harbor_version=$(basename "$(dirname "$hdir")")"
    echo "docker=$(sudo -n docker version --format '{{.Server.Version}}')"
  } > "$dir/info.txt"

  # 1. Harbor database (consistent, while Harbor keeps serving)
  t=$(now)
  sudo -n docker exec harbor-db pg_dump -U postgres -Fc registry > "$dir/harbor-db.dump"
  sudo -n docker exec -i harbor-db pg_restore -l < "$dir/harbor-db.dump" > /dev/null \
    || die "the database dump cannot be read back"
  log "1/4 Harbor database: $(size "$dir/harbor-db.dump") in $(( $(now) - t )) s"
  {
    echo "repositories=$(sudo -n docker exec harbor-db psql -U postgres -d registry -Atc 'select count(*) from repository')"
    echo "artifacts=$(sudo -n docker exec harbor-db psql -U postgres -d registry -Atc 'select count(*) from artifact')"
  } >> "$dir/info.txt"

  # 2. Harbor files ("gzip -1": the image layers are compressed already, and manager-01's CPU is precious)
  t=$(now)
  parts=""
  for p in "$DATA_DIR/registry" "$DATA_DIR/secret" "$DATA_DIR/job_logs" "$DATA_DIR/ca_download" /etc/harbor "$hdir"; do
    sudo -n test -e "$p" && parts="$parts ${p#/}"
  done
  # shellcheck disable=SC2086
  sudo -n tar -C / --numeric-owner -I 'gzip -1' -cf - $parts > "$dir/harbor-files.tar.gz"
  log "2/4 Harbor files: $(size "$dir/harbor-files.tar.gz") in $(( $(now) - t )) s"

  # 3. Swarm state, live. tar exit 1 = "file changed as we read it" (Raft writes all the time): fine
  t=$(now)
  rc=0
  sudo -n tar -C /var/lib/docker --numeric-owner -I 'gzip -1' -cf - swarm > "$dir/swarm.tar.gz" 2> "$dir/.tar_err" || rc=$?
  [ "$rc" -le 1 ] || die "tar of /var/lib/docker/swarm failed: $(cat "$dir/.tar_err")"
  rm -f "$dir/.tar_err"
  log "3/4 Swarm state: $(size "$dir/swarm.tar.gz") in $(( $(now) - t )) s"

  # 4. GlusterFS files, through a read-only mount (never read or write the bricks directly)
  t=$(now)
  mnt="$(mktemp -d /tmp/backup_gv.XXXXXX)"
  sudo -n mount -t glusterfs -o ro "localhost:/$VOLUME" "$mnt" || die "could not mount $VOLUME read-only"
  sudo -n tar -C "$mnt" --numeric-owner -I 'gzip -1' -cf - . > "$dir/gluster.tar.gz"
  sudo -n umount "$mnt" && rmdir "$mnt"
  mnt=""
  log "4/4 GlusterFS $VOLUME: $(size "$dir/gluster.tar.gz") in $(( $(now) - t )) s"

  ( cd "$dir" && sha256sum harbor-db.dump harbor-files.tar.gz swarm.tar.gz gluster.tar.gz > SHA256SUMS )
  chmod 600 "$dir"/*
  {
    echo "total=$(size "$dir")"
    echo "backup_seconds=$(( $(now) - t0 ))"
  } >> "$dir/info.txt"
  log "backup done: $(size "$dir") in $(( $(now) - t0 )) s -> $dir"

  if [ -n "${BACKUP_DEST:-}" ]; then
    t=$(now)
    log "sending it to $BACKUP_DEST at most $KBPS KB/s"
    scp -q -r -l $((KBPS * 8)) "$dir" "$BACKUP_DEST/" || die "scp to $BACKUP_DEST failed (the backup stays in $dir)"
    log "sent in $(( $(now) - t )) s. On that computer: bash backup.sh verify <folder>/backup_$stamp"
  else
    warn "the backup is only on manager-01 for now: copy it off the VMs (docs/runbook.md, 'Backup')"
  fi
  trap - EXIT
}

backup_list() {
  [ -d "$BACKUP_ROOT" ] || { log "no backup yet ($BACKUP_ROOT does not exist)"; return 0; }
  sudo -n du -sh "$BACKUP_ROOT"/backup_* 2> /dev/null || log "no backup yet in $BACKUP_ROOT"
  df -h "$BACKUP_ROOT" | tail -n 1 | awk '{ print "free on this disk: " $4 }'
}

backup_verify() {
  local dir="${1:-}"
  [ -n "$dir" ] && [ -f "$dir/SHA256SUMS" ] || die "usage: backup.sh verify DIR (DIR has a SHA256SUMS file)"
  ( cd "$dir" && sha256sum -c SHA256SUMS ) || die "the backup in $dir is damaged"
  log "every file of $dir matches its checksum"
}

# ---------- restore-harbor (S5) ----------
wait_healthy() {  # wait_healthy SECONDS
  local end=$(( $(now) + $1 )) st
  while [ "$(now)" -lt "$end" ]; do
    st="$(curl -fsS "https://$REGISTRY/api/v2.0/health" 2> /dev/null \
          | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' 2> /dev/null || true)"
    [ "$st" = "healthy" ] && return 0
    sleep 5
  done
  return 1
}

restore_harbor() {
  local dir="${1:-}" t0 t hdir pw tags repo="" tag="" n_repos want t_install t_db t_pull
  [ -n "$dir" ] && [ -f "$dir/harbor-files.tar.gz" ] && [ -f "$dir/harbor-db.dump" ] \
    || die "usage: backup.sh restore-harbor DIR (a backup folder made by 'backup.sh run')"
  dir="$(cd "$dir" && pwd)"
  sudo -n true 2> /dev/null || die "passwordless sudo is needed"
  [ "$(hostname)" != "manager-01" ] || die "not on manager-01: this rebuilds Harbor on a clean machine"
  LOG="/tmp/restore_harbor_$(date +%Y%m%d_%H%M%S).log"
  exec > >(tee -a "$LOG") 2>&1
  echo "backup.sh restore-harbor $dir on $(date '+%F %T') from $(hostname)"
  backup_verify "$dir"
  hdir="$(sed -n 's/^harbor_dir=//p' "$dir/info.txt")"
  want="$(sed -n 's/^repositories=//p' "$dir/info.txt")"
  [ -n "$hdir" ] || die "info.txt does not say where Harbor was installed"
  sudo -n docker inspect harbor-core > /dev/null 2>&1 && die "Harbor already exists on this machine: use a clean VM"
  t0=$(now)

  # 1. Docker (the project's usual way: get.docker.com, as in 01_prepare.sh)
  if ! command -v docker > /dev/null || ! sudo -n docker compose version > /dev/null 2>&1; then
    log "1/6 installing Docker"
    curl -fsSL https://get.docker.com | sudo -n sh > /dev/null
  else
    log "1/6 Docker is already installed"
  fi

  # 2. files back in place: images, secret keys, installer + harbor.yml, CA + certificate
  t=$(now)
  sudo -n tar -C / --numeric-owner -xzf "$dir/harbor-files.tar.gz"
  sudo -n test -f "$hdir/harbor.yml" || die "$hdir/harbor.yml missing after the extraction"
  # the name must lead here; on a real replacement, point the nodes' /etc/hosts to the new IP instead
  grep -q " $REGISTRY\$" /etc/hosts || echo "127.0.0.1 $REGISTRY" | sudo -n tee -a /etc/hosts > /dev/null
  sudo -n install -d "/etc/docker/certs.d/$REGISTRY"
  sudo -n install -m 644 /etc/harbor/ca/ca.crt "/etc/docker/certs.d/$REGISTRY/ca.crt"
  sudo -n install -m 644 /etc/harbor/ca/ca.crt /usr/local/share/ca-certificates/swarm-platform-lab-ca.crt
  sudo -n update-ca-certificates > /dev/null 2>&1
  log "2/6 files restored ($(sudo -n du -sh "$DATA_DIR/registry" | cut -f1) of images) in $(( $(now) - t )) s"

  # 3. Harbor's installer with the same harbor.yml: same name, passwords, certificate, data folder
  t=$(now)
  log "3/6 install.sh --with-trivy (downloads Harbor's images: several minutes)"
  ( cd "$hdir" && sudo -n ./install.sh --with-trivy > /tmp/restore_install.log 2>&1 ) \
    || die "install.sh failed: see /tmp/restore_install.log"
  wait_healthy 300 || die "Harbor is not healthy 5 minutes after install.sh (cd $hdir && sudo docker compose ps)"
  t_install=$(( $(now) - t ))
  log "   Harbor runs (empty database) after $t_install s"

  # 4. the database from the dump, Harbor stopped (only the log collector and PostgreSQL run)
  t=$(now)
  ( cd "$hdir" && sudo -n docker compose stop > /dev/null 2>&1 && sudo -n docker compose start log postgresql > /dev/null 2>&1 )
  for _ in $(seq 1 30); do sudo -n docker exec harbor-db pg_isready -U postgres > /dev/null 2>&1 && break; sleep 2; done
  sudo -n docker exec harbor-db dropdb -U postgres registry
  sudo -n docker exec harbor-db createdb -U postgres registry
  if ! sudo -n docker exec -i harbor-db pg_restore -U postgres -d registry --no-owner < "$dir/harbor-db.dump" 2> /tmp/restore_pg.err; then
    warn "pg_restore reported $(grep -c 'error' /tmp/restore_pg.err) error(s): see /tmp/restore_pg.err"
  fi
  ( cd "$hdir" && sudo -n docker compose up -d > /dev/null 2>&1 )
  wait_healthy 300 || die "Harbor is not healthy after the database restore"
  t_db=$(( $(now) - t ))
  log "4/6 database restored and Harbor healthy again in $t_db s"

  # 5. what the backup promised is there
  pw="$(sudo -n sed -n 's/^harbor_admin_password: *//p' "$hdir/harbor.yml" | sed -e "s/^'//" -e "s/'\$//" -e "s/''/'/g")"
  local q="${pw//\\/\\\\}"; q="${q//\"/\\\"}"   # escaped for a double-quoted curl config value
  ( umask 077; printf 'user = "admin:%s"\n' "$q" > /tmp/restore_curl.cfg )
  n_repos="$(curl -fsS -K /tmp/restore_curl.cfg "https://$REGISTRY/api/v2.0/projects/$PROJECT/repositories?page_size=100" \
             | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))' 2> /dev/null || echo 0)"
  if [ "$n_repos" = "$want" ]; then pass "project '$PROJECT' has its $n_repos repositories back"
  else fail "project '$PROJECT' has $n_repos repositories, the backup had $want (admin password changed since harbor.yml?)"; fi

  # 6. H3 after the restore: a logged-in pull works (Docker checks every layer's digest), an anonymous one is refused
  t=$(now)
  printf '%s' "$pw" | sudo -n docker login "$REGISTRY" -u admin --password-stdin > /dev/null 2>&1 \
    || fail "docker login as admin refused"
  tags="$(curl -fsS -K /tmp/restore_curl.cfg "https://$REGISTRY/api/v2.0/projects/$PROJECT/repositories?page_size=100" \
          | python3 -I -c 'import json,sys; [print(r["name"].split("/",1)[1]) for r in json.load(sys.stdin)]' 2> /dev/null || true)"
  for repo in $tags; do
    tag="$(curl -fsS -K /tmp/restore_curl.cfg "https://$REGISTRY/api/v2.0/projects/$PROJECT/repositories/$repo/artifacts?with_tag=true&page_size=1" \
           | python3 -I -c 'import json,sys; a=json.load(sys.stdin); print(a[0]["tags"][0]["name"] if a and a[0].get("tags") else "")' 2> /dev/null || true)"
    [ -n "$tag" ] || { warn "$repo has no tag: skipped"; continue; }
    if sudo -n docker pull -q "$REGISTRY/$PROJECT/$repo:$tag" > /dev/null 2>&1; then pass "pulled $PROJECT/$repo:$tag (every layer intact)"
    else fail "could not pull $PROJECT/$repo:$tag"; fi
  done
  t_pull=$(( $(now) - t ))
  sudo -n docker logout "$REGISTRY" > /dev/null 2>&1
  rm -f /tmp/restore_curl.cfg
  # the last image pulled above: remove it locally, then try again without a login
  sudo -n docker rmi -f "$REGISTRY/$PROJECT/$repo:$tag" > /dev/null 2>&1 || true
  if [ -n "$repo" ] && ! sudo -n docker pull -q "$REGISTRY/$PROJECT/$repo:$tag" > /dev/null 2>&1; then
    pass "an anonymous pull of $PROJECT/$repo is refused (the project stays private)"
  else
    fail "an anonymous pull worked: the project should be private"
  fi

  echo
  echo "for the report: S5 restore_time=$(( $(now) - t0 ))s install=${t_install}s db_restore=${t_db}s pulls=${t_pull}s repositories=$n_repos/$want backup_of=$(sed -n 's/^date=//p' "$dir/info.txt")"
  echo "log of this run: $LOG"
  if [ "$FAILS" -eq 0 ]; then echo "Result: every check passed"; else echo "Result: $FAILS check(s) failed"; exit 1; fi
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
  run)            backup_run ;;
  list)           backup_list ;;
  verify)         backup_verify "$@" ;;
  restore-harbor) restore_harbor "$@" ;;
  *) sed -n '2,/^$/p' "$0" | sed -e 's/^# \{0,1\}//'; exit 2 ;;
esac
