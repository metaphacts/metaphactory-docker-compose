#!/bin/sh
# Installs the dictionary cartridges that knowledge-extractor-cartridges-migrate
# queued in $PENDING again, from the ZIPs Knowledge Extractor lists as
# available (cartridge_storage), in one batch with a single setup. Runs once
# per `up`, after Knowledge Extractor is healthy; does nothing without a queue.
# The queue is removed only once every cartridge installed, so a failed run is
# retried on the next `up`.
set -eu

PENDING=/target/.reinstall-pending
API=${KNOWLEDGE_EXTRACTOR_MGMT_API:-http://knowledge-extractor:9083/ocm/mgmt/api}

log() { echo "[cartridges-reinstall] $*"; }
fail() { echo "[cartridges-reinstall] ERROR: $*" >&2; exit 1; }

if [ ! -s "$PENDING" ]; then
    log "nothing queued"
    exit 0
fi

post() {
    curl -sS --fail-with-body -m "$2" -X POST -H 'Content-Type: application/json' -d "$3" "$API/$1"
}

# one cartridge entry per line
info=$(post cartridge/getCartridgesInfo 60 '{}' | sed 's/{"type"/\n{"type"/g')

items=""
for name in $(cat "$PENDING"); do
    uri=$(printf '%s\n' "$info" \
        | grep -F "\"name\":\"$name\"" | grep -F '"state":"available"' \
        | sed -n 's/.*"uri":"\([^"]*\)".*/\1/p' | head -1)
    [ -n "$uri" ] || fail "Knowledge Extractor lists no available ZIP for $name"
    log "reinstalling $name from $uri"
    items="$items${items:+,}{\"cartridgeUri\":\"$uri\",\"withUpdate\":true}"
done

response=$(post cartridge/installCartridges 1800 "{\"cartridges\":[$items],\"withSetup\":true}") \
    || fail "installCartridges failed: $response"
if printf '%s' "$response" | grep -q '"errorCode":[1-9]'; then
    fail "installCartridges reported an error: $response"
fi

rm -f "$PENDING"
log "done; Knowledge Extractor is now setting up the reinstalled cartridges"
