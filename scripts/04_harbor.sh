#!/usr/bin/env bash
# 04_harbor.sh - installs Harbor (the private image registry) on manager-01
# and makes all 5 VMs trust it.
#
# What it does, in order:
#   1. Checks: runs ON manager-01, .env has a valid HARBOR_ADMIN_PASSWORD.
#   2. Creates a small certificate authority (CA) and an HTTPS certificate for
#      registry.<DOMAIN> and manager-01's Tailscale IP. Kept in /etc/harbor/.
#   3. Downloads Harbor's online installer (HARBOR_VERSION, default below).
#   4. Builds harbor.yml = Harbor's own template + our values from
#      config/harbor.yml.tpl, then runs install.sh --with-trivy.
#   5. Copies the CA to every VM, in /etc/docker/certs.d/registry.<DOMAIN>/ca.crt
#      (so Docker trusts Harbor) and in the system trust store (so curl does too).
#   6. Through Harbor's API: creates the private project "platform" (Trivy scan
#      on push) and the pull-only robot account "swarm-pull".
#   7. docker login: admin on manager-01 (can push), robot on manager-02/03 (pull only).
#   8. Smoke test: pushes hello-world to Harbor, pulls it back on manager-02.
#
# Safe to run again: each step checks what already exists.
#
# Usage (ON manager-01, from the repo folder):
#   bash scripts/04_harbor.sh
#
# Needs in .env (git-ignored):   HARBOR_ADMIN_PASSWORD='...'   (see .env.example)
# Optional in .env:              HARBOR_VERSION=v2.11.1
# The script adds to .env:       HARBOR_DB_PASSWORD, HARBOR_ROBOT_USER, HARBOR_ROBOT_SECRET
#
# Requirements: stages 0-3 done (check.sh preflight, gluster and cluster green).

source "$(dirname "$0")/lib.sh"
require_file "$NODES_FILE"

ENV_FILE="$ROOT_DIR/.env"
TPL_FILE="$ROOT_DIR/config/harbor.yml.tpl"
require_file "$TPL_FILE"

HARBOR_VERSION="${HARBOR_VERSION:-v2.11.1}"
REGISTRY="registry.$DOMAIN"
PROJECT="platform"
ROBOT="swarm-pull"
INSTALL_ROOT="/opt/harbor"
HARBOR_DIR="$INSTALL_ROOT/$HARBOR_VERSION/harbor"
CA_DIR="/etc/harbor/ca"
CERT_DIR="/etc/harbor/certs"
DATA_DIR="/srv/harbor"
API="https://$REGISTRY/api/v2.0"
SMOKE_IMAGE="$REGISTRY/$PROJECT/hello-world:smoke"

# Remote helper names (different from the local ones, so manager-01 never copies a file onto itself)
R_CA="/tmp/swarm_harbor_ca.remote.crt"
R_TRUST="/tmp/swarm_harbor_trust.remote.sh"

WORK="$(mktemp -d /tmp/swarm_harbor.XXXXXX)"
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT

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

# ---------- Step 1: checks ----------
log "Step 1/8: checking requirements"
[ "$(hostname)" = "manager-01" ] || die "run this script ON manager-01 (Harbor lives there). This machine is '$(hostname)'."
for name in $ALL_NODES; do
  node_ready "$name" || die "$name has no real Tailscale IP in $NODES_FILE"
done
M1_IP="$(node_ip manager-01)"

for tool in curl openssl python3; do
  command -v "$tool" > /dev/null || die "'$tool' is missing on manager-01 (run 01_prepare.sh)"
done
sudo -n true 2> /dev/null || die "passwordless sudo is needed on manager-01"
sudo -n docker compose version > /dev/null 2>&1 || die "the Docker Compose plugin is missing (run 01_prepare.sh)"

