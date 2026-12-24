import { BILLING_ORIGINS } from '../../checkout-contract';

/**
 * Determines whether the `/membership` billing route is available on the current origin.
 * In production builds (`DEV === false`), strictly restricted to `BILLING_ORIGINS`.
 */
export function isBillingOriginAvailable(): boolean {
  if (typeof window === 'undefined') return false;
  if (import.meta.env.DEV && import.meta.env.VITE_LOCAL_DEV_AUTH === 'true') return true;
  return Object.values(BILLING_ORIGINS).some((origin) => origin === window.location.origin);
}
