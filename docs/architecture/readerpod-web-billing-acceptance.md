# ReaderPod web billing release checks

Issue: [#1015](https://github.com/alexj11324/readerPod/issues/1015). Apple in-app purchases remain unchanged. ReaderPod uses its own Stripe account and catalog. Sandbox and live are separate.

## Checkout and access

- Use Stripe Checkout in subscription mode and Stripe Prices as the only source of web amounts. Select products by a server-owned plan allowlist; never accept an amount, arbitrary Price ID, or account ID from browser input.
- Require the existing verified ReaderPod login before starting a session. Put the authenticated Clerk subject in the same configured RevenueCat metadata field on both the Checkout Session and Subscription; never take it from the request body or a return URL.
- Use Stripe automatic tax, collect the billing address, and verify customer-facing tax and the tax calculation status on the first paid invoice and a renewed invoice. Keep the checkout feature closed until Stripe Payments is active, required tax settings are complete, and exact live prices and terms are confirmed.
- Use RevenueCat's Stripe notification integration and **register a purchase when the invoice has been paid**. A return URL, open invoice, client impression, or incomplete payment does not grant access. Production reads must accept only verified production purchases and must preserve another store's independently valid membership.
- Before opening to customers, exercise signed-in sandbox purchase, initial and renewal invoice tax, unpaid and canceled cases, refunds/credit notes, expiry, wrong account, and Apple paid membership alongside canceled Stripe membership. For live smoke, open the correctly priced checkout without submitting a charge.

## Tax and billing settings

- Stripe Tax requires an actual head-office address, applicable product classification, and active registrations where the business is required or authorized to collect. Do not use a sample address or register in production to manufacture a test. Test application of tax with Stripe's sandbox fixtures and an explicitly identified sandbox-only tax registration.
- Keep tax computation and final invoice generation in Stripe. Enable paid-payment receipts, confirm invoice history and PDF downloads, and verify Stripe-managed cancellation and payment method updates. Once Stripe Tax is configured, an invoice with automatic tax disabled is a release failure even if a generic tax dashboard is enabled.
- Determine how sales tax will be filed and remitted separately from checkout. Stripe Tax alone does not imply filing enrollment. If using Stripe Managed Payments as merchant of record, verify product eligibility and explicitly validate that an ineligible checkout does not silently fall back to a different tax responsibility. Do not describe these services as filing the owner's income tax.
- Review web subscription terms, billing/support contact, automatic renewals, cancellation and refunds before exposing the checkout. Do not share sandbox links, backend keys, private account data, or screenshots with personal information.

## Primary references

- [Stripe Tax sandbox testing](https://docs.stripe.com/tax/testing)
- [Stripe Tax filing and remitting](https://docs.stripe.com/tax/filing)
- [RevenueCat tracking of external Stripe purchases](https://www.revenuecat.com/docs/web/integrations/stripe/track-external-purchases)
- [RevenueCat Stripe server notifications](https://www.revenuecat.com/docs/platform-resources/server-notifications/stripe-server-notifications)
