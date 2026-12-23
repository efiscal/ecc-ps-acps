#!/bin/bash

set -euo pipefail

CURRENT_SCRIPT_PATH=$(cd "$(dirname "${BASH_SOURCE[1]}")" &>/dev/null && pwd)
cd "$CURRENT_SCRIPT_PATH/.."

# Messages, language and time (bin/_ui.sh).
# shellcheck source=_ui.sh
source "$CURRENT_SCRIPT_PATH/_ui.sh"

# Load environment variables from .env file
if [ -f .env ]; then
    set -a
    # shellcheck source=/dev/null
    source .env
    set +a
else
    die 'The .env file is missing from %s.' "$PWD"
fi

# Resolve the docker compose project name instead of hardcoding it, so volume
# names (${PROJECT}_<vol>) stay in sync if docker-compose.yml's `name:` changes.
# `docker compose config` honors the name: key, COMPOSE_PROJECT_NAME, -p and the
# directory-name fallback, i.e. the same value `docker compose` itself uses.
if ! command -v jq >/dev/null 2>&1; then
    die 'jq is needed and is not installed: dnf install jq   or   apt install jq'
fi
PROJECT=$(docker compose config --format json | jq -r '.name')
if [ -z "$PROJECT" ] || [ "$PROJECT" = "null" ]; then
    die 'Could not read the docker compose project name (docker compose config).'
fi
