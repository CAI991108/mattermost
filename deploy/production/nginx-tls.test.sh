#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
NGINX_CONFIG="$SCRIPT_DIR/nginx.conf"
COMPOSE_CONFIG="$SCRIPT_DIR/compose.yaml"
GATEWAY_DOCKERFILE="$SCRIPT_DIR/Dockerfile.gateway"

assert_contains() {
    local file=$1 expected=$2
    grep -Fq -- "$expected" "$file" \
        || { printf 'missing expected TLS configuration in %s: %s\n' "$file" "$expected" >&2; exit 1; }
}

assert_absent() {
    local file=$1 unexpected=$2
    if grep -Fq -- "$unexpected" "$file"; then
        printf 'unexpected insecure gateway configuration in %s: %s\n' "$file" "$unexpected" >&2
        exit 1
    fi
}

assert_contains "$NGINX_CONFIG" 'listen 8080;'
assert_contains "$NGINX_CONFIG" 'return 308 https://sai-net.cuhk.edu.cn$request_uri;'
assert_contains "$NGINX_CONFIG" 'listen 8443 ssl;'
assert_contains "$NGINX_CONFIG" 'ssl_certificate /run/tls/fullchain.pem;'
assert_contains "$NGINX_CONFIG" 'ssl_certificate_key /run/tls/privkey.pem;'
assert_contains "$NGINX_CONFIG" 'ssl_protocols TLSv1.2 TLSv1.3;'
assert_contains "$NGINX_CONFIG" 'add_header Strict-Transport-Security "max-age=31536000" always;'
assert_contains "$NGINX_CONFIG" 'proxy_set_header X-Forwarded-Proto $scheme;'
assert_contains "$NGINX_CONFIG" 'proxy_set_header X-Forwarded-Port 443;'
assert_absent "$NGINX_CONFIG" 'proxy_set_header X-Forwarded-Proto $http_x_forwarded_proto;'

assert_contains "$COMPOSE_CONFIG" '${BIND_ADDRESS:-10.22.111.16}:80:8080/tcp'
assert_contains "$COMPOSE_CONFIG" '${BIND_ADDRESS:-10.22.111.16}:443:8443/tcp'
assert_absent "$COMPOSE_CONFIG" '${BIND_ADDRESS:-10.22.111.16}:8065:8065/tcp'
assert_contains "$COMPOSE_CONFIG" '${TLS_CERT_DIR:-/srv/iuin/tls}/fullchain.pem'
assert_contains "$COMPOSE_CONFIG" '${TLS_CERT_DIR:-/srv/iuin/tls}/privkey.pem'
assert_contains "$COMPOSE_CONFIG" '${TLS_READER_GID:-3101}'

assert_contains "$GATEWAY_DOCKERFILE" 'id=gateway_tls_certificate'
assert_contains "$GATEWAY_DOCKERFILE" 'id=gateway_tls_private_key'

printf 'Nginx TLS gateway configuration is present\n'
