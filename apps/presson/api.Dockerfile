# api.Dockerfile - PressOn back end (Node.js 20, Express, Socket.IO).
#
# Build context: the folder that scripts/06_pilot.sh prepares on the build node:
#   upstream/   PressOn's code (github.com/Diraribnsalah/PressOn at PRESSON_REF)
#   platform/   this folder (apps/presson)
FROM node:20-alpine

WORKDIR /app
# puppeteer would download Chrome (about 170 MB) for the PDF export: not used here
ENV NODE_ENV=production PUPPETEER_SKIP_DOWNLOAD=true

# Dependencies first: Docker reuses this layer while package*.json do not change.
# Weak connection (phone hotspot): the npm cache is kept between builds (--mount),
# so a failed build does not download everything again. Fewer parallel downloads
# and more retries: a reset connection made npm stop with exit code 152.
# The bcrypt test stops the build here if its native module does not load.
COPY upstream/back_end_taskApp/package*.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm install --omit=dev --no-audit --no-fund --maxsockets=4 --fetch-retries=6 \
      --fetch-retry-mintimeout=20000 --fetch-retry-maxtimeout=120000 \
 && node -e "require('bcrypt').hashSync('build-test', 4)"

COPY upstream/back_end_taskApp/ ./
COPY platform/api-entrypoint.sh /usr/local/bin/api-entrypoint.sh
RUN chmod 755 /usr/local/bin/api-entrypoint.sh

# 1.0 and 1.1 run the same code: only this label changes, so the rolling
# update test changes nothing for the users.
ARG APP_VERSION=1.0
ENV APP_VERSION=$APP_VERSION PORT=8080
LABEL org.opencontainers.image.title="presson-api" \
      org.opencontainers.image.version=$APP_VERSION \
      org.opencontainers.image.source="https://github.com/Diraribnsalah/PressOn"

USER node
EXPOSE 8080

# PressOn has no health route. Any HTTP answer below 500 (here Express's 404)
# proves the server is up. The database is not part of the test on purpose:
# when it is down, restarting the API would not help.
HEALTHCHECK --interval=10s --timeout=3s --start-period=30s --retries=3 \
  CMD node -e "require('http').get('http://127.0.0.1:8080/api/health', r => process.exit(r.statusCode < 500 ? 0 : 1)).on('error', () => process.exit(1))"

ENTRYPOINT ["/usr/local/bin/api-entrypoint.sh"]
CMD ["node", "server.js"]
