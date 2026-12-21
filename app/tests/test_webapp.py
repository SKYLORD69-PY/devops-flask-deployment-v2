import os
import sys

import pytest

sys.path.insert(0, os.path.dirname(os.path.dirname(__file__)))
from webapp import create_app, load_settings  # noqa: E402


@pytest.fixture()
def conf(tmp_path):
    path = tmp_path / "app.conf"
    path.write_text("[app]\napp_name = From File\nenvironment = production\nbehind_proxy = true\n")
    return str(path)


def make_client(conf, **env):
    env.setdefault("SECRET_KEY", "test-secret")
    app = create_app(conf, environ=env)
    return app.test_client()


def test_health_returns_ok(conf):
    resp = make_client(conf).get("/health")
    assert resp.status_code == 200
    body = resp.get_json()
    assert body["status"] == "ok"
    assert body["app"] == "From File"


def test_index_page_renders(conf):
    resp = make_client(conf).get("/")
    assert resp.status_code == 200
    assert b"From File" in resp.data


def test_api_info_fields(conf):
    body = make_client(conf).get("/api/info").get_json()
    assert {"app", "version", "hostname", "python", "environment"} <= body.keys()


def test_unknown_route_is_404(conf):
    assert make_client(conf).get("/nope").status_code == 404


def test_env_overrides_config_file(conf):
    settings = load_settings(conf, {"SECRET_KEY": "x", "APP_NAME": "From Env"})
    assert settings["app_name"] == "From Env"


def test_config_file_overrides_defaults(conf):
    settings = load_settings(conf, {"SECRET_KEY": "x"})
    assert settings["app_name"] == "From File"
    assert settings["behind_proxy"] is True


def test_missing_config_file_uses_defaults(tmp_path):
    settings = load_settings(str(tmp_path / "missing.conf"), {})
    assert settings["app_name"] == "DevOps Demo App"


def test_production_requires_secret_key(conf):
    with pytest.raises(RuntimeError):
        load_settings(conf, {})  # conf sets environment=production, no SECRET_KEY


def test_unreadable_config_fails_fast(tmp_path):
    if os.geteuid() == 0:
        pytest.skip("root can read any file")
    path = tmp_path / "locked.conf"
    path.write_text("[app]\n")
    path.chmod(0o000)
    with pytest.raises(PermissionError):
        load_settings(str(path), {"SECRET_KEY": "x"})


def test_forwarded_headers_are_trusted_when_behind_proxy(conf):
    resp = make_client(conf).get("/api/info", headers={"X-Forwarded-For": "203.0.113.9", "X-Forwarded-Proto": "https"})
    body = resp.get_json()
    assert body["client_ip"] == "203.0.113.9"
    assert body["scheme"] == "https"


def test_index_shows_student_details_and_runtime_fields(conf):
    html = make_client(conf).get("/", headers={"X-Forwarded-For": "203.0.113.9"}).get_data(as_text=True)
    assert "Pranav Sachin Bagul" in html
    assert "Vijaybhoomi University" in html
    assert "DevOps 1 (STDE202)" in html
    assert "203.0.113.9" in html          # live X-Forwarded-For value
    assert "{{" not in html               # every template variable was rendered


def test_student_labels_can_be_overridden_by_environment(conf):
    html = make_client(conf, APP_STUDENT="Someone Else").get("/").get_data(as_text=True)
    assert "Someone Else" in html
