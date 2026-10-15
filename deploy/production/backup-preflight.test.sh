#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BACKUP_SCRIPT="$SCRIPT_DIR/backup.sh"
TLS_INSTALLER="$SCRIPT_DIR/install-gateway-tls.sh"
LIB="$SCRIPT_DIR/lib.sh"

test_root=$(mktemp -d)
cleanup() {
    rc=$?
    trap - EXIT INT TERM
    rm -rf -- "$test_root"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

exact_line() {
    local file=$1 expected=$2
    awk -v expected="$expected" '$0 == expected { print NR; exit }' "$file"
}

health_preflight_line=$(exact_line "$BACKUP_SCRIPT" 'run_full_health_preflight "$SCRIPT_DIR/health.sh"')
marker_publish_line=$(exact_line "$BACKUP_SCRIPT" "mv -f -- \"\$marker_tmp\" \"\$marker\"")
first_stop_line=$(exact_line "$BACKUP_SCRIPT" "docker stop --time 120 \"\$server_id\" >/dev/null")

[[ -n "$health_preflight_line" ]] \
    || { printf 'backup must run full production health before entering maintenance\n' >&2; exit 1; }
[[ -n "$marker_publish_line" && -n "$first_stop_line" ]] \
    || { printf 'backup maintenance boundaries could not be located\n' >&2; exit 1; }
(( health_preflight_line < marker_publish_line && health_preflight_line < first_stop_line )) \
    || { printf 'backup full-health preflight must precede its marker and first container stop\n' >&2; exit 1; }

installer_lock_line=$(exact_line "$TLS_INSTALLER" 'acquire_maintenance_lock "$DATA_ROOT/backups/.backup.lock" \')
certificate_publish_line=$(exact_line "$TLS_INSTALLER" "mv -f -- \"\$certificate_tmp\" \"\$TLS_CERT_DIR/fullchain.pem\"")

[[ -n "$installer_lock_line" ]] \
    || { printf 'TLS installer must acquire the production maintenance lock\n' >&2; exit 1; }
[[ -n "$certificate_publish_line" ]] \
    || { printf 'TLS certificate publication boundary could not be located\n' >&2; exit 1; }
(( installer_lock_line < certificate_publish_line )) \
    || { printf 'TLS installer must acquire the maintenance lock before replacing certificates\n' >&2; exit 1; }

events="$test_root/events"
failing_health="$test_root/failing-health"
cat > "$failing_health" <<'EOF'
#!/usr/bin/env bash
printf 'health\n' >> "$IUIN_TEST_EVENTS"
exit 23
EOF
chmod 0755 "$failing_health"

set +e
(
    set -Eeuo pipefail
    # shellcheck source=lib.sh
    source "$LIB"
    export IUIN_TEST_EVENTS="$events"
    run_full_health_preflight "$failing_health"
    printf 'marker\nstop\n' >> "$events"
)
health_status=$?
set -e
if (( health_status == 0 )); then
    printf 'full-health failure must stop entry into backup maintenance\n' >&2
    exit 1
fi
[[ $(< "$events") == health ]] \
    || { printf 'backup side effects ran after full-health failure\n' >&2; exit 1; }

lock_file="$test_root/maintenance.lock"
exec 8>"$lock_file"
flock -n 8
set +e
(
    set -Eeuo pipefail
    # shellcheck source=lib.sh
    source "$LIB"
    acquire_maintenance_lock "$lock_file" 'maintenance lock is busy'
    printf 'publish\n' >> "$events"
)
lock_status=$?
set -e
if (( lock_status == 0 )); then
    printf 'lock contention must reject TLS publication\n' >&2
    exit 1
fi
flock -u 8
exec 8>&-
[[ $(< "$events") == health ]] \
    || { printf 'TLS publication ran despite lock contention\n' >&2; exit 1; }

printf 'Backup and TLS installation enforce their pre-maintenance safety checks\n'
