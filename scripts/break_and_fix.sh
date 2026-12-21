#!/usr/bin/env bash
#
# break_and_fix.sh - deliberately break the deployment (and repair it) for troubleshooting practice.
#
#   sudo ./scripts/break_and_fix.sh break <scenario>
#   sudo ./scripts/break_and_fix.sh fix   <scenario>
#   sudo ./scripts/break_and_fix.sh status
#
# Scenarios:
#   stop-service   stop devops-app                       -> nginx answers 502 Bad Gateway
#   block-https    ufw rule denying 443/tcp               -> remote clients time out
#   bad-perms      make app.conf unreadable for the app   -> service crash-loops
#   wrong-port     nginx proxies to 127.0.0.1:8001        -> 502 although the app is healthy
#
# Diagnosis hints are printed after each "break". The method is documented in docs/troubleshooting.md.

set -euo pipefail

readonly SERVICE="devops-app"
readonly CONF="/etc/devops-app/app.conf"
readonly NGINX_SITE="/etc/nginx/sites-available/devops-app"
readonly SCENARIOS="stop-service block-https bad-perms wrong-port"

die() { echo "ERROR: $*" >&2; exit 1; }

usage() {
    sed -n '3,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

[[ $EUID -eq 0 ]] || die "run as root: sudo $0 ..."
[[ $# -ge 1 ]] || usage 1
action="$1"; scenario="${2:-}"

check_scenario() {
    [[ " $SCENARIOS " == *" ${scenario} "* ]] || die "unknown scenario '${scenario}'. Choose one of: ${SCENARIOS}"
}

local_check() {
    local code
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 https://127.0.0.1/health || true)"
    echo "   local check  curl -k https://127.0.0.1/health  ->  HTTP ${code:-000}"
}

do_break() {
    case "$scenario" in
        stop-service)
            systemctl stop "$SERVICE"
            cat <<'HINT'
Broken: devops-app is stopped.
Symptom : curl -k https://localhost/health  ->  502 Bad Gateway
Look at : systemctl status devops-app | sudo ss -tlnp | tail /var/log/nginx/devops-app.error.log
HINT
            ;;
        block-https)
            # ufw skips a deny that matches an existing allow ("Skipping inserting existing rule"),
            # so remove the allow first, then add the deny.
            ufw delete allow 443/tcp >/dev/null
            ufw deny 443/tcp comment 'HTTPS (blocked by drill)' >/dev/null
            cat <<'HINT'
Broken: ufw drops incoming 443/tcp.
Symptom : from ANOTHER machine  curl -k -m 5 https://<server-ip>/health  ->  times out (no answer at all)
          on the server itself it still works (loopback is always allowed)
Look at : sudo ufw status numbered | sudo ss -tlnp (nginx IS listening) | nc -vz <server-ip> 443 from the client
HINT
            ;;
        bad-perms)
            chown root:root "$CONF"; chmod 0600 "$CONF"
            systemctl restart "$SERVICE" || true
            cat <<'HINT'
Broken: /etc/devops-app/app.conf is now root:root 0600, the app (user devopsapp) cannot read it.
Symptom : 502 from nginx, service flaps between "activating (auto-restart)" and "failed"
Look at : systemctl status devops-app | journalctl -u devops-app -n 30 --no-pager | ls -l /etc/devops-app
HINT
            ;;
        wrong-port)
            sed -i 's#server 127.0.0.1:8000;#server 127.0.0.1:8001;#' "$NGINX_SITE"
            nginx -t && systemctl reload nginx
            cat <<'HINT'
Broken: nginx upstream points to port 8001, nothing listens there.
Symptom : 502 from nginx while "systemctl status devops-app" says active (running)
Look at : curl -s http://127.0.0.1:8000/health (app fine) | sudo ss -tlnp | grep -E '800[01]' | /var/log/nginx/devops-app.error.log
HINT
            ;;
    esac
    sleep 2   # let nginx workers / systemd settle (reload is asynchronous)
    local_check
}

do_fix() {
    case "$scenario" in
        stop-service) systemctl start "$SERVICE" ;;
        block-https)  ufw delete deny 443/tcp >/dev/null || echo "   (deny rule already gone)"
                      ufw allow 443/tcp comment HTTPS >/dev/null ;;
        bad-perms)    chown root:devopsapp "$CONF"; chmod 0640 "$CONF"
                      systemctl reset-failed "$SERVICE" 2>/dev/null || true
                      systemctl restart "$SERVICE" ;;
        wrong-port)   sed -i 's#server 127.0.0.1:8001;#server 127.0.0.1:8000;#' "$NGINX_SITE"
                      nginx -t && systemctl reload nginx ;;
    esac
    echo "Fixed: ${scenario}"
    sleep 2
    local_check
}

do_status() {
    echo "service : $(systemctl is-active "$SERVICE" 2>/dev/null || true)"
    echo "app.conf: $(stat -c '%U:%G %a' "$CONF" 2>/dev/null || echo missing)"
    echo "upstream: $(grep -o 'server 127.0.0.1:[0-9]*' "$NGINX_SITE" 2>/dev/null || echo unknown)"
    if command -v ufw >/dev/null 2>&1; then
        echo "ufw 443 : $(ufw status 2>/dev/null | grep -E '^443/tcp' | head -1 || true)"
    fi
    local_check
}

case "$action" in
    break)  check_scenario; do_break ;;
    fix)    check_scenario; do_fix ;;
    status) do_status ;;
    -h|--help|help) usage 0 ;;
    *)      usage 1 ;;
esac