PW="${HARBOR_ADMIN_PASSWORD:-}"
[ -n "$PW" ] || die "put HARBOR_ADMIN_PASSWORD='...' in $ENV_FILE first (see .env.example)"
case "$PW" in *"'"*) die "HARBOR_ADMIN_PASSWORD must not contain a single quote (')" ;; esac
if [ "${#PW}" -lt 8 ] || [ "${#PW}" -gt 128 ] || ! [[ "$PW" =~ [A-Z] ]] || ! [[ "$PW" =~ [a-z] ]] || ! [[ "$PW" =~ [0-9] ]]; then
  die "HARBOR_ADMIN_PASSWORD must have 8-128 characters with at least one uppercase letter, one lowercase letter and one digit (Harbor's rule)"
fi

if [ -z "${HARBOR_DB_PASSWORD:-}" ]; then
  HARBOR_DB_PASSWORD="$(openssl rand -hex 16)"
  env_set HARBOR_DB_PASSWORD "$HARBOR_DB_PASSWORD"
  log "   generated HARBOR_DB_PASSWORD and saved it in .env"
fi
log "   OK: Harbor $HARBOR_VERSION, name $REGISTRY ($M1_IP), data in $DATA_DIR"

# ---------- Step 2: CA and HTTPS certificate ----------
log "Step 2/8: HTTPS certificate for $REGISTRY"
CERT_CHANGED=0
sudo -n mkdir -p "$CA_DIR" "$CERT_DIR"
sudo -n chmod 700 "$CA_DIR"

if sudo -n test -s "$CA_DIR/ca.crt"; then
  log "   lab CA already exists"
else
  sudo -n openssl genrsa -out "$CA_DIR/ca.key" 4096 2> /dev/null
  sudo -n chmod 600 "$CA_DIR/ca.key"
  sudo -n openssl req -x509 -new -nodes -key "$CA_DIR/ca.key" -sha256 -days 1825 \
    -subj "/CN=Swarm Platform Lab CA" -out "$CA_DIR/ca.crt"
  log "   created the lab CA (valid 5 years)"
  CERT_CHANGED=1
fi
sudo -n cat "$CA_DIR/ca.crt" > "$WORK/ca.crt"

need_cert=1
if sudo -n test -s "$CERT_DIR/registry.crt"; then
  san="$(sudo -n openssl x509 -in "$CERT_DIR/registry.crt" -noout -ext subjectAltName 2> /dev/null || true)"
  if grep -q "DNS:$REGISTRY" <<< "$san" \
     && grep -q "IP Address:$M1_IP" <<< "$san" \
     && sudo -n openssl verify -CAfile "$CA_DIR/ca.crt" "$CERT_DIR/registry.crt" > /dev/null 2>&1 \
     && sudo -n openssl x509 -in "$CERT_DIR/registry.crt" -noout -checkend 2592000 > /dev/null 2>&1; then
    need_cert=0
  fi
fi

if [ "$need_cert" = "1" ]; then
  cat > "$WORK/san.ext" << EOF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:$REGISTRY,IP:$M1_IP
EOF
  sudo -n openssl genrsa -out "$CERT_DIR/registry.key" 4096 2> /dev/null
  sudo -n chmod 600 "$CERT_DIR/registry.key"
  sudo -n openssl req -new -key "$CERT_DIR/registry.key" -subj "/CN=$REGISTRY" -out "$WORK/registry.csr"
  sudo -n openssl x509 -req -in "$WORK/registry.csr" -CA "$CA_DIR/ca.crt" -CAkey "$CA_DIR/ca.key" \
    -CAcreateserial -days 825 -sha256 -extfile "$WORK/san.ext" -out "$CERT_DIR/registry.crt" 2> /dev/null
  log "   issued the certificate for $REGISTRY + $M1_IP (valid 825 days)"
  CERT_CHANGED=1
else
  log "   certificate already valid for $REGISTRY + $M1_IP"
fi

# ---------- Step 3: Harbor installer ----------
log "Step 3/8: Harbor $HARBOR_VERSION installer"
if [ -f "$HARBOR_DIR/install.sh" ] && [ -f "$HARBOR_DIR/harbor.yml.tmpl" ]; then
  log "   installer already in $HARBOR_DIR"
