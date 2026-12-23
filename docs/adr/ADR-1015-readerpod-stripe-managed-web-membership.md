# ADR-1015: Stripe Managed Payments for ReaderPod web memberships

Status: Accepted for implementation; production exposure closed pending provider acceptance.

ReaderPod uses an authenticated hosted Stripe Checkout session instead of a generic payment link, an embeddable public pricing table (identity not authenticated by Stripe), or a RevenueCat-managed checkout that can fall back to ordinary payments for ineligible products. Stripe is the source of prices and transactional billing; RevenueCat remains the purchase authority alongside Apple. Managed Payments must be positively observed per session; direct Stripe Tax checkout is not a fallback. The Gateway's trusted membership check attests the canonical account and environment before opening the checkout. Final URLs do not activate access. Start with Stripe/Link's official order management rather than exposing a ReaderPod-built payment portal.

Source: [Stripe Managed Payments](https://docs.stripe.com/payments/managed-payments/set-up), [RevenueCat external Stripe purchases](https://www.revenuecat.com/docs/web/integrations/stripe/track-external-purchases), [Release acceptance](../architecture/readerpod-web-billing-acceptance.md).
