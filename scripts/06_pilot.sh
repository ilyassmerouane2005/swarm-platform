#!/usr/bin/env bash
# 06_pilot.sh - deploys the pilot application PressOn on the platform (stage 6).
#
# PressOn is our team's task manager (github.com/Diraribnsalah/PressOn):
# Vue 3 front end, Node.js API with Socket.IO, MySQL database.
#
# What it does, in order:
#   1. Checks: runs ON manager-01, obs node labelled, app-net exists, Harbor
#      accepts the admin login, at least one worker is Ready and Active.
#   2. Images: builds them on BUILD_NODE (default: the obs node, manager-03,
#      which has the most CPU) from PressOn's code at commit PRESSON_REF, and
#      pushes them to Harbor: platform/presson-api:1.0 and :1.1,
#      presson-web:1.0, presson-db:1.0. Skipped when Harbor already has all 4
#      (FORCE_BUILD=1 builds again).
#   3. Settings: creates the missing PILOT_* passwords and keys in .env, then
#      the Swarm secrets made from them.
#   4. Storage for the database files, chosen by PILOT_DB_STORAGE in .env:
#      local (default): /var/lib/presson-db on one worker (PILOT_DB_NODE,
#        default the first active worker). The db always runs there.
#      gluster: /mnt/gv_apps/pilot/mysql, replicated by GlusterFS: the db can
#        restart on any worker. Needs fast links between the VMs: through the
#        Tailscale relay (DERP) a forced write took 0.7 s and MariaDB's first
#        start did not finish in 20 minutes.
#   5. Firewall: opens port 8000 on tailscale0 of the obs node.
#   6. Deploys the Swarm stack "pilot" (stacks/pilot.yml): web, api x2, db.
#   7. Waits until the 3 services run (first time: image downloads).
#   8. Creates the demo account and tests a login: nginx -> API -> database.
#
# Safe to run again: each step checks what already exists.
#
# Usage (ON manager-01, from the repo folder):
#   bash scripts/06_pilot.sh                 everything above
#   bash scripts/06_pilot.sh verify EMAIL    marks a PressOn account as verified.
#                                            PressOn e-mails a code at sign-up and
#                                            we have no mail server.
#
# Optional in .env: BUILD_NODE, PRESSON_REF, PILOT_DEMO_EMAIL, PILOT_API_TAG,
#   PILOT_DB_STORAGE (local or gluster), PILOT_DB_NODE
# The script adds to .env: PILOT_DB_PASSWORD, PILOT_DB_ROOT_PASSWORD,
#   PILOT_SECRET_KEY, PILOT_ENCRYPTION_KEY, PILOT_VAPID_PUBLIC_KEY,
#   PILOT_VAPID_PRIVATE_KEY, PILOT_DEMO_PASSWORD
#
# Requirements: stages 0-5 done (check.sh gluster, cluster, harbor green).
# The first build downloads about 600 MB (npm packages and base images).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

ENV_FILE="$ROOT_DIR/.env"
APP_DIR="$ROOT_DIR/apps/presson"
STACK_FILE="$ROOT_DIR/stacks/pilot.yml"
STACK="pilot"
OBS_NODE="${OBS_NODE:-worker-02}"
BUILD_NODE="${BUILD_NODE:-$OBS_NODE}"
PRESSON_REPO="Diraribnsalah/PressOn"
PRESSON_REF="${PRESSON_REF:-6572d4a2e664c3e18735b80085e767a3d99f1f24}"
REGISTRY="registry.$DOMAIN"
PROJECT="platform"
API_TAG="${PILOT_API_TAG:-1.0}"
WEB_TAG="1.0"
DB_TAG="1.0"
IMAGES="presson-api:1.0 presson-api:1.1 presson-web:$WEB_TAG presson-db:$DB_TAG"
DEMO_EMAIL="${PILOT_DEMO_EMAIL:-demo@lab.local}"
DB_STORAGE="${PILOT_DB_STORAGE:-local}"
case "$DB_STORAGE" in
  local)   DATA_DIR="/var/lib/presson-db" ;;
  gluster) DATA_DIR="/mnt/gv_apps/pilot/mysql" ;;
  *) echo "[ERROR] PILOT_DB_STORAGE must be 'local' or 'gluster', not '$DB_STORAGE'" >&2; exit 1 ;;
