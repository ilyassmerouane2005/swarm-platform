# config/harbor.yml.tpl - our settings for Harbor (stage 4).
#
# scripts/04_harbor.sh does not use this file on its own. It takes the
# harbor.yml.tmpl shipped inside Harbor's installer (the full list of Harbor
# settings, different in every Harbor version) and replaces only the keys
# listed below. That keeps the result valid for any Harbor 2.x version.
#
# Format: one "key: value" per line.
#   section.key   = a key nested under "section:" (for example https.certificate)
#   ${NAME}       = replaced by the value of NAME (from .env or set by the script)
# No secret is written in this file: passwords come from .env (git-ignored).

# Name in the TLS certificate and in every image name:
#   registry.lab.local/platform/<app>:<tag>
hostname: ${REGISTRY_HOST}

# HTTPS with the certificate signed by our own lab CA (created by 04_harbor.sh)
https.certificate: ${HARBOR_CERT}
https.private_key: ${HARBOR_KEY}

# First password of Harbor's "admin" account (HARBOR_ADMIN_PASSWORD in .env).
# Harbor only reads it on the very first install. To change it later, change it
# in the web UI, then put the new one in .env.
harbor_admin_password: ${HARBOR_ADMIN_PASSWORD}

# Password of Harbor's internal PostgreSQL database (generated into .env)
database.password: ${HARBOR_DB_PASSWORD}

# Where Harbor keeps its images and database. Not /data: on manager-01,
# /data/brick1 is the Gluster brick, and Harbor's data must stay off GlusterFS.
data_volume: ${HARBOR_DATA}