import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MembershipPage } from '../pages/MembershipPage';
import { stripePlans } from '../../checkout-contract';

const signOutMock = vi.fn(async () => {});
const auth = vi.hoisted(() => ({
  getToken: vi.fn(async () => 'signed.test.token'),
  signOut: vi.fn(async () => {}),
  user: {
    id: 'user_Fixture',
    email: 'reader@getreaderpod.app',
    fullName: 'Reader Fixture',
    initials: 'RF',
  },
}));
vi.mock('../lib/auth', () => ({ useReaderPodAuth: () => auth }));

const realisticPlans = [
  { plan: 'plus-monthly' as const, amount: 999, currency: 'usd' as const, revision: '0'.repeat(64) },
  { plan: 'plus-yearly' as const, amount: 8399, currency: 'usd' as const, revision: '1'.repeat(64) },
  { plan: 'pro-monthly' as const, amount: 1999, currency: 'usd' as const, revision: '2'.repeat(64) },
  { plan: 'pro-yearly' as const, amount: 14399, currency: 'usd' as const, revision: '3'.repeat(64) },
];

beforeEach(() => {
  sessionStorage.clear();
  auth.signOut = signOutMock;
  signOutMock.mockClear();
});

afterEach(() => vi.unstubAllGlobals());

describe('mounted membership page', () => {
  it('renders visible Free, Plus, and Pro cards with dynamic savings and redirects to the exact Managed sandbox session', async () => {
    const navigate = vi.fn();
    const url = 'https://checkout.stripe.com/g/pay/cs_test_fixture#abc';
    const calls = vi.fn(async (_path: string, options: RequestInit) =>
      options.method === 'POST'
        ? Response.json({ id: 'cs_test_fixture', url })
        : Response.json({ tier: 'free', status: 'expired', plans: realisticPlans }),
    );
    vi.stubGlobal('fetch', calls);

    render(
      <MemoryRouter initialEntries={['/membership']}>
        <MembershipPage mode="sandbox" navigate={navigate} />
      </MemoryRouter>,
    );

    const button = await screen.findByRole('button', { name: /Open test checkout/i });
    expect(screen.queryByRole('combobox')).not.toBeInTheDocument();
    expect(screen.getByTestId('membership-account-pill')).toHaveTextContent('reader@getreaderpod.app');

    // Defaults to Yearly and computes savings strictly from server quotes (Plus 30%, Pro 40%)
    expect(screen.getByRole('radio', { name: /Yearly/i })).toBeChecked();
    expect(screen.getByText(/Save up to 40%/i)).toBeInTheDocument();
    expect(within(screen.getByTestId('plan-card-plus')).getByText('$7.00')).toBeInTheDocument();
    expect(within(screen.getByTestId('plan-card-pro')).getByText('$12.00')).toBeInTheDocument();

    // Select Pro yearly and submit checkout
    await userEvent.click(screen.getByRole('radio', { name: 'Pro' }));
    expect(screen.getByTestId('checkout-summary-card')).toHaveTextContent('$143.99 USD / year');
    await userEvent.click(button);

    await waitFor(() => expect(navigate).toHaveBeenCalledExactlyOnceWith(url));
    expect(calls).toHaveBeenLastCalledWith(
      '/billing/sandbox-checkout',
      expect.objectContaining({
        method: 'POST',
        headers: {
          Authorization: 'Bearer signed.test.token',
          'X-ReaderPod-Checkout-Plan': 'pro-yearly',
          'X-ReaderPod-Checkout-Quote': '3'.repeat(64),
        },
      }),
    );
  });

  it.each([
    ['Monthly', 'Plus', 'plus-monthly', 0, '$9.99 USD / month'],
    ['Yearly', 'Plus', 'plus-yearly', 1, '$83.99 USD / year'],
    ['Monthly', 'Pro', 'pro-monthly', 2, '$19.99 USD / month'],
    ['Yearly', 'Pro', 'pro-yearly', 3, '$143.99 USD / year'],
  ])(
    'posts the exact server quote for %s %s and never posts when selecting',
    async (period, tier, plan, index, expectedSummary) => {
      const navigate = vi.fn();
      const calls = vi.fn(async (_path: string, options: RequestInit) =>
        options.method === 'POST'
          ? Response.json({
              id: 'cs_live_uifixture',
              url: 'https://checkout.stripe.com/g/pay/cs_live_uifixture#abc',
            })
          : Response.json({ tier: 'free', status: 'expired', plans: realisticPlans }),
      );
      vi.stubGlobal('fetch', calls);

      render(
        <MemoryRouter>
          <MembershipPage mode="live" navigate={navigate} />
        </MemoryRouter>,
      );

      const button = await screen.findByRole('button', { name: /Continue to checkout/i });
      await userEvent.click(screen.getByRole('radio', { name: new RegExp(`^${period}`, 'i') }));
      await userEvent.click(screen.getByRole('radio', { name: tier }));

      // Selecting never triggers POST
      expect(calls).toHaveBeenCalledTimes(1);
      expect(screen.getByTestId('checkout-summary-card')).toHaveTextContent(expectedSummary);

      await userEvent.click(button);
      await waitFor(() => expect(navigate).toHaveBeenCalledOnce());
      expect(calls).toHaveBeenLastCalledWith(
        '/billing/checkout',
        expect.objectContaining({
          method: 'POST',
          headers: {
            Authorization: 'Bearer signed.test.token',
            'X-ReaderPod-Checkout-Plan': plan,
            'X-ReaderPod-Checkout-Quote': String(index).repeat(64),
          },
        }),
      );
    },
  );

  it('rejects an unrelated or cross-environment destination even when the Worker returned success', async () => {
    const navigate = vi.fn();
    vi.stubGlobal(
      'fetch',
      vi.fn(async (_path: string, options: RequestInit) =>
        options.method === 'POST'
          ? Response.json({
              id: 'cs_live_expected',
              url: 'https://checkout.stripe.com/g/pay/cs_live_other#abc',
            })
          : Response.json({ tier: 'free', status: 'expired', plans: realisticPlans }),
      ),
    );
    render(
      <MemoryRouter>
        <MembershipPage mode="live" navigate={navigate} />
      </MemoryRouter>,
    );
    await userEvent.click(await screen.findByRole('button', { name: /Continue to checkout/i }));
    expect(
      await screen.findByText('Could not confirm this account’s membership. Try again in a moment.'),
    ).toBeInTheDocument();
    expect(navigate).not.toHaveBeenCalled();
  });

  it('reports submitted separately from eligibility and changes tier only after refreshing the authority', async () => {
    const fetcher = vi
      .fn()
      .mockResolvedValueOnce(Response.json({ tier: 'free', status: 'expired', plans: realisticPlans }))
      .mockResolvedValueOnce(Response.json({ tier: 'pro', status: 'active', plans: [] }));
    vi.stubGlobal('fetch', fetcher);

    render(
      <MemoryRouter initialEntries={['/membership?result=submitted&tier=pro']}>
        <MembershipPage mode="live" />
      </MemoryRouter>,
    );

    expect(screen.getByTestId('checkout-submitted-banner')).toHaveTextContent(
      /You returned from checkout/i,
    );
    expect(await screen.findByText('Current membership: Free')).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'Refresh membership' }));

    expect(await screen.findByText('Current membership: Pro')).toBeInTheDocument();
    expect(screen.getByTestId('checkout-confirmed-banner')).toHaveTextContent(
      'Welcome to ReaderPod Pro',
    );
    expect(screen.getByTestId('active-membership-card')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /Continue to checkout/i })).not.toBeInTheDocument();
    expect(fetcher).toHaveBeenCalledTimes(2);
    expect(
      fetcher.mock.calls.every(([url, options]) => url === '/billing/checkout' && !options.method),
    ).toBe(true);
  });

  it('shows cancellation without assuming that any paid membership was canceled and displays active billing links', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => Response.json({ tier: 'plus', status: 'active', plans: [] })),
    );
    render(
      <MemoryRouter initialEntries={['/membership?result=canceled']}>
        <MembershipPage mode="live" />
      </MemoryRouter>,
    );
    expect(screen.getByTestId('checkout-canceled-banner')).toHaveTextContent(/You left checkout/i);
    expect(await screen.findByText('Current membership: Plus')).toBeInTheDocument();
    expect(screen.getByTestId('active-membership-card')).toHaveTextContent('ReaderPod Plus');
    expect(screen.queryByRole('button', { name: /Continue to checkout/i })).not.toBeInTheDocument();
  });

  it('offers one-click reopen recovery when checkout_in_progress blocks switching plans', async () => {
    const navigate = vi.fn();
    const reopenedUrl = 'https://checkout.stripe.com/g/pay/cs_live_reopen#xyz';
    let postCount = 0;
    const calls = vi.fn(async (_path: string, options: RequestInit) => {
      if (options.method !== 'POST') {
        return Response.json({ tier: 'free', status: 'expired', plans: realisticPlans });
      }
      postCount += 1;
      if (postCount === 1) {
        return Response.json({ id: 'cs_live_reopen', url: reopenedUrl });
      }
      if (postCount === 2) {
        return Response.json({ code: 'checkout_in_progress' }, { status: 409 });
      }
      return Response.json({ id: 'cs_live_reopen', url: reopenedUrl });
    });
    vi.stubGlobal('fetch', calls);

    render(
      <MemoryRouter initialEntries={['/membership']}>
        <MembershipPage mode="live" navigate={navigate} />
      </MemoryRouter>,
    );

    const submit = await screen.findByRole('button', { name: /Continue to checkout/i });
    // First attempt: Plus yearly
    await userEvent.click(submit);
    await waitFor(() => expect(navigate).toHaveBeenCalledTimes(1));

    // User switches to Pro yearly and hits 409 checkout_in_progress
    await userEvent.click(screen.getByRole('radio', { name: 'Pro' }));
    await userEvent.click(submit);

    const reopenBtn = await screen.findByTestId('reopen-previous-checkout');
    expect(reopenBtn).toHaveTextContent('Reopen Plus yearly');

    await userEvent.click(reopenBtn);
    await waitFor(() => expect(navigate).toHaveBeenCalledTimes(2));
    expect(calls).toHaveBeenLastCalledWith(
      '/billing/checkout',
      expect.objectContaining({
        method: 'POST',
        headers: {
          Authorization: 'Bearer signed.test.token',
          'X-ReaderPod-Checkout-Plan': 'plus-yearly',
          'X-ReaderPod-Checkout-Quote': '1'.repeat(64),
        },
      }),
    );
  });

  it('allows switching accounts from the membership header and renders verified plan comparison rows', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () =>
        Response.json({
          tier: 'free',
          status: 'expired',
          plans: stripePlans.map((plan, index) => ({
            plan,
            amount: 1200 + index,
            currency: 'usd',
            revision: String(index).repeat(64),
          })),
        }),
      ),
    );
    render(
      <MemoryRouter initialEntries={['/membership']}>
        <MembershipPage mode="live" />
      </MemoryRouter>,
    );

    await screen.findByRole('button', { name: /Continue to checkout/i });
    expect(screen.getByText('Up to 2,000')).toBeInTheDocument();
    expect(screen.getByText('5h / mo + Standard')).toBeInTheDocument();

    await userEvent.click(screen.getByTestId('membership-switch-account'));
    expect(signOutMock).toHaveBeenCalledOnce();
  });
});
