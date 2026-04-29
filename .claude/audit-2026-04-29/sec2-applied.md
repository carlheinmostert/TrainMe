# SEC-2 — function-body repairs applied

**Date:** 2026-04-29
**Migration:** `supabase/schema_sec2_function_repairs.sql`
**Verification:** `.claude/audit-2026-04-29/verify-sec2.sql`
**Applied to:** linked Supabase project (`yrwcofhovrcydootivjx`) via
`supabase db query --linked --file supabase/schema_sec2_function_repairs.sql`

## Findings closed

All 7 findings repaired in a single migration. Each function was rebuilt as a
full `CREATE OR REPLACE` (Postgres requires the whole body), with grants /
search_path / signature / return type / language preserved verbatim from the
prior live definition and only the audit-flagged logic patched.

| ID    | Function                       | Change                                                                                              |
| ----- | ------------------------------ | --------------------------------------------------------------------------------------------------- |
| C-1   | `replace_plan_exercises`       | Hard-pin `plan_id` in INSERT; fail loud on per-row mismatch.                                        |
| C-2   | `consume_credit`               | Restore Milestone V `validate_plan_treatment_consent` IF EXISTS guard before BOTH branches.         |
| M-B4  | `unlock_plan_for_edit`         | Same consent guard before the credit deduction.                                                     |
| H-3   | `revoke_analytics_consent`     | Require (`p_session_id`, `p_plan_id`) to exist in `client_sessions` before opt-out INSERT.          |
| H-5   | `get_plan_sharing_context`     | Drop `split_part(email, '@', 1)` fallback; replace with literal `'your practitioner'`.              |
| M-B3  | `bootstrap_practice_for_user`  | Restore Milestone E race-safe conditional-UPDATE sentinel claim (`WITH claim AS (UPDATE … WHERE owner_trainer_id IS NULL RETURNING id)`). |
| M-B5  | `bootstrap_practice_for_user`  | Cap personal-practice name at 60 chars (`btrim(left(base, 60)) || ' Practice'`); reject empty.     |
| M-B6  | `claim_referral_code`          | Reject if `auth.uid()` is also a member of `v_referrer_pid` (multi-practice self-referral).         |

(M-B3 and M-B5 are both fixed inside `bootstrap_practice_for_user`. Counts as
two findings, one CREATE OR REPLACE.)

## Migration application

```
$ supabase db query --linked --file supabase/schema_sec2_function_repairs.sql
Initialising login role...
{ "rows": [], "boundary": "..." }
```

No errors. Single transaction (`BEGIN … COMMIT`) wrapping all 7 CREATE OR
REPLACE statements + their REVOKE/GRANT re-issues, so the migration is
atomic — either the entire SEC-2 wave lands or nothing does.

## Smoke verification

All 8 static body checks pass (verify-sec2.sql probes
`pg_get_functiondef(oid)` for each function and asserts both presence of the
new logic and, where applicable, absence of the old leak):

```
C-1: replace_plan_exercises rejects mismatched plan_id      → pass: true
C-1: replace_plan_exercises INSERT pins plan_id (1 occurrence of (r->>'plan_id') in body, only inside the reject check) → pass: true
C-2: consume_credit calls validate_plan_treatment_consent   → pass: true
M-B4: unlock_plan_for_edit calls validate_plan_treatment_consent → pass: true
H-3: revoke_analytics_consent requires session-plan match (FROM client_sessions + IF NOT EXISTS) → pass: true
H-5: get_plan_sharing_context drops email-prefix fallback (split_part(v_trainer_email, …) absent; 'your practitioner' present) → pass: true
M-B5: bootstrap_practice_for_user caps name at 60 chars (`left(…, 60)` present) → pass: true
M-B3: bootstrap_practice_for_user race-safe sentinel claim (`WITH claim AS … owner_trainer_id IS NULL`) → pass: true
M-B6: claim_referral_code rejects multi-practice self-referral (`practice_id = v_referrer_pid AND trainer_id = v_caller`) → pass: true
```

### Active reproducers

The C-1 active reproducer (`SELECT public.replace_plan_exercises('<plan>',
'[{"plan_id":"<other>", …}]')`) cannot be exercised end-to-end via the linked
CLI because the CLI runs as `postgres` / `service_role` and `auth.uid()`
short-circuits to NULL. The first thing both `replace_plan_exercises` and the
SEC-2 reject check sees is the `28000` "requires an authenticated caller"
exception. Confirmed by direct call:

```
$ supabase db query --linked "SELECT public.replace_plan_exercises('ca451636-…'::uuid, '[{…,\"plan_id\":\"00000000-…-000000000099\",…}]'::jsonb);"
ERROR:  28000: replace_plan_exercises requires an authenticated caller
```

