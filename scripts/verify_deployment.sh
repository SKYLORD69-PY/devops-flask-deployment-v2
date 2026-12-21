#!/usr/bin/env bash
# verify_deployment.sh - read-only acceptance check of a finished deployment.
#
# Prints one PASS / FAIL / SKIP line per check and exits 0 when nothing failed.
# It changes nothing and never prints the contents of secret files.
# Run it as root (sudo) for the full set; as a normal user the checks that need
# root (firewall, sshd, file ownership of the service user) are reported as SKIP.
#
# Usage: sudo ./scripts/verify_deployment.sh [--quiet]
#   BASE_URL=https://localhost   address used for the HTTP checks (default shown)
set -uo pipefail

APP_NAME="devops-app"
APP_USER="devopsapp"
APP_HOME="/opt/devops-app"
CONF_DIR="/etc/devops-app"
LOG_DIR="/var/log/devops-app"
TLS_KEY="/etc/ssl/private/devops-app.key"
BASE_URL="${BASE_URL:-https://localhost}"
QUIET=0
[[ "${1:-}" == "--quiet" ]] && QUIET=1

pass=0 fail=0 skip=0
ok()   { pass=$((pass + 1)); (( QUIET )) || printf 'PASS  %s\n' "$1"; }
bad()  { fail=$((fail + 1)); printf 'FAIL  %s\n' "$1"; }
skp()  { skip=$((skip + 1)); (( QUIET )) || printf 'SKIP  %s\n' "$1"; }
check() { # check "description" command...   (PASS when the command succeeds)
    local desc=$1; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}
has() { grep -qE -- "$2" <<<"$1"; }   # has "text" "regex"
eq()  { [[ "$1" == "$2" ]]; }           # eq "a" "b"
is_root() { [[ $EUID -eq 0 ]]; }
mode_of()  { stat -c '%a' "$1" 2>/dev/null; }
owner_of() { stat -c '%U:%G' "$1" 2>/dev/null; }

section() { (( QUIET )) || printf '\n== %s ==\n' "$1"; }

section "Service and processes"
if command -v systemctl >/dev/null 2>&1; then
    check "systemd: ${APP_NAME} is active" systemctl is-active --quiet "${APP_NAME}"
    check "systemd: ${APP_NAME} starts at boot (enabled)" systemctl is-enabled --quiet "${APP_NAME}"
    check "systemd: nginx is active" systemctl is-active --quiet nginx
else
    skp "systemctl not available on this host"
fi
if id "${APP_USER}" >/dev/null 2>&1; then
    ok "service user '${APP_USER}' exists"
    shell=$(getent passwd "${APP_USER}" | cut -d: -f7)
    case "$shell" in
        */nologin|*/false) ok "service user has no login shell (${shell})" ;;
        *) bad "service user has a login shell (${shell})" ;;
    esac
else
    bad "service user '${APP_USER}' exists"
fi

section "Network listeners"
listeners=$(ss -tln 2>/dev/null || true)
if [[ -z "$listeners" ]]; then
    skp "ss not available"
else
    if grep -qE '(^|[[:space:]])127\.0\.0\.1:8000[[:space:]]' <<<"$listeners"; then ok "gunicorn listens on 127.0.0.1:8000"; else bad "gunicorn listens on 127.0.0.1:8000"; fi
    if grep -qE '(0\.0\.0\.0|\*|\[::\]):8000[[:space:]]' <<<"$listeners"; then
        bad "port 8000 is exposed on a public address (must be loopback only)"
    else
        ok "port 8000 is not exposed publicly"
    fi
    if grep -qE ':80[[:space:]]' <<<"$listeners"; then ok "nginx listens on port 80"; else bad "nginx listens on port 80"; fi
    if grep -qE ':443[[:space:]]' <<<"$listeners"; then ok "nginx listens on port 443"; else bad "nginx listens on port 443"; fi
fi

