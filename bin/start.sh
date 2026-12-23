#!/bin/bash

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

# Start the stack. Rather than always pulling, decide per image:
#   - not present locally          -> pull it (no version to compare against)
#   - present, newer in registry   -> offer to pull/update
#   - present, already up to date   -> leave it as is
#   - present, registry unreachable -> say so and keep using the local image
#
# A registry that is down or not responding is never fatal: we print a notice
# and carry on with whatever images are already present locally.

# How long to wait on the registry before treating it as "not responding".
REGISTRY_TIMEOUT=15

# When set, skip the whole image check/pull step and start with local images.
SKIP_CHECK=0

usage() {
    ui_help start <<'EOF'
Usage: ./bin/start.sh [-n|--no-check] [--lang xx] [-h|--help]

Starts ECC. By default each image is checked against the registry and, if a newer
version exists, you are offered to pull it; missing images are pulled
automatically. A registry that is down is never fatal: it is reported and the
local images are used.

Options:
  -n, --no-check   Skip the image check and pull; start ECC with the images
                   present on this server.
  --lang xx        Language of the messages: en, ro, ru, uk (the saved one: ./bin/lang.sh).
  -h, --help       Show this help and exit.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -n | --no-check)
            SKIP_CHECK=1
            shift
            ;;
        --lang)
            shift
            [ $# -gt 0 ] && shift
            ;;
        --lang=*) shift ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            bad 'Unknown argument: %s' "$1"
            usage
            exit 1
            ;;
    esac
done

# sha256 manifest digest of the image stored LOCALLY (empty if unknown).
local_digest() {
    local ref="$1"
    local repo="${ref%:*}"
    docker image inspect "$ref" --format '{{json .RepoDigests}}' 2>/dev/null \
        | jq -r --arg repo "$repo" '.[]? | select(startswith($repo + "@")) | sub(".*@"; "")' \
        | head -1
}

# sha256 manifest digest of the image in the REGISTRY. Empty if the registry is
# unreachable, not responding (timeout) or the tag is missing.
remote_digest() {
    timeout "$REGISTRY_TIMEOUT" docker buildx imagetools inspect "$1" \
        --format '{{.Manifest.Digest}}' 2>/dev/null
}

if [ "$SKIP_CHECK" = "1" ]; then
    info 'No image check (--no-check): starting with the images on this server...'
    docker compose up -d
    ok 'Started in %s.' "$(ui_elapsed)"
    exit 0
fi

# Resolve services -> images from the compose config.
mapfile -t SVC_IMG < <(docker compose config --format json \
    | jq -r '.services | to_entries[] | "\(.key)\t\(.value.image)"')

if [ "${#SVC_IMG[@]}" -eq 0 ]; then
    die 'Could not read the services and their images from the compose configuration.'
fi

declare -A IMG_STATUS   # image -> missing|current|update|unknown|registry-error
declare -A IMG_DECISION # image -> pull|skip (cached after prompting once)
PULL_SERVICES=()
REGISTRY_PROBLEM=0

say 'Checking the images...'
for line in "${SVC_IMG[@]}"; do
    svc="${line%%$'\t'*}"
    img="${line#*$'\t'}"

    # Determine the status of each unique image only once.
    if [ -z "${IMG_STATUS[$img]:-}" ]; then
        if ! docker image inspect "$img" >/dev/null 2>&1; then
            IMG_STATUS[$img]="missing"
        else
            spin_start 'Asking the registry about %s...' "$img"
            rd=$(remote_digest "$img") || rd=""
            spin_stop -
            if [ -z "$rd" ]; then
                IMG_STATUS[$img]="registry-error"
                REGISTRY_PROBLEM=1
            else
                ld=$(local_digest "$img")
                if [ -z "$ld" ]; then
                    IMG_STATUS[$img]="unknown"
                elif [ "$ld" = "$rd" ]; then
                    IMG_STATUS[$img]="current"
                else
                    IMG_STATUS[$img]="update"
                fi
            fi
        fi
    fi

    case "${IMG_STATUS[$img]}" in
        missing)
            info '[%s] %s: not on this server: it will be pulled.' "$svc" "$img"
            PULL_SERVICES+=("$svc")
            ;;
        current)
            ok '[%s] %s: up to date.' "$svc" "$img"
            ;;
        registry-error)
            warn '[%s] %s: on this server; the registry does not answer: the local image is used.' "$svc" "$img"
            ;;
        update | unknown)
            # Prompt once per image; reuse the decision for its other services.
            if [ -z "${IMG_DECISION[$img]:-}" ]; then
                IMG_DECISION[$img]="skip"
                if [ "${IMG_STATUS[$img]}" = "update" ]; then
                    if ask_yes '%s: a newer version is in the registry. Pull it?' "$img"; then
                        IMG_DECISION[$img]="pull"
                    fi
                elif ask_yes '%s: on this server, but its version cannot be checked. Pull it anyway?' "$img"; then
                    IMG_DECISION[$img]="pull"
                fi
            fi
            if [ "${IMG_DECISION[$img]}" = "pull" ]; then
                PULL_SERVICES+=("$svc")
            fi
            ;;
    esac
done

if [ "$REGISTRY_PROBLEM" = "1" ]; then
    warn 'The registry seems to have problems (it does not answer within %d s). Going on with the images already on this server.' "$REGISTRY_TIMEOUT"
fi

if [ "${#PULL_SERVICES[@]}" -gt 0 ]; then
    say 'Pulling: %s' "${PULL_SERVICES[*]}"
    if ! docker compose pull "${PULL_SERVICES[@]}"; then
        warn 'One or more pulls failed (registry problems?). Going on.'
    fi
fi

say 'Starting ECC...'
docker compose up -d
ok 'Started in %s.' "$(ui_elapsed)"
