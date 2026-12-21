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
git clone https://github.com/SKYLORD69-PY/devops-flask-deployment.git
cd devops-flask-deployment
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

## Further reading

- [Architecture](docs/architecture.md)
- [How an HTTP request travels to the app](docs/request-journey.md)
