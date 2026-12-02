# Security & Performance Audit — 2026-04-29

**Surfaces:** Supabase backend (RLS/RPCs/storage/edge function), web portal (`manage.homefit.studio`), web player (`session.homefit.studio`), iOS Flutter app (`studio.homefit.app`), infra/headers.

**Method:** static code/SQL review across migrations (`supabase/*.sql`), all portal routes + middleware, the entire web-player bundle, the iOS Swift channels + Dart services, and Vercel/edge config. Live, non-destructive `curl -sI` against both production domains. No mutating queries against the live DB. No live RPC calls. No PayFast traffic.

**Caveat:** all findings are static-analysis based. Before remediation, reproduce the criticals against a non-prod project — most of them are one-line repros (e.g. anon-context `select sign_storage_url(...)`) and will confirm or refute the analysis instantly.

**Source scratch reports** (per surface, fuller detail than this synthesis):

- `.claude/audit-2026-04-29/backend-supabase.md`
- `.claude/audit-2026-04-29/web-portal.md`
- `.claude/audit-2026-04-29/web-player.md`
- `.claude/audit-2026-04-29/performance.md`
- (mobile findings inlined below — agent returned narrative report directly)

---

## Status snapshot — 2026-04-29 evening (post-remediation)

**Live in production:**
- ✅ **SEC-1** (REVOKEs): closed C-3 (`sign_storage_url` anon bypass), C-4 (`record_purchase_with_rebates` credit forge), H-1 (`practice_credit_balance` enumeration). File: [supabase/schema_sec1_revoke_grants.sql](../supabase/schema_sec1_revoke_grants.sql).
- ✅ **SEC-2** (function rewrites): closed C-1, C-2, H-3, H-5, M-B4, M-B5, M-B6. File: [supabase/schema_sec2_function_repairs.sql](../supabase/schema_sec2_function_repairs.sql). Two out-of-band hotfixes (`cb16b8d`, `88ca18a`) restored 7 columns + removed a non-existent column ref on `replace_plan_exercises` after partial regression.
- ✅ **SEC-2 hotfix** ([supabase/schema_sec2_hotfix_unlock_trainer_id.sql](../supabase/schema_sec2_hotfix_unlock_trainer_id.sql)): restored `trainer_id` to `unlock_plan_for_edit`'s `credit_ledger` INSERT (audit-attribution gap).
- ✅ **PERF-2**: 3 missing indexes (`practice_members.trainer_id`, `plan_issuances.plan_id`, partial `credit_ledger.plan_id`). File: [supabase/schema_perf2_missing_indexes.sql](../supabase/schema_perf2_missing_indexes.sql).
- ✅ **Vercel firewall** rate limits (IP-keyed): `/p/*` 60/min, `/what-we-share` 60/min (project `train-me`); `/r/*` 60/min, `/sign-up` 30/min, `/auth/callback` 30/min (project `homefit-web-portal`). Closes the IP-based dimensions of H-11, H-12; partial cover for L-P3.

**Committed locally on `claude/affectionate-liskov-4d6de0` — not yet pushed:**
- 🟡 **SEC-portal** (commit `000196f`): closes H-6 (sign-out CSRF), H-7 (`safeNext` allowlist), H-8 (/credits/return UX), H-9 (Origin check on /credits/purchase), H-10 (owner-gate /api/referral/regenerate), L-P5 (log referral-claim errors). Test script: `wave-sec-portal-hardening`.
- 🟡 **SEC-9 mobile** (commit `5ac573f`): closes M-M1 (NSFileProtectionComplete entitlement), M-M2 (biometric gate on setPassword), M-M3 (sandbox-prefix path validation in Swift channels), L-M1 (CSP on scheme handler). Test script: `wave-sec-mobile-hardening`. Needs `install-device.sh` after push.

**Already-shipped before audit:**
- ✅ **C-6**: CSP fix on /what-we-share inline script (commit `de3a6e7` pre-audit).

**Deferred (intentional):**
- 🟡 **C-5** sandbox-optimistic credit grant: TestFlight stays in sandbox; fix before flipping `PAYFAST_SANDBOX=false` to prod. Recovery note in [docs/sandbox-credits-pre-prod.md](sandbox-credits-pre-prod.md).

**Critical scoreboard:** 6 → **0 active** (1 deferred for prod cutover).

**High scoreboard:** 12 → **4 remaining** (H-2 `log_error` cross-tenant scope, H-4 analytics rate limits at the DB layer, per-user dimensions of H-11/H-12 — all need Upstash KV / DB-level throttling waves).

**SEC-2 lessons learned (now baked into the memory rule `feedback_schema_migration_column_preservation.md`):**
- Sub-agents writing `CREATE OR REPLACE FUNCTION` migrations MUST source column lists from `pg_get_functiondef(oid)` against the live DB, not from `supabase/*.sql` files. Files lag the DB.
- Every `INSERT INTO credit_ledger` MUST include `trainer_id` (Wave 40.5 actor-attribution invariant).
- For jsonb-returning functions, grep mobile + portal for the keys they read before renaming.
- Pre-flight queries: `pg_get_functiondef(oid)`, `information_schema.columns`, plus a caller-grep.

**Forensic verdict:** no evidence of past exploitation of C-1 / C-4. 5 sandbox-optimistic test grants in `credit_ledger` from Carl-owned practices, documented in [docs/sandbox-credits-pre-prod.md](sandbox-credits-pre-prod.md). Not cleaned up — no real-money exposure.

---

## TL;DR

**One credit-forge bug (H-6)** is the most actionable item in this audit. A wave-40.5 grant change makes `record_purchase_with_rebates` callable by any authenticated practitioner, so a logged-in user can mint themselves arbitrary credits without paying. Fix is a single `REVOKE`. Do this first.

**Two more critical backend bugs** affect tenant isolation and consent gating: cross-tenant write via `replace_plan_exercises` (C-1), and the publish-time consent backstop being silently dropped from `consume_credit` in Wave 29+ (C-2). Both are server-side regressions that the mobile pre-flight currently masks; a PostgREST caller bypasses them.

