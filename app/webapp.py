"""Demo web app for the STDE202 DevOps project.

Settings are never hard-coded. They are resolved in this order
(highest priority first):

1. environment variables   (APP_NAME, APP_ENV, APP_GREETING, APP_STUDENT, APP_UNIVERSITY,
   APP_COURSE, APP_LOG_LEVEL, APP_BEHIND_PROXY, SECRET_KEY)
2. the INI config file     (/etc/devops-app/app.conf, override with APP_CONFIG_FILE)
3. built-in safe defaults

Secrets (SECRET_KEY) are only ever read from the environment.
"""
from __future__ import annotations

import configparser
import logging
import os
import platform
import secrets
import socket
import time
from datetime import datetime, timezone
from pathlib import Path

from flask import Flask, jsonify, render_template, request
from werkzeug.middleware.proxy_fix import ProxyFix

DEFAULT_CONFIG_PATH = "/etc/devops-app/app.conf"

DEFAULTS = {
    "app_name": "DevOps Demo App",
    "environment": "development",
    "greeting": "Hello from the DevOps project",
    "log_level": "INFO",
    "behind_proxy": "false",
    "student": "Pranav Sachin Bagul",
    "university": "Vijaybhoomi University",
    "course": "DevOps 1 (STDE202)",
}

# setting name -> environment variable that overrides it
ENV_OVERRIDES = {
    "app_name": "APP_NAME",
    "environment": "APP_ENV",
    "greeting": "APP_GREETING",
    "log_level": "APP_LOG_LEVEL",
    "behind_proxy": "APP_BEHIND_PROXY",
    "student": "APP_STUDENT",
    "university": "APP_UNIVERSITY",
    "course": "APP_COURSE",
}

_VERSION_FILE = Path(__file__).with_name("VERSION")
_STARTED_AT = time.time()

log = logging.getLogger("devops-app")


def read_version() -> str:
    try:
        return _VERSION_FILE.read_text(encoding="utf-8").strip()
    except OSError:
        return "unknown"


def load_settings(config_path: str | None = None, environ: dict | None = None) -> dict:
    """Return the merged settings dict (see module docstring for precedence)."""
    env = os.environ if environ is None else environ
    path = Path(config_path or env.get("APP_CONFIG_FILE", DEFAULT_CONFIG_PATH))

    settings: dict = dict(DEFAULTS)
    parser = configparser.ConfigParser()
    try:
        with path.open(encoding="utf-8") as handle:
            parser.read_file(handle)
    except FileNotFoundError:
        log.warning("config file %s not found, using defaults and environment", path)
    # PermissionError (or any other OSError) is deliberately NOT caught:
    # a config file that exists but cannot be read must stop the service
    # (fail fast) instead of silently running with the wrong settings.

    if parser.has_section("app"):
        settings.update({k: v for k, v in parser["app"].items() if k in DEFAULTS})

    for key, var in ENV_OVERRIDES.items():
        if env.get(var):
            settings[key] = env[var]

    settings["behind_proxy"] = str(settings["behind_proxy"]).strip().lower() in {"1", "true", "yes", "on"}
    settings["log_level"] = str(settings["log_level"]).upper()

    secret = env.get("SECRET_KEY", "")
    if not secret:
        if settings["environment"].lower() == "production":
            raise RuntimeError("SECRET_KEY must be set (via /etc/devops-app/app.env) in production")
        secret = secrets.token_hex(16)  # throw-away key for development and tests
    settings["secret_key"] = secret
    return settings


def create_app(config_path: str | None = None, environ: dict | None = None) -> Flask:
    settings = load_settings(config_path, environ)
    logging.basicConfig(
        level=getattr(logging, settings["log_level"], logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    app = Flask(__name__)
    app.config["SECRET_KEY"] = settings["secret_key"]
    app.config["APP_SETTINGS"] = {k: v for k, v in settings.items() if k != "secret_key"}
    if settings["behind_proxy"]:
        # trust exactly one proxy hop (nginx) for X-Forwarded-* headers
        app.wsgi_app = ProxyFix(app.wsgi_app, x_for=1, x_proto=1, x_host=1)

    version = read_version()
    hostname = socket.gethostname()

    def uptime() -> int:
        return int(time.time() - _STARTED_AT)

    @app.after_request
    def no_cache(response):
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.get("/")
    def index():
        return render_template(
            "index.html",
            name=settings["app_name"],
            greeting=settings["greeting"],
            student=settings["student"],
            university=settings["university"],
            course=settings["course"],
            environment=settings["environment"],
            version=version,
            hostname=hostname,
            uptime=uptime(),
            client_ip=request.remote_addr,
            scheme=request.scheme,
            host=request.host,
            forwarded_for=request.headers.get("X-Forwarded-For", "-"),
        )

    @app.get("/health")
    def health():
        return jsonify(status="ok", app=settings["app_name"], version=version, uptime_seconds=uptime())

    @app.get("/api/info")
    def info():
        return jsonify(
            app=settings["app_name"],
            version=version,
            environment=settings["environment"],
            hostname=hostname,
            python=platform.python_version(),
            server_time_utc=datetime.now(timezone.utc).isoformat(timespec="seconds"),
            client_ip=request.remote_addr,
            scheme=request.scheme,
        )

    return app
