-- ============================================================================
-- SEC-1: REVOKE EXECUTE on three over-permissive SECURITY DEFINER functions
-- ============================================================================
-- Closes three findings from the 2026-04-29 security audit
-- (docs/security-perf-audit-2026-04-29.md):
--
--   C-3 — sign_storage_url GRANTed to anon → anyone with a plan UUID can mint
--         signed URLs into the private raw-archive bucket, bypassing consent.
--   C-4 — record_purchase_with_rebates GRANTed to authenticated (Wave 40.5
--         regression) → any authenticated practitioner can fabricate purchase
--         credit-ledger rows without paying PayFast.
--   H-1 — practice_credit_balance GRANTed to anon → balance enumeration across
--         arbitrary practices.
--
-- Internal callers keep working: get_plan_full and the mask-sidecar variants
-- run as `postgres` (SECURITY DEFINER) and so retain access to sign_storage_url.
-- The PayFast webhook authenticates as `service_role` and so retains access to
-- record_purchase_with_rebates. Authenticated portal/mobile users retain
-- access to practice_credit_balance via the per-RPC re-grant below.
-- ============================================================================

-- C-4: only the PayFast webhook (service_role) may insert purchase rows.
REVOKE EXECUTE ON FUNCTION public.record_purchase_with_rebates(
  uuid, integer, numeric, text, text, numeric, uuid
) FROM authenticated, anon, public;

GRANT EXECUTE ON FUNCTION public.record_purchase_with_rebates(
  uuid, integer, numeric, text, text, numeric, uuid
) TO service_role;

-- C-3: signing helper is for SECURITY DEFINER callers only.
REVOKE EXECUTE ON FUNCTION public.sign_storage_url(text, text, integer)
  FROM anon, authenticated, public;

-- H-1: balance reads require an authenticated practice member.
REVOKE EXECUTE ON FUNCTION public.practice_credit_balance(uuid)
  FROM anon, public;

GRANT EXECUTE ON FUNCTION public.practice_credit_balance(uuid)
  TO authenticated;
