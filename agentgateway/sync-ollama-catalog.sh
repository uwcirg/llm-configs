#!/bin/sh
# Rebuild agentgateway's Ollama model-catalog overlay from Ollama /api/tags.
# Agentgateway watches the catalog file and reloads it on change.
#
# Runs in a loop so newly pulled models appear on /v1/models as ollama/<tag>
# without restarting the gateway.

set -eu

OLLAMA_URL="${OLLAMA_URL:-http://ollama:11434}"
CATALOG_PATH="${CATALOG_PATH:-/catalog/ollama-catalog.json}"
SYNC_INTERVAL_SEC="${SYNC_INTERVAL_SEC:-30}"
LAST_FINGERPRINT=""

fetch_names() {
  # One model name per line, sorted. sed is enough for Ollama's flat JSON tags.
  curl --fail --silent --show-error "${OLLAMA_URL}/api/tags" \
    | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | sort -u
}

json_escape() {
  # Ollama tags are almost always [A-Za-z0-9._:-]; still escape JSON basics.
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

write_catalog() {
  tmp="${CATALOG_PATH}.tmp.$$"
  first=1
  printf '%s' '{"providers":{"ollama":{"models":{' >"$tmp"
  while IFS= read -r name || [ -n "$name" ]; do
    [ -n "$name" ] || continue
    esc=$(json_escape "$name")
    if [ "$first" -eq 1 ]; then
      first=0
    else
      printf ',' >>"$tmp"
    fi
    printf '"%s":{"tags":["local"]}' "$esc" >>"$tmp"
  done
  printf '%s\n' '}}}}' >>"$tmp"
  mv "$tmp" "$CATALOG_PATH"
}

echo "syncing Ollama tags from ${OLLAMA_URL} into ${CATALOG_PATH} every ${SYNC_INTERVAL_SEC}s"

while true; do
  if names=$(fetch_names); then
    fingerprint=$(printf '%s\n' "$names" | tr '\n' '|')
    if [ "$fingerprint" != "$LAST_FINGERPRINT" ]; then
      printf '%s\n' "$names" | write_catalog
      count=$(printf '%s\n' "$names" | sed '/^$/d' | wc -l | tr -d ' ')
      echo "wrote ${count} ollama model(s) to ${CATALOG_PATH}"
      LAST_FINGERPRINT="$fingerprint"
    fi
  else
    echo "warning: failed to fetch ${OLLAMA_URL}/api/tags; will retry" >&2
  fi
  sleep "$SYNC_INTERVAL_SEC"
done
