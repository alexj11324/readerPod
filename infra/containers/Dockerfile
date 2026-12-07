# Cloudflare Containers Dockerfile for ReaderPod Django + Django Ninja API (ADR 0002 & 0004)
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    DJANGO_SETTINGS_MODULE=readerpod.settings \
    LOCAL_R2_DIR=/tmp/readerpod-r2

WORKDIR /app

RUN pip install --no-cache-dir uv gunicorn

COPY backend/pyproject.toml /app/pyproject.toml
RUN uv sync --no-dev --no-install-project

COPY backend/ /app/

EXPOSE 8000
CMD ["sh", "-c", "uv run python manage.py migrate --noinput && exec uv run --with gunicorn gunicorn readerpod.wsgi:application --bind 0.0.0.0:8000 --workers 2 --threads 4 --timeout 60"]