esac
WEB_PORT=8000
B="/tmp/swarm_pilot_build"       # build folder on BUILD_NODE

for f in api.Dockerfile api-entrypoint.sh web.Dockerfile nginx.conf db.Dockerfile schema-only.awk pilot-sql; do
  require_file "$APP_DIR/$f"
done
require_file "$STACK_FILE"

WORK="$(mktemp -d /tmp/swarm_pilot.XXXXXX)" || die "cannot create a temp folder in /tmp (disk full? run: df -h / /tmp)"
chmod 700 "$WORK"
PUSH_LOGIN=0
cleanup() {
  # never leave the admin login on the build node
  if [ "$PUSH_LOGIN" = "1" ]; then
    run_on "$BUILD_NODE" "sudo -n rm -rf $B/dockercfg" > /dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

# ---------- Helpers ----------
# Adds or replaces KEY='VALUE' in .env (VALUE must not contain a single quote)
env_set() {
  local key="$1" val="$2"
  touch "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  if grep -q "^${key}=" "$ENV_FILE"; then
    grep -v "^${key}=" "$ENV_FILE" > "$WORK/env.tmp" || true
    cat "$WORK/env.tmp" > "$ENV_FILE"
  fi
  printf "%s='%s'\n" "$key" "$val" >> "$ENV_FILE"
}

# Escapes a value for a double-quoted string in a curl config file
curl_quote() {
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\"/\\\"}"
  printf '%s' "$v"
}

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

valid_email() { [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]]; }

# Prints the node that runs the database (empty if none)
db_node() {
  sudo -n docker service ps "${STACK}_db" --filter desired-state=running \
    --format '{{.Node}} {{.CurrentState}}' 2> /dev/null | awk '$2 == "Running" { print $1; exit }'
}

# db_sql < file.sql -> runs SQL in PressOn's database (inside the db container)
db_sql() {
  local n
  n="$(db_node)"
  [ -n "$n" ] || die "service ${STACK}_db is not running (sudo docker service ps ${STACK}_db --no-trunc)"
  run_on "$n" "c=\$(sudo -n docker ps -q -f name=${STACK}_db. -f status=running | head -n1); [ -n \"\$c\" ] && sudo -n docker exec -i \"\$c\" pilot-sql -N"
}

# verify_account EMAIL -> sets is_verified=1 (what PressOn does after the e-mailed code)
verify_account() {
  local n
  valid_email "$1" || die "'$1' does not look like an e-mail address"
  n="$(printf "UPDATE users SET is_verified = 1, verification_token = NULL WHERE email = '%s';\nSELECT COUNT(*) FROM users WHERE email = '%s' AND is_verified = 1;\n" "$1" "$1" \
       | db_sql | tail -n1)"
  [ "$n" = "1" ] || die "no PressOn account with e-mail $1 (sign up on the site first)"
  log "   account $1 is verified: it can log in"
}

# JSON body from variables B_<name>, built by Python (safe quoting): json_body email password
json_body() {
  python3 -I -c 'import json, os, sys; print(json.dumps({k: os.environ["B_" + k] for k in sys.argv[1:]}))' "$@"
}

# ---------- Sub-command "verify" ----------
case "${1:-}" in
  "") ;;
  verify)
    [ -n "${2:-}" ] || die "usage: bash scripts/06_pilot.sh verify EMAIL"
    verify_account "$2"
    exit 0 ;;
  *) die "usage: bash scripts/06_pilot.sh [verify EMAIL]" ;;
esac

