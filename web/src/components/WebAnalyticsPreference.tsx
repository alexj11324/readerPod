import { useEffect, useState } from 'react';
import { webFunnel } from '../lib/webFunnel';

export function WebAnalyticsLanding() {
  useEffect(() => {
    webFunnel().record('web_app_landed');
  }, []);
  return null;
}

export function WebAnalyticsPreference() {
  const funnel = webFunnel();
  const [enabled, setEnabled] = useState(() => funnel.consented());
  useEffect(() => {
    const refresh = () => setEnabled(funnel.consented());
    window.addEventListener('storage', refresh);
    return () => window.removeEventListener('storage', refresh);
  }, [funnel]);

  if (!funnel.enabled) return null;
  return (
    <label className="inline-flex items-start gap-1.5 text-xs text-[var(--text-secondary)]">
      <input
        type="checkbox"
        checked={enabled}
        className="mt-0.5"
        onChange={(event) => {
          const allowed = funnel.setConsent(event.target.checked);
          setEnabled(allowed);
          if (allowed) funnel.record('web_app_landed');
        }}
      />
      <span>Share web analytics <span className="block text-[var(--text-muted)]">Anonymous visits and account setup</span></span>
    </label>
  );
}
