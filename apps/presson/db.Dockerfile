# db.Dockerfile - MariaDB with PressOn's tables (structure only, no rows).
#
# PressOn.sql in the upstream repository also holds its authors' real accounts
# (e-mails, password hashes, Google tokens). schema-only.awk drops every
# INSERT, so our database starts empty. The checks stop the build if the
# result looks wrong.
#
# Build context: the folder that scripts/06_pilot.sh prepares (upstream/ + platform/).
FROM mariadb:11.4 AS schema
COPY upstream/PressOn.sql /tmp/PressOn.sql
COPY platform/schema-only.awk /tmp/schema-only.awk
RUN awk -f /tmp/schema-only.awk /tmp/PressOn.sql > /tmp/schema.sql \
 && test "$(grep -c '^CREATE TABLE' /tmp/schema.sql)" -ge 20 \
 && ! grep -qE '^(INSERT|\()' /tmp/schema.sql

FROM mariadb:11.4
# The image's entrypoint runs this file once, when the data folder is empty
COPY --from=schema /tmp/schema.sql /docker-entrypoint-initdb.d/10-presson-schema.sql
COPY platform/pilot-sql /usr/local/bin/pilot-sql
RUN chmod 755 /usr/local/bin/pilot-sql

ARG APP_VERSION=1.0
LABEL org.opencontainers.image.title="presson-db" \
      org.opencontainers.image.version=$APP_VERSION