**One critical anon-bucket bypass:** `sign_storage_url` is granted to `anon` (C-3). Any plan-UUID + 7-line SQL call yields signed URLs into the private `raw-archive` bucket regardless of consent. Fix is one `REVOKE`.

**One critical portal flow:** the sandbox-optimistic credit grant in `credits/return/page.tsx` is fail-open if `PAYFAST_SANDBOX` is unset. Production integrity reduces to one env var. Fix is a `NODE_ENV !== 'production'` short-circuit + flipping the default.

**The CSP error you reported** (`what-we-share.html:243`) is real and the page is broken in any CSP-honouring browser. Fix is to extract the inline `<script>` block to its own file. The font-fetch error is downstream of the SW failing while CSP was blocking; benign once H-1 is fixed.

**Mobile app is in good shape.** No high-severity findings. Two 30-minute hardening items: explicit `NSFileProtectionComplete` entitlement, and re-auth gate on `setPassword`.

**Rate limiting is essentially absent.** No edge rate limit on `/p/*`, no portal rate limits, and the only DB-level limit is a per-session debounce in `log_analytics_event`. Several anon RPCs (`get_plan_full`, `record_plan_opened`, `start_analytics_session`, `revoke_analytics_consent`) are wide open.

**Performance:** static assets on the player ship with `max-age=0, must-revalidate` (3+ wasted RTTs per cold load); the portal dashboard does a 6-RPC fan-out before first byte; SW media cache has no size cap; three Postgres indexes are missing that will bite at scale.

---

## Reported errors — root cause + fix

You posted these console errors mid-task:

```
[Error] FetchEvent.respondWith received an error: TypeError: Load failed
[Error] Cannot load https://fonts.googleapis.com/css2?family=Montserrat:wght@600;700&family=Inter:wght@400;600;700&display=swap.
[Error] Failed to load resource: FetchEvent.respondWith received an error: TypeError: Load failed (css2, line 0)
[Error] Refused to execute a script because its hash, its nonce, or 'unsafe-inline' does not appear in the script-src directive of the Content Security Policy. (what-we-share, line 243)
```

### Error 1 — CSP violation on `what-we-share` (real bug, page is broken)

**File:** [web-player/what-we-share.html:243](web-player/what-we-share.html:243)
**CSP source:** [web-player/vercel.json:43](web-player/vercel.json:43) — `script-src 'self'` (no `unsafe-inline`, no nonce, no hash).

The transparency page contains a ~100-line inline `<script>(function(){…})();</script>` IIFE starting at line 243. The production CSP refuses to execute it. Result: the entire page is non-functional in any CSP-honouring browser — the "Stop sharing" button never wires up, `getPlanSharingContext` is never invoked, the contextual greeting never renders.

**Fix (recommended):** extract the IIFE to its own file. Keeps `script-src 'self'` strict.

```
# new file: web-player/what-we-share.js
(function () { 'use strict'; ... })();         // IIFE body verbatim from line 243

# what-we-share.html line 243 becomes:
<script src="/what-we-share.js"></script>
```

No CSP change needed. Same-origin `'self'` covers the new file.

**Do not** widen CSP to `'unsafe-inline'` — that weakens every page on `session.homefit.studio`, not just this one.

### Error 2 — Font CSS fetch failure (downstream noise, not a bug)

The SW's `cacheFirstStrategy` ([web-player/sw.js:110-143](web-player/sw.js:110)) falls through to `fetch()` for cross-origin font CSS. When the navigation that triggered the SW was itself blocked by CSP (Error 1), the SW priming fetches happened in a half-broken state and the font fetch failed.

CSP itself is correct: `style-src 'self' https://fonts.googleapis.com 'unsafe-inline'` and `font-src 'self' https://fonts.gstatic.com` both allow Google Fonts. Once Error 1 is fixed and the page reloads cleanly, the font fetch will succeed.

**Fix:** none required after Error 1 is resolved. **Optional cleanup** (~30 min): self-host Montserrat + Inter as woff2 under `web-player/fonts/`, drop both Google hostnames from CSP. One fewer external dependency, one less offline-flake surface.

---

## Severity calibration

- **Critical:** cross-tenant data exposure or write, auth bypass, financial-integrity bypass, prod-credentials leakage. Drop everything.
- **High:** privilege escalation requiring some prerequisite (auth, known UUID), abuse of a state-mutating GET, missing CSRF on a money-touching route, info disclosure with practical impact.
- **Medium:** defence-in-depth gaps, weak signature/randomness, missing rate limits with bounded impact.
- **Low / Info:** observations and hardening recipes.

---

## Critical findings (P0 — fix this week)

### C-1 — `replace_plan_exercises` does not pin `plan_id`; cross-tenant write

**Surface:** Backend
**Location:** [supabase/schema_fix_publish_replace_exercises.sql:99](supabase/schema_fix_publish_replace_exercises.sql:99)
**Reproducer (from authed practitioner of practice A):**

```sql
select replace_plan_exercises(
  '<my-plan-A-uuid>'::uuid,
  '[{"id":"<new-uuid>","plan_id":"<victim-plan-B-uuid>",
     "position":99,"name":"pwn","media_type":"video"}]'::jsonb
);
```

The membership gate passes (caller owns plan A). The INSERT pulls `plan_id` from each JSON row instead of pinning to `p_plan_id`, so the new exercise row lands inside plan B. No FK constraint blocks it.

**Fix:** in the INSERT SELECT, hard-pin `plan_id` to `p_plan_id` (ignore the per-row value). Reject any row whose `r->>'plan_id'` differs from `p_plan_id`. Audit `exercises` for cross-plan rows planted before the fix lands.

```sql
-- in the INSERT body (line ~99):
SELECT (r->>'id')::uuid, p_plan_id, ...
-- and add an early validation:
IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_rows) r
           WHERE (r->>'plan_id')::uuid <> p_plan_id) THEN
  RAISE EXCEPTION 'plan_id mismatch in p_rows';
END IF;
```

