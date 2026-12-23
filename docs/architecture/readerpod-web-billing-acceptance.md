# ReaderPod web billing release checks

Issue: [#1015](https://github.com/alexj11324/readerPod/issues/1015). Apple in-app purchases remain unchanged. ReaderPod uses its own Stripe account and catalog. Sandbox and live are separate.

## Checkout and access

- Use Stripe Checkout in subscription mode and Stripe Prices as the only source of web amounts. Select products by a server-owned plan allowlist; never accept an amount, arbitrary Price ID, or account ID from browser input.
- Require the existing verified ReaderPod login before starting a session. Put the authenticated Clerk subject in the same configured RevenueCat metadata field on both the Checkout Session and Subscription; never take it from the request body or a return URL.
- Collect billing location through Stripe and verify customer-facing tax and the tax calculation status on the first paid invoice and a renewed invoice. Keep the checkout feature closed until Stripe Payments is active, required tax settings are complete, and exact live prices and terms are confirmed.
- Use RevenueCat's Stripe notification integration and **register a purchase when the invoice has been paid**. A return URL, open invoice, client impression, or incomplete payment does not grant access. Production reads must accept only verified production purchases and must preserve another store's independently valid membership.
- Before opening to customers, exercise signed-in sandbox purchase, initial and renewal invoice tax, unpaid and canceled cases, refunds/credit notes, expiry, wrong account, and Apple paid membership alongside canceled Stripe membership. For live smoke, open the correctly priced checkout without submitting a charge.

## Tax and billing settings

- Stripe Tax requires an actual head-office address, applicable product classification, and active registrations where the business is required or authorized to collect. Do not use a sample address or register in production to manufacture a test. Test application of tax with Stripe's sandbox fixtures and an explicitly identified sandbox-only tax registration.
- Keep tax computation and final invoice generation in Stripe. Enable paid-payment receipts, confirm invoice history and PDF downloads, and verify Stripe-managed cancellation and payment method updates. For ordinary Stripe Tax (not Managed Payments), an invoice with automatic tax disabled is a release failure even if a generic tax dashboard is enabled.
- Determine how sales tax will be filed and remitted separately from checkout. Stripe Tax alone does not imply filing enrollment. If using Stripe Managed Payments as merchant of record, verify product eligibility and explicitly validate that an ineligible checkout does not silently fall back to a different tax responsibility. Do not describe these services as filing the owner's income tax.
- Review web subscription terms, billing/support contact, automatic renewals, cancellation and refunds before exposing the checkout. Do not share sandbox links, backend keys, private account data, or screenshots with personal information.

## Primary references

- [Stripe Managed Payments Checkout setup](https://docs.stripe.com/payments/managed-payments/set-up)

- [Stripe Tax sandbox testing](https://docs.stripe.com/tax/testing)
- [Stripe Tax filing and remitting](https://docs.stripe.com/tax/filing)
- [RevenueCat tracking of external Stripe purchases](https://www.revenuecat.com/docs/web/integrations/stripe/track-external-purchases)
- [RevenueCat Stripe server notifications](https://www.revenuecat.com/docs/platform-resources/server-notifications/stripe-server-notifications)

### Managed Payments decision and test-only rehearsal

The account’s readiness and product eligibility do not enable individual transactions. A staging-only opt-in using the isolated test key, sandbox catalog, signed-in allowlist and exact staging origin may exercise Managed Payments: request `managed_payments[enabled]=true`, do not send `automatic_tax`, and reject a session without a positive Managed Payments response. Never retry as ordinary checkout. Confirm the Stripe-hosted page identifies Link as seller, verify address-based tax and the resulting invoice using test mode, then verify paid same-account entitlement, cancellation/refund, and no Apple or production entitlement from test data. Provider-facing testing and normal review are still required; this opt-in creates no production route.

### Provider tax acceptance (sandbox only)

On December 23, 2026, an isolated Stripe-hosted Managed Payments session for the same tax classification as the live catalog (`txcd_10103100`) showed Link as seller and quoted USD 19.99 plus USD 4.00 tax for a UK test billing address. The test card completed the subscription. Stripe reported the session as test mode, paid and Managed Payments enabled; the paid invoice showed USD 23.99 total with USD 4.00 standard-rated tax and a PDF. The fixture subscription was canceled immediately and its isolated product was archived.

An earlier NYC test using the generic sandbox classification returned USD 0.00 with `product_exempt`; it is not a prediction of tax on the live catalog. These direct provider tests do not exercise the ReaderPod account, webhook, revenue entitlements, renewal or customer portal. Do not use them as launch approval or as a tax-rate table in application code.
