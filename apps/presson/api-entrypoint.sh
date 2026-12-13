#!/bin/sh
# api-entrypoint.sh - starts PressOn's API with its secrets.
#
# PressOn reads every setting from environment variables. Swarm gives secrets
# as files in /run/secrets/ (they never show in "docker service inspect"), so
# each file /run/secrets/NAME becomes the variable NAME before the server starts.
set -eu

for f in /run/secrets/*; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  case "$name" in
    *[!A-Za-z0-9_]*) continue ;;   # not a valid variable name: skip it
  esac
  export "$name=$(cat "$f")"
done

exec "$@"
