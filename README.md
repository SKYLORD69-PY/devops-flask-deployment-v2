# DevOps Flask Deployment

A small Flask web app deployed the way it would be in production: a dedicated service user,
a managed `systemd` service, nginx as a TLS reverse proxy, configuration kept out of the code,
and everything reproducible from this repository with one script.

Project for **DevOps 1 (STDE202)**, Vijaybhoomi School of Science and Technology.

## Architecture

![Architecture](docs/img/architecture.png)

```
client --DNS--> IP --:443--> [ufw] --> nginx (TLS, reverse proxy) --> gunicorn 127.0.0.1:8000 --> Flask app
                                            ^ config: /etc/devops-app/app.conf + app.env (systemd EnvironmentFile)
```

Only nginx is reachable from outside. The app listens on the loopback interface only and runs as the
unprivileged `devopsapp` user. Details: [docs/architecture.md](docs/architecture.md).

## Repository layout

```
.
├── setup.sh                  # reproduces the whole server setup on a fresh machine
├── app/                      # Flask application, requirements, tests
├── config/
│   ├── app.conf              # non-secret settings (INI)
│   ├── app.env.example       # environment / secrets template
│   ├── devops-app.service    # systemd unit
│   ├── nginx/devops-app.conf # reverse proxy + TLS
│   └── logrotate/devops-app
├── scripts/                  # operational scripts
└── docs/                     # architecture, request journey and other documentation
```

## Quick start

Requirements: a fresh **Ubuntu 22.04 or 24.04** machine (VM or physical host) and a user with `sudo`.
Tested on Ubuntu 24.04 running on a physical laptop.

```bash
sudo apt-get update && sudo apt-get install -y git
git clone https://github.com/SKYLORD69-PY/devops-flask-deployment-v2.git
cd devops-flask-deployment-v2
sudo ./setup.sh                 # optional: --domain app.example.com
```

**Before you run it:** copy your SSH public key to the server (`ssh-copy-id <user>@<server-ip>`).
`setup.sh` only disables password login when the admin user already has a key, so you cannot lock
yourself out. Useful flags: `--skip-ssh`, `--skip-firewall`, `--admin-user NAME`.

`setup.sh` is idempotent: running it again updates the deployment and keeps the generated secrets.
Its output is also written to `/var/log/devops-app-setup.log`.

## Configuration

Nothing is hard-coded in the application. Settings are resolved in this order:
**environment variable > `/etc/devops-app/app.conf` > built-in default**.

| Where | File | Holds | Mode |
|-------|------|-------|------|
| Config file | `/etc/devops-app/app.conf` | app name, greeting, student/university/course labels, log level, proxy trust | `0640 root:devopsapp` |
| Environment | `/etc/devops-app/app.env` | `SECRET_KEY`, gunicorn bind/workers/timeout | `0640 root:devopsapp` |

`app.env` is created by `setup.sh` with a random `SECRET_KEY` and is never committed (see `.gitignore`).

## Verify the deployment

```bash
systemctl status devops-app                 # service is active (running)
curl -I  http://localhost/                  # 301 redirect to HTTPS
curl -k  https://localhost/health           # {"status":"ok", ...}
sudo ss -tlnp | grep -E ':(80|443|8000)\b'  # who listens where
```

## What is implemented

- Dedicated `devopsapp` system user, directory layout and least-privilege file permissions
- App run by `systemd` (gunicorn), restarted on failure, sandboxed with systemd hardening options
- nginx reverse proxy with HTTP to HTTPS redirect, TLS 1.2/1.3 and security headers
- Configuration via INI file and environment variables, secrets generated at install time
- Idempotent `setup.sh` with error handling and a setup log
- Monitoring: cron runs `health_check.sh` every minute (disk, memory, CPU, `/health`) with timestamped WARN/CRIT logging
- Hardening: SSH key-only login (password and root login disabled) and a `ufw` firewall that allows only 22, 80 and 443

## Git workflow

`main` is protected by convention: every feature is developed on a `feature/*` branch and merged
through a pull request. Releases are annotated tags (`v1.0`).

## Monitoring

`scripts/health_check.sh` is installed to `/opt/devops-app/scripts/` and run by cron every minute as
`devopsapp` (`/etc/cron.d/devops-app-monitor`). It checks disk (`/`), memory and CPU against the thresholds in
`/etc/devops-app/monitor.conf` (defaults: WARN 80 %, CRIT 90 %) and calls `/health` through nginx, so one probe
covers TLS, the proxy and the app. Every line in `/var/log/devops-app/monitor.log` has an ISO 8601 timestamp and
a level (`INFO`, `WARN`, `CRIT`).

| Exit code | Meaning |
|-----------|---------|
| 0 | everything OK |
| 1 | at least one WARN |
| 2 | at least one CRIT, or the app is down |
| 3 | usage or configuration error |

```bash
sudo -u devopsapp /opt/devops-app/scripts/health_check.sh                 # run once, print and log
sudo -u devopsapp env DISK_WARN=1 MEM_WARN=1 /opt/devops-app/scripts/health_check.sh   # force WARN lines for a demo
tail -n 20 /var/log/devops-app/monitor.log
```

Thresholds are validated before any check runs, `flock` prevents overlapping runs, `curl --max-time` bounds a hanging
app, and the log is rotated weekly by logrotate.

## Security and hardening

- **SSH key-only login.** `config/ssh/00-devops-hardening.conf` sets `PasswordAuthentication no`,
  `PermitRootLogin no` and a few more limits. The file is named `00-` because sshd uses the **first** value it
  reads, and cloud images ship `50-cloud-init.conf` with `PasswordAuthentication yes`.
- **Lock-out safeguards in `setup.sh`.** Password login is only disabled if the admin user already has a key in
  `~/.ssh/authorized_keys`; the new file is checked with `sshd -t` and removed again on error; the effective value is
  read back with `sshd -T`. Always test a second SSH session before closing the first.
- **Firewall.** `ufw` denies all incoming traffic, allows outgoing, and opens only 22/tcp (added before `ufw enable`),
  80/tcp and 443/tcp. gunicorn listens on `127.0.0.1:8000` and is never exposed.

```bash
sudo sshd -T | grep -E '^(passwordauthentication|permitrootlogin|pubkeyauthentication) '
sudo ufw status verbose
sudo ss -tlnp | grep -E ':(22|80|443|8000)\b'
```

## Troubleshooting drills and verification

- `sudo ./scripts/break_and_fix.sh break|fix|status <scenario>` creates and repairs four faults:
  `stop-service`, `block-https`, `bad-perms`, `wrong-port`.
- `sudo ./scripts/verify_deployment.sh` is a read-only acceptance check of the finished deployment.
- Method, expected symptoms, diagnosis and the crash-recovery test are written up in
  [docs/troubleshooting.md](docs/troubleshooting.md).

## Further reading

- [Architecture](docs/architecture.md)
- [How an HTTP request travels to the app](docs/request-journey.md)
- [Troubleshooting method, drills and crash-recovery test](docs/troubleshooting.md)
- The documented [merge conflict](docs/merge-conflict.md)
- [Changelog](CHANGELOG.md)
