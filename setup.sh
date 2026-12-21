#!/usr/bin/env bash
#
# setup.sh - reproduce the whole server setup on a fresh Ubuntu 22.04 / 24.04 machine.
#
#   sudo ./setup.sh [--domain NAME]
#
# What it does (safe to re-run, every step is idempotent):
#   1. installs packages            5. installs config files + secrets
#   2. creates the service user     6. creates a self-signed TLS certificate
#   3. creates directories + perms  7. installs and starts the systemd service
#   4. deploys the app (venv)       8. configures nginx as reverse proxy
#
# Run it from inside a checkout of the repository.

set -Eeuo pipefail

# ----------------------------------------------------------------------------
# Settings (edit here, nothing else in the script is hard-coded)
# ----------------------------------------------------------------------------
readonly APP_NAME="devops-app"
readonly APP_USER="devopsapp"
readonly APP_GROUP="devopsapp"
readonly APP_HOME="/opt/devops-app"
readonly CONF_DIR="/etc/devops-app"
readonly LOG_DIR="/var/log/devops-app"
readonly TLS_CERT="/etc/ssl/certs/devops-app.crt"
readonly TLS_KEY="/etc/ssl/private/devops-app.key"
readonly SETUP_LOG="/var/log/devops-app-setup.log"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_DIR
DOMAIN=""
SKIP_FIREWALL=0
SKIP_SSH=0
ADMIN_USER=""

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
log()  { printf '%s [setup] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '%s [setup] WARNING: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { printf '%s [setup] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; exit 1; }

on_error() {
    local line="$1" cmd="$2"
    die "command failed at line ${line}: ${cmd} (full log: ${SETUP_LOG})"
}
trap 'on_error "${LINENO}" "${BASH_COMMAND}"' ERR

usage() {
    cat <<EOF
Usage: sudo ./setup.sh [options]

Options:
  --domain NAME   host name used in the TLS certificate (default: this machine's hostname)
  --skip-firewall do not touch the firewall
  --skip-ssh      do not harden sshd
  --admin-user U  user whose SSH key must exist before password login is disabled
                  (default: the user who ran sudo)
  -h, --help      show this help
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --domain)  [[ $# -ge 2 ]] || die "--domain needs a value"; DOMAIN="$2"; shift 2 ;;
            --skip-firewall) SKIP_FIREWALL=1; shift ;;
            --skip-ssh)      SKIP_SSH=1; shift ;;
            --admin-user)    [[ $# -ge 2 ]] || die "--admin-user needs a value"; ADMIN_USER="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *)         usage >&2; die "unknown option: $1" ;;
        esac
    done
    if [[ -z "$DOMAIN" ]]; then
        DOMAIN="$(hostname -f 2>/dev/null || hostname)"
    fi
}

# ----------------------------------------------------------------------------
# Steps
# ----------------------------------------------------------------------------
preflight() {
    [[ $EUID -eq 0 ]] || die "run as root: sudo ./setup.sh"
    command -v apt-get >/dev/null || die "apt-get not found - this script targets Ubuntu/Debian"

    mkdir -p "$(dirname "$SETUP_LOG")"
    exec > >(tee -a "$SETUP_LOG") 2>&1

    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        case "${ID:-}-${VERSION_ID:-}" in
            ubuntu-22.04|ubuntu-24.04) log "detected ${PRETTY_NAME}" ;;
            *) warn "tested on Ubuntu 22.04/24.04 only; detected ${PRETTY_NAME:-unknown}" ;;
        esac
    fi

    local required=(app/webapp.py app/wsgi.py app/requirements.txt config/app.conf config/app.env.example
                    config/devops-app.service config/nginx/devops-app.conf config/logrotate/devops-app
                    config/ssh/00-devops-hardening.conf
                    scripts/health_check.sh config/monitor.conf config/cron/devops-app-monitor)
    for f in "${required[@]}"; do
        [[ -f "${REPO_DIR}/${f}" ]] || die "missing ${f} - run setup.sh from a full checkout of the repository"
    done
    log "preflight OK (repo: ${REPO_DIR}, domain: ${DOMAIN})"
}

install_packages() {
    log "installing packages"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq nginx python3 python3-venv python3-pip openssl curl rsync \
        cron logrotate dnsutils iputils-ping iproute2 ca-certificates >/dev/null
}

create_service_user() {
    if id "$APP_USER" >/dev/null 2>&1; then
        log "service user ${APP_USER} already exists"
    else
        log "creating system user ${APP_USER} (no login shell, no password)"
        useradd --system --user-group --home-dir "$APP_HOME" --no-create-home \
                --shell /usr/sbin/nologin "$APP_USER"
    fi
}

create_directories() {
    log "creating directory structure"
    install -d -o root -g "$APP_GROUP" -m 0750 "$APP_HOME" "$APP_HOME/app" "$APP_HOME/scripts"
    install -d -o root -g "$APP_GROUP" -m 0750 "$CONF_DIR"
    install -d -o "$APP_USER" -g "$APP_GROUP" -m 0750 "$LOG_DIR"
}

deploy_application() {
    log "deploying application to ${APP_HOME}/app"
    rsync -a --delete --exclude tests --exclude __pycache__ --exclude '*.pyc' \
        "${REPO_DIR}/app/" "${APP_HOME}/app/"

    if [[ ! -x "${APP_HOME}/venv/bin/python" ]]; then
        log "creating virtualenv"
        python3 -m venv "${APP_HOME}/venv"
    fi
    "${APP_HOME}/venv/bin/pip" install --quiet --disable-pip-version-check \
        -r "${APP_HOME}/app/requirements.txt"

    # code is owned by root and only readable by the service user (cannot be modified by it)
    chown -R root:"$APP_GROUP" "$APP_HOME"
    chmod -R u=rwX,g=rX,o= "$APP_HOME"
}

install_configuration() {
    log "installing configuration into ${CONF_DIR}"
    install -o root -g "$APP_GROUP" -m 0640 "${REPO_DIR}/config/app.conf" "${CONF_DIR}/app.conf"

    if [[ -f "${CONF_DIR}/app.env" ]]; then
        log "keeping existing ${CONF_DIR}/app.env (contains the generated SECRET_KEY)"
    else
        log "creating ${CONF_DIR}/app.env with a freshly generated SECRET_KEY"
        local key tmp
        key="$(openssl rand -hex 32)"
        tmp="$(mktemp)"
        sed "s/__GENERATED_BY_SETUP_SH__/${key}/" "${REPO_DIR}/config/app.env.example" > "$tmp"
        install -o root -g "$APP_GROUP" -m 0640 "$tmp" "${CONF_DIR}/app.env"
        rm -f "$tmp"
    fi

    install -m 0644 "${REPO_DIR}/config/logrotate/devops-app" /etc/logrotate.d/devops-app
}

setup_tls_certificate() {
    if [[ -f "$TLS_CERT" && -f "$TLS_KEY" ]]; then
        log "TLS certificate already present, keeping it"
        return
    fi
    log "creating self-signed TLS certificate for ${DOMAIN} (365 days)"
    local san="DNS:${DOMAIN},DNS:localhost,IP:127.0.0.1" ip
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')" || true
    [[ -n "$ip" ]] && san+=",IP:${ip}"
    install -d -m 0710 -o root -g root "$(dirname "$TLS_KEY")" 2>/dev/null || true
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
        -keyout "$TLS_KEY" -out "$TLS_CERT" \
        -subj "/CN=${DOMAIN}" -addext "subjectAltName=${san}" 2>/dev/null
    chmod 0600 "$TLS_KEY"
    chmod 0644 "$TLS_CERT"
}

install_systemd_service() {
    log "installing systemd unit ${APP_NAME}.service"
    install -m 0644 "${REPO_DIR}/config/devops-app.service" "/etc/systemd/system/${APP_NAME}.service"
    systemctl daemon-reload
    systemctl enable "${APP_NAME}.service" >/dev/null
    systemctl restart "${APP_NAME}.service"
}

configure_nginx() {
    log "configuring nginx reverse proxy"
    install -m 0644 "${REPO_DIR}/config/nginx/devops-app.conf" "/etc/nginx/sites-available/${APP_NAME}"
    if [[ ! -e /proc/net/if_inet6 ]]; then
        warn "IPv6 is disabled on this host - removing the IPv6 listen lines from the nginx site"
        sed -i '/listen \[::\]/d' "/etc/nginx/sites-available/${APP_NAME}"
    fi
    ln -sfn "/etc/nginx/sites-available/${APP_NAME}" "/etc/nginx/sites-enabled/${APP_NAME}"
    rm -f /etc/nginx/sites-enabled/default
    nginx -t
    systemctl enable nginx >/dev/null
    systemctl restart nginx
}

install_monitoring() {
    log "installing health monitoring (health_check.sh + cron job)"
    install -o root -g "$APP_GROUP" -m 0750 "${REPO_DIR}/scripts/health_check.sh" "${APP_HOME}/scripts/health_check.sh"
    install -o root -g "$APP_GROUP" -m 0640 "${REPO_DIR}/config/monitor.conf" "${CONF_DIR}/monitor.conf"
    install -o root -g root -m 0644 "${REPO_DIR}/config/cron/devops-app-monitor" /etc/cron.d/devops-app-monitor
    # pre-create the log so it belongs to the service user even if root runs the script first
    touch "${LOG_DIR}/monitor.log"
    chown "$APP_USER":"$APP_GROUP" "${LOG_DIR}/monitor.log"
    chmod 0640 "${LOG_DIR}/monitor.log"
    systemctl enable --now cron >/dev/null 2>&1 || warn "could not enable the cron service - monitoring will not run"
}

configure_firewall() {
    if [[ $SKIP_FIREWALL -eq 1 ]]; then
        log "skipping firewall configuration (--skip-firewall)"
        return
    fi
    command -v ufw >/dev/null 2>&1 || apt-get install -y -qq ufw >/dev/null

    local ssh_port
    ssh_port="$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }')" || true
    ssh_port="${ssh_port:-22}"

    log "configuring ufw: deny incoming, allow ${ssh_port}/tcp (SSH), 80/tcp (HTTP), 443/tcp (HTTPS)"
    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    # SSH is allowed BEFORE the firewall is enabled, otherwise the current session would be cut off
    ufw allow "${ssh_port}/tcp" comment 'SSH' >/dev/null
    ufw allow 80/tcp comment 'HTTP' >/dev/null
    ufw allow 443/tcp comment 'HTTPS' >/dev/null
    ufw --force enable >/dev/null
    ufw status verbose
}

harden_ssh() {
    if [[ $SKIP_SSH -eq 1 ]]; then
        log "skipping SSH hardening (--skip-ssh)"
        return
    fi
    command -v sshd >/dev/null 2>&1 || apt-get install -y -qq openssh-server >/dev/null

    # Safety first: never disable password login unless the admin can still get in with a key.
    local admin home keys dropin backup=""
    admin="${ADMIN_USER:-${SUDO_USER:-root}}"
    home="$(getent passwd "$admin" | cut -d: -f6)"
    [[ -n "$home" ]] || die "admin user '${admin}' does not exist (use --admin-user)"
    keys="${home}/.ssh/authorized_keys"
    if ! grep -Eqs '^(ssh-|ecdsa-|sk-)' "$keys"; then
        warn "no SSH public key found in ${keys}"
        warn "NOT hardening sshd: disabling passwords now would lock you out."
        warn "Add a key (ssh-copy-id ${admin}@<server>), then run: sudo ./setup.sh --admin-user ${admin}"
        return
    fi
    if ! grep -Eqs '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config; then
        warn "/etc/ssh/sshd_config does not include sshd_config.d/*.conf - skipping SSH hardening"
        return
    fi

    dropin="/etc/ssh/sshd_config.d/00-devops-hardening.conf"
    if [[ -f "$dropin" ]]; then backup="$(mktemp)"; cp -p "$dropin" "$backup"; fi
    install -d -m 0755 /etc/ssh/sshd_config.d /run/sshd
    install -m 0644 "${REPO_DIR}/config/ssh/00-devops-hardening.conf" "$dropin"
    if [[ "$admin" == "root" ]]; then
        # only root has a key here: keep key-based root login so we do not lock ourselves out
        sed -i 's/^PermitRootLogin .*/PermitRootLogin prohibit-password/' "$dropin"
    fi

    if ! sshd -t; then
        if [[ -n "$backup" ]]; then cp -p "$backup" "$dropin"; else rm -f "$dropin"; fi
        die "sshd rejected the new configuration - rolled back, SSH left unchanged"
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd

    local effective
    effective="$(sshd -T 2>/dev/null | awk '$1 == "passwordauthentication" { print $2 }')"
    if [[ "$effective" == "no" ]]; then
        log "SSH hardened: key-only login for ${admin} (PasswordAuthentication no)"
    else
        warn "effective PasswordAuthentication is '${effective}' - another file in sshd_config.d overrides ${dropin}"
    fi
    warn "keep this session open and test a NEW ssh login from another terminal before logging out"
}

verify_deployment() {
    log "verifying deployment"
    local i
    for i in $(seq 1 15); do
        if curl -fsS --max-time 3 http://127.0.0.1:8000/health >/dev/null 2>&1; then
            break
        fi
        sleep 1
        if [[ $i -eq 15 ]]; then
            die "app did not answer on 127.0.0.1:8000 - check: journalctl -u ${APP_NAME} -n 50 --no-pager"
        fi
    done
    log "app answers on 127.0.0.1:8000"
    curl -fsSk --max-time 5 https://127.0.0.1/health >/dev/null \
        || die "nginx did not proxy /health - check: tail /var/log/nginx/devops-app.error.log"
    log "nginx proxies https://127.0.0.1/health to the app"
}

print_summary() {
    local ip
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
    cat <<EOF

==================================================================
 Setup finished.
   App URL (self-signed cert):  https://${ip:-<server-ip>}/
   Health endpoint:             https://${ip:-<server-ip>}/health
   Service status:              systemctl status ${APP_NAME}
   Setup log:                   ${SETUP_LOG}
==================================================================
EOF
}

main() {
    parse_args "$@"
    preflight
    install_packages
    create_service_user
    create_directories
    deploy_application
    install_configuration
    setup_tls_certificate
    install_systemd_service
    configure_nginx
    install_monitoring
    configure_firewall
    harden_ssh
    verify_deployment
    print_summary
}

main "$@"
