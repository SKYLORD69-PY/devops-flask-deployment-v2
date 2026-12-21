# How an HTTP request travels to the app

Example: a browser opens `https://app.example.com/health`.

| # | Layer (TCP/IP model) | What happens | Where to see it |
|---|----------------------|--------------|-----------------|
| 1 | Application: DNS | The browser asks the configured resolver for the **A/AAAA record** of the name. The resolver walks root, `.com`, then the authoritative server and returns an IP address (cached for the record's TTL). | `dig app.example.com` |
| 2 | Internet: IP + routing | The client builds IP packets addressed to the server's IP. Routers forward them hop by hop using their routing tables. Inside the LAN the client first resolves the gateway's MAC with ARP. | `ping`, `traceroute` |
| 3 | Transport: TCP | A three-way handshake (`SYN`, `SYN/ACK`, `ACK`) opens a connection to **port 443**. The firewall (`ufw`) only lets 22, 80 and 443 through, everything else is dropped. | `ss -tn`, `ufw status` |
| 4 | Application: TLS | Client and nginx negotiate TLS 1.2/1.3: nginx sends its certificate, keys are agreed, the rest of the traffic is encrypted. | `curl -vk https://...` |
| 5 | Application: HTTP | The browser sends `GET /health HTTP/1.1` with `Host: app.example.com`. | `curl -v` |
| 6 | nginx | nginx matches the `server` block and `location /`, adds `X-Forwarded-For`, `X-Forwarded-Proto` and `Host`, and opens a **new** plain-HTTP connection to `127.0.0.1:8000`. | `/var/log/nginx/devops-app.access.log` |
| 7 | gunicorn + Flask | A gunicorn worker (user `devopsapp`) receives the request, Flask routes it to `health()`, which returns JSON with status 200. | `journalctl -u devops-app`, `access.log` |
| 8 | Back | The response travels the same way in reverse: Flask, gunicorn, nginx (adds security headers, encrypts), TCP segments, IP packets, browser. | |

## Key ideas

- **DNS** turns a name into an IP address. It is only needed to *find* the server, after that everything uses the IP.
- **IP** gets packets to the right machine, **TCP** gives a reliable ordered byte stream to the right *process* (port),
  **TLS** makes that stream private, **HTTP** is the request/response language on top.
- **Two TCP connections** exist per request: client to nginx (TLS) and nginx to gunicorn (plain HTTP on loopback).
  That is why a stopped app produces `502 Bad Gateway` from nginx instead of a connection error for the client.
- **Failure signatures differ by layer**: DNS failure (`Could not resolve host`), blocked by firewall (connection *times out*),
  nothing listening (connection *refused*), app down behind nginx (`502`), app error (`500`).
