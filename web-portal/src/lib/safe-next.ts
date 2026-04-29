/**
 * Validate a `?next=` query param before treating it as a post-sign-in
 * destination.
 *
 * SEC-5 (H-7, 2026-04-29): tightened from "any same-origin path" to an
 * explicit allowlist of internal routes. The previous implementation let
 * an attacker craft a magic-link with `?next=/auth/sign-out` (or any
 * other internal mutation route) so a user clicking the link would be
 * authenticated then immediately bounced into a state-changing handler.
 * The fixed-set allowlist below is the surface the user might
 * legitimately deep-link to from a sign-up or referral flow.
 *
 * Anything else collapses to the supplied fallback (defaults to
 * /dashboard) so an attacker can't smuggle a redirect through the
 * `next` query param.
 *
 * Shared by:
 *   - `src/app/page.tsx`           (signed-in branch — Wave 32 fix)
 *   - `src/components/SignInGate.tsx` (post-password / magic-link)
 *   - `src/app/auth/callback/route.ts` (OAuth/PKCE callback)
 *
 * Keep these three call sites in lockstep — the credits-chip redirect
 * chain depends on every step honouring `?next=` identically.
 */
const ALLOWED_NEXT_PREFIXES = [
  '/dashboard',
  '/credits',
  '/clients',
  '/audit',
  '/network',
  '/account',
  '/members',
  '/r',
  '/sign-up',
] as const;

export function safeNext(
  raw: string | null | undefined,
  fallback: string = '/dashboard',
): string {
  if (!raw) return fallback;
  if (!raw.startsWith('/')) return fallback;
  if (raw.startsWith('//')) return fallback;

  // Strip query / hash before path matching so `?next=/dashboard?foo=bar`
  // and `?next=/credits#bundle-50` both validate. We re-attach the
  // original raw string after the prefix check passes.
  const pathOnly = raw.split('?')[0].split('#')[0];

  for (const prefix of ALLOWED_NEXT_PREFIXES) {
    if (pathOnly === prefix || pathOnly.startsWith(prefix + '/')) {
      return raw;
    }
  }
  return fallback;
}
