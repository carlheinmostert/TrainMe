import { NextResponse } from 'next/server';
import { getServerClient } from '@/lib/supabase-server';

// SEC-5 (H-6, 2026-04-29): POST-only. The previous GET handler let an
// attacker log a user out via a one-pixel `<img src="/auth/sign-out">`
// embedded in a third-party page (CSRF-via-image). Browsers issue GET
// for resource loads and the cookie travels by default, so the user
// would be silently signed out the moment they viewed the attacker's
// page or email. POST + the SameSite=Lax cookie default + CORS prevent
// this — POST forms cannot be submitted cross-origin without an
// explicit `<form>` and the browser-side preflight.
export async function POST(request: Request) {
  const supabase = await getServerClient();
  await supabase.auth.signOut();
  return NextResponse.redirect(new URL('/', request.url), { status: 303 });
}
