#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC2034
DEFAULT_REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/../.." && pwd)
REPO_ROOT=${IUIN_REPO_ROOT:-$DEFAULT_REPO_ROOT}
ENV_FILE=${ENV_FILE:-$SCRIPT_DIR/.env}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

log() {
    printf '[iuin] %s\n' "$*"
}

calls_bundle_proxy_path() {
    local path=$1

    if [[ "$path" == /static/* && "$path" != /static/plugins/* ]]; then
        path="/static/plugins/${path#/static/}"
    fi
    printf '%s\n' "$path"
}

require_root() {
    (( EUID == 0 )) || die "run this command as root (sudo $0)"
}

load_env() {
    [[ -r "$ENV_FILE" ]] || die "missing $ENV_FILE; run bootstrap.sh first"
    # This is an administrator-owned, non-secret deployment configuration file.
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a

    : "${COMPOSE_PROJECT_NAME:=iuin}"
    : "${DATA_ROOT:=/srv/iuin}"
    : "${BIND_ADDRESS:=10.22.111.16}"
    : "${PUBLISH_INTERFACE:=enp65s0f0}"
    : "${LAN_CIDR:=10.0.0.0/8}"
    : "${SITE_URL:=https://sai-net.cuhk.edu.cn}"
    : "${TLS_CERT_DIR:=$DATA_ROOT/tls}"
    : "${TLS_READER_GID:=3101}"
    : "${SMTP_UI_URL:=http://10.22.111.16:8025}"
    : "${SMTP_HOST:=mailpit}"
    : "${SMTP_PORT:=1025}"
    : "${SMTP_PRIVATE_ADDRESS:=172.30.0.2}"
    : "${SMTP_PRIVATE_SUBNET:=172.30.0.0/24}"
    : "${SMTP_FROM_NAME:=IUIN}"
    : "${SMTP_FROM_ADDRESS:=mattermost@iuin.test}"
    : "${SMTP_REPLY_TO_ADDRESS:=no-reply@iuin.test}"
    : "${SMTP_SUPPORT_ADDRESS:=support@iuin.test}"
    : "${POSTGRES_DB:=mattermost}"
    : "${POSTGRES_USER:=mattermost}"
    : "${MINIO_BUCKET:=mattermost}"
    : "${ADMIN_USERNAME:=litangchao}"
    : "${ADMIN_EMAIL:=123090284@link.cuhk.edu.cn}"
    : "${MAILPIT_MAX_MESSAGES:=1000}"
    : "${MAILPIT_MAX_AGE:=14d}"
    : "${MAILPIT_MAX_MESSAGE_SIZE:=25}"
    : "${MAILPIT_SMTP_MAX_RECIPIENTS:=50}"
    : "${GATEWAY_CPUS:=2.0}"
    : "${GATEWAY_MEMORY:=1g}"
    : "${BACKUP_RETENTION_DAYS:=14}"

    [[ "$DATA_ROOT" == /* ]] || die "DATA_ROOT must be an absolute path"
    DATA_ROOT=$(realpath -m -- "$DATA_ROOT")
    TLS_CERT_DIR=$(realpath -m -- "$TLS_CERT_DIR")
    [[ "$COMPOSE_PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]] || die "invalid COMPOSE_PROJECT_NAME"
    [[ "$BIND_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "invalid BIND_ADDRESS"
    [[ "$PUBLISH_INTERFACE" =~ ^[[:alnum:]_.:-]+$ ]] || die "invalid PUBLISH_INTERFACE"
    [[ "$LAN_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "invalid LAN_CIDR"
    [[ "$SITE_URL" =~ ^https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
        || die "SITE_URL must be a lowercase HTTPS origin without a port or path"
    TLS_SERVER_NAME=${SITE_URL#https://}
    [[ "$TLS_SERVER_NAME" == *.* ]] || die "SITE_URL must contain a fully-qualified hostname"
    [[ "$TLS_CERT_DIR" == /* && "$TLS_CERT_DIR" != "$DATA_ROOT" \
        && "$TLS_CERT_DIR" == "$DATA_ROOT/"* ]] \
        || die "TLS_CERT_DIR must be a directory below DATA_ROOT"
    [[ "$TLS_READER_GID" =~ ^[1-9][0-9]{2,4}$ ]] \
        || die "TLS_READER_GID must be a numeric system group ID"
    [[ "$POSTGRES_DB" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || die "invalid POSTGRES_DB"
    [[ "$POSTGRES_USER" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || die "invalid POSTGRES_USER"
    [[ "$MINIO_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "invalid MINIO_BUCKET"
    [[ "$ADMIN_USERNAME" =~ ^[a-z0-9._-]+$ ]] || die "invalid ADMIN_USERNAME"
    [[ "$ADMIN_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "invalid ADMIN_EMAIL"
    [[ "$SMTP_UI_URL" =~ ^http://[^/[:space:]]+(:[0-9]+)?/?$ ]] || die "invalid SMTP_UI_URL"
    [[ "$SMTP_HOST" =~ ^[a-zA-Z0-9.-]+$ ]] || die "invalid SMTP_HOST"
    [[ "$SMTP_PRIVATE_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "invalid SMTP_PRIVATE_ADDRESS"
    [[ "$SMTP_PRIVATE_SUBNET" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "invalid SMTP_PRIVATE_SUBNET"
    if [[ ! "$SMTP_PORT" =~ ^[0-9]+$ ]] || (( 10#$SMTP_PORT <= 0 || 10#$SMTP_PORT > 65535 )); then
        die "invalid SMTP_PORT"
    fi
    if [[ "$SMTP_FROM_NAME" == *$'\r'* || "$SMTP_FROM_NAME" == *$'\n'* ]]; then
        die "invalid SMTP_FROM_NAME"
    fi
    for email in "$SMTP_FROM_ADDRESS" "$SMTP_REPLY_TO_ADDRESS" "$SMTP_SUPPORT_ADDRESS"; do
        [[ "$email" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "invalid SMTP email address"
    done
    [[ "$MAILPIT_MAX_MESSAGES" =~ ^[1-9][0-9]*$ ]] || die "invalid MAILPIT_MAX_MESSAGES"
    [[ "$MAILPIT_MAX_AGE" =~ ^[1-9][0-9]*[hd]$ ]] || die "invalid MAILPIT_MAX_AGE"
    [[ "$MAILPIT_MAX_MESSAGE_SIZE" =~ ^[1-9][0-9]*$ ]] || die "invalid MAILPIT_MAX_MESSAGE_SIZE"
    [[ "$MAILPIT_SMTP_MAX_RECIPIENTS" =~ ^[1-9][0-9]*$ ]] || die "invalid MAILPIT_SMTP_MAX_RECIPIENTS"
    [[ "$BACKUP_RETENTION_DAYS" =~ ^[0-9]+$ ]] || die "invalid BACKUP_RETENTION_DAYS"
}

ensure_gateway_tls_group() {
    local group_entry existing_gid
    group_entry=$(getent group iuin-tls || true)
    if [[ -n "$group_entry" ]]; then
        existing_gid=$(cut -d: -f3 <<< "$group_entry")
        [[ "$existing_gid" == "$TLS_READER_GID" ]] \
            || die "iuin-tls group uses GID $existing_gid instead of $TLS_READER_GID"
        return
    fi
    [[ -z "$(getent group "$TLS_READER_GID" || true)" ]] \
        || die "TLS_READER_GID $TLS_READER_GID is already assigned to another host group"
    groupadd --system --gid "$TLS_READER_GID" iuin-tls
}

normalize_pem_line_endings() {
    local source=$1
    [[ -f "$source" && ! -L "$source" ]] \
        || die "PEM source must be a regular file: $source"
    sed 's/\r$//' -- "$source"
}

normalize_and_validate_gateway_tls_material() {
    local source_certificate=$1 private_key=$2 normalized_certificate=$3
    local minimum_validity_seconds=${4:-604800}
    local trust_store=${5:-/etc/ssl/certs/ca-certificates.crt}
    [[ "$source_certificate" != "$normalized_certificate" ]] \
        || die "normalized TLS destination must differ from its source"
    normalize_pem_line_endings "$source_certificate" > "$normalized_certificate"
    validate_gateway_tls_material \
        "$normalized_certificate" "$private_key" "$minimum_validity_seconds" "$trust_store"
}

acquire_maintenance_lock() {
    local lock_file=$1 busy_message=$2
    exec 9>"$lock_file"
    flock -n 9 || die "$busy_message"
}

run_full_health_preflight() {
    local health_script=$1
    [[ -x "$health_script" && ! -L "$health_script" ]] \
        || die "full-health preflight must be an executable regular file: $health_script"
    log "validating full production health before entering maintenance"
    "$health_script"
}

validate_gateway_tls_material() {
    local certificate=$1 private_key=$2 minimum_validity_seconds=${3:-604800}
    # The optional trust-store argument is for isolated behavior tests. Production
    # callers deliberately use the host CA bundle default rather than configuration.
    local trust_store=${4:-/etc/ssl/certs/ca-certificates.crt}
    local certificate_public_key private_public_key certificate_count
    [[ -f "$certificate" && ! -L "$certificate" ]] \
        || die "TLS certificate chain must be a regular file: $certificate"
    [[ -f "$private_key" && ! -L "$private_key" ]] \
        || die "TLS private key must be a regular file: $private_key"
    [[ "$minimum_validity_seconds" =~ ^[0-9]+$ ]] \
        || die "TLS minimum validity must be a non-negative number of seconds"
    [[ -f "$trust_store" ]] || die "TLS trust store must be a regular file: $trust_store"

    certificate_count=$(grep -c '^-----BEGIN CERTIFICATE-----$' "$certificate" || true)
    (( certificate_count >= 2 )) || die "TLS certificate file must include the leaf and intermediate chain"
    openssl x509 -in "$certificate" -noout >/dev/null \
        || die "invalid TLS certificate chain"
    openssl pkey -in "$private_key" -noout -check >/dev/null 2>&1 \
        || die "invalid TLS private key"
    openssl x509 -in "$certificate" -noout -checkend "$minimum_validity_seconds" >/dev/null \
        || die "TLS certificate expires before the required minimum validity (${minimum_validity_seconds}s)"
    openssl verify -purpose sslserver -verify_hostname "$TLS_SERVER_NAME" \
        -CAfile "$trust_store" -untrusted "$certificate" "$certificate" >/dev/null \
        || die "TLS certificate chain is not trusted for $TLS_SERVER_NAME"

    certificate_public_key=$(openssl x509 -in "$certificate" -pubkey -noout \
        | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
    private_public_key=$(openssl pkey -in "$private_key" -pubout -outform DER 2>/dev/null \
        | sha256sum | awk '{print $1}')
    [[ -n "$certificate_public_key" && "$certificate_public_key" == "$private_public_key" ]] \
        || die "TLS certificate and private key do not match"
}

validate_installed_gateway_tls_metadata() {
    local certificate="$TLS_CERT_DIR/fullchain.pem" private_key="$TLS_CERT_DIR/privkey.pem" path
    [[ -d "$TLS_CERT_DIR" && ! -L "$TLS_CERT_DIR" \
        && $(stat --format '%u:%g:%a' "$TLS_CERT_DIR") == "0:$TLS_READER_GID:750" ]] \
        || die "TLS_CERT_DIR must be root:iuin-tls mode 0750"
    for path in "$certificate" "$private_key"; do
        [[ $(stat --format '%u:%g:%a:%h' "$path" 2>/dev/null) \
            == "0:$TLS_READER_GID:440:1" ]] \
            || die "installed TLS file must be root:iuin-tls mode 0440 with one hard link: $path"
    done
}

validate_installed_gateway_tls() {
    local minimum_validity_seconds=${1:-604800}
    local trust_store=${2:-/etc/ssl/certs/ca-certificates.crt}
    local certificate="$TLS_CERT_DIR/fullchain.pem" private_key="$TLS_CERT_DIR/privkey.pem"
    validate_installed_gateway_tls_metadata
    validate_gateway_tls_material \
        "$certificate" "$private_key" "$minimum_validity_seconds" "$trust_store"
}

# Print the resident services encoded by a strict immutable deployment
# manifest. Format 1 is the pre-gateway four-container layout; format 2 is the
# five-container layout with the independently receipted Nginx gateway.
deployment_manifest_services() {
    local manifest=$1 format actual expected container_count
    [[ -f "$manifest" && ! -L "$manifest" ]] || return 1
    format=$(awk -F= '$1 == "format" { sub(/^[^=]*=/, ""); print; exit }' "$manifest")
    container_count=$(grep -c '^container=' "$manifest") || return 1
    actual=$(sed -n 's/^container=\([^[:space:]]\+\) .*/\1/p' "$manifest" | LC_ALL=C sort)
    case "$format" in
        1)
            expected=$'iuin-server\nmailpit\nminio\npostgres'
            [[ "$container_count" -eq 4 && "$actual" == "$expected" ]] || return 1
            printf '%s\n' postgres minio mailpit iuin-server
            ;;
        2)
            expected=$'gateway\niuin-server\nmailpit\nminio\npostgres'
            [[ "$container_count" -eq 5 && "$actual" == "$expected" ]] || return 1
            printf '%s\n' postgres minio mailpit iuin-server gateway
            ;;
        *) return 1 ;;
    esac
}

