# Changelog

## v1.0 - 2026-12-21

First release: a complete, reproducible deployment of a Flask app on Ubuntu.

### Added
- Flask app with `/`, `/health` and `/api/info`; settings from config file and environment variables;
  card-style start page showing the live runtime values served through nginx
- `setup.sh`: idempotent provisioning (packages, service user, directories and permissions, virtualenv,
  secrets, self-signed TLS certificate, systemd unit, nginx reverse proxy)
- systemd unit with sandboxing options, restart on failure
- nginx TLS reverse proxy with HTTP to HTTPS redirect and security headers
- Monitoring: `health_check.sh` (disk, memory, CPU, `/health`), thresholds in `monitor.conf`, cron every minute, logrotate
- Security: SSH key-only login with lock-out safeguards, ufw allowing only 22, 80 and 443
- Troubleshooting drills (`break_and_fix.sh`), the read-only `verify_deployment.sh`, and written diagnosis for four
  failure scenarios plus a crash-recovery test
- Documentation: architecture, request journey, troubleshooting, merge conflict
