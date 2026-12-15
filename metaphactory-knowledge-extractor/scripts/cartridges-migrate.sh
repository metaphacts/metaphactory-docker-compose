#!/bin/sh
# Keeps the cartridge_install_storage volume in step with the Knowledge
# Extractor image. Runs once per `up`, before Knowledge Extractor starts, in the
# Knowledge Extractor image itself: the image's own cartridges are visible at
# $IMAGE, the volume is mounted at $VOLUME, cartridge_storage read-only at $STORE.
#
#   empty volume                    -> seed it from the image
#   volume holds the image's setup  -> nothing to do (same base cartridges)
#   volume holds another setup      -> migrate: reseed from the image, keep the
#                                      higher concept ID counter, and queue the
#                                      dictionary cartridges installed at runtime
#                                      for knowledge-extractor-cartridges-reinstall
#
# A migration first writes its decisions to $STATE and resumes from it, so an
# interrupted run is finished by the next one instead of losing the list.
# Exits non-zero (and Knowledge Extractor does not start) when it cannot keep
# what is installed, e.g. a runtime-installed cartridge without its ZIP.
set -eu

IMAGE=/opt/ocm/ocmsvc/progs/cartridges
VOLUME=/target
STORE=/store
STATE=$VOLUME/.migrate-state
PENDING=$VOLUME/.reinstall-pending
# dictionary cartridges the image the volume was seeded from ships; anything
# else in dictionary/ was installed at runtime
BASE=$VOLUME/.base-cartridges
COUNTER=_generated/lastOcidRange.txt
# UID:GID the Knowledge Extractor image runs as; files this script writes as
# root are handed to it. Same as the knowledge-extractor-init container.
OWNER=1000650000:0

log() { echo "[cartridges-migrate] $*"; }
fail() { echo "[cartridges-migrate] ERROR: $*" >&2; exit 1; }

# prints a counter as a plain integer: whitespace/newlines stripped, empty or
# non-numeric input becomes 0 (keeps the integer comparison below from failing
# under set -e)
to_int() {
    v=$(printf %s "$1" | tr -d '[:space:]')
    case "$v" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo "$v" ;;
    esac
}

image_dictionaries() {
    for dir in "$IMAGE"/dictionary/*/; do
        [ -d "$dir" ] && basename "$dir"
    done
    return 0
}

record_base() {
    image_dictionaries > "$BASE"
    chown "$OWNER" "$BASE"
}

setup_version() {
    sed -n 's/.*"versionId" *: *"\([0-9][0-9]*\)".*/\1/p' "$1/_generated/_version-current.json" 2>/dev/null | head -1
}

# ZIP of a converted or provided cartridge: <name>.zip or <name>_<suffix>.zip
has_zip() {
    for dir in "$STORE/converted" "$STORE/provided"; do
        for zip in "$dir/$1.zip" "$dir/$1"_*.zip; do
            [ -f "$zip" ] && return 0
        done
    done
    return 1
}

image_version=$(setup_version "$IMAGE")
[ -n "$image_version" ] || fail "cannot read the image's setup version from $IMAGE/_generated/_version-current.json"

if [ ! -f "$STATE" ]; then
    # a fresh ext4-backed volume already holds lost+found
    if [ -z "$(ls -A "$VOLUME" | grep -v '^lost+found$')" ]; then
        log "empty volume: seeding from the image (setup version $image_version)"
        cp -a "$IMAGE/." "$VOLUME/"
        record_base
        chown "$OWNER" "$VOLUME"
        exit 0
    fi
    if [ -e "$VOLUME/_generated/_version-$image_version.json" ]; then
        log "volume holds the image's setup version $image_version: nothing to migrate"
        # a volume seeded before this script existed: its base is this image's
        [ -f "$BASE" ] || record_base
        exit 0
    fi

    log "volume was not seeded from this image (its setup version $image_version is missing): migrating"
    pending=""
    # still queued from an earlier migration whose reinstall did not finish
    if [ -f "$PENDING" ]; then
        pending=$(cat "$PENDING")
    fi
    missing=""
    for dir in "$VOLUME"/dictionary/*/; do
        [ -d "$dir" ] || continue
        name=$(basename "$dir")
        if [ -e "$IMAGE/dictionary/$name" ]; then
            log "  $name: shipped by the new image, not reinstalled"
        elif [ -f "$BASE" ] && grep -qxF "$name" "$BASE"; then
            log "  $name: shipped by the previous image only, dropped"
        elif has_zip "$name"; then
            pending=$(printf '%s\n%s\n' "$pending" "$name")
        elif [ -f "$BASE" ]; then
            missing="$missing $name"
        else
            # no record of the previous image's cartridges (volume from
            # before this script): a cartridge without a ZIP is taken to be one
            log "  WARNING: $name has no ZIP in cartridge_storage; assumed shipped by the previous image, dropped"
        fi
    done
    [ -z "$missing" ] || fail "no ZIP in cartridge_storage (converted/ or provided/) for runtime-installed cartridge(s):$missing. Nothing was changed. Restore the ZIPs, or remove these cartridges, before upgrading."
    pending=$(printf '%s\n' "$pending" | sed '/^$/d' | sort -u)

    for dir in "$VOLUME"/knowledge/*/; do
        [ -d "$dir" ] || continue
        name=$(basename "$dir")
        [ -e "$IMAGE/knowledge/$name" ] || log "  knowledge/$name: not reinstalled (metaphactory installs knowledge cartridges per extraction job)"
    done

    counter=$(to_int "$(cat "$VOLUME/$COUNTER" 2>/dev/null)")
    {
        echo "counter=$counter"
        for name in $pending; do echo "pending=$name"; done
    } > "$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
else
    log "resuming an interrupted migration"
fi

counter=$(to_int "$(sed -n 's/^counter=//p' "$STATE")")
pending=$(sed -n 's/^pending=//p' "$STATE")

log "reseeding from the image"
find "$VOLUME" -mindepth 1 -maxdepth 1 ! -name .migrate-state ! -name .reinstall-pending -exec rm -rf {} +
cp -a "$IMAGE/." "$VOLUME/"
record_base

image_counter=$(to_int "$(cat "$VOLUME/$COUNTER" 2>/dev/null)")
if [ "$counter" -gt "$image_counter" ]; then
    printf %s "$counter" > "$VOLUME/$COUNTER"
    log "concept ID counter: kept $counter (image ships $image_counter)"
else
    log "concept ID counter: kept the image's $image_counter (volume had $counter)"
fi

if [ -n "$pending" ]; then
    printf '%s\n' $pending > "$PENDING"
    chown "$OWNER" "$PENDING"
    log "queued for reinstall:" $pending
else
    rm -f "$PENDING"
fi
chown "$OWNER" "$VOLUME"
rm -f "$STATE"
log "migration done"
