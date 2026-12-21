# Troubleshooting

## Method

1. **Reproduce** the problem from the client's point of view (`curl -v`, browser).
2. **Locate the layer**: what *kind* of failure is it? (table below)
3. **Read the evidence** at that layer: service status, logs, listening sockets, firewall rules.
4. **Form one hypothesis**, change one thing, test again.
5. **Verify** end to end and **write it down**.

### The failure signature tells you the layer

| What the client sees | Meaning | First commands |
|----------------------|---------|----------------|
| `Could not resolve host` | DNS | `dig <name>`, `cat /etc/resolv.conf` |
| connection **times out** (no answer) | packets dropped: firewall, routing, wrong IP | `sudo ufw status numbered`, `ping`, `traceroute` |
| connection **refused** (instant) | host reachable, nothing listens on that port | `sudo ss -tlnp`, `systemctl status nginx` |
| **502 Bad Gateway** | nginx works, the app behind it does not | `systemctl status devops-app`, `curl 127.0.0.1:8000/health`, nginx error log |
| **500** | the app answered with an error | `journalctl -u devops-app`, app logs |
| TLS error / certificate warning | TLS layer | `curl -vk`, `openssl s_client -connect host:443` |

Layered check from the server, bottom to top:

```bash
ip -br a                                   # 1. network up, which IP?
sudo ufw status verbose                    # 2. firewall policy
sudo ss -tlnp | grep -E ':(22|80|443|8000)\b'   # 3. who listens
systemctl status devops-app nginx          # 4. services
curl -s  http://127.0.0.1:8000/health      # 5. app directly (bypasses nginx)
curl -sk https://127.0.0.1/health          # 6. app through nginx
sudo tail -n 20 /var/log/nginx/devops-app.error.log
sudo journalctl -u devops-app -n 30 --no-pager
```

Comparing steps 5 and 6 splits the problem in half: if 5 works and 6 does not, the fault is in nginx
or the firewall; if 5 already fails, it is the app.

## Drills

`sudo ./scripts/break_and_fix.sh break <scenario>` creates the fault, `... fix <scenario>` repairs it.

### Scenario 1: the application service is stopped (`stop-service`)

| | |
|--|--|
| **Break** | `sudo systemctl stop devops-app` |
| **Symptom** | `curl -k https://localhost/health` returns `502 Bad Gateway` |
| **Diagnosis** | 1. `systemctl status devops-app` shows `inactive (dead)`. 2. `ss -tlnp` shows nginx on 80/443 but **nothing on 8000**. 3. `curl http://127.0.0.1:8000/health` fails with *connection refused*. 4. nginx error log (`/var/log/nginx/devops-app.error.log`): `connect() failed (111: Connection refused) while connecting to upstream ... upstream: "http://127.0.0.1:8000/health"`. The very first request after the stop can instead log `recv() failed (104: Connection reset by peer)`, because nginx still holds an idle keep-alive connection to the dead worker; the next request shows *refused*. |
| **Root cause** | nginx is healthy but its upstream (gunicorn) is not running. |
| **Fix** | `sudo systemctl start devops-app` |
| **Verify** | `curl -k https://localhost/health` returns `{"status":"ok",...}`; `systemctl status` shows `active (running)`. |
| **Lesson** | `Restart=on-failure` restarts crashes, not a deliberate `stop`. The monitor script logs `CRIT app ... unreachable/HTTP 502` for the whole outage. |

### Scenario 2: the firewall blocks HTTPS (`block-https`)

| | |
|--|--|
| **Break** | `sudo ufw delete allow 443/tcp` then `sudo ufw deny 443/tcp` (ufw refuses to insert a deny that matches an existing allow, so the allow must go first) |
| **Symptom** | From another machine: `curl -k -m 5 https://<server-ip>/health` hangs and ends with `Connection timed out`. On the server itself it still works because loopback traffic is always allowed. |
| **Diagnosis** | 1. *Timeout*, not *refused*: packets are dropped, nobody answered. 2. On the server `ss -tlnp` shows nginx **is** listening on 443, so it is not a service problem. 3. `sudo ufw status numbered` shows `443/tcp DENY IN` (and no `ALLOW` for 443). 4. `curl http://<server-ip>/` (port 80) still redirects, confirming a port-specific rule. |
| **Root cause** | A deny rule for 443/tcp replaced the allow rule, so the firewall drops that port. |
| **Fix** | `sudo ufw delete deny 443/tcp` then `sudo ufw allow 443/tcp comment HTTPS` |
| **Verify** | `sudo ufw status` lists 443 as ALLOW; the remote `curl` answers again. |
| **Lesson** | ufw matches rules by port and protocol: a duplicate-looking rule with a different action is silently skipped, so always re-check with `ufw status numbered` after a change. |