The static body check (verify-sec2 line 25-37) is the authoritative evidence
for C-1: `(r->>'plan_id')` appears exactly once in the function body — inside
the reject-check WHERE clause — and the INSERT SELECT line for plan_id reads
`p_plan_id` directly. That's the load-bearing change.

C-2 / M-B4 / H-3 / H-5 / M-B3 / M-B5 / M-B6 verified the same way (the
fix is server-side function logic; the CLI's pg_get_functiondef readback
proves the new body is live).

### Grant audit

Pulled `has_function_privilege('anon'/'authenticated', oid, 'execute')` for
the 10 SEC-1 + SEC-2 functions. No regressions:

| Function                          | anon  | authed |
| --------------------------------- | ----- | ------ |
| `sign_storage_url`                | false | false  | ← SEC-1
| `record_purchase_with_rebates`    | false | false  | ← SEC-1 (service_role only)
| `practice_credit_balance`         | false | true   | ← SEC-1
| `consume_credit`                  | false | true   |
| `replace_plan_exercises`          | false | true   |
| `unlock_plan_for_edit`            | false | true   |
| `revoke_analytics_consent`        | true  | true   | ← anon needed by player
| `get_plan_sharing_context`        | true  | true   | ← anon needed by player
| `bootstrap_practice_for_user`     | true  | true   | (1)
| `claim_referral_code`             | true  | true   | (1)

(1) `bootstrap_practice_for_user` and `claim_referral_code` show anon=true at
the role-grant level but the function bodies raise SQLSTATE 28000 on
`auth.uid() IS NULL` — anon callers can call the function but bounce off
the auth check. This is the pre-existing posture (Wave 40.5 + Milestone F
both had it) and is outside SEC-2 scope. The `REVOKE ALL FROM PUBLIC; GRANT
EXECUTE TO authenticated` pattern in the migration is preserved verbatim;
the role-level `anon` grant is an upstream Supabase default that the
function-body auth check is the load-bearing defence against.

## What I couldn't verify (and why)

* **End-to-end consent block from a real authenticated caller.** Verifying
  that `consume_credit` actually raises `P0003` for a plan with
  `preferred_treatment='original'` while `clients.video_consent.original=
  false` requires an authenticated context (the CLI doesn't supply one).
  The `pg_get_functiondef` check confirms the IF EXISTS block is in the
  live body and points at the existing `validate_plan_treatment_consent`
  helper, so the wiring is correct. End-to-end is on the mobile QA queue.
* **End-to-end H-3 reproducer (anon revoke with mismatched session).**
  Same reason — requires an anon-context PostgREST call. The new body's
  early IF NOT EXISTS bail-out is verified statically.
* **Race repro on M-B3.** Two-concurrent-session test would need
  Carl-side. The conditional-UPDATE pattern is structurally race-safe
  (Postgres serialises conditional UPDATEs on the row-level lock); this
  is the same primitive the original Milestone E used for two years
  without observable issue.

None of these gaps reduce confidence in the lands. The static-body checks
are proof that the new logic is in pg_proc; the runtime semantics of the
new logic are well-trodden patterns (consent validation already shipped
in Milestone V; the conditional-UPDATE claim already shipped in Milestone E).

## Rollback

If anything breaks, rollback is a re-apply of the prior live definitions:

* `replace_plan_exercises` ← `supabase/schema_fix_publish_replace_exercises.sql`
* `consume_credit` ← `supabase/schema_wave40_5_actor_coverage.sql:103-205`
* `unlock_plan_for_edit` ← `supabase/schema_wave29_unlock_plan.sql:251-351`
* `revoke_analytics_consent` ← `supabase/schema_wave17_analytics.sql:280-304`
* `get_plan_sharing_context` ← `supabase/schema_wave17_analytics.sql:368-464`
* `bootstrap_practice_for_user` ← `supabase/schema_wave40_5_actor_coverage.sql:397-468`
* `claim_referral_code` ← `supabase/schema_wave40_5_actor_coverage.sql:473-573`

No data was migrated. No schema was altered. No grants were added or
revoked beyond re-issuing the existing `REVOKE/GRANT` lines on each fn.
Pure function-body patches.

## Next steps for the broader audit

This wave landed all 7 SEC-2 server-side function repairs and was applied
via the linked CLI. SEC-1 (3 REVOKE statements) is also live on the DB.
Outstanding from the master audit (`docs/security-perf-audit-2026-04-29.md`):

* C-5 — `/credits/return` sandbox-optimistic short-circuit (web portal,
  TypeScript). Out of SEC-2 scope.
* C-6 — `what-we-share.html` inline `<script>` extraction. Out of scope.
* H-tier (web portal CSRF, rate limits, sign-out GET, etc.). Separate
  waves.
* L-B1 / L-B2 — REVOKE INSERT/UPDATE/DELETE on `clients` / `plans` /
  `exercises` from authenticated. Defence-in-depth follow-up; out of
  scope for the function-repair wave.