else
  url="https://github.com/goharbor/harbor/releases/download/$HARBOR_VERSION/harbor-online-installer-$HARBOR_VERSION.tgz"
  log "   downloading $url"
  curl -fL --retry 3 -o "$WORK/harbor.tgz" "$url" \
    || die "download failed. Does Harbor version $HARBOR_VERSION exist? See https://github.com/goharbor/harbor/releases"
  sudo -n mkdir -p "$INSTALL_ROOT/$HARBOR_VERSION"
  sudo -n tar xzf "$WORK/harbor.tgz" -C "$INSTALL_ROOT/$HARBOR_VERSION"
  [ -f "$HARBOR_DIR/harbor.yml.tmpl" ] || die "unexpected installer layout: $HARBOR_DIR/harbor.yml.tmpl not found"
fi

# ---------- Step 4: harbor.yml + install ----------
log "Step 4/8: harbor.yml and installation"
cat > "$WORK/render.py" << 'PY'
# render.py TEMPLATE OVERRIDES OUTPUT
# Copies Harbor's template and replaces the keys listed in OVERRIDES.
import os, re, sys

tmpl_path, over_path, out_path = sys.argv[1:4]

def expand(value):
    return re.sub(r"\$\{([A-Z_][A-Z0-9_]*)\}", lambda m: os.environ[m.group(1)], value)

def quote(key, value):
    # Harbor's own shell scripts read hostname and data_volume with grep/awk,
    # so those must stay unquoted. Passwords are quoted (YAML-safe).
    if "password" not in key:
        return value
    return "'" + value.replace("'", "''") + "'"

overrides = []
with open(over_path, encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        key, _, value = line.partition(":")
        overrides.append((key.strip(), expand(value.strip())))

with open(tmpl_path, encoding="utf-8") as f:
    lines = f.read().split("\n")

for key, value in overrides:
    parts = key.split(".")
    done = False
    if len(parts) == 1:
        for i, line in enumerate(lines):
            if re.match(r"^" + re.escape(key) + r":", line):
                lines[i] = key + ": " + quote(key, value)
                done = True
                break
    else:
        section, sub = parts[0], parts[1]
        inside = False
        for i, line in enumerate(lines):
            if re.match(r"^" + re.escape(section) + r":", line):
                inside = True
                continue
            if inside:
                if line and not line[0].isspace() and not line.startswith("#"):
                    break
                m = re.match(r"^(\s+)" + re.escape(sub) + r":", line)
                if m:
                    lines[i] = m.group(1) + sub + ": " + quote(key, value)
                    done = True
                    break
    if not done:
        sys.exit("render.py: key '%s' not found in %s" % (key, tmpl_path))

with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines))
PY

export REGISTRY_HOST="$REGISTRY"
export HARBOR_CERT="$CERT_DIR/registry.crt"
export HARBOR_KEY="$CERT_DIR/registry.key"
export HARBOR_ADMIN_PASSWORD="$PW"
export HARBOR_DB_PASSWORD
export HARBOR_DATA="$DATA_DIR"
( umask 077; python3 -I "$WORK/render.py" "$HARBOR_DIR/harbor.yml.tmpl" "$TPL_FILE" "$WORK/harbor.yml" )

CONFIG_CHANGED=0
if sudo -n cmp -s "$WORK/harbor.yml" "$HARBOR_DIR/harbor.yml"; then
  log "   harbor.yml unchanged"
else
  sudo -n install -m 600 "$WORK/harbor.yml" "$HARBOR_DIR/harbor.yml"
  log "   wrote $HARBOR_DIR/harbor.yml"
  CONFIG_CHANGED=1
fi
sudo -n mkdir -p "$DATA_DIR"

running="$(sudo -n docker ps -q --filter 'name=^harbor-core$' --filter status=running)"
if [ -z "$running" ] || [ "$CONFIG_CHANGED" = "1" ] || [ "$CERT_CHANGED" = "1" ]; then
  log "   running install.sh --with-trivy (downloads about 10 images: several minutes)"
  ( cd "$HARBOR_DIR" && sudo -n ./install.sh --with-trivy )
else
  log "   Harbor is already running with this configuration"
fi