### Scenario 3: the app cannot read its configuration (`bad-perms`)

| | |
|--|--|
| **Break** | `sudo chown root:root /etc/devops-app/app.conf && sudo chmod 600 /etc/devops-app/app.conf` then restart the service |
| **Symptom** | `502` from nginx; `systemctl status devops-app` alternates between `activating (auto-restart)` and `failed` |
| **Diagnosis** | 1. `journalctl -u devops-app -n 30` shows `PermissionError: [Errno 13] Permission denied: '/etc/devops-app/app.conf'` followed by `Worker failed to boot` and `exit-code`. 2. `ls -l /etc/devops-app` shows `-rw------- root root`. 3. `sudo -u devopsapp cat /etc/devops-app/app.conf` reproduces the error. |
| **Root cause** | The file is not readable by the service user `devopsapp` (it must be `root:devopsapp 0640`). The app deliberately fails fast instead of running with wrong settings. |
| **Fix** | `sudo chown root:devopsapp /etc/devops-app/app.conf && sudo chmod 640 /etc/devops-app/app.conf && sudo systemctl reset-failed devops-app && sudo systemctl restart devops-app` |
| **Verify** | service `active (running)`, `/health` returns 200. |
| **Lesson** | `sudo -u <service user> <command>` is the quickest way to test "can the service user do this?". After repeated crashes systemd stops retrying (`StartLimitBurst=5`), hence `reset-failed`. |

### Scenario 4: nginx points to the wrong port (`wrong-port`)

| | |
|--|--|
| **Break** | change `server 127.0.0.1:8000;` to `:8001` in the nginx site and reload |
| **Symptom** | `502`, but `systemctl status devops-app` says `active (running)` |
| **Diagnosis** | `curl http://127.0.0.1:8000/health` works (the app is fine); the nginx error log names `upstream: "http://127.0.0.1:8001/..."`; `ss -tlnp` shows gunicorn on 8000 only. |
| **Root cause** | nginx upstream and gunicorn bind address disagree. |
| **Fix** | restore port 8000, `sudo nginx -t && sudo systemctl reload nginx` |
| **Lesson** | "service is running" is not the same as "service is reachable". Always test the path, not only the process. |

### Scenario 5: the application process crashes (crash recovery)

| | |
|--|--|
| **Break** | `sudo kill -9 "$(systemctl show devops-app -p MainPID --value)"` (SIGKILL = an abrupt crash) |
| **Before** | `systemctl show devops-app -p MainPID -p NRestarts` prints the current PID and `NRestarts=0` |
| **Symptom** | Requests during the 3 to 4 seconds of downtime get `502 Bad Gateway` from nginx; afterwards the app answers again without any human action. |
| **Diagnosis** | After `sleep 5`: `MainPID` is a different number, `NRestarts=1`, `ActiveState=active`, `curl -sk https://localhost/health` returns 200. `journalctl -u devops-app -n 15 --no-pager` shows `Main process exited, code=killed, status=9/KILL` followed by `Scheduled restart job`. |
| **Root cause / mechanism** | `config/devops-app.service` has `Restart=on-failure` and `RestartSec=3`: when the main process dies with a signal or a non-zero code, systemd waits 3 seconds and starts it again. `StartLimitBurst=5` within 60 seconds stops a crash loop (see `bad-perms`). |
| **Lesson** | A crash is restarted automatically, a deliberate `systemctl stop` is not (compare Scenario 1). Supervision by systemd is what makes the service self-healing. |

## Useful one-liners

```bash
sudo nginx -t                              # validate nginx config before reloading
sudo systemd-analyze verify /etc/systemd/system/devops-app.service
sudo sshd -t                               # validate sshd config before reloading
sudo journalctl -u devops-app -f           # follow the app log live
tail -f /var/log/devops-app/monitor.log    # follow the monitor
```
