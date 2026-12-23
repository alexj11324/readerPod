import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { MembershipPage } from '../pages/MembershipPage';
import { stripePlans } from '../../checkout-contract';

const auth = vi.hoisted(() => ({ getToken: vi.fn(async () => 'signed.test.token'), user: { id: 'user_Fixture' } }));
vi.mock('../lib/auth', () => ({ useReaderPodAuth: () => auth }));

const plans = stripePlans.map((plan, index) => ({ plan, amount: 1200 + index, currency: 'usd', revision: String(index).repeat(64) }));
afterEach(() => vi.unstubAllGlobals());

describe('mounted membership page', () => {
  it('redirects on the real button handler to the exact Managed sandbox session returned by the Worker', async () => {
    const navigate = vi.fn();
    const url = 'https://checkout.stripe.com/g/pay/cs_test_fixture#abc';
    const calls = vi.fn(async (_path: string, options: RequestInit) => options.method === 'POST'
      ? Response.json({ id: 'cs_test_fixture', url })
      : Response.json({ tier: 'free', status: 'expired', plans }));
    vi.stubGlobal('fetch', calls);
    render(<MemoryRouter initialEntries={['/membership']}><MembershipPage mode="sandbox" navigate={navigate} /></MemoryRouter>);
    const button = await screen.findByRole('button', { name: 'Open test checkout' });
    expect(screen.getByRole('option', { name: 'Pro yearly · $12.03 USD' })).toBeInTheDocument();
    await userEvent.selectOptions(screen.getByRole('combobox'), 'pro-yearly');
    await userEvent.click(button);
    await waitFor(() => expect(navigate).toHaveBeenCalledExactlyOnceWith(url));
    expect(calls).toHaveBeenLastCalledWith('/billing/sandbox-checkout', expect.objectContaining({
      method: 'POST',
      headers: { Authorization: 'Bearer signed.test.token', 'X-ReaderPod-Checkout-Plan': 'pro-yearly', 'X-ReaderPod-Checkout-Quote': '3'.repeat(64) },
    }));
  });

  it('rejects an unrelated or cross-environment destination even when the Worker returned success', async () => {
    const navigate = vi.fn();
    vi.stubGlobal('fetch', vi.fn(async (_path: string, options: RequestInit) => options.method === 'POST'
      ? Response.json({ id: 'cs_live_expected', url: 'https://checkout.stripe.com/g/pay/cs_live_other#abc' })
      : Response.json({ tier: 'free', status: 'expired', plans })));
    render(<MemoryRouter><MembershipPage mode="live" navigate={navigate} /></MemoryRouter>);
    await userEvent.click(await screen.findByRole('button', { name: 'Continue to checkout' }));
    expect(await screen.findByText('Could not confirm this account’s membership. Try again in a moment.')).toBeInTheDocument();
    expect(navigate).not.toHaveBeenCalled();
  });

  it('reports submitted separately from eligibility and changes tier only after refreshing the authority', async () => {
    const fetcher = vi.fn()
      .mockResolvedValueOnce(Response.json({ tier: 'free', status: 'expired', plans }))
      .mockResolvedValueOnce(Response.json({ tier: 'pro', status: 'active', plans: [] }));
    vi.stubGlobal('fetch', fetcher);
    render(<MemoryRouter initialEntries={['/membership?result=submitted&tier=pro']}><MembershipPage mode="live" /></MemoryRouter>);
    expect(screen.getByText(/You returned from checkout/)).toBeInTheDocument();
    expect(await screen.findByText('Current membership: Free')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Refresh membership' }));
    expect(await screen.findByText('Current membership: Pro')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Continue to checkout' })).not.toBeInTheDocument();
    expect(fetcher).toHaveBeenCalledTimes(2);
    expect(fetcher.mock.calls.every(([url, options]) => url === '/billing/checkout' && !options.method)).toBe(true);
  });

  it('shows cancellation without assuming that any paid membership was canceled', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => Response.json({ tier: 'plus', status: 'active', plans: [] })));
    render(<MemoryRouter initialEntries={['/membership?result=canceled']}><MembershipPage mode="live" /></MemoryRouter>);
    expect(screen.getByText(/You left checkout/)).toBeInTheDocument();
    expect(await screen.findByText('Current membership: Plus')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Continue to checkout' })).not.toBeInTheDocument();
  });
});