log "   waiting for Harbor to report healthy (up to 5 minutes)"
healthy=0
for _ in $(seq 1 60); do
  st="$(curl -fsS --cacert "$WORK/ca.crt" "$API/health" 2> /dev/null \
        | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' 2> /dev/null || true)"
  if [ "$st" = "healthy" ]; then healthy=1; break; fi
  sleep 5
done
[ "$healthy" = "1" ] || die "Harbor is not healthy after 5 minutes. Look at: cd $HARBOR_DIR && sudo docker compose ps"
log "   Harbor is healthy"

# ---------- Step 5: every VM trusts the lab CA ----------
log "Step 5/8: making all 5 VMs trust the lab CA"
cat > "$WORK/trust.sh" << 'TRUST'
#!/usr/bin/env bash
# usage: trust.sh REGISTRY CA_FILE   (runs as root on each VM)
set -eu
REG="$1"
CA="$2"
mkdir -p "/etc/docker/certs.d/$REG"
install -m 644 "$CA" "/etc/docker/certs.d/$REG/ca.crt"
install -m 644 "$CA" /usr/local/share/ca-certificates/swarm-platform-lab-ca.crt
update-ca-certificates > /dev/null 2>&1
rm -f "$CA"
TRUST

failed=0
for n in $ALL_NODES; do
  if copy_to "$n" "$WORK/ca.crt" "$R_CA" \
     && copy_to "$n" "$WORK/trust.sh" "$R_TRUST" \
     && run_on "$n" "sudo -n bash $R_TRUST '$REGISTRY' $R_CA && rm -f $R_TRUST" \
     && [ "$(run_on "$n" "curl -fsS https://$REGISTRY/api/v2.0/ping" 2> /dev/null)" = "Pong" ]; then
    log "   $n trusts $REGISTRY and reaches it over HTTPS"
  else
    warn "$n: CA install or HTTPS test failed (Tailscale up? port 443 open on manager-01's tailscale0? $REGISTRY in /etc/hosts?)"
    failed=$((failed + 1))
  fi
done
[ "$failed" -eq 0 ] || die "$failed VM(s) do not trust Harbor yet: fix them and run this script again"

# ---------- Step 6: project "platform" and robot "swarm-pull" ----------
log "Step 6/8: Harbor project '$PROJECT' and robot account '$ROBOT'"
( umask 077; printf 'user = "admin:%s"\n' "$(curl_quote "$PW")" > "$WORK/curl.admin" )
api() { curl -sS --cacert "$WORK/ca.crt" -K "$WORK/curl.admin" -H 'Content-Type: application/json' "$@"; }

code="$(api -o /dev/null -w '%{http_code}' "$API/users/current")"
[ "$code" = "200" ] || die "Harbor refused the admin login (HTTP $code). If the admin password was changed in the web UI, put the current one in .env."

code="$(api -o /dev/null -w '%{http_code}' -I "$API/projects?project_name=$PROJECT")"
if [ "$code" = "200" ]; then
  log "   project '$PROJECT' already exists"
else
  code="$(api -o "$WORK/out" -w '%{http_code}' -X POST "$API/projects" \
          -d "{\"project_name\":\"$PROJECT\",\"public\":false,\"metadata\":{\"auto_scan\":\"true\"}}")"
  [ "$code" = "201" ] || die "could not create project '$PROJECT' (HTTP $code): $(cat "$WORK/out")"
  log "   created private project '$PROJECT'"
fi
code="$(api -o "$WORK/out" -w '%{http_code}' -X PUT "$API/projects/$PROJECT" -d '{"metadata":{"auto_scan":"true"}}')"
[ "$code" = "200" ] || warn "could not switch on scan-on-push for '$PROJECT' (HTTP $code)"

robot_ok() {
  local user="${HARBOR_ROBOT_USER:-}" secret="${HARBOR_ROBOT_SECRET:-}"
  [ -n "$user" ] && [ -n "$secret" ] || return 1
  ( umask 077; printf 'user = "%s:%s"\n' "$(curl_quote "$user")" "$(curl_quote "$secret")" > "$WORK/curl.robot" )
  code="$(curl -s -o /dev/null -w '%{http_code}' --cacert "$WORK/ca.crt" -K "$WORK/curl.robot" \
          "https://$REGISTRY/service/token?service=harbor-registry&scope=repository:$PROJECT/hello-world:pull")"
  [ "$code" = "200" ]
}

if robot_ok; then
  log "   robot account already set up (credentials in .env work)"
else
  # Remove an old robot with the same name (its secret is lost), then create it again
  api "$API/robots?q=name%3D~$ROBOT&page_size=100" > "$WORK/robots.json"
  old_ids="$(python3 -I -c '
import json, sys
robot = sys.argv[2]
try:
    items = json.load(open(sys.argv[1]))
except Exception:
    items = []
for r in items if isinstance(items, list) else []:
    name = r.get("name", "")
    if name.endswith("+" + robot) or name.endswith("$" + robot):
        print(r["id"])
' "$WORK/robots.json" "$ROBOT")"
  for id in $old_ids; do
    api -o /dev/null -X DELETE "$API/robots/$id"
    log "   removed old robot account (id $id)"
  done
  body="{\"name\":\"$ROBOT\",\"description\":\"pull-only account for the Swarm nodes\",\"duration\":-1,\"level\":\"project\",\"disable\":false,\"permissions\":[{\"kind\":\"project\",\"namespace\":\"$PROJECT\",\"access\":[{\"resource\":\"repository\",\"action\":\"pull\"}]}]}"
  code="$(api -o "$WORK/robot.json" -w '%{http_code}' -X POST "$API/robots" -d "$body")"
  [ "$code" = "201" ] || die "could not create the robot account (HTTP $code): $(cat "$WORK/robot.json")"
  HARBOR_ROBOT_USER="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$WORK/robot.json")"
  HARBOR_ROBOT_SECRET="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["secret"])' "$WORK/robot.json")"
  case "$HARBOR_ROBOT_SECRET$HARBOR_ROBOT_USER" in *"'"*) die "unexpected quote in robot credentials" ;; esac
  env_set HARBOR_ROBOT_USER "$HARBOR_ROBOT_USER"
  env_set HARBOR_ROBOT_SECRET "$HARBOR_ROBOT_SECRET"
  robot_ok || die "the new robot account does not work"
  log "   created robot account $HARBOR_ROBOT_USER (pull only), credentials saved in .env"