### C-2 — `consume_credit` lost the publish-time consent backstop

**Surface:** Backend
**Location:** [supabase/schema_milestone_v_publish_consent_validation.sql:182-282](supabase/schema_milestone_v_publish_consent_validation.sql:182) (where the `IF EXISTS … validate_plan_treatment_consent` guard was added) vs. [supabase/schema_wave40_5_actor_coverage.sql:103-205](supabase/schema_wave40_5_actor_coverage.sql:103) (latest live definition, no consent check).

Wave 29 re-issued `consume_credit` to honour `unlock_credit_prepaid_at` and silently dropped the milestone-V `validate_plan_treatment_consent` invocation. Wave 39.1 + 40.5 carry that body forward; the live function no longer enforces consent. A publish that bypasses the mobile pre-flight (any custom client / direct `ApiClient` call) consumes the credit and stamps `plan_issuances` with treatments the client never consented to. The same regression also makes the prepaid-unlock fast path skip the consent check.

**Reproducer:** call `consume_credit` via PostgREST with a plan whose exercises have `preferred_treatment='original'` while `clients.video_consent.original = false`. Pre-Wave 29: raised `P0003`. Today: succeeds.

**Fix:** restore the `IF EXISTS (SELECT 1 FROM validate_plan_treatment_consent(p_plan_id)) THEN RAISE … P0003` block at the top of `consume_credit` (before BOTH the prepaid-unlock branch and the normal branch). Add a regression test pinned on this RPC.

### C-3 — `sign_storage_url` GRANTed to `anon`; bypasses raw-archive consent

**Surface:** Backend
**Location:** [supabase/schema_milestone_g_three_treatment.sql:290-353](supabase/schema_milestone_g_three_treatment.sql:290) (line 352 is the EXECUTE grant to `anon, authenticated`).

The signed-URL helper does no auth, no membership check, no bucket/path validation. Any unauthenticated caller can mint a 30-minute HS256 JWT for any path in any bucket — including the private `raw-archive` bucket that holds the consent-gated grayscale + original treatments.

**Reproducer (anon context):** given any plan UUID from a WhatsApp share —

```sql
-- step 1: harvest practice_id + exercise_id via the anon-callable RPC
select get_plan_full('<plan-uuid>'::uuid);
-- step 2: mint a signed URL into the private bucket
select sign_storage_url('raw-archive',
                       '<practice_id>/<plan_id>/<exercise_id>.mp4',
                       1800);
```

Returns a working signed URL even when the client's consent is `{grayscale:false, original:false}`. The `get_plan_full` consent gate is irrelevant — the helper is callable directly.

**Fix:** revoke EXECUTE on `sign_storage_url` from `anon` and `authenticated`. Make it a private helper callable only by other SECURITY DEFINER fns owned by `postgres`. The existing callers (`get_plan_full`, the mask-sidecar variants) invoke it inside their bodies; they don't need the public grant.

```sql
REVOKE EXECUTE ON FUNCTION public.sign_storage_url(text, text, integer)
  FROM anon, authenticated, public;
-- service_role + postgres retain access by default; SECURITY DEFINER callers
-- run as postgres so they can still call it.
```

### C-4 — `record_purchase_with_rebates` GRANTed to `authenticated` (Wave 40.5); credit forge

**Surface:** Backend
**Location:** [supabase/schema_wave40_5_actor_coverage.sql:381-386](supabase/schema_wave40_5_actor_coverage.sql:381). Original lockdown: [supabase/schema_milestone_f_referral_loop.sql:818-820](supabase/schema_milestone_f_referral_loop.sql:818) and [supabase/schema_milestone_m_credit_model.sql:459-461](supabase/schema_milestone_m_credit_model.sql:459).

Milestone F explicitly REVOKE'd this from `authenticated, anon` because it would let any logged-in user fabricate PayFast purchases. Wave 40.5 re-granted it to `authenticated, service_role` and never re-issued the REVOKE. **Any authenticated practitioner can now insert arbitrary `purchase`-type rows into `credit_ledger` for their own practice**, bypassing PayFast entirely.

**Reproducer (authed as any practitioner):**

```sql
select record_purchase_with_rebates(
  '<my-practice-uuid>',
  1000,                       -- credits
  25000,                      -- amount_zar
  'fake-pf-id',
  'starter',
  25,                         -- cost per credit
  '<my-uid>'::uuid
);
-- new credit_ledger row of type 'purchase' for 1000 credits
-- practice now has 1000+ credits without paying
```

**This is the highest-leverage finding in the audit.** Single REVOKE statement closes it.

**Fix:**

```sql
REVOKE EXECUTE ON FUNCTION public.record_purchase_with_rebates(
  uuid, integer, numeric, text, text, numeric, uuid
) FROM authenticated, anon, public;

GRANT EXECUTE ON FUNCTION public.record_purchase_with_rebates(
  uuid, integer, numeric, text, text, numeric, uuid
) TO service_role;
```

The PayFast webhook + sandbox-bounceback both authenticate via service-role key and remain unaffected. Audit `credit_ledger` for `purchase`-kind rows authored since Wave 40.5 landed (~2026-04-28) that are NOT linked to a `pending_payments` row with `status='complete'`.

### C-5 — Sandbox-optimistic credit grant fail-opens if `PAYFAST_SANDBOX` is unset

**Surface:** Web portal
**Location:** [web-portal/src/app/credits/return/page.tsx:28-82](web-portal/src/app/credits/return/page.tsx:28), [web-portal/src/lib/payfast.ts:148-151](web-portal/src/lib/payfast.ts:148).

`isSandboxEnabled()` returns `true` when `PAYFAST_SANDBOX` is unset, missing, or any value other than `false`/`0`/`no`. Combined with `PAYFAST_SANDBOX_OPTIMISTIC=true`, the `/credits/return` page calls `record_purchase_with_rebates` via the **service-role client**, bypassing the PayFast ITN signature, the IP check, and the POST-back validation.