# ---------- Step 1: checks ----------
log "Step 1/8: checking requirements"
[ "$(hostname)" = "manager-01" ] || die "run this script ON manager-01. This machine is '$(hostname)'."
for name in $ALL_NODES; do
  node_ready "$name" || die "$name has no real Tailscale IP in $NODES_FILE"
done
for tool in curl openssl python3 tar sha256sum; do
  command -v "$tool" > /dev/null || die "'$tool' is missing on manager-01"
done
sudo -n docker node ls > /dev/null 2>&1 || die "manager-01 is not a Swarm manager, or there is no leader (sudo docker node ls on manager-03)"

label="$(sudo -n docker node inspect "$OBS_NODE" --format '{{ index .Spec.Labels "obs" }}' 2> /dev/null || true)"
[ "$label" = "true" ] || die "$OBS_NODE does not have the label obs=true (OBS_NODE in .env?)"
sudo -n docker network inspect app-net > /dev/null 2>&1 || die "overlay network app-net is missing (run 03_swarm.sh)"

[ -n "${HARBOR_ADMIN_PASSWORD:-}" ] || die "HARBOR_ADMIN_PASSWORD is missing in $ENV_FILE"
( umask 077; printf 'user = "admin:%s"\n' "$(curl_quote "$HARBOR_ADMIN_PASSWORD")" > "$WORK/curl.admin" )
code="$(curl -s -m 10 -o /dev/null -w '%{http_code}' -K "$WORK/curl.admin" "https://$REGISTRY/api/v2.0/users/current" || true)"
[ "$code" = "200" ] || die "Harbor does not accept the admin login (HTTP $code). Is Harbor up? cd /opt/harbor/v2.11.1/harbor && sudo docker compose ps"

# worker-02 may be drained (plan B): then the app runs on worker-01 only
WORKERS="$(sudo -n docker node ls --filter role=worker --format '{{.Hostname}} {{.Status}} {{.Availability}}' \
           | awk '$2 == "Ready" && $3 == "Active" { print $1 }' | tr '\n' ' ')"
[ -n "${WORKERS// /}" ] || die "no worker is Ready and Active (sudo docker node ls)"
for n in $(nodes_by_role worker); do
  case " $WORKERS " in
    *" $n "*) ;;
    *) warn "$n is not Ready+Active: api and db run on the other worker only. Back: sudo docker node update --availability active $n" ;;
  esac
done
run_on "$BUILD_NODE" "command -v curl > /dev/null && sudo -n docker info > /dev/null 2>&1" \
  || die "$BUILD_NODE cannot build images (SSH, curl or docker missing?)"
log "   OK: active workers: $WORKERS, build node: $BUILD_NODE"

