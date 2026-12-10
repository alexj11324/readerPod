# Serverless run-and-stop Cloudflare Container for open-source RSSHub (Layer 1 Author Discovery).
# Started on demand by `RssHubContainer` and stopped immediately post-request (`this.stop()`)
# so zero idle container compute is billed beyond the active fetch window.
FROM diygod/rsshub:latest

ENV NODE_ENV=production \
    PORT=1200 \
    LISTEN_INADDR_ANY=1 \
    CACHE_TYPE=memory \
    CACHE_EXPIRE=300 \
    REQUEST_TIMEOUT=12000 \
    DISALLOW_ROBOT=true

EXPOSE 1200
COPY adapter.mjs start.mjs /app/rsshub-adapter/

WORKDIR /app/rsshub-adapter
CMD ["node", "start.mjs"]