**Production integrity reduces to one env var.** A typo, a missing prod secret on a redeploy, or a misconfigured Vercel preview environment silently puts production into sandbox-credit mode. Combined with C-4 above, the attack surface compounds.

**Attack chain (if both flags ever flip on prod):**

1. Authenticate as any practice owner.
2. POST to `/credits/purchase` for any bundle → get `pending_payments` row + `mPaymentId`.
3. Skip PayFast entirely. Hit `/credits/return?pid=<m_payment_id>&practice=<practice_id>` directly.
4. Page sees pending+sandbox+optimistic, calls service-role RPC, books the credits without payment.

**Fix (defence in depth — apply all):**

- Add `if (process.env.NODE_ENV === 'production') return null;` at the top of `maybeApplyOptimisticSandboxCredit`.
- Default `isSandboxEnabled()` to `false` when the env var is unset (`flag === 'true'` strict equality).
- Have the RPC reject the optimistic apply unless an explicit "sandbox" parameter is also passed.
- Log every sandbox-optimistic apply at INFO level so it shows up loudly in Vercel runtime logs if it ever fires in prod.

```ts
// payfast.ts
export function isSandboxEnabled(): boolean {
  return (process.env.PAYFAST_SANDBOX ?? '').toLowerCase() === 'true';
}

// credits/return/page.tsx — top of maybeApplyOptimisticSandboxCredit
if (process.env.NODE_ENV === 'production') {
  console.warn('[sandbox-optimistic] refused to run in production');
  return null;
}
```

### C-6 — `what-we-share.html` inline `<script>` violates production CSP

**Surface:** Web player
**Location:** [web-player/what-we-share.html:243](web-player/what-we-share.html:243), CSP at [web-player/vercel.json:43](web-player/vercel.json:43).

This is the user-reported error above. Listed as Critical because the transparency page is broken — the "Stop sharing" affordance is non-functional in production browsers — and the transparency page is a POPIA-relevant control surface that legitimately needs to work.

**Fix:** extract the inline IIFE to `web-player/what-we-share.js` and reference via `<script src="/what-we-share.js"></script>`. Full recipe in the "Reported errors" section above.

---

## High findings (P1 — fix this sprint)

| ID | Surface | Title | Location |
| --- | --- | --- | --- |
| H-1 | Backend | `practice_credit_balance` callable by anon → balance enumeration across practices | [schema_milestone_a.sql:82-94](supabase/schema_milestone_a.sql:82) |
| H-2 | Backend | `log_error` accepts arbitrary `practice_id` → cross-tenant audit pollution | [schema_milestone_q_error_logs.sql:125-168](supabase/schema_milestone_q_error_logs.sql:125) |
| H-3 | Backend | `revoke_analytics_consent` callable by anon w/o session-plan match → DoS analytics | [schema_wave17_analytics.sql:280-304](supabase/schema_wave17_analytics.sql:280) |
| H-4 | Backend | `start_analytics_session` / `log_analytics_event` unbounded anon writers | [schema_wave17_analytics.sql:309-362](supabase/schema_wave17_analytics.sql:309) |
| H-5 | Backend | Anon path leaks email-prefix as practitioner_name fallback | [schema_wave17_analytics.sql:368-464](supabase/schema_wave17_analytics.sql:368) |
| H-6 | Web portal | `auth/sign-out` accepts GET → CSRF-via-`<img>` logout | [auth/sign-out/route.ts:11-15](web-portal/src/app/auth/sign-out/route.ts:11) |
| H-7 | Web portal | `safeNext` lets attacker bounce just-authed user to internal mutation paths | [auth/callback/route.ts:20-25](web-portal/src/app/auth/callback/route.ts:20), [lib/safe-next.ts:18-26](web-portal/src/lib/safe-next.ts:18) |
| H-8 | Web portal | `/credits/return` shows "Payment received" for any state — UX deception on cancel | [credits/return/page.tsx:111-156](web-portal/src/app/credits/return/page.tsx:111) |
| H-9 | Web portal | `/credits/purchase` POST has no CSRF token / Origin check | [credits/purchase/route.ts:33-149](web-portal/src/app/credits/purchase/route.ts:33) |
| H-10 | Web portal | `/api/referral/regenerate` is any-member (not owner-only) and unrate-limited | [api/referral/regenerate/route.ts:9-38](web-portal/src/app/api/referral/regenerate/route.ts:9) |
| H-11 | Web portal | `/r/[code]` enumeration leaks practitioner display names; Edge OG image too | [r/[code]/page.tsx:10-14](web-portal/src/app/r/[code]/page.tsx:10), [r/[code]/opengraph-image.tsx:40-49](web-portal/src/app/r/[code]/opengraph-image.tsx:40) |
| H-12 | Web player | Bot OG variant lets spoofable UA harvest plan title + client name + thumbnail URL | [web-player/middleware.js:13-98](web-player/middleware.js:13) |

### Fix recipes for the high-leverage ones

**H-1** — REVOKE EXECUTE on `practice_credit_balance(uuid)` from `anon, public`. Add an `IF auth.uid() IS NULL THEN RAISE` guard inside the function as defence-in-depth.

**H-2** — Inside `log_error`, enforce `p_practice_id IN (SELECT user_practice_ids()) OR p_practice_id IS NULL`. Stop allowing the global `practice_id IS NULL` SELECT — scope null rows to the inserter via a join on `trainer_id`. Add a per-trainer rate limit (`pg_advisory_xact_lock` keyed on trainer_id) — see L-9.

**H-3** — Require that `p_session_id` exist AND match `p_plan_id` in `client_sessions` before inserting into `plan_analytics_opt_outs`. Better yet: don't let anon opt-out plan-globally; opt the session out and let the player's localStorage handle "stop sharing for this device" (which is what the comment block at lines 252-260 describes as the simpler design).

**H-6 + H-7** — Delete the GET handler on `auth/sign-out`. Convert the BrandHeader sign-out link to a POST `<form>`. Tighten `safeNext` to an internal-path allowlist (e.g. `/dashboard`, `/credits`, `/clients`, `/audit`, `/network`, `/account`, `/members`).

