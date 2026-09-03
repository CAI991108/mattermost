#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PREDICATE="$SCRIPT_DIR/gateway-port-conflicts.awk"
BIND_ADDRESS=10.22.111.16

cases=(
    'wildcard IPv4|legacy-v4 (a1)|a1\tlegacy-v4\t0.0.0.0:80->8080/tcp'
    'wildcard IPv6|legacy-v6 (a2)|a2\tlegacy-v6\t[::]:443->8443/tcp'
    'exact bind address|legacy-exact (a3)|a3\tlegacy-exact\t10.22.111.16:443->8443/tcp'
    'loopback||a4\tloopback-only\t127.0.0.1:80->8080/tcp'
    'unrelated address||a5\tother-interface\t10.22.111.17:443->8443/tcp'
    'other port||a6\tother-port\t0.0.0.0:8443->8443/tcp'
    'gateway exemption||a7\tiuin-gateway\t0.0.0.0:80->8080/tcp, [::]:443->8443/tcp'
)

failures=0
for test_case in "${cases[@]}"; do
    IFS='|' read -r label expected input <<< "$test_case"
    actual=$(printf '%b\n' "$input" | awk -v bind_address="$BIND_ADDRESS" -f "$PREDICATE")
    if [[ "$actual" != "$expected" ]]; then
        printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$label" "$expected" "$actual" >&2
        failures=$((failures + 1))
    fi
done

(( failures == 0 )) || exit 1
printf 'gateway port conflict predicate tests passed (%d cases)\n' "${#cases[@]}"
