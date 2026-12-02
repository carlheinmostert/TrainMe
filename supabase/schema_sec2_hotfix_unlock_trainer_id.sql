-- ============================================================================
-- SEC-2 hotfix: unlock_plan_for_edit credit-ledger INSERT was missing trainer_id
-- ============================================================================
-- Wave 40.5 stamped trainer_id on every credit_ledger write so the audit page
-- can attribute who consumed each credit. The SEC-2 rewrite of
-- unlock_plan_for_edit (closing M-B4 / restoring the consent backstop) dropped
-- trainer_id from the consumption INSERT. The companion consume_credit RPC
-- correctly retained it.
--
-- This file is the live function body verbatim (pg_get_functiondef on
-- 2026-04-29) with one surgical change: trainer_id added to the INSERT column
-- list and v_caller appended to the VALUES tuple.
--
-- Preserves: M-B4 consent backstop, 'balance' + 'prepaid_at' jsonb keys
-- (callers expect these names), FOR UPDATE locks, idempotent prepaid path.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.unlock_plan_for_edit(p_plan_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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

  -- HOTFIX: trainer_id added (Wave 40.5 actor coverage).
  INSERT INTO credit_ledger (practice_id, delta, type, plan_id, notes, trainer_id)
  VALUES (
    v_practice_id,
    -1,
    'consumption',
    p_plan_id,
    'unlock_plan_for_edit',
    v_caller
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
$function$;