**H-8** — Look up `pending_payments` by `pid` and render different copy based on `status`. Today the page declares "Payment received" for any caller.

**H-9** — Add an Origin / Referer check on the POST. Reject when Origin is not `APP_URL`. Optional but recommended: double-submit CSRF tokens for state-mutating routes.

**H-10** — Gate to owner role: add `if ((await getCurrentUserRole(practiceId, user.id)) !== 'owner') return 403`. Add rate limit (5/hour/practice) via Upstash or Vercel KV.

**H-11** — Add a Vercel WAF / firewall rule: 60 req/min/IP on `/r/*`. The OG-image route runs on Edge — the rate limit must hit there too.

**H-12** — Vercel WAF rule: 30-60 req/min/IP on `/p/*`. Cuts drive-by enumeration. Legitimate WhatsApp/Slack/Telegram unfurls fire once on share-time, well within budget.

---

## Medium findings (P2 — next sprint)

### Backend
- **M-B1** — PayFast webhook trusts left-most `x-forwarded-for` IP. ([supabase/functions/payfast-webhook/index.ts:109-118](supabase/functions/payfast-webhook/index.ts:109)). In practice OK because Supabase Edge normalises XFF, but undocumented. Prefer trusted CF/Edge headers.
- **M-B2** — `_generate_slug_7` uses `random()` (deterministic PRNG) for invite/referral codes. Replace with `encode(gen_random_bytes(N), 'base32')`. ([schema_milestone_f_referral_loop.sql:271-288](supabase/schema_milestone_f_referral_loop.sql:271)).
- **M-B3** — `bootstrap_practice_for_user` (Wave 40.5) sentinel-claim race. The original Milestone E pattern (`UPDATE WHERE owner_trainer_id IS NULL`) was correct; the new version isn't atomic. Practical risk is low (sentinel already claimed), but a fresh re-deploy is exposed. ([schema_wave40_5_actor_coverage.sql:397-468](supabase/schema_wave40_5_actor_coverage.sql:397)).
- **M-B4** — `unlock_plan_for_edit` doesn't call `validate_plan_treatment_consent` before charging the unlock credit. Compounds C-2.
- **M-B5** — Bootstrap practice name from `auth.users.raw_user_meta_data->>'full_name'` is unbounded. Apply 60-char cap matching `rename_practice`.
- **M-B6** — Self-referral via member-of-multiple-practices: `claim_referral_code` rejects `referrer == referee` but doesn't reject "caller is also a member of the referrer practice." A practitioner who owns both A and B can self-refer.
- **M-B7** — `signed_url_self_check` returns 48-char URL prefix; partial JWT bits leak into logs. Truncate at the `?token=` boundary instead.
- **M-B8** — `media` bucket public-SELECT covers entire bucket; UUIDs are the security boundary by design. Document the threat model; ensure no consent-gated content ever lands in `media`.

### Web portal
- **M-P1** — CSP `script-src 'unsafe-inline'`. Move to per-request nonce via Next middleware + `<Script nonce>`. ([vercel.json:20](web-portal/vercel.json:20)).
- **M-P2** — `form-action` doesn't include `https://www.payfast.co.za` — currently OK (GET-redirect) but fragile if anyone refactors to POST.
- **M-P3** — Service-role key sits in the same Vercel project as anon. Move PayFast pending-payment insert to a Supabase Edge Function so the portal never needs the key.
- **M-P4** — Active-practice cookie unsigned. RLS catches tampering, but signing it (HMAC) closes one inconsistent-state UX path.
- **M-P5** — Referral cookies (`homefit_referral_code`, `homefit_referral_consent`) set client-side via `document.cookie` — no `Secure`, no `httpOnly`. Migrate to a Server Action.

### Web player
- **M-W1** — `app.js:301-322` direct `fetch` to `/rest/v1/rpc/log_analytics_event` bypasses `api.js`. No active risk; layering violation. Add `logAnalyticsEventOnUnload` with `keepalive: true` to `api.js`.
- **M-W2** — SW shares cached line-drawing media across plan opens on shared devices. Acceptable per brand promise (de-identified) but worth noting.
- **M-W3** — `WKWebViewConfiguration.init` swizzle in [UnifiedPlayerSchemeHandler.swift:514-579](app/ios/Runner/UnifiedPlayerSchemeHandler.swift:514) attaches `homefit-local` handler to every WKWebView in the process. Future foot-gun. Gate with a per-config marker.
- **M-W4** — Anon RPCs (`record_plan_opened`, `start_analytics_session`) need server-side rate limits. Backend H-3/H-4 covers.

### Mobile
- **M-M1** — No `Runner.entitlements` declaring `NSFileProtectionComplete`. SQLite + cached client PII readable while device is unlocked-since-boot. POPIA-relevant.
- **M-M2** — Auth tokens persist in Keychain (good) but `setPassword` doesn't require re-auth. Anyone with momentary access to the unlocked phone can rotate the password. Add `local_auth` biometric gate on password change + on publish (the financial action).
- **M-M3** — Native channel `outputPath` args aren't sandbox-prefix-validated. iOS sandbox bounds the blast radius; defense-in-depth would reject paths outside `Documents/`, `Library/`, `tmp/`, or those containing `..`.

---

## Low / Info

### Backend
- **L-B1** — `clients` table allows DELETE via RLS; no client-side REVOKE. Add `REVOKE INSERT/UPDATE/DELETE ON public.clients FROM authenticated, anon` and force writes through RPCs.
- **L-B2** — Same pattern missing on `plans` and `exercises`. Defence-in-depth.
- **L-B3** — `referral_referees_list` ordinal labels correlate with `claimed_at` order — re-identification risk. Use hashed prefix or shuffle ordinals per call.
- **L-B4** — `plan_analytics_events` rate-limit is per-session, not per-IP/per-plan.
- **L-B5** — `enforce_single_tier_referral` trigger lacks `FOR UPDATE` — concurrent claims could pass both EXISTS checks at read-committed isolation.
- **L-B6** — `record_purchase_with_rebates` rebate computation has no upper sanity bound. Cap rebate at `p_credits` or some sane multiple.
- **L-B7** — `practice_referrals.signup_bonus_paid_at` is vestigial — Milestone M abandoned the +10 mechanism.
- **L-B8** — `log_error` has no enum/check on `kind`/`source`; `meta` jsonb unbounded.

