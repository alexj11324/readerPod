import os
from pathlib import Path

import dj_database_url

BASE_DIR = Path(__file__).resolve().parent.parent

SECRET_KEY = os.environ.get("DJANGO_SECRET_KEY", "dev-insecure-readerpod-secret-key-change-me")
DEBUG = os.environ.get("DJANGO_DEBUG", "true").lower() == "true"
ALLOWED_HOSTS = [h.strip() for h in os.environ.get("DJANGO_ALLOWED_HOSTS", "*").split(",") if h.strip()]

INSTALLED_APPS = [
    "django.contrib.admin",
    "django.contrib.auth",
    "django.contrib.contenttypes",
    "django.contrib.sessions",
    "django.contrib.messages",
    "django.contrib.staticfiles",
    "apps.accounts",
    "apps.extraction",
    "apps.library",
    "apps.ingestion",
    "apps.discovery",
    "apps.translation",
    "apps.audio",
    "apps.ai_companion",
    "apps.sync",
    "apps.extended",
]

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.csrf.CsrfViewMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
]

POSTHOG_PROJECT_TOKEN = os.environ.get("POSTHOG_PROJECT_TOKEN", "")
POSTHOG_HOST = os.environ.get("POSTHOG_HOST", "https://us.i.posthog.com")
if POSTHOG_PROJECT_TOKEN:
    MIDDLEWARE.append("posthog.integrations.django.PosthogContextMiddleware")

ROOT_URLCONF = "readerpod.urls"

TEMPLATES = [
    {
        "BACKEND": "django.template.backends.django.DjangoTemplates",
        "DIRS": [],
        "APP_DIRS": True,
        "OPTIONS": {
            "context_processors": [
                "django.template.context_processors.debug",
                "django.template.context_processors.request",
                "django.contrib.auth.context_processors.auth",
                "django.contrib.messages.context_processors.messages",
            ],
        },
    },
]

WSGI_APPLICATION = "readerpod.wsgi.application"
ASGI_APPLICATION = "readerpod.asgi.application"

# PlanetScale for Postgres via DATABASE_URL (ADR 0004); local SQLite fallback for offline tests
DATABASE_URL = os.environ.get("DATABASE_URL", "")
if DATABASE_URL:
    is_sqlite = DATABASE_URL.startswith("sqlite:")
    DATABASES = {
        "default": dj_database_url.parse(
            DATABASE_URL,
            conn_max_age=0 if is_sqlite else 60,
            ssl_require=not is_sqlite,
        ),
    }
else:
    DATABASES = {
        "default": {
            "ENGINE": "django.db.backends.sqlite3",
            "NAME": BASE_DIR / "db.sqlite3",
        }
    }

LANGUAGE_CODE = "en-us"
TIME_ZONE = "UTC"
USE_I18N = True
USE_TZ = True
STATIC_URL = "static/"
DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"

# Clerk Auth (ADR 0003)
CLERK_JWKS_URL = os.environ.get("CLERK_JWKS_URL", "")
CLERK_ISSUER = os.environ.get("CLERK_ISSUER", "")
CLERK_AUDIENCE = os.environ.get("CLERK_AUDIENCE", "")

# Cloudflare R2 / AI Gateway / Email Sending (ADR 0002 & 0004)
CLOUDFLARE_R2_ENDPOINT = os.environ.get("CLOUDFLARE_R2_ENDPOINT", "")
CLOUDFLARE_R2_BUCKET = os.environ.get("CLOUDFLARE_R2_BUCKET", "readerpod-content")
CLOUDFLARE_R2_ACCESS_KEY_ID = os.environ.get("CLOUDFLARE_R2_ACCESS_KEY_ID", "")
CLOUDFLARE_R2_SECRET_ACCESS_KEY = os.environ.get("CLOUDFLARE_R2_SECRET_ACCESS_KEY", "")
CLOUDFLARE_AI_GATEWAY_COMPAT_URL = os.environ.get("CLOUDFLARE_AI_GATEWAY_COMPAT_URL", "")
CLOUDFLARE_AI_GATEWAY_TOKEN = os.environ.get("CLOUDFLARE_AI_GATEWAY_TOKEN", "")
CF_AI_GATEWAY_ACCOUNT_ID = os.environ.get("CF_AI_GATEWAY_ACCOUNT_ID", "")
CF_AI_GATEWAY_ID = os.environ.get("CF_AI_GATEWAY_ID", "")
CF_AIG_TOKEN = os.environ.get("CF_AIG_TOKEN", CLOUDFLARE_AI_GATEWAY_TOKEN)
CF_AIG_BYOK_ALIAS = os.environ.get("CF_AIG_BYOK_ALIAS", "")
CF_AIG_FIRECRAWL_PROVIDER = os.environ.get("CF_AIG_FIRECRAWL_PROVIDER", "")
AI_GATEWAY_MODEL = os.environ.get(
    "AI_GATEWAY_MODEL",
    os.environ.get("CLOUDFLARE_AI_GATEWAY_MODEL", "google-ai-studio/gemini-2.5-flash"),
)
AI_PROVIDER_API_KEY = os.environ.get("AI_PROVIDER_API_KEY", "")

# Content Acquisition (ADR 0005 & ADR 0020)
FIRECRAWL_API_KEY = os.environ.get("FIRECRAWL_API_KEY", "")
RSSHUB_BASE_URL = os.environ.get("RSSHUB_BASE_URL", "")

# Markdown-First Content Architecture (Expand-Contract rollout & instant rollback flags)
CONTENT_READ_PREFER_MARKDOWN = (
    os.environ.get("CONTENT_READ_PREFER_MARKDOWN", "true").strip().lower() == "true"
)
CONTENT_WRITE_MARKDOWN = (
    os.environ.get("CONTENT_WRITE_MARKDOWN", "true").strip().lower() == "true"
)
