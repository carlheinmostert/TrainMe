-- ============================================================================
-- SEC-2: Function-body repairs for seven SECURITY DEFINER findings
-- ============================================================================
-- Closes the following findings from the 2026-04-29 security audit
-- (docs/security-perf-audit-2026-04-29.md and
--  .claude/audit-2026-04-29/backend-supabase.md):
--
--   C-1   replace_plan_exercises    — does not pin plan_id; cross-tenant write.
--                                    Hard-pin INSERT plan_id to p_plan_id and
--                                    raise loud on any per-row mismatch.
--
--   C-2   consume_credit            — Wave 29+ silently dropped the milestone-V
--                                    publish-time consent backstop. Restore the
--                                    validate_plan_treatment_consent IF EXISTS
--                                    block at the top, BEFORE both the prepaid-
--                                    unlock fast path and the normal branch.
--
--   M-B4  unlock_plan_for_edit      — does not validate consent before charging
--                                    the unlock credit. Add the same backstop
--                                    early in the function so a malformed plan
--                                    can't pre-pay an unlock.
--
--   H-3   revoke_analytics_consent  — anon-callable, accepted unmatched
--                                    (session_id, plan_id) and would still
--                                    insert plan-globally into
--                                    plan_analytics_opt_outs. Require the
--                                    pair to actually exist in client_sessions
--                                    before inserting; quiet no-op otherwise.
--
--   H-5   get_plan_sharing_context  — leaked the practitioner email-prefix as
--                                    practitioner_name fallback on the anon
--                                    path. Fall back to 'your practitioner'
--                                    instead. display_name / full_name chain
--                                    is unchanged.
--
--   M-B5  bootstrap_practice_for_user (name-from-metadata) — practice name
--                                    built from unbounded
--                                    raw_user_meta_data->>'full_name'. Cap at
--                                    60 chars (matching rename_practice) and
--                                    reject empty results.
--   M-B3  bootstrap_practice_for_user (sentinel claim) — Wave 40.5 lost the
--                                    race-safe conditional UPDATE on the
--                                    Carl-sentinel. Restore the original
--                                    Milestone E `WITH claim AS (UPDATE …
--                                    WHERE owner_trainer_id IS NULL RETURNING
--                                    id)` pattern so two concurrent first-time
--                                    sign-ins can't both claim it.
--
--   M-B6  claim_referral_code       — rejects same-practice self-referral but
--                                    not multi-practice self-referral. Reject
--                                    if auth.uid() is also a member of the
--                                    referrer practice.
--
-- All seven are CREATE OR REPLACE on functions that already exist in the live
-- DB (verified via pg_proc on 2026-04-29). Each block re-issues the migration's
-- original GRANT/REVOKE so a CREATE OR REPLACE doesn't silently widen access.
--
-- Apply via the linked CLI:
--   supabase db query --linked --file supabase/schema_sec2_function_repairs.sql
-- ============================================================================

BEGIN;

