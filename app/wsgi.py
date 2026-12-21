"""WSGI entry point: gunicorn starts the app with `gunicorn wsgi:app`."""
from webapp import create_app

app = create_app()