# ---------- Step 2: images ----------
log "Step 2/8: images in Harbor ($REGISTRY/$PROJECT/presson-*)"
harbor_has() {   # harbor_has REPO TAG -> success if Harbor has platform/REPO:TAG
  [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' -K "$WORK/curl.admin" \
        "https://$REGISTRY/api/v2.0/projects/$PROJECT/repositories/$1/artifacts/$2" || true)" = "200" ]
}
missing=""
for i in $IMAGES; do
  harbor_has "${i%%:*}" "${i##*:}" || missing="$missing $i"
done

if [ -z "$missing" ] && [ "${FORCE_BUILD:-0}" != "1" ]; then
  log "   the 4 images are already in Harbor (FORCE_BUILD=1 to build them again)"
else
  log "   building on $BUILD_NODE from $PRESSON_REPO at ${PRESSON_REF:0:7} (first time: 5 to 15 minutes)"
  # PressOn's code (upstream/) and our Dockerfiles (platform/) in one folder
  run_on "$BUILD_NODE" "sudo -n rm -rf $B && mkdir -p $B/upstream $B/platform && \
    curl -fsSL --retry 3 https://codeload.github.com/$PRESSON_REPO/tar.gz/$PRESSON_REF \
    | tar -xz --strip-components=1 -C $B/upstream" \
    || die "$BUILD_NODE could not download PressOn (Internet? does PRESSON_REF=$PRESSON_REF exist?)"
  tar -C "$APP_DIR" -cf - . | run_on "$BUILD_NODE" "tar -xf - -C $B/platform" \
    || die "could not copy apps/presson to $BUILD_NODE"

  # build IMAGE DOCKERFILE VERSION. Up to 3 tries: npm downloads can fail on a weak
  # connection, and the npm cache keeps what the failed try already downloaded.
  build() {
    local img="$REGISTRY/$PROJECT/$1:$3" logf="$B/build-$1-$3.log" try
    for try in 1 2 3; do
      log "   building $1:$3 (try $try of 3, log on $BUILD_NODE: $logf)"
      if run_on "$BUILD_NODE" "cd $B && sudo -n docker build --progress=plain -f platform/$2 \
        --build-arg APP_VERSION=$3 -t $img . > $logf 2>&1 || { tail -n 15 $logf; exit 1; }"; then
        return 0
      fi
      warn "build of $1:$3 failed (try $try of 3)"
    done
    die "build of $1:$3 failed 3 times (full log on $BUILD_NODE: $logf)"
  }
  build presson-api api.Dockerfile 1.0
  build presson-api api.Dockerfile 1.1
  build presson-web web.Dockerfile "$WEB_TAG"
  build presson-db db.Dockerfile "$DB_TAG"

  # The build node is logged in to Harbor with the pull-only robot. For the push
  # it logs in as admin in a separate Docker config folder, deleted right after.
  PUSH_LOGIN=1
  run_on "$BUILD_NODE" "sudo -n mkdir -p -m 700 $B/dockercfg && \
    sudo -n env DOCKER_CONFIG=$B/dockercfg docker login $REGISTRY -u admin --password-stdin > /dev/null" \
    <<< "$HARBOR_ADMIN_PASSWORD" || die "docker login as admin failed on $BUILD_NODE"
  for i in $IMAGES; do
    run_on "$BUILD_NODE" "sudo -n env DOCKER_CONFIG=$B/dockercfg docker push -q $REGISTRY/$PROJECT/$i > /dev/null" \
      || die "push of $i failed"
    log "   pushed $REGISTRY/$PROJECT/$i (Trivy scans it in Harbor)"
  done
  run_on "$BUILD_NODE" "sudo -n rm -rf $B/dockercfg"
  PUSH_LOGIN=0
fi

# ---------- Step 3: passwords, keys, Swarm secrets ----------
log "Step 3/8: passwords, keys and Swarm secrets"
gen() {   # gen KEY VALUE -> keeps KEY from .env, or saves VALUE as KEY
  local key="$1"
  if [ -z "${!key:-}" ]; then
    printf -v "$key" '%s' "$2"
    env_set "$key" "$2"
    log "   generated $key (saved in .env)"
  fi
}
gen PILOT_DB_PASSWORD      "$(openssl rand -hex 16)"
gen PILOT_DB_ROOT_PASSWORD "$(openssl rand -hex 16)"
gen PILOT_SECRET_KEY       "$(openssl rand -hex 32)"   # signs the login tokens (JWT)
gen PILOT_ENCRYPTION_KEY   "$(openssl rand -hex 16)"   # 32 characters = the AES-256 key PressOn expects
gen PILOT_DEMO_PASSWORD    "Demo-$(openssl rand -hex 4)"

# PressOn sets up web-push when it starts and crashes without a valid key pair
if [ -z "${PILOT_VAPID_PUBLIC_KEY:-}" ] || [ -z "${PILOT_VAPID_PRIVATE_KEY:-}" ]; then
  keys="$(run_on "$BUILD_NODE" "sudo -n docker run --rm $REGISTRY/$PROJECT/presson-api:1.0 \
    node -e \"const k = require('web-push').generateVAPIDKeys(); console.log(k.publicKey + ' ' + k.privateKey)\"")" \
    || die "could not generate the web-push keys on $BUILD_NODE"
  read -r pub priv <<< "$keys"
  [[ "$pub" =~ ^[A-Za-z0-9_-]{80,}$ && "$priv" =~ ^[A-Za-z0-9_-]{40,}$ ]] \
    || die "unexpected output from the web-push key generator"
  PILOT_VAPID_PUBLIC_KEY="$pub"
  PILOT_VAPID_PRIVATE_KEY="$priv"
  env_set PILOT_VAPID_PUBLIC_KEY "$pub"
  env_set PILOT_VAPID_PRIVATE_KEY "$priv"
  log "   generated the web-push (VAPID) key pair (saved in .env)"