fi

# ---------- Step 7: docker login ----------
log "Step 7/8: docker login on the managers"
printf '%s' "$PW" | sudo -n docker login "$REGISTRY" -u admin --password-stdin > /dev/null \
  || die "docker login as admin failed on manager-01"
log "   manager-01: logged in as admin (push + pull)"
for m in manager-02 manager-03; do
  if run_on "$m" "sudo -n docker login $REGISTRY -u '$HARBOR_ROBOT_USER' --password-stdin > /dev/null" <<< "$HARBOR_ROBOT_SECRET"; then
    log "   $m: logged in as $HARBOR_ROBOT_USER (pull only)"
  else
    die "docker login with the robot account failed on $m"
  fi
done

# ---------- Step 8: smoke test ----------
log "Step 8/8: push hello-world to Harbor, pull it back on manager-02"
sudo -n docker pull -q hello-world > /dev/null || die "could not pull hello-world from Docker Hub (Internet access?)"
sudo -n docker tag hello-world "$SMOKE_IMAGE"
sudo -n docker push -q "$SMOKE_IMAGE" > /dev/null || die "push to $SMOKE_IMAGE failed"
log "   pushed $SMOKE_IMAGE"
run_on manager-02 "sudo -n docker pull -q $SMOKE_IMAGE > /dev/null" || die "manager-02 could not pull $SMOKE_IMAGE"
log "   manager-02 pulled it back"

log "Harbor is ready: https://$REGISTRY  (user: admin)"
log "Images go to: $REGISTRY/$PROJECT/<app>:<tag>   (Trivy scans each push)"
log "Deploy stacks with: docker stack deploy --with-registry-auth -c stacks/<file>.yml <name>"
log "Next: run 'bash tests/check.sh harbor'"