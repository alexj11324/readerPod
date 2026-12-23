# #1015 Web membership
- `GET /billing/checkout` (production) and `GET /billing/sandbox-checkout` (staging) require the same-origin authenticated browser bearer. They report an authoritative membership snapshot and provider prices when available; an existing paid membership has no purchasable plans.
- The same paths accept `POST` with `X-ReaderPod-Checkout-Plan` (plus-monthly, plus-yearly, pro-monthly, pro-yearly). The browser cannot supply prices, the buyer's identity, or the server-persisted provider idempotency key. Returns matching Stripe session ID and URL, no entitlement.
- Errors: 401 sign in; 403 inadmissible; 404 closed/wrong environment; 409 existing membership; 503 authority/provider unavailable. All responses are private and not cached.