fi

# make_secret NAME VALUE -> prints the Swarm secret name "pilot_NAME_<hash>",
# created if missing. A secret cannot change, so a new value gets a new name.
make_secret() {
  local full
  full="${STACK}_$1_$(printf '%s' "$2" | sha256sum | cut -c1-10)"
  if ! sudo -n docker secret inspect "$full" > /dev/null 2>&1; then
    printf '%s' "$2" | sudo -n docker secret create "$full" - > /dev/null || die "could not create secret $full"
    log "   created Swarm secret $full" >&2
  fi
  printf '%s' "$full"
}
S_DB_PASSWORD="$(make_secret db_password "$PILOT_DB_PASSWORD")"
S_DB_ROOT_PASSWORD="$(make_secret db_root_password "$PILOT_DB_ROOT_PASSWORD")"
S_SECRET_KEY="$(make_secret secret_key "$PILOT_SECRET_KEY")"
S_ENCRYPTION_KEY="$(make_secret encryption_key "$PILOT_ENCRYPTION_KEY")"
S_VAPID_PRIVATE_KEY="$(make_secret vapid_private_key "$PILOT_VAPID_PRIVATE_KEY")"
log "   OK: 5 secrets ready"

# ---------- Step 4: database folder ----------
# The db service runs only on nodes with the label pilot_db=true (stacks/pilot.yml)
log "Step 4/8: database folder ($DB_STORAGE: $DATA_DIR)"
if [ "$DB_STORAGE" = "local" ]; then
  DB_NODE="${PILOT_DB_NODE:-${WORKERS%% *}}"
  case " $WORKERS " in
    *" $DB_NODE "*) ;;
    *) die "PILOT_DB_NODE=$DB_NODE is not an active worker (active: $WORKERS)" ;;
  esac
  run_on "$DB_NODE" "sudo -n mkdir -p $DATA_DIR" || die "could not create $DATA_DIR on $DB_NODE"
  DB_NODES="$DB_NODE"
  log "   OK: $DATA_DIR on $DB_NODE's own disk (the db always runs on $DB_NODE)"
else
  first=""
  for n in $WORKERS; do
    if run_on "$n" "mountpoint -q /mnt/gv_apps || sudo -n mount /mnt/gv_apps; mountpoint -q /mnt/gv_apps"; then
      log "   $n: /mnt/gv_apps is mounted"
      [ -n "$first" ] || first="$n"
    else
      die "$n: /mnt/gv_apps is not mounted and 'sudo mount /mnt/gv_apps' failed (check: sudo gluster volume status gv_apps on manager-01)"
    fi
  done
  run_on "$first" "sudo -n mkdir -p $DATA_DIR" || die "could not create $DATA_DIR on $first"
  DB_NODES="$WORKERS"
  log "   OK: $DATA_DIR exists (the same folder on every worker)"
fi
for n in $(nodes_by_role worker); do
  case " $DB_NODES " in
    *" $n "*) sudo -n docker node update --label-add pilot_db=true "$n" > /dev/null ;;
    *) sudo -n docker node update --label-rm pilot_db "$n" > /dev/null 2>&1 || true ;;
  esac
done
log "   label pilot_db=true on: $DB_NODES"

# ---------- Step 5: firewall ----------
log "Step 5/8: opening port $WEB_PORT on $OBS_NODE (tailscale0)"
run_on "$OBS_NODE" "sudo -n ufw allow in on tailscale0 to any port $WEB_PORT proto tcp > /dev/null" \
  || die "$OBS_NODE: could not add the firewall rule"
