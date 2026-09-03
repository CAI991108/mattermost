#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_root
load_env
require_compose
require_secret admin_initial_password

wait_for_health iuin-server 300

mmctl=(compose exec --no-TTY iuin-server /mattermost/bin/mmctl --local)
# ADMIN_USERNAME is loaded from the validated deployment environment by lib.sh.
# shellcheck disable=SC2153
admin_username=$ADMIN_USERNAME
if "${mmctl[@]}" user search "$ADMIN_USERNAME" >/dev/null 2>&1; then
    log "administrator account $ADMIN_USERNAME already exists"
elif existing_admin=$("${mmctl[@]}" user search "$ADMIN_EMAIL" 2>/dev/null); then
    admin_username=$(awk -F': ' '$1 == "username" { print $2; exit }' <<< "$existing_admin")
    [[ "$admin_username" =~ ^[a-z0-9._-]+$ ]] \
        || die "administrator email belongs to an account with an invalid username"
    log "administrator email already belongs to $admin_username; reusing that account"
else
    admin_password=$(tr -d '\r\n' < "$(secret_path admin_initial_password)")
    [[ -n "$admin_password" ]] || die "administrator password is empty"
    "${mmctl[@]}" user create \
        --username "$ADMIN_USERNAME" \
        --email "$ADMIN_EMAIL" \
        --password "$admin_password" \
        --system-admin \
        --email-verified \
        --disable-welcome-email
    unset admin_password
fi

# Both commands are safe to repeat and repair manually changed role/verification state.
"${mmctl[@]}" user edit email "$admin_username" "$ADMIN_EMAIL"
"${mmctl[@]}" roles system-admin "$admin_username"
"${mmctl[@]}" user verify "$admin_username"
log "administrator $admin_username is present, verified, and a system admin"
