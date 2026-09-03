#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_root
load_env
require_compose
require_secret mailpit_ui_password
validate_installed_gateway_tls 0

case "${1:-}" in
    '') health_mode=full ;;
    --internal) health_mode=internal ;;
    *) die "usage: sudo $0 [--internal]" ;;
esac

fence_specs=(tcp:80 tcp:443 tcp:8025 tcp:8065 tcp:8443 udp:8443)

umask 077
mailpit_curl_config=$(mktemp)
cleanup() {
    rc=$?
    trap - EXIT INT TERM
    rm -f -- "$mailpit_curl_config"
    unset mailpit_ui_password
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

first_jump_target() {
    local chain=$1
    iptables -w -S "$chain" 2>/dev/null | awk '
        $1 == "-A" {
            for (i = 1; i < NF; i++) {
                if ($i == "-j") { print $(i + 1); exit }
            }
        }
    '
}

managed_jump_precedes_terminal() {
    local chain=$1 managed=$2
    iptables -w -S "$chain" 2>/dev/null | awk -v managed="$managed" '
        $1 == "-A" {
            target = ""
            for (i = 1; i < NF; i++) {
                if ($i == "-j") { target = $(i + 1); break }
            }
            if (target == managed) { found = 1; exit 0 }
            if (target == "ACCEPT" || target == "DROP" || target == "RETURN") { exit 1 }
        }
        END { if (!found) exit 1 }
    '
}

chain_has_exact_fence_targets() {
    local chain=$1 targets expected
    targets=$(iptables -w -S "$chain" 2>/dev/null | awk '
        $1 == "-A" {
            target = ""
            for (i = 1; i < NF; i++) {
                if ($i == "-j") { target = $(i + 1); break }
            }
            print target
        }
    ') || return 1
    printf -v expected 'DROP\n%.0s' "${fence_specs[@]}"
    expected+=RETURN
    [[ "$targets" == "$expected" ]]
}

mailpit_ui_password=$(tr -d '\r\n' < "$(secret_path mailpit_ui_password)")
[[ "$mailpit_ui_password" =~ ^[a-f0-9]{64}$ ]] || die "unexpected Mailpit UI password format"
printf 'user = "%s:%s"\n' "$ADMIN_USERNAME" "$mailpit_ui_password" > "$mailpit_curl_config"
chmod 0600 "$mailpit_curl_config"
unset mailpit_ui_password

failed=0
restart_policies_ok=true
expected_restart_policy=unless-stopped
[[ "$health_mode" == full ]] || expected_restart_policy=maintenance-safe
for service in postgres minio mailpit iuin-server gateway; do
    container_id=$(compose ps --quiet "$service")
    if [[ -z "$container_id" ]]; then
        printf '%-14s %s\n' "$service" missing
        failed=1
        continue
    fi
    status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container_id")
    printf '%-14s %s\n' "$service" "$status"
    [[ "$status" == healthy ]] || failed=1
    restart_policy=$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$container_id")
    if [[ "$health_mode" == full ]]; then
        [[ "$restart_policy" == unless-stopped ]] || restart_policies_ok=false
    elif [[ "$service" == postgres || "$service" == gateway ]]; then
        [[ "$restart_policy" == no || "$restart_policy" == unless-stopped ]] || restart_policies_ok=false
    else
        [[ "$restart_policy" == no ]] || restart_policies_ok=false
    fi
done
if [[ "$restart_policies_ok" == true ]]; then
    printf '%-14s %s\n' restart-policy "$expected_restart_policy"
else
    printf '%-14s %s\n' restart-policy failed
    failed=1
fi

compose --profile ops run --rm --no-deps --pull never minio-init check >/dev/null || failed=1
if [[ "$health_mode" == full ]]; then
    curl --fail --silent --show-error --max-time 10 "$SITE_URL/api/v4/system/ping" \
        | jq -e '.status == "OK"' >/dev/null || failed=1

    redirect_location=$(curl --silent --show-error --max-time 10 --head \
        --resolve "$TLS_SERVER_NAME:80:$BIND_ADDRESS" \
        --output /dev/null --write-out '%{redirect_url}' \
        "http://$TLS_SERVER_NAME/")
    if [[ "$redirect_location" == "https://$TLS_SERVER_NAME/" ]]; then
        printf '%-14s %s\n' gateway-http redirected
    else
        printf '%-14s %s\n' gateway-http failed
        failed=1
    fi

    installed_fingerprint=$(openssl x509 -in "$TLS_CERT_DIR/fullchain.pem" \
        -noout -fingerprint -sha256 | cut -d= -f2)
    presented_fingerprint=""
    if ! presented_fingerprint=$(timeout --signal=TERM --kill-after=2s 10s \
        openssl s_client -connect "$BIND_ADDRESS:443" \
        -servername "$TLS_SERVER_NAME" </dev/null 2>/dev/null \
        | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2); then
        presented_fingerprint=""
    fi
    if [[ -n "$presented_fingerprint" && "$presented_fingerprint" == "$installed_fingerprint" ]]; then
        printf '%-14s %s\n' gateway-tls verified
    else
        printf '%-14s %s\n' gateway-tls failed
        failed=1
    fi

    websocket_status=$(curl --http1.1 --silent --show-error --max-time 3 \
        --output /dev/null --write-out '%{http_code}' \
        --header 'Connection: Upgrade' \
        --header 'Upgrade: websocket' \
        --header 'Sec-WebSocket-Version: 13' \
        --header 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
        --header "Origin: $SITE_URL" \
        "$SITE_URL/api/v4/websocket" 2>/dev/null || true)
    if [[ "$websocket_status" == 101 ]]; then
        printf '%-14s %s\n' gateway-ws upgraded
    else
        printf '%-14s %s\n' gateway-ws "failed ($websocket_status)"
        failed=1
    fi
fi

gateway_id=$(compose ps --quiet gateway)
server_id=$(compose ps --quiet iuin-server)
mailpit_id=$(compose ps --quiet mailpit)
desktop_landing_environment_ok=false
docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$server_id" \
    | grep --quiet --fixed-strings --line-regexp \
        'MM_SERVICESETTINGS_ENABLEDESKTOPLANDINGPAGE=false' \
    && desktop_landing_environment_ok=true
if [[ "$desktop_landing_environment_ok" == true && "$health_mode" == internal ]]; then
    printf '%-14s %s\n' desktop-page configured
elif [[ "$desktop_landing_environment_ok" == true ]] \
    && curl --fail --silent --show-error --max-time 10 \
        "$SITE_URL/api/v4/config/client?format=old" \
        | jq -e '.EnableDesktopLandingPage == "false"' >/dev/null; then
    printf '%-14s %s\n' desktop-page disabled
else
    printf '%-14s %s\n' desktop-page failed
    failed=1
fi
if [[ $(docker port "$gateway_id" 8080/tcp) == "$BIND_ADDRESS:80" ]] \
    && [[ $(docker port "$gateway_id" 8443/tcp) == "$BIND_ADDRESS:443" ]] \
    && [[ -z "$(docker port "$gateway_id" 8065/tcp 2>/dev/null || true)" ]] \
    && [[ -z "$(docker port "$server_id" 8065/tcp 2>/dev/null || true)" ]] \
    && [[ $(docker port "$server_id" 8443/tcp) == "$BIND_ADDRESS:8443" ]] \
    && [[ $(docker port "$server_id" 8443/udp) == "$BIND_ADDRESS:8443" ]] \
    && [[ $(docker port "$mailpit_id" 8025/tcp) == "$BIND_ADDRESS:8025" ]] \
    && [[ -z "$(docker port "$mailpit_id" 1025/tcp 2>/dev/null || true)" ]]; then
    printf '%-14s %s\n' published-ports ok
else
    printf '%-14s %s\n' published-ports failed
    failed=1
fi

web_network="${COMPOSE_PROJECT_NAME}_web"
gateway_publish_network="${COMPOSE_PROJECT_NAME}_gateway_publish"
backend_network="${COMPOSE_PROJECT_NAME}_backend"
egress_network="${COMPOSE_PROJECT_NAME}_egress"
mail_network="${COMPOSE_PROJECT_NAME}_mail"
mail_ui_network="${COMPOSE_PROJECT_NAME}_mail_ui"
gateway_networks=$(docker inspect --format \
    '{{range $name, $config := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$gateway_id" \
    | awk 'NF' | LC_ALL=C sort)
server_networks=$(docker inspect --format \
    '{{range $name, $config := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$server_id" \
    | awk 'NF' | LC_ALL=C sort)
trusted_proxy_environment_ok=false
docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$server_id" \
    | grep --quiet --fixed-strings --line-regexp \
        'MM_SERVICESETTINGS_TRUSTEDPROXYIPHEADER=X-Forwarded-For' \
    && trusted_proxy_environment_ok=true
if [[ "$gateway_networks" == "$(printf '%s\n%s' \
        "$gateway_publish_network" "$web_network" | LC_ALL=C sort)" \
    && "$server_networks" == "$(printf '%s\n%s\n%s\n%s' \
        "$backend_network" "$egress_network" "$mail_network" "$web_network" | LC_ALL=C sort)" \
    && $(docker network inspect --format '{{.Internal}}' "$web_network") == true \
    && $(docker network inspect --format \
        '{{index .Options "com.docker.network.bridge.name"}}' "$web_network") == br-iuin-web \
    && $(docker network inspect --format '{{.Internal}}' "$gateway_publish_network") == false \
    && $(docker network inspect --format \
        '{{index .Options "com.docker.network.bridge.name"}}' "$gateway_publish_network") == br-iuin-gwpub \
    && $(docker network inspect --format \
        '{{index .Options "com.docker.network.bridge.enable_ip_masquerade"}}' \
        "$gateway_publish_network") == false \
    && "$trusted_proxy_environment_ok" == true ]]; then
    printf '%-14s %s\n' gateway-net isolated-publish
else
    printf '%-14s %s\n' gateway-net failed
    failed=1
fi

gateway_proxy_response=$(compose exec --no-TTY gateway /usr/bin/wget -q -T 5 -O - \
    --no-check-certificate --header "Host: $TLS_SERVER_NAME" \
    https://127.0.0.1:8443/api/v4/system/ping 2>/dev/null || true)
if printf '%s' "$gateway_proxy_response" | jq -e '.status == "OK"' >/dev/null 2>&1; then
    printf '%-14s %s\n' gateway-proxy ok
else
    printf '%-14s %s\n' gateway-proxy failed
    failed=1
fi

calls_plugins_response=$(compose exec --no-TTY gateway /usr/bin/wget -q -T 5 -O - \
    --no-check-certificate --header "Host: $TLS_SERVER_NAME" \
    https://127.0.0.1:8443/api/v4/plugins/webapp 2>/dev/null || true)
calls_bundle_path=$(printf '%s' "$calls_plugins_response" | jq -er \
    '.[] | select(.id == "com.mattermost.calls") | .webapp.bundle_path' 2>/dev/null || true)
calls_bundle_path=$(calls_bundle_proxy_path "$calls_bundle_path")
# shellcheck disable=SC2016  # The script is evaluated inside the gateway container.
if [[ "$calls_bundle_path" =~ ^/static/plugins/com\.mattermost\.calls/[A-Za-z0-9._-]+\.js$ ]] \
    && compose exec --no-TTY gateway /bin/sh -c '
        bundle_file=$(mktemp /tmp/iuin-calls-bundle.XXXXXX) || exit 1
        trap '\''rm -f -- "$bundle_file"'\'' EXIT
        /usr/bin/wget -q -T 15 -O "$bundle_file" --no-check-certificate \
            --header "Host: $2" "https://127.0.0.1:8443$1" \
            && awk '\''
                index($0, "共享屏幕") { translated = 1 }
                index($0, "开始介绍") { stale = 1 }
                END { exit !(translated && !stale) }
            '\'' "$bundle_file"
    ' calls-label-check "$calls_bundle_path" "$TLS_SERVER_NAME"; then
    printf '%-14s %s\n' calls-label translated
else
    printf '%-14s %s\n' calls-label failed
    failed=1
fi

if compose exec --no-TTY gateway /usr/bin/wget -q -T 3 -O /dev/null \
    http://1.1.1.1 >/dev/null 2>&1; then
    printf '%-14s %s\n' gateway-egress exposed
    failed=1
else
    printf '%-14s %s\n' gateway-egress blocked
fi

mailpit_networks=$(docker inspect --format \
    '{{range $name, $config := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$mailpit_id" \
    | awk 'NF' | LC_ALL=C sort)
smtp_bind_environment_ok=false
docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$mailpit_id" \
    | grep --quiet --fixed-strings --line-regexp "MP_SMTP_BIND_ADDR=$SMTP_PRIVATE_ADDRESS:$SMTP_PORT" \
    && smtp_bind_environment_ok=true
if [[ "$mailpit_networks" == "$(printf '%s\n%s' "$mail_network" "$mail_ui_network" | sort)" \
    && $(docker network inspect --format '{{index .Options "com.docker.network.bridge.name"}}' "$mail_network") == br-iuin-mail \
    && $(docker network inspect --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$mail_network") == "$SMTP_PRIVATE_SUBNET" \
    && $(docker network inspect --format '{{.Internal}}' "$mail_network") == true \
    && $(docker network inspect --format '{{index .Options "com.docker.network.bridge.name"}}' "$mail_ui_network") == br-iuin-mailui \
    && "$smtp_bind_environment_ok" == true ]]; then
    printf '%-14s %s\n' smtp-bind private-only
else
    printf '%-14s %s\n' smtp-bind failed
    failed=1
fi
mail_ui_ip=$(docker inspect --format \
    "{{with index .NetworkSettings.Networks \"$mail_ui_network\"}}{{.IPAddress}}{{end}}" "$mailpit_id")
if [[ "$mail_ui_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
    && ! printf 'QUIT\r\n' | curl --silent --show-error --connect-timeout 2 --max-time 3 \
        "telnet://$mail_ui_ip:$SMTP_PORT" >/dev/null 2>&1; then
    printf '%-14s %s\n' smtp-ui-net closed
else
    printf '%-14s %s\n' smtp-ui-net exposed
    failed=1
fi

if [[ "$health_mode" == internal ]]; then
    printf '%-14s %s\n' host-probes fenced
elif curl --fail --silent --show-error --max-time 10 "${SMTP_UI_URL%/}/readyz" >/dev/null; then
    printf '%-14s %s\n' mailpit-api ready
else
    printf '%-14s %s\n' mailpit-api failed
    failed=1
fi

if [[ "$health_mode" == full ]]; then
    mailpit_ui_status=$(curl --silent --show-error --max-time 10 --output /dev/null \
        --write-out '%{http_code}' "${SMTP_UI_URL%/}/api/v1/messages" || true)
    if [[ "$mailpit_ui_status" == 401 ]]; then
        printf '%-14s %s\n' mailpit-auth required
    else
        printf '%-14s %s\n' mailpit-auth failed
        failed=1
    fi

    if curl --fail --silent --show-error --max-time 10 \
        --config "$mailpit_curl_config" "${SMTP_UI_URL%/}/api/v1/messages?limit=1" \
        | jq -e '.messages | type == "array"' >/dev/null; then
        printf '%-14s %s\n' mailpit-login ok
    else
        printf '%-14s %s\n' mailpit-login failed
        failed=1
    fi
fi

if compose exec --no-TTY iuin-server /bin/sh -c \
    "printf 'QUIT\\r\\n' | /usr/bin/curl --silent --show-error --connect-timeout 5 --max-time 10 telnet://mailpit:1025" \
    >/dev/null; then
    printf '%-14s %s\n' smtp-private reachable
else
    printf '%-14s %s\n' smtp-private failed
    failed=1
fi

mapfile -t resident_services < <(docker ps \
    --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
    --format '{{.Label "com.docker.compose.service"}}' \
    | LC_ALL=C sort)
resident_count=${#resident_services[@]}
if [[ "$resident_count" -eq 5 \
    && "${resident_services[*]}" == 'gateway iuin-server mailpit minio postgres' ]]; then
    printf '%-14s %s\n' containers "5 resident"
else
    printf '%-14s %s\n' containers "expected exact five, found $resident_count"
    failed=1
fi

calls_ready=false
for _ in {1..30}; do
    if compose exec --no-TTY iuin-server /bin/sh -c \
        "awk '\$2 ~ /:20FB$/ && \$4 == \"0A\" { found=1 } END { exit !found }' /proc/net/tcp /proc/net/tcp6 && awk '\$2 ~ /:20FB$/ { found=1 } END { exit !found }' /proc/net/udp /proc/net/udp6"; then
        calls_ready=true
        break
    fi
    sleep 2
done
if [[ "$calls_ready" == true ]]; then
    printf '%-14s %s\n' calls-media ok
else
    printf '%-14s %s\n' calls-media failed
    failed=1
fi

expected_docker_user_first=IUIN-FILTER
docker_daemon_config_ok=false
[[ "$health_mode" == full ]] || expected_docker_user_first=IUIN-RESTORE
docker_daemon_config_metadata=$(stat --format '%u:%g:%a:%h' /etc/docker/daemon.json 2>/dev/null || true)
if [[ "$docker_daemon_config_metadata" =~ ^0:0:(600|640|644):1$ ]] \
    && jq -e '.["live-restore"] == false and .["allow-direct-routing"] == false' \
        /etc/docker/daemon.json >/dev/null 2>&1; then
    docker_daemon_config_ok=true
fi
if [[ $(docker info --format '{{.LiveRestoreEnabled}}' 2>/dev/null) == false \
    && "$docker_daemon_config_ok" == true ]]; then
    printf '%-14s %s\n' docker-runtime ok
else
    printf '%-14s %s\n' docker-runtime unsafe-daemon-config
    failed=1
fi
if [[ $(docker info --format '{{.FirewallBackend.Driver}}' 2>/dev/null) == iptables ]] \
    && [[ $(first_jump_target FORWARD) == DOCKER-USER ]] \
    && iptables -w -C DOCKER-USER -j IUIN-FILTER >/dev/null 2>&1 \
    && managed_jump_precedes_terminal DOCKER-USER IUIN-FILTER \
    && [[ $(first_jump_target DOCKER-USER) == "$expected_docker_user_first" ]] \
    && [[ $(first_jump_target INPUT) == IUIN-MAIL-INPUT ]]; then
    printf '%-14s %s\n' docker-firewall ok
else
    printf '%-14s %s\n' docker-firewall missing
    failed=1
fi

firewall_ports_ok=true
wg0_available=false
ip link show wg0 >/dev/null 2>&1 && wg0_available=true
for spec in "${fence_specs[@]}"; do
    protocol=${spec%%:*}
    port=${spec##*:}
    iptables -w -C IUIN-FILTER -i "$PUBLISH_INTERFACE" -s "$LAN_CIDR" \
        -p "$protocol" -m conntrack --ctdir ORIGINAL \
        --ctorigdst "$BIND_ADDRESS" --ctorigdstport "$port" -j RETURN \
        >/dev/null 2>&1 || firewall_ports_ok=false
    iptables -w -C IUIN-FILTER \
        -p "$protocol" -m conntrack --ctdir ORIGINAL \
        --ctorigdst "$BIND_ADDRESS" --ctorigdstport "$port" -j DROP \
        >/dev/null 2>&1 || firewall_ports_ok=false
    if [[ "$port" == 80 || "$port" == 443 || "$port" == 8443 ]] \
        && [[ "$wg0_available" == true ]]; then
        iptables -w -C IUIN-FILTER -i wg0 -s "$LAN_CIDR" \
            -p "$protocol" -m conntrack --ctdir ORIGINAL \
            --ctorigdst "$BIND_ADDRESS" --ctorigdstport "$port" -j RETURN \
            >/dev/null 2>&1 || firewall_ports_ok=false
    fi
done
if [[ "$firewall_ports_ok" == true ]]; then
    printf '%-14s %s\n' firewall-ports lan-only
else
    printf '%-14s %s\n' firewall-ports failed
    failed=1
fi

if iptables -w -C IUIN-FILTER -i br-iuin-mailui -m conntrack --ctdir ORIGINAL -j DROP >/dev/null 2>&1; then
    printf '%-14s %s\n' mailpit-egress blocked
else
    printf '%-14s %s\n' mailpit-egress failed
    failed=1
fi

if iptables -w -C IUIN-FILTER -i br-iuin-gwpub \
    -m conntrack --ctdir ORIGINAL -j DROP >/dev/null 2>&1; then
    printf '%-14s %s\n' gateway-edge blocked
else
    printf '%-14s %s\n' gateway-edge failed
    failed=1
fi

container_host_blocked=true
iptables -w -C INPUT -j IUIN-MAIL-INPUT >/dev/null 2>&1 || container_host_blocked=false
for bridge in br-iuin-mail br-iuin-mailui br-iuin-web br-iuin-gwpub; do
    iptables -w -C IUIN-MAIL-INPUT -i "$bridge" -m conntrack --ctdir ORIGINAL -j DROP \
        >/dev/null 2>&1 || container_host_blocked=false
done
if [[ "$container_host_blocked" == true ]]; then
    printf '%-14s %s\n' container-host blocked
else
    printf '%-14s %s\n' container-host failed
    failed=1
fi

if ! iptables -w -C DOCKER-USER -j IUIN-UPD-FWD >/dev/null 2>&1 \
    && ! iptables -w -C INPUT -j IUIN-UPD-INPUT >/dev/null 2>&1; then
    printf '%-14s %s\n' firewall-update complete
else
    printf '%-14s %s\n' firewall-update fenced
    failed=1
fi

maintenance_fence_ok=true
if [[ "$health_mode" == internal ]]; then
    managed_jump_precedes_terminal DOCKER-USER IUIN-RESTORE || maintenance_fence_ok=false
    [[ $(first_jump_target OUTPUT) == IUIN-RESTORE-OUT ]] || maintenance_fence_ok=false
    chain_has_exact_fence_targets IUIN-RESTORE || maintenance_fence_ok=false
    chain_has_exact_fence_targets IUIN-RESTORE-OUT || maintenance_fence_ok=false
    for spec in "${fence_specs[@]}"; do
        protocol=${spec%%:*}
        port=${spec##*:}
        iptables -w -C IUIN-RESTORE -p "$protocol" \
            -m conntrack --ctorigdst "$BIND_ADDRESS" --ctorigdstport "$port" -j DROP \
            >/dev/null 2>&1 || maintenance_fence_ok=false
        iptables -w -C IUIN-RESTORE-OUT -p "$protocol" \
            -m conntrack --ctorigdst "$BIND_ADDRESS" --ctorigdstport "$port" -j DROP \
            >/dev/null 2>&1 || maintenance_fence_ok=false
    done
else
    ! iptables -w -C DOCKER-USER -j IUIN-RESTORE >/dev/null 2>&1 || maintenance_fence_ok=false
    ! iptables -w -C OUTPUT -j IUIN-RESTORE-OUT >/dev/null 2>&1 || maintenance_fence_ok=false
fi
if [[ "$maintenance_fence_ok" == true ]]; then
    printf '%-14s %s\n' maintenance-fence "$health_mode"
else
    printf '%-14s %s\n' maintenance-fence failed
    failed=1
fi

(( failed == 0 )) || die "one or more health checks failed"
trap - EXIT INT TERM
rm -f -- "$mailpit_curl_config"
log "all production $health_mode health checks passed"