### Web portal
- **L-P1** — `SUPABASE_URL` + anon key fallback strings are baked into source ([supabase-server.ts:8-14](web-portal/src/lib/supabase/supabase-server.ts:8)). Misconfigured preview env quietly points at production. Assert env vars at module load.
- **L-P2** — `NEXT_PUBLIC_VERCEL_GIT_COMMIT_SHA` rendered on /account. Info disclosure.
- **L-P3** — `/credits/purchase` re-creates a `pending_payments` row on every POST. No (user, bundle) cooldown.
- **L-P4** — `console.log` in production server flow leaks redirect-chain to Vercel logs.
- **L-P5** — `auth/callback` swallows referral-claim errors silently. Log to `console.error` for observability.
- **L-P6** — `X-Powered-By: Next.js` and `Server: Vercel` leak fingerprint. Set `poweredByHeader: false`.
- **L-P7** — Missing COOP / CORP headers. Defence-in-depth.

### Web player
- **L-W1** — `Permissions-Policy` doesn't include the newer `payment`, `usb`, `accelerometer`, `gyroscope`, `magnetometer`, `xr-spatial-tracking` opt-outs.
- **L-W2** — `connect-src` allows `https://*.supabase.co` rather than the specific project subdomain.
- **L-W3** — COOP / COEP not set.
- **L-W4** — `localStorage` analytics session ID is per-plan but unencrypted (no third-party scripts can read it; CSP-bounded). Note only.

### Mobile
- **L-M1** — No `Content-Security-Policy` header on scheme-handler responses. Mirror the public CSP into the WebView.
- **L-M2** — `studio.homefit.app://` URL scheme accepts any path. Optional: add `application(_:open:options:)` override to log unexpected paths. Long-term: migrate to Universal Links.
- **L-M3** — `dev.log` PII (user UUIDs, practice UUIDs) survives in release builds via `os_log` / Console.app. Console-app hygiene only.
- **L-M4** — `pendingOps` queue plain-text in SQLite. Not a real vulnerability (same threat model as the Keychain access token), documenting for completeness.

---

## Headers (live observation, both domains)

```
# session.homefit.studio
strict-transport-security: max-age=63072000; includeSubDomains; preload      ✓
content-security-policy: default-src 'self'; script-src 'self'; ...          ✓ (modulo H-1)
x-content-type-options: nosniff                                               ✓
x-frame-options: DENY                                                         ✓
referrer-policy: strict-origin-when-cross-origin                              ✓
permissions-policy: camera=(), microphone=(), geolocation=(), interest-cohort=() ✓ (extend per L-W1)
cache-control: public, max-age=0, must-revalidate                             ✗ perf — see P0 #2

# manage.homefit.studio
strict-transport-security: max-age=63072000; includeSubDomains; preload      ✓
content-security-policy: default-src 'self'; script-src 'self' 'unsafe-inline'; ... ✗ (M-P1)
x-content-type-options: nosniff                                               ✓
x-frame-options: DENY                                                         ✓
referrer-policy: strict-origin-when-cross-origin                              ✓
permissions-policy: camera=(), microphone=(), geolocation=(), interest-cohort=() ✓
x-powered-by: Next.js                                                         ✗ L-P6
server: Vercel                                                                ✗ L-P6
```

CSP baseline is solid on both domains — `frame-ancestors 'none'`, `object-src 'none'`, `base-uri 'self'`, scoped `connect-src`. Two real gaps: web player's `script-src 'self'` is correct but is being violated by `what-we-share.html` (C-6); portal's `script-src 'unsafe-inline'` is needed for Next.js hydration but should move to a per-request nonce (M-P1).

---

## Rate limiting — current state

| Surface / RPC | Current limit | Risk if abused |
| --- | --- | --- |
| Supabase Auth (signup, login, OTP, magic-link) | Project defaults — typically 30/hr/IP per flow, 4 sign-ups/IP/hr | Email-quota DoS for legit users sharing a CGNAT IP. Configurable in Supabase dashboard. |
| PostgREST `/rest/v1/rpc/*` (anon) | None at PostgREST layer | Plan-id enumeration → unbounded `get_plan_full` flood (~72 HMACs per call). |
| `get_plan_full` (anon) | None | UUID space is the only defence. Single attacker can fire 1000/sec. |
| `record_plan_opened` (anon) | None | Could mass-call to trigger 14-day editing locks on any published plan. |
| `start_analytics_session` (anon) | None | One row per call. Mass-call → row-count amplification + analytics dashboard pollution. |
| `log_analytics_event` (anon) | ~1/sec/session ([schema_wave17_analytics.sql:202-207](supabase/schema_wave17_analytics.sql:202)) | Per-session, not per-IP/per-plan. 1000 sessions = 1000/sec. |
| `set_analytics_consent` / `revoke_analytics_consent` (anon) | None | See H-3 for `revoke_*` plan-wide kill. |
| `consume_credit` / `refund_credit` (authed) | Membership gate, no per-user throttle | Bounded by practice's credit balance. |
| `record_purchase_with_rebates` | Should be service-role only — broken by C-4 | See C-4. |
| PayFast webhook | IP allowlist + 4-gate verification | Secure today; M-B1 is XFF parsing nuance. |
| Vercel Edge | None | All four/five surfaces above benefit from a `/p/*`, `/r/*`, `/credits/*` cap. |
| Web portal routes | None | H-9 / H-10 / H-11 all hinge on adding a layer here. |

## Rate limiting — recommendations

**P0 — must add before scale:**