section "HTTP behaviour through nginx"
if command -v curl >/dev/null 2>&1; then
    redirect=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "${BASE_URL/https:/http:}/" 2>/dev/null || true)
    if [[ "$redirect" == 301\ https://* ]]; then ok "HTTP redirects to HTTPS (${redirect%% *})"; else bad "HTTP redirects to HTTPS (got: ${redirect:-no answer})"; fi
    body=$(curl -sk --max-time 5 "${BASE_URL}/health" 2>/dev/null || true)
    code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' "${BASE_URL}/health" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then ok "GET /health returns 200 over HTTPS"; else bad "GET /health returns 200 over HTTPS (got: ${code:-none})"; fi
    if grep -q '"status"[[:space:]]*:[[:space:]]*"ok"' <<<"$body"; then ok '/health body reports status "ok"'; else bad '/health body reports status "ok"'; fi
    code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' "${BASE_URL}/" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then ok "GET / returns 200"; else bad "GET / returns 200 (got: ${code:-none})"; fi
    headers=$(curl -skI --max-time 5 "${BASE_URL}/" 2>/dev/null || true)
    if grep -qi '^x-content-type-options: *nosniff' <<<"$headers"; then ok "security header X-Content-Type-Options present"; else bad "security header X-Content-Type-Options present"; fi
else
    skp "curl not available"
fi

section "Permissions"
if is_root; then
    if [[ "$(owner_of "${APP_HOME}")" == "root:${APP_USER}" ]]; then ok "${APP_HOME} is root:${APP_USER}"; else bad "${APP_HOME} is root:${APP_USER} (got $(owner_of "${APP_HOME}"))"; fi
    if sudo -n -u "${APP_USER}" test -w "${APP_HOME}" 2>/dev/null || su -s /bin/sh -c "test -w '${APP_HOME}'" "${APP_USER}" 2>/dev/null; then
        bad "service user can write to the code directory (it must not)"
    else
        ok "service user cannot write to the code directory"
    fi
    if su -s /bin/sh -c "test -w '${LOG_DIR}'" "${APP_USER}" 2>/dev/null; then
        ok "service user can write to ${LOG_DIR}"
    else
        bad "service user can write to ${LOG_DIR}"
    fi
    if [[ "$(mode_of "${CONF_DIR}/app.env")" == "640" && "$(owner_of "${CONF_DIR}/app.env")" == "root:${APP_USER}" ]]; then ok "${CONF_DIR}/app.env is root:${APP_USER} 0640"; else bad "${CONF_DIR}/app.env is root:${APP_USER} 0640"; fi
    if [[ "$(mode_of "${TLS_KEY}")" == "600" ]]; then ok "TLS private key is mode 0600"; else bad "TLS private key is mode 0600"; fi
    if grep -rqs 'SECRET_KEY=__GENERATED_BY_SETUP_SH__' "${CONF_DIR}/app.env"; then
        bad "app.env still holds the placeholder secret"
    else
        ok "app.env holds a generated secret (value not shown)"
    fi
else
    skp "permission checks need root (run with sudo)"
fi

section "Firewall and SSH"
if is_root; then
    if command -v ufw >/dev/null 2>&1; then
        ufw_out=$(ufw status verbose 2>/dev/null || true)
        if grep -q '^Status: active' <<<"$ufw_out"; then ok "ufw is active"; else bad "ufw is active"; fi
        if grep -qi 'deny (incoming)' <<<"$ufw_out"; then ok "ufw default: deny incoming"; else bad "ufw default: deny incoming"; fi
        for p in 22 80 443; do
            if grep -qE "^${p}/tcp +ALLOW IN" <<<"$ufw_out"; then ok "ufw allows ${p}/tcp"; else bad "ufw allows ${p}/tcp"; fi
        done
    else
        skp "ufw not installed"
    fi
    if command -v sshd >/dev/null 2>&1; then
        eff=$(sshd -T 2>/dev/null || true)
        if grep -qi '^passwordauthentication no' <<<"$eff"; then ok "sshd: PasswordAuthentication no"; else bad "sshd: PasswordAuthentication no"; fi
        if grep -qiE '^permitrootlogin (no|prohibit-password|without-password)' <<<"$eff"; then ok "sshd: root password login disabled"; else bad "sshd: root password login disabled"; fi
    else
        skp "sshd not installed"
    fi
else
    skp "firewall and sshd checks need root (run with sudo)"
fi

section "Monitoring"
if [[ -f "/etc/cron.d/${APP_NAME}-monitor" ]] || { is_root && [[ -x "${APP_HOME}/scripts/health_check.sh" ]]; }; then
    check "cron job /etc/cron.d/${APP_NAME}-monitor is installed" test -f "/etc/cron.d/${APP_NAME}-monitor"
    if is_root; then
        check "health_check.sh is installed and executable" test -x "${APP_HOME}/scripts/health_check.sh"
    else
        skp "health_check.sh check needs root (run with sudo)"
    fi
else
    skp "monitoring is not installed on this host"
fi

printf '\nResult: %d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
(( fail == 0 ))
