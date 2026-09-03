#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
COMPOSE_CONFIG="$SCRIPT_DIR/compose.yaml"

if ! grep -Fq -- 'MM_CALLS_GROUP_CALLS_ALLOWED: "true"' "$COMPOSE_CONFIG"; then
    printf 'channel calls must be explicitly enabled in %s\n' "$COMPOSE_CONFIG" >&2
    exit 1
fi

printf 'Channel calls are explicitly enabled\n'