require_repo() {
    [[ "$REPO_ROOT" == /* && -e "$REPO_ROOT/.git" ]] || die "IUIN_REPO_ROOT must reference the repository root"
}

compose() {
    local project_directory=${IUIN_PROJECT_DIRECTORY:-$SCRIPT_DIR}
    docker compose \
        --project-directory "$project_directory" \
        --env-file "$ENV_FILE" \
        --file "$SCRIPT_DIR/compose.yaml" \
        "$@"
}

require_docker() {
    command -v docker >/dev/null 2>&1 || die "Docker is not installed"
    docker info >/dev/null 2>&1 || die "Docker daemon is not available"
}

require_compose() {
    require_docker
    docker compose version >/dev/null 2>&1 || die "Docker Compose v2 is not installed"
}

run_supervised_maintenance() {
    local unit_prefix=$1
    shift
    local unit
    unit="${unit_prefix}-$(date -u +'%Y%m%dT%H%M%SZ')-$$"
    command -v systemd-run >/dev/null 2>&1 || die "systemd-run is required for supervised maintenance"
    systemd-run --quiet --wait --collect --pipe \
        --unit="$unit" \
        --property=TimeoutStartSec=12h \
        --property=TimeoutStopSec=2h \
        --property=OnFailure=iuin-backup-recover.service \
        /usr/bin/env \
            IUIN_MAINTENANCE_SUPERVISED=1 \
            "ENV_FILE=$ENV_FILE" \
            "IUIN_REPO_ROOT=$REPO_ROOT" \
            /usr/bin/bash "$@"
}

secret_path() {
    printf '%s/secrets/%s' "$DATA_ROOT" "$1"
}

require_secret() {
    local path
    path=$(secret_path "$1")
    [[ -s "$path" ]] || die "required secret is missing or empty: $path"
}

immutable_seed_hash() {
    local root=$1 unexpected
    [[ -d "$root" && ! -L "$root" ]] || return 1
    unexpected=$(find "$root" -mindepth 1 ! -type d ! -type f -print -quit)
    [[ -z "$unexpected" ]] || return 1
    LC_ALL=C tar --sort=name --mtime='UTC 1970-01-01' \
        --owner=0 --group=0 --numeric-owner --format=gnu \
        --create --file=- --directory="$root" . \
        | sha256sum | awk '{print $1}'
}

wait_for_health() {
    local service=$1
    local timeout=${2:-300}
    local started now status
    started=$(date +%s)
    while :; do
        status=$(compose ps --format json "$service" 2>/dev/null | jq -r 'if type == "array" then (.[0].Health // .[0].State // "missing") else (.Health // .State // "missing") end' 2>/dev/null || true)
        case "$status" in
            healthy|running) return 0 ;;
            unhealthy|exited|dead) compose logs --tail 100 "$service" >&2 || true; die "$service entered state $status" ;;
        esac
        now=$(date +%s)
        (( now - started < timeout )) || { compose logs --tail 100 "$service" >&2 || true; die "timed out waiting for $service"; }
        sleep 3
    done
}

wait_for_container_health() {
    local container=$1
    local timeout=${2:-300}
    local started now status
    started=$(date +%s)
    while :; do
        status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container" 2>/dev/null || true)
        case "$status" in
            healthy|running) return 0 ;;
            unhealthy|exited|dead)
                docker logs --tail 100 "$container" >&2 || true
                die "container $container entered state $status"
                ;;
        esac
        now=$(date +%s)
        if (( now - started >= timeout )); then
            docker logs --tail 100 "$container" >&2 || true
            die "timed out waiting for container $container"
        fi
        sleep 3
    done
}
