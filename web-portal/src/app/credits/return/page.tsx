import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getServerClient } from '@/lib/supabase-server';
import { createAdminApi, createPortalApi } from '@/lib/supabase/api';
import { BrandHeader } from '@/components/BrandHeader';
import { isSandboxEnabled } from '@/lib/payfast';

type SearchParams = { pid?: string; practice?: string };

// PayFast redirects the buyer here after a successful payment. In production
// credits are applied by the ITN webhook (server-to-server), which is the
// authoritative path and preserves the 4-gate authenticity check.
//
// Sandbox wrinkle: PayFast's shared sandbox does not fire ITNs automatically,
// and even a custom sandbox merchant sometimes fails to deliver them. To keep
// end-to-end testing unblocked WITHOUT weakening production, we expose an
// explicit opt-in flag `PAYFAST_SANDBOX_OPTIMISTIC=true` that lets THIS page
// (on buyer bounce-back) promote a `pending_payments` row to complete and
// write the `credit_ledger` purchase row itself.
//
// Guards:
//   • PAYFAST_SANDBOX must be true  (production never takes this path)
//   • PAYFAST_SANDBOX_OPTIMISTIC must be explicitly true
//   • The `pid` must exist in pending_payments and match this user's practice
//   • The row must still be `status = 'pending'` — idempotent re-lands are a no-op
// Any failure is swallowed silently; the page still renders its confirmation UI
// and the real ITN (if it eventually arrives) is idempotent in the webhook.
async function maybeApplyOptimisticSandboxCredit(
  userId: string,
  pid: string,
): Promise<{ applied: boolean; credits?: number; reason?: string }> {
  const sandbox = isSandboxEnabled();
  const optimistic =
    (process.env.PAYFAST_SANDBOX_OPTIMISTIC ?? '').toLowerCase() === 'true';
  if (!sandbox || !optimistic) return { applied: false, reason: 'disabled' };

  // All the data-access below goes through the shared admin wrapper in
  // `@/lib/supabase/api`. createAdminApi() throws if the service-role key
  // is missing — catch and translate to a soft-fail so the UI still shows
  // the confirmation page (the real ITN, when it arrives, is idempotent).
  let admin;
  try {
    admin = await createAdminApi();
  } catch {
    return { applied: false, reason: 'no service role' };
  }

  // Look up the pending payment by its id (= the PayFast m_payment_id we sent).
  const pending = await admin.findPendingPayment(pid);
  if (!pending) return { applied: false, reason: 'lookup failed' };

  // Idempotent — if another signal already completed it, bail.
  if (pending.status !== 'pending') {
    return { applied: false, reason: `already ${pending.status}` };
  }

  // Authorisation — the signed-in user must actually belong to the practice
  // this payment was issued for. Uses the anon JWT's membership row via the
  // same server client the page already has.
  const authedClient = await getServerClient();
  const api = createPortalApi(authedClient);
  const isMember = await api.isUserInPractice(pending.practice_id, userId);
  if (!isMember) return { applied: false, reason: 'not a member' };

  // Apply: route through `applyPendingPaymentWithRebates` so the sandbox
  // path mirrors the ITN webhook — purchase ledger row + any referral
  // rebate row (5% lifetime rebate with a 1-credit goodwill floor on the
  // referrer's first rebate from each referee) are booked atomically in
  // a single DB transaction.
  const costPerCreditZar = Number(pending.amount_zar) / Number(pending.credits);
  const result = await admin.applyPendingPaymentWithRebates(pid, {
    practice_id: pending.practice_id,
    credits: pending.credits,
    amount_zar: Number(pending.amount_zar),
    bundle_key: pending.bundle_key ?? null,
    cost_per_credit_zar: costPerCreditZar,
  });
  if (!result.applied) {
    return { applied: false, reason: result.reason };
  }
  return { applied: true, credits: pending.credits };
}

