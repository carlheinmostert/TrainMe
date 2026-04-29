-- ============================================================================
-- SEC-2 verification queries
-- ============================================================================
-- Run after applying supabase/schema_sec2_function_repairs.sql:
--   supabase db query --linked --file .claude/audit-2026-04-29/verify-sec2.sql
--
-- Each block emits a row with `finding` + `pass` (boolean) so a quick scan of
-- the output tells you which fixes landed and which didn't.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- C-1 — replace_plan_exercises body has both the early reject AND the pinned
-- INSERT plan_id. The pinned-INSERT check looks for the literal `p_plan_id`
-- (not `r->>'plan_id'`) on the plan_id column line of the INSERT SELECT.
-- ----------------------------------------------------------------------------
SELECT
  'C-1: replace_plan_exercises rejects mismatched plan_id'                AS finding,
  pg_get_functiondef(oid) ILIKE '%per-row plan_id must match p_plan_id%'  AS pass
  FROM pg_proc
 WHERE proname = 'replace_plan_exercises'
   AND pronamespace = 'public'::regnamespace;

SELECT
  'C-1: replace_plan_exercises INSERT pins plan_id (not row plan_id)'    AS finding,
  -- The reject check matches the per-row form; the INSERT must read p_plan_id
  -- on the plan_id column line. Use a positional check: count occurrences of
  -- the row-level grab `(r->>'plan_id')` — should be 1 (only in the reject
  -- check), not 2.
  (
    array_length(
      string_to_array(pg_get_functiondef(oid), '(r->>''plan_id'')'),
      1
    ) - 1
  ) = 1                                                                  AS pass
  FROM pg_proc
 WHERE proname = 'replace_plan_exercises'
   AND pronamespace = 'public'::regnamespace;

-- Optional active reproducer: caller is unauthenticated here (CLI runs as
-- service_role / postgres which short-circuits auth.uid()). The early auth
-- check fires first, so this only confirms the function is reachable. The
-- pg_get_functiondef checks above are the real evidence.
DO $$
DECLARE
  v_msg text;
BEGIN
  BEGIN
    PERFORM public.replace_plan_exercises(
      'ca451636-375f-4fc4-9a6a-883366d63db1'::uuid,
      '[{"id":"00000000-0000-0000-0000-000000000001","plan_id":"00000000-0000-0000-0000-000000000099","position":0,"name":"x","media_type":"video"}]'::jsonb
    );
    RAISE NOTICE 'C-1 reproducer: function returned without raising (unexpected)';
  EXCEPTION
    WHEN OTHERS THEN
      v_msg := SQLERRM;
      RAISE NOTICE 'C-1 reproducer raised: %', v_msg;
  END;
END $$;


-- ----------------------------------------------------------------------------
-- C-2 — consume_credit body invokes validate_plan_treatment_consent.
-- ----------------------------------------------------------------------------
SELECT
  'C-2: consume_credit calls validate_plan_treatment_consent'          AS finding,
  pg_get_functiondef(oid) ILIKE '%validate_plan_treatment_consent(p_plan_id)%'
                                                                       AS pass
  FROM pg_proc
 WHERE proname = 'consume_credit'
   AND pronamespace = 'public'::regnamespace
   AND pronargs = 3;


-- ----------------------------------------------------------------------------
-- M-B4 — unlock_plan_for_edit body invokes validate_plan_treatment_consent.
-- ----------------------------------------------------------------------------
SELECT
  'M-B4: unlock_plan_for_edit calls validate_plan_treatment_consent'   AS finding,
  pg_get_functiondef(oid) ILIKE '%validate_plan_treatment_consent(p_plan_id)%'
                                                                       AS pass
  FROM pg_proc
 WHERE proname = 'unlock_plan_for_edit'
   AND pronamespace = 'public'::regnamespace;


-- ----------------------------------------------------------------------------
-- H-3 — revoke_analytics_consent body has the (session_id, plan_id) match
-- check before the opt-out INSERT.
-- ----------------------------------------------------------------------------
SELECT
  'H-3: revoke_analytics_consent requires session-plan match'          AS finding,
  pg_get_functiondef(oid) ILIKE '%FROM client_sessions%'
    AND pg_get_functiondef(oid) ILIKE '%id = p_session_id%'
    AND pg_get_functiondef(oid) ILIKE '%plan_id = p_plan_id%'
    -- The new shape adds an explicit IF NOT EXISTS block; the previous
    -- definition only used the same condition inside an UPDATE.
    AND pg_get_functiondef(oid) ILIKE '%IF NOT EXISTS%'                AS pass
  FROM pg_proc
 WHERE proname = 'revoke_analytics_consent'
   AND pronamespace = 'public'::regnamespace;


-- ----------------------------------------------------------------------------
-- H-5 — get_plan_sharing_context dropped the email-prefix fallback for the
-- anon path. Be precise: the audit specifically called out
-- `split_part(email, '@', 1)` as the leak. We want it gone.
-- ----------------------------------------------------------------------------
SELECT
  'H-5: get_plan_sharing_context drops email-prefix fallback'          AS finding,
  pg_get_functiondef(oid) NOT ILIKE '%split_part(v_trainer_email%'
    AND pg_get_functiondef(oid) ILIKE '%''your practitioner''%'        AS pass
  FROM pg_proc
 WHERE proname = 'get_plan_sharing_context'
   AND pronamespace = 'public'::regnamespace;


-- ----------------------------------------------------------------------------
-- M-B5 — bootstrap_practice_for_user caps the practice name at 60 chars.
-- ----------------------------------------------------------------------------
SELECT
  'M-B5: bootstrap_practice_for_user caps name at 60 chars'            AS finding,
  pg_get_functiondef(oid) ILIKE '%left(%, 60)%'                        AS pass
  FROM pg_proc
 WHERE proname = 'bootstrap_practice_for_user'
   AND pronamespace = 'public'::regnamespace;

-- ----------------------------------------------------------------------------
-- M-B3 — bootstrap_practice_for_user uses the conditional-UPDATE sentinel
-- claim pattern (Milestone E shape).
-- ----------------------------------------------------------------------------
SELECT
  'M-B3: bootstrap_practice_for_user race-safe sentinel claim'         AS finding,
  pg_get_functiondef(oid) ILIKE '%WITH claim AS%'
    AND pg_get_functiondef(oid) ILIKE '%owner_trainer_id IS NULL%'     AS pass
  FROM pg_proc
 WHERE proname = 'bootstrap_practice_for_user'
   AND pronamespace = 'public'::regnamespace;


-- ----------------------------------------------------------------------------
-- M-B6 — claim_referral_code rejects multi-practice self-referral.
-- ----------------------------------------------------------------------------
SELECT
  'M-B6: claim_referral_code rejects multi-practice self-referral'     AS finding,
  -- Look for the new EXISTS subquery against practice_members keyed on the
  -- referrer side. The pre-fix body only checked v_referrer_pid =
  -- p_referee_practice_id (the same-practice case).
  pg_get_functiondef(oid) ILIKE '%practice_id = v_referrer_pid%'
    AND pg_get_functiondef(oid) ILIKE '%trainer_id  = v_caller%'       AS pass
  FROM pg_proc
 WHERE proname = 'claim_referral_code'
   AND pronamespace = 'public'::regnamespace
   AND pronargs = 3;
