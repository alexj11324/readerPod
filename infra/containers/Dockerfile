# Cloudflare Containers Dockerfile for ReaderPod Django + Django Ninja API (ADR 0002 & 0004)
ARG READERPOD_PYTHON_BASE=mirror.gcr.io/library/python@sha256:4a68d3169325c47e1bafbb86425220f03fbdff6f079a419e8d39407183288217
FROM ${READERPOD_PYTHON_BASE}

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    DJANGO_SETTINGS_MODULE=readerpod.settings \
    LOCAL_R2_DIR=/tmp/readerpod-r2

WORKDIR /app

ARG READERPOD_UV_VERSION=0.10.9
RUN if [ -n "$READERPOD_UV_VERSION" ]; then pip install --no-cache-dir "uv==$READERPOD_UV_VERSION"; else pip install --no-cache-dir uv; fi

COPY backend/pyproject.toml backend/uv.lock /app/
RUN uv sync --compile-bytecode --frozen --no-dev --no-install-project

COPY backend/ /app/
RUN .venv/bin/python -m compileall -q apps readerpod
# The protected image build supplies this immutable source revision. Default builds
# still work, but an unbound image can never pass the release probe.
ARG READERPOD_SOURCE_REVISION=""
RUN printf '%s\n' "${READERPOD_SOURCE_REVISION}" > /app/.readerpod-source-revision
LABEL org.opencontainers.image.revision="${READERPOD_SOURCE_REVISION}"
# Generated once by protected CI before building, then recorded with the pushed
# immutable image digest. This is an artifact identity, not a self-hashing OCI digest.
ARG READERPOD_ARTIFACT_ID=""
RUN printf '%s\n' "${READERPOD_ARTIFACT_ID}" > /app/.readerpod-artifact-id
LABEL org.readerpod.artifact-id="${READERPOD_ARTIFACT_ID}"
COPY infra/containers/entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

EXPOSE 8000
CMD ["/app/entrypoint.sh"]