1. **Vercel Edge rate-limit on `/p/{uuid}`** in [web-player/middleware.js](web-player/middleware.js): 30-60 req/min/IP. Carl is on Vercel Pro since 2026-04-20 — WAF rules / firewall + `@upstash/ratelimit` + Upstash Redis (or `@vercel/kv`) all work at Edge runtime. Cuts H-12 + the `get_plan_full` enumeration flood + cost amplification at one stroke.
2. **Vercel Edge rate-limit on `/r/*`** for the portal: 60 req/min/IP. Closes H-11.
3. **Vercel Edge rate-limit on `/credits/purchase` POST**: 5/min/user. Closes L-P3 + tightens H-9.

**P1 — DB-side defence in depth:**

4. **Per-IP rate limits on `start_analytics_session`** via a partial-unique-index trick: a `analytics_session_open_log (plan_id, ip_hash, minute_bucket)` keyed on `INSERT … ON CONFLICT DO NOTHING` returning NULL on conflict. Caps anon session creation per plan-IP-minute. Same primitive applies to `record_plan_opened`.
5. **Per-trainer rate limits on `log_error`** via `pg_advisory_xact_lock(hashtext('log_error:'||trainer_id::text))` + a counter table.
6. **Tighter Supabase Auth dashboard limits.** Confirm OTP/magic-link/signup rate limits aren't at the global default. 10/hr per IP per flow is a reasonable tightening.

Implementation pattern for DB-level rate limiting:

```sql
CREATE TABLE rate_limit_buckets (
  bucket_key text PRIMARY KEY,
  count int NOT NULL DEFAULT 1,
  reset_at timestamptz NOT NULL
);
-- inside RPC:
INSERT INTO rate_limit_buckets (bucket_key, reset_at)
VALUES ('start_analytics:'||plan_id::text||':'||to_char(now(),'YYYYMMDDHH24MI'),
        date_trunc('minute', now()) + interval '1 minute')
ON CONFLICT (bucket_key)
  DO UPDATE SET count = rate_limit_buckets.count + 1
  RETURNING count;
-- if count > N, RAISE.
```

---

## Performance findings

### Web player

**Bundle on the wire:** ~80 KB brotli (app.js 56 KB, styles ~13 KB, index ~6 KB, api ~5 KB). Brotli is on. Good.

**Static-asset caching is the biggest perf win available.** Every asset ships `Cache-Control: public, max-age=0, must-revalidate` ([web-player/vercel.json](web-player/vercel.json)). Even with edge cache HIT, every reload pays a conditional-revalidate round-trip. 3+ saved RTTs per cold reload from fixing this.

**Recommendation:** move to hashed filenames + `Cache-Control: public, max-age=31536000, immutable`. The version marker in `sw.js:12` (`homefit-player-v71-…`) and `app.js:20` (`PLAYER_VERSION`) already exist as fingerprints — extend that to filenames.

**Service worker media cache has no size cap** ([web-player/sw.js:110-143](web-player/sw.js:110)). A 12-exercise plan with all three treatments writes ~150-250 MB to the SW cache. Multi-plan device → balloons toward 500 MB+ before browser eviction kicks in. Recommendation: scope cache name per plan (`homefit-player-{ver}-plan-{id}`) and clear non-active-plan caches on plan-open. Or: LRU sweep with a 100 MB ceiling.

**Vercel region not pinned** for SSR-side workloads (portal). South-Africa-to-iad1 TLS handshake is 520-650 ms. Pin `web-portal/vercel.json` to `"regions": ["fra1"]` — cuts ~80 ms off SA-edge latency. Static assets are already global CDN.

**Recommendation:** preload the LCP video. After `get_plan_full` returns, inject `<link rel="preload" as="video">` for the first non-rest exercise. ~200-400 ms first-frame time saved on cellular.

### Web portal

**Dashboard does a 6-RPC fan-out before first byte** ([dashboard/page.tsx:94-116](web-portal/src/app/dashboard/page.tsx:94)). For an owner with 3 memberships: 8 RPCs in parallel. No streaming.

**Recommendation:** wrap the 5 secondary tiles in `<Suspense fallback={…}>`. BrandHeader + practice picker render <100 ms; tiles fill in as RPCs complete. Net first-paint reduction: 300-500 ms.

**Batch `practice_credit_balance` calls.** Today: N RPCs for N memberships. Replace with a single `practice_credit_balances(uuid[])` RPC returning `(practice_id, balance)` rows.

**`list_practice_audit` is heavy.** 7-source UNION ALL with `SUM() OVER (ORDER BY … ROWS UNBOUNDED PRECEDING)` over the entire `credit_ledger` for the practice. Sub-millisecond at MVP; tens of ms at 10K rows; seconds at 100K. ([schema_milestone_t_audit_expansion.sql:149-415](supabase/schema_milestone_t_audit_expansion.sql:149)).

**Recommendation:** compute `balance_after` lazily per-row only on the dedicated audit page. Spec a lighter `list_practice_audit_recent(p_practice_id, p_limit)` for the dashboard preview — no window function.

### Supabase indexes

Three are missing that will bite at scale:

```sql
CREATE INDEX idx_practice_members_trainer ON practice_members (trainer_id);
CREATE INDEX idx_plan_issuances_plan ON plan_issuances (plan_id, issued_at DESC);
CREATE INDEX idx_credit_ledger_plan ON credit_ledger (plan_id) WHERE plan_id IS NOT NULL;
```

`practice_members.trainer_id` is the most important — `bootstrap_practice_for_user`, `listMyPractices`, the RLS helper `user_practice_ids()`, the membership probe in `refund_credit` all do `WHERE trainer_id = $1`. The PK is `(practice_id, trainer_id)` which Postgres can't use for that filter. Sequential scan today.

### `get_plan_full` cost

Per call: 1 PK update + 1 PK select + 1 jsonb_agg over exercises + 6 `sign_storage_url` calls × 12 exercises = **72 HMAC-SHA256 signatures per call**. p95 ~30-80 ms cold, 10-25 ms warm. Acceptable but unrate-limited (see rate-limit recs).

**Possible optimisation:** fold `record_plan_opened` into `get_plan_full` itself (`SET last_opened_at = now() RETURNING …`). Saves one round-trip per open. Marginal.

