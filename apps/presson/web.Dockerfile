# web.Dockerfile - PressOn front end (Vue 3) served by nginx. nginx also
# forwards /api and /socket.io to the API replicas (see nginx.conf).
#
# Build context: the folder that scripts/06_pilot.sh prepares (upstream/ + platform/).

# ---- Stage 1: build the Vue app into static files (dist/) ----
FROM node:20-alpine AS build
WORKDIR /src
COPY upstream/frontend/package*.json ./
# Same download settings as api.Dockerfile: npm cache kept between builds, retries
RUN --mount=type=cache,target=/root/.npm \
    npm install --no-audit --no-fund --maxsockets=4 --fetch-retries=6 \
      --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000
COPY upstream/frontend/ ./

# The upstream code calls its own server on Railway (and localhost:3000 in one
# place). Here the page and the API share one address, so every URL becomes
# relative ("/api/...") and Socket.IO connects to the page's own address.
# The last grep stops the build if a hard-coded address is left.
RUN grep -rlE 'presson-production\.up\.railway\.app|localhost:3000' src > /tmp/files \
 && while IFS= read -r f; do \
      sed -i -e 's#"https://presson-production\.up\.railway\.app"#window.location.origin#g' \
             -e 's#https://presson-production\.up\.railway\.app##g' \
             -e 's#http://localhost:3000##g' "$f"; \
    done < /tmp/files \
 && echo "patched: $(tr '\n' ' ' < /tmp/files)" \
 && ! grep -rnE 'railway\.app|localhost:3000' src

RUN npm run build

# ---- Stage 2: nginx with the built files ----
FROM nginx:1.28-alpine
COPY --from=build /src/dist /usr/share/nginx/html
COPY platform/nginx.conf /etc/nginx/conf.d/default.conf

ARG APP_VERSION=1.0
LABEL org.opencontainers.image.title="presson-web" \
      org.opencontainers.image.version=$APP_VERSION \
      org.opencontainers.image.source="https://github.com/Diraribnsalah/PressOn"

HEALTHCHECK --interval=10s --timeout=3s --retries=3 \
  CMD wget -q -O /dev/null http://127.0.0.1/nginx-health || exit 1
