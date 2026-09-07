#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
ARCHIVE=${1:-}
SNAPSHOT_ROOT=$REPO_ROOT
SNAPSHOT_TEMP=

if (( $# > 1 )); then
    printf 'usage: %s [tracked-build-context.tar]\n' "$0" >&2
    exit 2
fi
if [[ -n "$ARCHIVE" && (! -f "$ARCHIVE" || -L "$ARCHIVE") ]]; then
    printf 'tracked build context is not a regular file: %s\n' "$ARCHIVE" >&2
    exit 2
fi

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    if [[ -n "$SNAPSHOT_TEMP" && "$SNAPSHOT_TEMP" == /tmp/iuin-product-customizations.* ]]; then
        rm -rf -- "$SNAPSHOT_TEMP"
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

snapshot_paths=(
    deploy/production/deploy.sh
    deploy/production/health.sh
    deploy/production/lib.sh
    deploy/production/nginx.conf
    server/channels/app/limits.go
    webapp/channels/src/components/post_view/channel_intro_message/channel_intro_message.tsx
    webapp/channels/src/plugins/index.ts
)
if [[ -n "$ARCHIVE" ]]; then
    SNAPSHOT_TEMP=$(mktemp -d /tmp/iuin-product-customizations.XXXXXX)
    tar --extract --file="$ARCHIVE" --directory="$SNAPSHOT_TEMP" -- "${snapshot_paths[@]}"
    SNAPSHOT_ROOT=$SNAPSHOT_TEMP
fi
for snapshot_path in "${snapshot_paths[@]}"; do
    [[ -f "$SNAPSHOT_ROOT/$snapshot_path" && ! -L "$SNAPSHOT_ROOT/$snapshot_path" ]] || {
        printf 'snapshot path is not a regular file: %s\n' "$snapshot_path" >&2
        exit 2
    }
done

assert_contains() {
    local contents=$1 expected=$2 description=$3

    if [[ "$contents" != *"$expected"* ]]; then
        printf 'missing required production customization: %s\n' "$description" >&2
        return 1
    fi
}

assert_absent() {
    local contents=$1 unexpected=$2 description=$3

    if [[ "$contents" == *"$unexpected"* ]]; then
        printf 'regressed production customization: %s\n' "$description" >&2
        return 1
    fi
}

channel_intro=$(<"$SNAPSHOT_ROOT/webapp/channels/src/components/post_view/channel_intro_message/channel_intro_message.tsx")
nginx_config=$(<"$SNAPSHOT_ROOT/deploy/production/nginx.conf")
plugin_loader=$(<"$SNAPSHOT_ROOT/webapp/channels/src/plugins/index.ts")
deploy_script=$(<"$SNAPSHOT_ROOT/deploy/production/deploy.sh")
health_script=$(<"$SNAPSHOT_ROOT/deploy/production/health.sh")
server_limits=$(<"$SNAPSHOT_ROOT/server/channels/app/limits.go")

assert_contains "$server_limits" 'maxUsersLimit     = 1600' \
    'IUIN account warning threshold must remain 1600'
assert_contains "$server_limits" 'maxUsersHardLimit = 2000' \
    'IUIN account capacity must remain 2000 across rebuilds'

assert_contains "$channel_intro" $'function createSetHeaderButton() {\n    return null;\n}' \
    'channel intro header action must remain disabled'
assert_absent "$channel_intro" 'EditChannelHeaderModal' \
    'channel intro must not import or open the edit-header modal'
assert_absent "$channel_intro" 'createNotificationPreferencesButton' \
    'channel intro must not render the Notifications action'
assert_contains "$nginx_config" "sub_filter '开始介绍' '共享屏幕';" \
    'Calls screen-sharing label must use the approved Chinese translation'
# shellcheck disable=SC2016  # Match the literal TypeScript template expression.
assert_contains "$plugin_loader" 'iuin-build=${encodeURIComponent(buildHash)}' \
    'Calls bundle URL must invalidate caches for the translation override'
# shellcheck disable=SC2016  # Match the literal variable reference in deploy.sh.
assert_contains "$deploy_script" 'product-customizations.test.sh" "$build_context_archive"' \
    'deployments must validate product customizations in the tracked commit archive'
assert_contains "$health_script" "printf '%-14s %s\\n' calls-label translated" \
    'deployment health must verify the Calls translation in the served bundle'

normalized_calls_paths=$(
    IUIN_REPO_ROOT="$SNAPSHOT_ROOT" /usr/bin/bash --noprofile --norc -c '
        set -euo pipefail
        source "$1"
        calls_bundle_proxy_path "/static/com.mattermost.calls/calls_bundle.js"
        calls_bundle_proxy_path "/static/plugins/com.mattermost.calls/calls_bundle.js"
    ' calls-bundle-path-test "$SNAPSHOT_ROOT/deploy/production/lib.sh"
)
if [[ "$normalized_calls_paths" != $'/static/plugins/com.mattermost.calls/calls_bundle.js\n/static/plugins/com.mattermost.calls/calls_bundle.js' ]]; then
    printf 'Calls bundle path normalization does not preserve both API path formats\n' >&2
    exit 1
fi

printf 'Required production customizations are present\n'