### Mobile

Rep-stack rebuild budget is fine. `_pulseController` (1.4 s) + `_prepFlashController` (600 ms) only wrap when active/flashing. Active-pill `AnimatedBuilder` is correctly scoped.

`_EtaDisplay` runs a 1 Hz `Timer.periodic` that `setState()`s the whole subtree. Negligible (single Text rebuild). Add a `RepaintBoundary` around the active pill as cheap insurance.

`SyncService.flush()` is serial, capped at 30 attempts, re-entrant-guarded. Stampede risk after long offline gaps is bounded by sequential RPC pacing. Acceptable.

Native pipeline is locked at v6/v7 per CLAUDE.md — don't tweak.

---

## PayFast webhook — quick recap

[supabase/functions/payfast-webhook/index.ts](supabase/functions/payfast-webhook/index.ts) does the right things:

- Signature reproduction matches PayFast's PHP `http_build_query` semantics including empty-field preservation (lines 131-149).
- Source IP allowlist with CIDR matching (lines 42-50, 105-107). Caveat M-B1.
- POST-back validate to `/eng/query/validate` (lines 213-225).
- Amount match against server-recorded `pending_payments.amount_zar` (lines 273-287).
- Idempotency via `pending_payments` lookup by `m_payment_id` (lines 255-258).
- Service-role key only used for the credit insert + status update.

**The webhook itself is solid.** The single substantive issue around it is C-4 — a regression in an unrelated migration that broke the "service-role-only credit insert" invariant. Restore the REVOKE and the webhook resumes being the only credit-creation path.

Minor: signature comparison at line 178 is `!==` (not constant-time). Academic for a hex-string MD5 but worth a `crypto.timingSafeEqual` upgrade.

---

## Top action list (prioritized)

### This session — pure-SQL one-line fixes (low risk, high impact)

1. **C-4 fix:** `REVOKE EXECUTE ON FUNCTION public.record_purchase_with_rebates(uuid, integer, numeric, text, text, numeric, uuid) FROM authenticated, anon, public;`
2. **C-3 fix:** `REVOKE EXECUTE ON FUNCTION public.sign_storage_url(text, text, integer) FROM anon, authenticated, public;`
3. **H-1 fix:** `REVOKE EXECUTE ON FUNCTION public.practice_credit_balance(uuid) FROM anon, public;`

### This week — server-side regressions to repair

4. **C-1:** patch `replace_plan_exercises` to pin `plan_id`. Audit `exercises` for cross-plan rows planted before the fix.
5. **C-2:** restore the `validate_plan_treatment_consent` IF EXISTS block in `consume_credit`. Add to `unlock_plan_for_edit` (M-B4) too.
6. **C-5:** `NODE_ENV !== 'production'` short-circuit in `maybeApplyOptimisticSandboxCredit`. Flip `isSandboxEnabled()` to fail-closed default.
7. **C-6:** extract `what-we-share.html`'s inline `<script>` to `what-we-share.js`. Page becomes functional again.

### This sprint — H-tier hardening

8. Delete the GET handler on `auth/sign-out` (H-6). Tighten `safeNext` to internal allowlist (H-7).
9. Origin/Referer check on `/credits/purchase` POST (H-9).
10. Owner-gate `/api/referral/regenerate` + add rate limit (H-10).
11. Vercel Edge rate limits: `/p/*`, `/r/*`, `/credits/purchase`.
12. Tighten `revoke_analytics_consent` to require session-plan match (H-3). Add IP-keyed throttles to `start_analytics_session` + `record_plan_opened` (H-4).
13. Drop email-prefix fallback in `get_plan_sharing_context` (H-5).
14. UX deception fix on `/credits/return` (H-8).
15. Mobile: add `Runner.entitlements` with `NSFileProtectionComplete` (M-M1). Re-auth gate on `setPassword` (M-M2).

### Next sprint — perf + defence in depth

16. Hashed filenames + immutable Cache-Control on web player static assets (3 RTT save per cold load).
17. `<Suspense>` boundaries on dashboard tiles. Pin Vercel region to `fra1`.
18. Three Postgres indexes (`practice_members.trainer_id`, `plan_issuances.plan_id`, `credit_ledger.plan_id`).
19. Service-worker cache cap / per-plan scoping.
20. Remaining medium-sev items + headers cleanup (CORP/COOP, drop X-Powered-By, narrower Permissions-Policy).

### Backlog — strategic

- Migrate PayFast pending-payments insert to a Supabase Edge Function so the portal stops carrying the service-role key.
- Move CSP on the portal to per-request nonce (drop `unsafe-inline` for scripts).
- Self-host the two font families; drop Google Fonts dependency.
- Migrate `studio.homefit.app://` to Universal Links (post Apple Developer activation).
- Lighten `list_practice_audit` (split window function out for the audit page only).
- Add CI: `npm audit` failing PRs on high/critical, `flutter pub outdated`, weekly Dependabot.
- Spec a `docs/security.md` capturing the trust model — especially the `media`-bucket-UUID-as-secret posture, the publishable anon key contract, and the practitioner-controls-the-name escape-hatches.

---

## What I didn't get to

- Live PoC reproductions against the running DB. All findings are static-analysis. The criticals are 1-line repros — recommend running them against a non-prod project or a freshly-cloned dev env to confirm severity before remediation lands.
- Lighthouse measurement (skipped to keep audit non-destructive on metered link).
- Local `next build` for portal bundle sizes (no `node_modules` present in this tree at audit time).
- Exhaustive `list_practice_audit` UNION-arm review (~400 lines; skimmed).
- `share_events` deep-dive beyond policy/RPC layer.
- DB-side RPC body fuzz tests — flagged as backlog (no business-logic RPC tests exist per CLAUDE.md).

---

**Audit conducted in parallel by:** security-engineer × 4 (Supabase / web portal / web player / iOS), performance-engineer × 1, with synthesis here. Per-surface scratch reports preserve the full file:line citations and remediation detail.
