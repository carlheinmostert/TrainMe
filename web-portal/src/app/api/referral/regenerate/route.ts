import { NextResponse } from 'next/server';
import { getServerClient } from '@/lib/supabase-server';
import { createPortalApi, PortalReferralApi } from '@/lib/supabase/api';

// Rotate the practice's referral code. RLS + the backend RPCs enforce
// that only members of the practice can trigger this. We still verify
// auth here so unauth'd callers get a clean 401 instead of a Postgrest
// error.
//
// SEC-5 (H-10, 2026-04-29): owner-gate. Previously any practice MEMBER
// could rotate the code, so a disgruntled practitioner could break the
// owner's referral pipeline (existing /r/{code} links 404 once revoked)
// without the owner noticing. Now restricted to role='owner', matching
// the `/credits/purchase` ownership policy. Rate-limiting is deferred
// to the upcoming Upstash KV wave.
export async function POST(request: Request) {
  const supabase = await getServerClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();
  if (!user) {
    return NextResponse.json({ error: 'not signed in' }, { status: 401 });
  }

  const body = (await request.json().catch(() => null)) as {
    practiceId?: string;
  } | null;
  const practiceId = body?.practiceId;
  if (!practiceId) {
    return NextResponse.json({ error: 'practiceId required' }, { status: 400 });
  }

  // Owner-only. `getCurrentUserRole` returns null for non-members and
  // 'practitioner' for non-owner members; both must collapse to 403.
  const portal = createPortalApi(supabase);
  const role = await portal.getCurrentUserRole(practiceId, user.id);
  if (role !== 'owner') {
    return NextResponse.json({ error: 'forbidden' }, { status: 403 });
  }

  const api = new PortalReferralApi(supabase);
  const revoked = await api.revokeCode(practiceId);
  if (!revoked) {
    return NextResponse.json({ error: 'revoke failed' }, { status: 500 });
  }

  const code = await api.generateCode(practiceId);
  if (!code) {
    return NextResponse.json({ error: 'generate failed' }, { status: 500 });
  }

  return NextResponse.json({ code });
}