export default async function CreditsReturnPage({
  searchParams,
}: {
  searchParams: Promise<SearchParams>;
}) {
  const supabase = await getServerClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) redirect('/');

  const params = await searchParams;
  const practiceId = params.practice ?? '';

  let appliedSandboxCredits: number | undefined;
  if (params.pid) {
    const result = await maybeApplyOptimisticSandboxCredit(user.id, params.pid);
    if (result.applied) appliedSandboxCredits = result.credits;
  }

  // Wave 40 P3 — header right-cluster needs the membership list to power
  // the practice switcher chip. List is small (a practitioner typically
  // belongs to 1-2 practices) so the extra round-trip is negligible.
  const portalApi = createPortalApi(supabase);
  const practices = await portalApi.listMyPractices();

  // SEC-5 (H-8, 2026-04-29): branch the rendered copy on the actual
  // pending_payments row state. Previously we declared "Payment
  // received" regardless of `?pid=` validity, so any PayFast cancel,
  // failure, or fabricated `?pid=fake` quietly lied to the buyer that
  // their payment landed. We now look up the row (service-role read,
  // soft-fail to a generic message) and pick a state-appropriate UI.
  type RenderState =
    | 'sandbox-applied'
    | 'complete'
    | 'pending'
    | 'cancelled'
    | 'failed'
    | 'not-found'
    | 'no-pid';

  let renderState: RenderState = appliedSandboxCredits
    ? 'sandbox-applied'
    : params.pid
      ? 'pending' // optimistic default until we look it up
      : 'no-pid';
  let pendingCreditCount: number | undefined;

  if (params.pid && !appliedSandboxCredits) {
    try {
      const admin = await createAdminApi();
      const row = await admin.findPendingPayment(params.pid);
      if (!row) {
        renderState = 'not-found';
      } else {
        pendingCreditCount = row.credits;
        switch (row.status) {
          case 'complete':
            renderState = 'complete';
            break;
          case 'cancelled':
            renderState = 'cancelled';
            break;
          case 'failed':
            renderState = 'failed';
            break;
          default:
            renderState = 'pending';
        }
      }
    } catch {
      // Service-role lookup unavailable — fall through to the legacy
      // "we'll confirm shortly" copy rather than break the page.
      renderState = 'pending';
    }
  }

  const isHopeful =
    renderState === 'sandbox-applied' || renderState === 'complete';
  const isWaiting = renderState === 'pending' || renderState === 'no-pid';
  const isProblem =
    renderState === 'cancelled' ||
    renderState === 'failed' ||
    renderState === 'not-found';

  let title: string;
  let body: string;
  if (renderState === 'sandbox-applied') {
    title = 'Payment received';
    body = `Thanks — ${appliedSandboxCredits} credits have been added to your practice (sandbox mode).`;
  } else if (renderState === 'complete') {
    title = 'Payment received';
    body = pendingCreditCount
      ? `Thanks — ${pendingCreditCount} credits have been added to your practice.`
      : 'Thanks — your credits have been added to your practice.';
  } else if (renderState === 'pending') {
    title = 'Awaiting payment confirmation';
    body =
      'PayFast has not yet confirmed this payment. This usually takes a few seconds. Refresh this page to check again.';
  } else if (renderState === 'no-pid') {
    title = 'Awaiting payment confirmation';
    body =
      'PayFast has acknowledged your payment. Your credits will appear on your dashboard as soon as we receive PayFast’s confirmation notification (usually within a few seconds).';
  } else if (renderState === 'cancelled') {
    title = 'Payment cancelled';
    body =
      'This payment was cancelled and no credits were charged. You can try again from the credits page.';
  } else if (renderState === 'failed') {
    title = 'Payment did not go through';
    body =
      'PayFast reported a problem with this payment and no credits were charged. Please try again.';
  } else {
    // not-found
    title = 'Payment session not found';
    body =
      'We couldn’t find a payment with that reference. If you just paid, refresh in a few seconds. Otherwise, please start a new purchase.';
  }

  // Tailwind tokens — sage for hopeful, brand-coral for waiting,
  // red-500 for problem. Match the rest of the portal palette.
  const containerClass = isProblem
    ? 'rounded-lg border border-red-500/40 bg-red-500/10 p-8 text-center'
    : isWaiting
      ? 'rounded-lg border border-brand/40 bg-brand/5 p-8 text-center'
      : 'rounded-lg border border-brand/40 bg-brand/10 p-8 text-center';
  const titleClass = isProblem
    ? 'font-heading text-2xl font-bold text-red-400'
    : 'font-heading text-2xl font-bold text-brand';

  const refreshHref = params.pid
    ? `/credits/return?pid=${params.pid}${
        practiceId ? `&practice=${practiceId}` : ''
      }`
    : `/credits/return${practiceId ? `?practice=${practiceId}` : ''}`;

  return (
    <main className="flex min-h-screen flex-col">
      <BrandHeader
        showSignOut
        practiceId={practiceId || undefined}
        userEmail={user.email ?? ''}
        practices={practices}
      />
      <div className="mx-auto w-full max-w-2xl flex-1 px-6 py-16">
        <div className={containerClass}>
          <h1 className={titleClass}>{title}</h1>
          <p className="mt-3 text-sm text-ink">{body}</p>
          {params.pid && (
            <p className="mt-4 text-xs text-ink-dim">
              Reference: <code className="font-mono">{params.pid}</code>
            </p>
          )}
          <div className="mt-8 flex justify-center gap-3">
            {isHopeful && (
              <>
                <Link
                  href={
                    practiceId
                      ? `/dashboard?practice=${practiceId}`
                      : '/dashboard'
                  }
                  className="rounded-md bg-brand px-5 py-2.5 text-sm font-semibold text-surface-bg transition hover:bg-brand-light"
                >
                  Back to dashboard
                </Link>
                <Link
                  href={
                    practiceId ? `/credits?practice=${practiceId}` : '/credits'
                  }
                  className="rounded-md border border-surface-border px-5 py-2.5 text-sm font-semibold text-ink transition hover:border-brand"
                >
                  Buy another bundle
                </Link>
              </>
            )}
            {isWaiting && (
              <>
                <Link
                  href={refreshHref}
                  className="rounded-md bg-brand px-5 py-2.5 text-sm font-semibold text-surface-bg transition hover:bg-brand-light"
                >
                  Refresh
                </Link>
                <Link
                  href={
                    practiceId
                      ? `/dashboard?practice=${practiceId}`
                      : '/dashboard'
                  }
                  className="rounded-md border border-surface-border px-5 py-2.5 text-sm font-semibold text-ink transition hover:border-brand"
                >
                  Back to dashboard
                </Link>
              </>
            )}
            {isProblem && (
              <>
                <Link
                  href={
                    practiceId ? `/credits?practice=${practiceId}` : '/credits'
                  }
                  className="rounded-md bg-brand px-5 py-2.5 text-sm font-semibold text-surface-bg transition hover:bg-brand-light"
                >
                  Try again
                </Link>
                <Link
                  href={
                    practiceId
                      ? `/dashboard?practice=${practiceId}`
                      : '/dashboard'
                  }
                  className="rounded-md border border-surface-border px-5 py-2.5 text-sm font-semibold text-ink transition hover:border-brand"
                >
                  Back to dashboard
                </Link>
              </>
            )}
          </div>
        </div>
      </div>
    </main>
  );
}