log "   OK"

# ---------- Step 6: deploy ----------
log "Step 6/8: deploying stack '$STACK' (web on $OBS_NODE, api x2 and db on the workers)"
OBS_IP="$(node_ip "$OBS_NODE")"
SITE="http://$OBS_IP:$WEB_PORT"
deploy_env=(
  "REGISTRY=$REGISTRY"
  "API_TAG=$API_TAG"
  "WEB_TAG=$WEB_TAG"
  "DB_TAG=$DB_TAG"
  "SITE_URL=$SITE"
  "DATA_DIR=$DATA_DIR"
  "VAPID_PUBLIC_KEY=$PILOT_VAPID_PUBLIC_KEY"
  "S_DB_PASSWORD=$S_DB_PASSWORD"
  "S_DB_ROOT_PASSWORD=$S_DB_ROOT_PASSWORD"
  "S_SECRET_KEY=$S_SECRET_KEY"
  "S_ENCRYPTION_KEY=$S_ENCRYPTION_KEY"
  "S_VAPID_PRIVATE_KEY=$S_VAPID_PRIVATE_KEY"
)
# sudo removes the user's environment, so "env" passes the variables to docker.
# --with-registry-auth: the nodes pull from Harbor with manager-01's login.
sudo -n env "${deploy_env[@]}" docker stack deploy --detach=true --prune --with-registry-auth -c "$STACK_FILE" "$STACK"

# ---------- Step 7: wait ----------
log "Step 7/8: waiting for stack '$STACK' (first time: downloads + database creation, up to 30 minutes)"
wait_stack "$STACK" 1800
log "   running: $(stack_status "$STACK" | tr '\n' ' ')"

# ---------- Step 8: demo account and end-to-end test ----------
log "Step 8/8: demo account and end-to-end test"
up=0
for _ in $(seq 1 24); do
  if curl -fsS -m 5 "$SITE/" 2> /dev/null | grep -qE 'id="?app"?'; then up=1; break; fi
  sleep 5
done
[ "$up" = "1" ] || die "the PressOn page does not answer on $SITE (sudo docker service logs ${STACK}_web)"
log "   page OK: $SITE"

# Sign-up creates the account, then fails to send the e-mail (no mail server):
# the answer does not matter. 409 = the account already exists.
B_username="demo" B_email="$DEMO_EMAIL" B_password="$PILOT_DEMO_PASSWORD" json_body username email password \
  | curl -s -m 20 -o /dev/null -H 'Content-Type: application/json' --data-binary @- "$SITE/api/auth/signup" || true
verify_account "$DEMO_EMAIL"

code="$(B_email="$DEMO_EMAIL" B_password="$PILOT_DEMO_PASSWORD" json_body email password \
        | curl -s -m 15 -o "$WORK/login.out" -w '%{http_code}' -H 'Content-Type: application/json' \
               --data-binary @- "$SITE/api/auth/login" || true)"
if [ "$code" != "200" ] || ! grep -q '"token"' "$WORK/login.out"; then
  die "login of $DEMO_EMAIL failed (HTTP $code): $(head -c 300 "$WORK/login.out" 2> /dev/null). Logs: sudo docker service logs ${STACK}_api"
fi
log "   login OK: nginx -> api -> database works"

log "Done. PressOn runs on the platform:"
log "   Site          $SITE   (on $OBS_NODE itself: http://localhost:$WEB_PORT)"
log "   Demo account  $DEMO_EMAIL   password: grep PILOT_DEMO_PASSWORD .env"
log "   New account   sign up on the site, then: bash scripts/06_pilot.sh verify <email>"
log "   Coroot        http://$OBS_IP:8080   (pilot_web -> pilot_api -> pilot_db on the service map)"
log "Next: run 'bash tests/check.sh update' (scale + rolling update with 0 failed requests)"
