# Architecture

![Architecture](img/architecture.png)

## Components

| Component | Runs as | Listens on | Purpose |
|-----------|---------|-----------|---------|
| ufw | kernel (netfilter) | - | default-deny firewall, allows 22, 80, 443 only |
| nginx | `www-data` workers (root master) | `0.0.0.0:80`, `0.0.0.0:443` | TLS termination, HTTP to HTTPS redirect, reverse proxy |
| gunicorn + Flask | `devopsapp` | `127.0.0.1:8000` | the application, managed by `devops-app.service` |
| sshd | root (privilege separation) | `:22` | administration, public-key login only |
| cron + `health_check.sh` | `devopsapp` | - | monitoring, writes `/var/log/devops-app/monitor.log` |

## Filesystem layout

| Path | Owner / mode | Content |
|------|--------------|---------|
| `/opt/devops-app/app` | `root:devopsapp` `0750` | application code (read-only for the service) |
| `/opt/devops-app/venv` | `root:devopsapp` `0750` | Python virtualenv with pinned dependencies |
| `/opt/devops-app/scripts` | `root:devopsapp` `0750` | operational scripts |
| `/etc/devops-app` | `root:devopsapp` `0750` | `app.conf`, `app.env` (both `0640`) |
| `/var/log/devops-app` | `devopsapp:devopsapp` `0750` | application and monitoring logs |
| `/etc/ssl/private/devops-app.key` | `root:root` `0600` | TLS private key |

The code directory is owned by root: if the application is ever compromised, the service user
cannot modify its own code. The only place it can write is its log directory
(`ReadWritePaths=` in the unit file).

## Design decisions

- **gunicorn behind nginx**: Flask's built-in server is not meant for production. nginx handles TLS,
  slow clients and static concerns; gunicorn handles Python workers.
- **Loopback only**: the app port is not reachable from outside even if the firewall were misconfigured.
- **systemd, not nohup/screen**: automatic restart (`Restart=on-failure`), start at boot, logs in the journal.
- **Config split**: non-secret settings in a reviewable file, secrets in a root-owned env file outside Git.
- **Self-signed certificate**: no public domain is required for the project. With a real domain,
  replace it using `certbot --nginx` (the nginx paths in `config/nginx/devops-app.conf` are the only change).
