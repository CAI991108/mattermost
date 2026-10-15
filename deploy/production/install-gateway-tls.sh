#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_root
load_env
ensure_gateway_tls_group

[[ $# -eq 2 ]] || die "usage: sudo $0 <fullchain.pem> <privkey.pem>"
source_certificate=$1
source_private_key=$2

umask 077
normalized_certificate=$(mktemp)
certificate_tmp=
private_key_tmp=
cleanup() {
    rc=$?
    trap - EXIT INT TERM
    rm -f -- "$normalized_certificate"
    [[ -z "$certificate_tmp" ]] || rm -f -- "$certificate_tmp"
    [[ -z "$private_key_tmp" ]] || rm -f -- "$private_key_tmp"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

normalize_and_validate_gateway_tls_material \
    "$source_certificate" "$source_private_key" "$normalized_certificate"

[[ -d "$DATA_ROOT/backups" && ! -L "$DATA_ROOT/backups" \
    && $(stat --format '%u:%g:%a' "$DATA_ROOT/backups") == 0:0:700 ]] \
    || die "invalid backup root: $DATA_ROOT/backups"
acquire_maintenance_lock "$DATA_ROOT/backups/.backup.lock" \
    "another backup, restore, deployment, or TLS installation is running"

if [[ -e "$TLS_CERT_DIR" || -L "$TLS_CERT_DIR" ]]; then
    [[ -d "$TLS_CERT_DIR" && ! -L "$TLS_CERT_DIR" ]] \
        || die "TLS_CERT_DIR must be a real directory: $TLS_CERT_DIR"
fi
install -d -m 0750 -o root -g "$TLS_READER_GID" "$TLS_CERT_DIR"
certificate_tmp=$(mktemp "$TLS_CERT_DIR/.fullchain.pem.XXXXXX")
private_key_tmp=$(mktemp "$TLS_CERT_DIR/.privkey.pem.XXXXXX")

install -m 0440 -o root -g "$TLS_READER_GID" "$normalized_certificate" "$certificate_tmp"
install -m 0440 -o root -g "$TLS_READER_GID" "$source_private_key" "$private_key_tmp"
validate_gateway_tls_material "$certificate_tmp" "$private_key_tmp"
mv -f -- "$certificate_tmp" "$TLS_CERT_DIR/fullchain.pem"
mv -f -- "$private_key_tmp" "$TLS_CERT_DIR/privkey.pem"
sync -f "$TLS_CERT_DIR/fullchain.pem" "$TLS_CERT_DIR/privkey.pem" "$TLS_CERT_DIR"
validate_installed_gateway_tls_metadata

certificate_summary=$(openssl x509 -in "$TLS_CERT_DIR/fullchain.pem" \
    -noout -fingerprint -sha256 -enddate)
fingerprint=$(sed -n 's/^[^=]*=//p' <<< "$certificate_summary" | sed -n '1p')
expiry=$(sed -n 's/^[^=]*=//p' <<< "$certificate_summary" | sed -n '2p')
log "installed TLS certificate for $TLS_SERVER_NAME (SHA-256 $fingerprint; expires $expiry)"