-- ============================================================================
-- C-1 — replace_plan_exercises: hard-pin plan_id; reject any per-row mismatch.
-- ============================================================================
-- Body carried forward from supabase/schema_fix_publish_replace_exercises.sql
-- with two surgical changes:
--   1. New IF EXISTS guard rejects any input row whose r->>'plan_id' differs
--      from p_plan_id. Fails loud (ERRCODE 22023, raises an exception) so a
--      misbehaving caller can't sneak a row into another plan.
--   2. INSERT SELECT replaces (r->>'plan_id')::uuid with the literal p_plan_id
--      so even a forged row whose plan_id matches a sibling plan they DO own
--      can't steer the write — the column is server-pinned.
-- Membership / search_path / signature / return type / grants unchanged.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.replace_plan_exercises(
  p_plan_id uuid,
  p_rows    jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_caller uuid := auth.uid();
  v_practice_id uuid;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'replace_plan_exercises requires an authenticated caller'
      USING ERRCODE = '28000';
  END IF;

  IF p_plan_id IS NULL THEN
    RAISE EXCEPTION 'replace_plan_exercises: p_plan_id is required'
      USING ERRCODE = '22023';
  END IF;

  SELECT practice_id INTO v_practice_id
    FROM public.plans
   WHERE id = p_plan_id
   LIMIT 1;

  IF v_practice_id IS NULL THEN
    RAISE EXCEPTION 'replace_plan_exercises: plan % not found', p_plan_id
      USING ERRCODE = '22023';
  END IF;

  -- Practice-membership gate — mirrors every other SECURITY DEFINER RPC.
  IF NOT (v_practice_id IN (SELECT public.user_practice_ids())) THEN
    RAISE EXCEPTION 'replace_plan_exercises: caller % is not a member of practice %',
      v_caller, v_practice_id
      USING ERRCODE = '42501';
  END IF;

  -- SEC-2 (C-1): reject any input row whose plan_id disagrees with
  -- p_plan_id. The INSERT below pins plan_id to p_plan_id regardless,
  -- but the explicit fail-loud check makes the contract obvious and
  -- catches misbehaving callers (or buggy clients) early.
  IF EXISTS (
    SELECT 1
      FROM jsonb_array_elements(coalesce(p_rows, '[]'::jsonb)) AS r
     WHERE r ? 'plan_id'
       AND NULLIF(r->>'plan_id', '') IS NOT NULL
       AND (r->>'plan_id')::uuid IS DISTINCT FROM p_plan_id
  ) THEN
    RAISE EXCEPTION
      'replace_plan_exercises: per-row plan_id must match p_plan_id (%)', p_plan_id
      USING ERRCODE = '22023';
  END IF;

  -- Atomic DELETE + INSERT in one transaction. The DEFERRABLE INITIALLY
  -- DEFERRED UNIQUE (plan_id, position) index holds its check until the
  -- end of this transaction, so intermediate collisions during INSERT
  -- (from reorders) are resolved before the check fires.
  DELETE FROM public.exercises WHERE plan_id = p_plan_id;

  -- Explicit column list keeps the RPC tolerant of forward-compatible
  -- schema additions. SEC-2 (C-1): plan_id is hard-pinned to p_plan_id;
  -- the per-row plan_id is intentionally ignored.
  IF jsonb_array_length(coalesce(p_rows, '[]'::jsonb)) > 0 THEN
    INSERT INTO public.exercises (
      id,
      plan_id,
      position,
      name,
      media_url,
      thumbnail_url,
      media_type,
      reps,
      sets,
      hold_seconds,
      notes,
      circuit_id,
      include_audio,
      custom_duration_seconds,
      preferred_treatment,
      prep_seconds
    )
    SELECT
      (r->>'id')::uuid,
      p_plan_id,
      (r->>'position')::integer,
      r->>'name',
      r->>'media_url',
      r->>'thumbnail_url',
      r->>'media_type',
      NULLIF(r->>'reps', '')::integer,
      NULLIF(r->>'sets', '')::integer,
      NULLIF(r->>'hold_seconds', '')::integer,
      r->>'notes',
      r->>'circuit_id',
      COALESCE((r->>'include_audio')::boolean, false),
      NULLIF(r->>'custom_duration_seconds', '')::integer,
      r->>'preferred_treatment',
      NULLIF(r->>'prep_seconds', '')::integer
    FROM jsonb_array_elements(p_rows) AS r;
  END IF;
END;
$fn$;

GRANT EXECUTE ON FUNCTION public.replace_plan_exercises(uuid, jsonb) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.replace_plan_exercises(uuid, jsonb) FROM anon, public;


-- ============================================================================
-- C-2 — consume_credit: restore the publish-time consent backstop.
-- ============================================================================
-- Body carried forward from supabase/schema_wave40_5_actor_coverage.sql
-- (the live definition) with one surgical change:
--   * The Milestone V `IF EXISTS (SELECT 1 FROM
--     validate_plan_treatment_consent(p_plan_id))` guard is restored AFTER
--     the membership check and BEFORE both the prepaid-unlock fast path and
--     the normal credit-burn branch. A violation raises SQLSTATE P0003
--     (business rule violation), which the mobile client catches as a typed
--     UnconsentedTreatmentsException.
--
-- Everything else (Wave 29 prepaid-unlock fast path, Wave 39.1 clock reset,
-- Wave 40.5 trainer_id stamping, locking, balance recompute) is identical.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.consume_credit(
  p_practice_id uuid,
  p_plan_id     uuid,
  p_credits     integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller       uuid := auth.uid();
  v_is_member    boolean;
  v_balance      integer;
  v_new_balance  integer;
  v_prepaid_at   timestamptz;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'consume_credit requires an authenticated caller'
      USING ERRCODE = '28000';
  END IF;

  IF p_practice_id IS NULL THEN
    RAISE EXCEPTION 'consume_credit: p_practice_id is required'
      USING ERRCODE = '22023';
  END IF;

  IF p_credits IS NULL OR p_credits <= 0 THEN
    RAISE EXCEPTION 'consume_credit: p_credits must be positive (got %)', p_credits
      USING ERRCODE = '22023';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM practice_members
     WHERE practice_id = p_practice_id
       AND trainer_id  = v_caller
  ) INTO v_is_member;

  IF NOT v_is_member THEN
    RAISE EXCEPTION 'consume_credit: caller % is not a member of practice %', v_caller, p_practice_id
      USING ERRCODE = '42501';
  END IF;

  -- SEC-2 (C-2 / restore Milestone V): publish-time consent backstop.
  -- Runs BEFORE both the prepaid-unlock fast path and the normal
  -- credit-burn branch so a malformed plan can never burn a credit
  -- (or consume a prepaid unlock) with treatments the client hasn't
  -- consented to. validate_plan_treatment_consent is SECURITY DEFINER
  -- and membership-checks internally, so this is safe to call without
  -- additional guarding here.
  IF p_plan_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.validate_plan_treatment_consent(p_plan_id)
  ) THEN
    RAISE EXCEPTION
      'consume_credit: plan % has exercises with unconsented treatments', p_plan_id
      USING ERRCODE = 'P0003';
  END IF;

  PERFORM 1 FROM practices WHERE id = p_practice_id FOR UPDATE;

  SELECT unlock_credit_prepaid_at
    INTO v_prepaid_at
    FROM plans
   WHERE id = p_plan_id
     AND practice_id = p_practice_id
   FOR UPDATE;

  IF v_prepaid_at IS NOT NULL THEN
    UPDATE plans
       SET unlock_credit_prepaid_at = NULL,
           first_opened_at          = NULL,
           last_opened_at           = NULL
     WHERE id = p_plan_id;

    SELECT COALESCE(SUM(delta), 0)::integer
      INTO v_balance
      FROM credit_ledger
     WHERE practice_id = p_practice_id;

    RETURN jsonb_build_object(
      'ok',                true,
      'new_balance',       v_balance,
      'prepaid_unlock_at', v_prepaid_at
    );
  END IF;

  SELECT COALESCE(SUM(delta), 0)::integer
    INTO v_balance
    FROM credit_ledger
   WHERE practice_id = p_practice_id;

  IF v_balance < p_credits THEN
    RETURN jsonb_build_object(
      'ok',      false,
      'reason',  'insufficient_credits',
      'balance', v_balance
    );
  END IF;

  -- Wave 40.5: stamp trainer_id on the consumption ledger row.
  INSERT INTO credit_ledger (practice_id, delta, type, plan_id, notes, trainer_id)
  VALUES (
    p_practice_id,
    -p_credits,
    'consumption',
    p_plan_id,
    'consume_credit(' || p_credits::text || ')',
    v_caller
  );

  v_new_balance := v_balance - p_credits;

  RETURN jsonb_build_object(
    'ok',          true,
    'new_balance', v_new_balance
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.consume_credit(uuid, uuid, integer) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.consume_credit(uuid, uuid, integer) FROM public, anon;


-- ============================================================================
-- M-B4 — unlock_plan_for_edit: validate consent before charging the unlock.
-- ============================================================================
-- Body carried forward from supabase/schema_wave29_unlock_plan.sql with one
-- new IF EXISTS guard inserted after the membership check and before the
-- credit deduction. A malformed plan now fails loud BEFORE any ledger row
-- is written, matching the consume_credit contract.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.unlock_plan_for_edit(
  p_plan_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller       uuid := auth.uid();
  v_practice_id  uuid;
  v_prepaid_at   timestamptz;
  v_balance      integer;
  v_new_balance  integer;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'unlock_plan_for_edit requires an authenticated caller'
      USING ERRCODE = '28000';
  END IF;

  IF p_plan_id IS NULL THEN
    RAISE EXCEPTION 'unlock_plan_for_edit: p_plan_id is required'
      USING ERRCODE = '22023';
  END IF;

  SELECT practice_id, unlock_credit_prepaid_at
    INTO v_practice_id, v_prepaid_at
    FROM plans
   WHERE id = p_plan_id
   LIMIT 1;

  IF v_practice_id IS NULL THEN
    RAISE EXCEPTION 'unlock_plan_for_edit: plan % not found', p_plan_id
      USING ERRCODE = 'P0002';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM practice_members
     WHERE practice_id = v_practice_id AND trainer_id = v_caller
  ) THEN
    RAISE EXCEPTION 'unlock_plan_for_edit: caller % is not a member of practice %',
      v_caller, v_practice_id
      USING ERRCODE = '42501';
  END IF;

  -- SEC-2 (M-B4): publish-time consent backstop. A malformed plan can't
  -- even pre-pay an unlock; rejection happens before any credit is moved.
  -- validate_plan_treatment_consent does its own membership check.
  IF EXISTS (
    SELECT 1 FROM public.validate_plan_treatment_consent(p_plan_id)
  ) THEN
    RAISE EXCEPTION
      'unlock_plan_for_edit: plan % has exercises with unconsented treatments', p_plan_id
      USING ERRCODE = 'P0003';
  END IF;

  -- Already prepaid (idempotent re-tap from the sheet): return current
  -- balance + the existing stamp. No double-charge.
  IF v_prepaid_at IS NOT NULL THEN
    SELECT COALESCE(SUM(delta), 0)::integer
      INTO v_balance
      FROM credit_ledger
     WHERE practice_id = v_practice_id;
    RETURN jsonb_build_object(
      'ok',          true,
      'balance',     v_balance,
      'prepaid_at',  v_prepaid_at
    );
  END IF;

  PERFORM 1 FROM practices WHERE id = v_practice_id FOR UPDATE;
  PERFORM 1 FROM plans     WHERE id = p_plan_id     FOR UPDATE;

  SELECT COALESCE(SUM(delta), 0)::integer
    INTO v_balance
    FROM credit_ledger
   WHERE practice_id = v_practice_id;

  IF v_balance < 1 THEN
    RETURN jsonb_build_object(
      'ok',      false,
      'reason',  'insufficient_credits',
      'balance', v_balance
    );
  END IF;

  INSERT INTO credit_ledger (practice_id, delta, type, plan_id, notes)
  VALUES (
    v_practice_id,
    -1,
    'consumption',
    p_plan_id,
    'unlock_plan_for_edit'
  );

  v_new_balance := v_balance - 1;

  UPDATE plans
     SET unlock_credit_prepaid_at = now()
   WHERE id = p_plan_id
  RETURNING unlock_credit_prepaid_at INTO v_prepaid_at;

  RETURN jsonb_build_object(
    'ok',          true,
    'balance',     v_new_balance,
    'prepaid_at',  v_prepaid_at
  );
END;
$$;

GRANT EXECUTE ON FUNCTION public.unlock_plan_for_edit(uuid) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.unlock_plan_for_edit(uuid) FROM anon, public;


-- ============================================================================
-- H-3 — revoke_analytics_consent: require (session_id, plan_id) to match.
-- ============================================================================
-- Body carried forward from supabase/schema_wave17_analytics.sql with two
-- surgical changes:
--   1. Bail out (quiet no-op) when (p_session_id, p_plan_id) doesn't exist
--      in client_sessions. Closes the anon-DoS path where guessing a UUID
--      would still write into plan_analytics_opt_outs and kill analytics
--      plan-globally.
--   2. The session UPDATE + the opt-out INSERT now both run only after the
--      pair is validated. Genuine revoke calls (the player has the real
--      session id) are unaffected.
-- Anon GRANT preserved (the player calls this anonymously).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.revoke_analytics_consent(
  p_plan_id UUID,
  p_session_id UUID
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- SEC-2 (H-3): require that (session_id, plan_id) actually exists. Anon
  -- callers can no longer kill analytics for arbitrary plans by guessing
  -- a session UUID. Genuine revoke calls from the web player carry the
  -- real session id minted by start_analytics_session.
  IF p_plan_id IS NULL OR p_session_id IS NULL THEN
    RETURN;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM client_sessions
     WHERE id = p_session_id
       AND plan_id = p_plan_id
  ) THEN
    RETURN;
  END IF;

  -- Revoke consent on the current session
  UPDATE client_sessions
     SET consent_granted = false,
         consent_decided_at = now()
   WHERE id = p_session_id
     AND plan_id = p_plan_id;

  -- Record plan-level opt-out for future sessions
  INSERT INTO plan_analytics_opt_outs (plan_id)
    VALUES (p_plan_id)
    ON CONFLICT (plan_id) DO NOTHING;
END;
$$;

GRANT EXECUTE ON FUNCTION public.revoke_analytics_consent(UUID, UUID) TO anon, authenticated;


-- ============================================================================
-- H-5 — get_plan_sharing_context: drop the email-prefix fallback for anon.
-- ============================================================================
-- Body carried forward from supabase/schema_wave17_analytics.sql with one
-- surgical change:
--   * The final fallback (when both display_name and full_name are missing
--     from raw_user_meta_data) was split_part(trainer_email, '@', 1) — a
--     partial email leak on the anon path. Now: 'your practitioner'. The
--     display_name / full_name chain is unchanged; user-controlled
--     disclosures still take priority.
-- Anon GRANT preserved (this is anon-callable by design).
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_plan_sharing_context(p_plan_id UUID)
RETURNS TABLE (
  practitioner_name TEXT,
  practice_name TEXT,
  client_first_name TEXT,
  analytics_allowed BOOLEAN
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_practice_id    UUID;
  v_client_id      UUID;
  v_trainer_id     UUID;
  v_practice_label TEXT;
  v_client_name    TEXT;
  v_analytics      BOOLEAN;
  v_trainer_meta   JSONB;
  v_trainer_name   TEXT;
BEGIN
  -- Resolve plan
  SELECT p.practice_id, p.client_id
    INTO v_practice_id, v_client_id
    FROM plans p
   WHERE p.id = p_plan_id
     AND p.deleted_at IS NULL;

  IF NOT FOUND THEN
    RETURN; -- returns empty result set
  END IF;

  -- Get practice name
  SELECT pr.name INTO v_practice_label
    FROM practices pr
   WHERE pr.id = v_practice_id;

  -- Get client first name + analytics consent
  IF v_client_id IS NOT NULL THEN
    SELECT
      split_part(c.name, ' ', 1),
      COALESCE((c.video_consent ->> 'analytics_allowed')::boolean, true)
    INTO v_client_name, v_analytics
      FROM clients c
     WHERE c.id = v_client_id
       AND c.deleted_at IS NULL;

    IF NOT FOUND THEN
      -- Client deleted — fall back
      v_client_name := NULL;
      v_analytics := false;
    END IF;
  ELSE
    v_client_name := NULL;
    v_analytics := true; -- no client means no client-level opt-out
  END IF;

  -- If analytics disabled at client level, return NULL row (page falls back to generic)
  IF v_analytics IS FALSE THEN
    RETURN;
  END IF;

  -- Get most recent practitioner who published this plan
  SELECT pi.trainer_id INTO v_trainer_id
    FROM plan_issuances pi
   WHERE pi.plan_id = p_plan_id
   ORDER BY pi.issued_at DESC
   LIMIT 1;

  IF v_trainer_id IS NOT NULL THEN
    SELECT u.raw_user_meta_data
      INTO v_trainer_meta
      FROM auth.users u
     WHERE u.id = v_trainer_id;

    -- SEC-2 (H-5): user-controlled display_name / full_name remain the
    -- preferred disclosure chain. The previous fallback to
    -- split_part(email, '@', 1) leaked the practitioner's email-prefix
    -- to anon callers; replaced with 'your practitioner'. Practice name
    -- is returned alongside in `practice_name`, so client-side copy
    -- ("Shared by your practitioner at {practice_name}") still has a
    -- specific brand to anchor on without leaking individual identity.
    v_trainer_name := COALESCE(
      NULLIF(btrim(v_trainer_meta ->> 'display_name'), ''),
      NULLIF(btrim(v_trainer_meta ->> 'full_name'),    ''),
      'your practitioner'
    );
  ELSE
    v_trainer_name := 'your practitioner';
  END IF;

  RETURN QUERY SELECT
    v_trainer_name,
    v_practice_label,
    v_client_name,
    v_analytics;
END;
$$;

GRANT EXECUTE ON FUNCTION public.get_plan_sharing_context(UUID) TO anon, authenticated;


-- ============================================================================
-- M-B3 + M-B5 — bootstrap_practice_for_user: race-safe sentinel claim +
-- bounded practice name.
-- ============================================================================
-- Body carried forward from supabase/schema_wave40_5_actor_coverage.sql with
-- two surgical changes:
--   1. (M-B3) Carl-sentinel claim path returns to the original Milestone E
--      conditional-UPDATE pattern (`WITH claim AS (UPDATE … WHERE
--      owner_trainer_id IS NULL RETURNING id)`). Two concurrent first-time
--      sign-ins can no longer both claim it — the conditional UPDATE
--      serialises naturally. Practical risk on this DB is low (the
--      sentinel is already claimed) but a fresh re-deploy is exposed.
--   2. (M-B5) Personal practice name now bounded by `left(coalesce(name,
--      'My'), 60)` then `btrim`, with a fallback to 'My' if the result is
--      empty. Matches the rename_practice 60-char cap. The practice name
--      can no longer be set to an unbounded user-controlled string at
--      bootstrap time.
--
-- Wave 40.5's signup_bonus stamping (trainer_id = v_caller) is preserved.
-- The practice_members owner INSERT (Wave 40.5 swapped owner_trainer_id
-- claim for an explicit member row) is preserved on path (c). On path (b),
-- both the conditional UPDATE (M-B3) AND the practice_members INSERT run,
-- since the sentinel may have been seeded with NULL owner_trainer_id and
-- no member row.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.bootstrap_practice_for_user()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller     uuid := auth.uid();
  v_existing   uuid;
  v_sentinel   uuid;
  v_claimed    boolean;
  v_new_pid    uuid;
  v_has_bonus  boolean;
  v_meta_name  text;
  v_email      text;
  v_local      text;
  v_base       text;
  v_practice_name text;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'bootstrap_practice_for_user requires an authenticated caller'
      USING ERRCODE = '28000';
  END IF;

  -- (a) Already has a membership? Return the first practice.
  SELECT practice_id INTO v_existing
    FROM practice_members
   WHERE trainer_id = v_caller
   LIMIT 1;

  IF v_existing IS NOT NULL THEN
    RETURN v_existing;
  END IF;

  -- (b) Carl-sentinel practice — race-safe conditional-UPDATE claim.
  -- Restored from schema_milestone_e_safe_rpcs.sql:204-212. Loser of a
  -- concurrent claim race gets v_claimed = false and falls through to
  -- path (c); winner stamps owner_trainer_id and inserts the member row.
  SELECT id INTO v_sentinel
    FROM practices
   WHERE name = 'Carl Practice'
   LIMIT 1;

  IF v_sentinel IS NOT NULL THEN
    WITH claim AS (
      UPDATE practices
         SET owner_trainer_id = v_caller
       WHERE id = v_sentinel
         AND owner_trainer_id IS NULL
      RETURNING id
    )
    SELECT EXISTS (SELECT 1 FROM claim) INTO v_claimed;

    IF v_claimed THEN
      INSERT INTO practice_members (practice_id, trainer_id, role)
      VALUES (v_sentinel, v_caller, 'owner')
      ON CONFLICT DO NOTHING;
      RETURN v_sentinel;
    END IF;
    -- Fall through: someone else won the claim. Build a fresh practice.
  END IF;

  -- (c) Fresh personal practice. SEC-2 (M-B5): name is bounded.
  SELECT raw_user_meta_data->>'full_name', email
    INTO v_meta_name, v_email
    FROM auth.users
   WHERE id = v_caller;

  -- Pick a base. Prefer full_name; fall back to the email local-part;
  -- finally fall back to the literal 'My'.
  v_base := NULLIF(btrim(coalesce(v_meta_name, '')), '');

  IF v_base IS NULL AND v_email IS NOT NULL AND position('@' IN v_email) > 1 THEN
    v_local := split_part(v_email, '@', 1);
    v_base := NULLIF(btrim(v_local), '');
  END IF;

  IF v_base IS NULL THEN
    v_base := 'My';
  END IF;

  -- Cap at 60 chars (matches rename_practice). 60 chars + ' Practice' (9)
  -- gives a 69-char ceiling — well within any reasonable display surface.
  v_practice_name := btrim(left(v_base, 60)) || ' Practice';

  -- Defence-in-depth: if btrim/left somehow leaves an empty base, fall
  -- back to the literal default rather than producing ' Practice'.
  IF v_practice_name = ' Practice' OR length(btrim(v_practice_name)) = 0 THEN
    v_practice_name := 'My Practice';
  END IF;

  INSERT INTO practices (name, owner_trainer_id)
  VALUES (v_practice_name, v_caller)
  RETURNING id INTO v_new_pid;

  INSERT INTO practice_members (practice_id, trainer_id, role)
  VALUES (v_new_pid, v_caller, 'owner');

  -- Grant the organic signup bonus (+3). Idempotency: check first.
  SELECT EXISTS (
    SELECT 1 FROM credit_ledger
     WHERE practice_id = v_new_pid
       AND type = 'signup_bonus'
  ) INTO v_has_bonus;

  IF NOT v_has_bonus THEN
    -- Wave 40.5: stamp trainer_id
    INSERT INTO credit_ledger (practice_id, delta, type, notes, trainer_id)
    VALUES (v_new_pid, 3, 'signup_bonus', 'Organic signup bonus', v_caller);
  END IF;

  RETURN v_new_pid;
END;
$$;

REVOKE ALL ON FUNCTION public.bootstrap_practice_for_user() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.bootstrap_practice_for_user() TO authenticated;


-- ============================================================================
-- M-B6 — claim_referral_code: reject multi-practice self-referral.
-- ============================================================================
-- Body carried forward from supabase/schema_wave40_5_actor_coverage.sql
-- with one surgical change:
--   * After resolving v_referrer_pid, also reject if auth.uid() is a
--     member of the referrer practice. The existing line 520 check (
--     v_referrer_pid = p_referee_practice_id) only catches the same-
--     practice case. A practitioner who's a member of BOTH the referrer
--     and referee practices would otherwise be able to refer themselves
--     across the two practices and pocket the lifetime 5% rebate.
--
-- Wave 40.5 trainer_id stamping on the referral_signup_bonus ledger row
-- is preserved.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.claim_referral_code(
  p_code                 text,
  p_referee_practice_id  uuid,
  p_consent_to_naming    boolean
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_caller         uuid := auth.uid();
  v_referrer_pid   uuid;
  v_is_member      boolean;
  v_has_bonus      boolean;
  v_inserted       boolean := false;
  v_self_referrer  boolean;
BEGIN
  IF v_caller IS NULL THEN
    RAISE EXCEPTION 'claim_referral_code requires an authenticated caller'
      USING ERRCODE = '28000';
  END IF;

  IF p_code IS NULL OR p_referee_practice_id IS NULL THEN
    RETURN false;
  END IF;

  p_code := lower(trim(p_code));

  SELECT EXISTS (
    SELECT 1 FROM practice_members
     WHERE practice_id = p_referee_practice_id
       AND trainer_id  = v_caller
  ) INTO v_is_member;

  IF NOT v_is_member THEN
    RETURN false;
  END IF;

  SELECT practice_id INTO v_referrer_pid
    FROM referral_codes
   WHERE code = p_code
     AND revoked_at IS NULL;

  IF v_referrer_pid IS NULL THEN
    RETURN false;
  END IF;

  IF v_referrer_pid = p_referee_practice_id THEN
    RETURN false;  -- same-practice self-referral
  END IF;

  -- SEC-2 (M-B6): multi-practice self-referral. The same trainer can't
  -- own (or be a member of) the referrer practice AND claim the code on
  -- behalf of a referee practice they also belong to. Rejects silently
  -- (matches the milestone-F silent-fail contract).
  SELECT EXISTS (
    SELECT 1 FROM practice_members
     WHERE practice_id = v_referrer_pid
       AND trainer_id  = v_caller
  ) INTO v_self_referrer;

  IF v_self_referrer THEN
    RETURN false;
  END IF;

  IF EXISTS (
    SELECT 1 FROM practice_referrals
     WHERE referee_practice_id = p_referee_practice_id
  ) THEN
    RETURN false;
  END IF;

  BEGIN
    INSERT INTO practice_referrals (
      referee_practice_id,
      referrer_practice_id,
      code_used,
      referee_named_consent
    ) VALUES (
      p_referee_practice_id,
      v_referrer_pid,
      p_code,
      COALESCE(p_consent_to_naming, false)
    );
    v_inserted := true;
  EXCEPTION
    WHEN check_violation THEN
      RETURN false;
    WHEN unique_violation THEN
      RETURN false;
  END;

  IF v_inserted THEN
    SELECT EXISTS (
      SELECT 1 FROM credit_ledger
       WHERE practice_id = p_referee_practice_id
         AND type = 'referral_signup_bonus'
    ) INTO v_has_bonus;

    IF NOT v_has_bonus THEN
      -- Wave 40.5: stamp trainer_id
      INSERT INTO credit_ledger (practice_id, delta, type, notes, trainer_id)
      VALUES (
        p_referee_practice_id,
        5,
        'referral_signup_bonus',
        'Referral signup bonus (code ' || p_code || ')',
        v_caller
      );
    END IF;
  END IF;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.claim_referral_code(text, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_referral_code(text, uuid, boolean) TO authenticated;


COMMIT;

-- ============================================================================
-- Verification — see .claude/audit-2026-04-29/verify-sec2.sql
-- ============================================================================
