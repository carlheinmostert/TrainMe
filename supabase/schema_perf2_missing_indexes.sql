-- ============================================================================
-- PERF-2: missing indexes flagged in the 2026-04-29 performance audit
-- ============================================================================
-- All idempotent (IF NOT EXISTS). All catch sequential scans that work today
-- at MVP scale but bite at 10K+ rows. See
-- docs/security-perf-audit-2026-04-29.md "Supabase indexes".
-- ============================================================================

-- The PRIMARY KEY (practice_id, trainer_id) cannot serve `WHERE trainer_id = $1`.
-- Hits every bootstrap_practice_for_user, listMyPractices, user_practice_ids(),
-- refund_credit membership probe.
CREATE INDEX IF NOT EXISTS idx_practice_members_trainer
  ON practice_members (trainer_id);

-- list_practice_sessions / list_sessions_for_client scan plan_issuances by plan_id
-- for the latest_issuance + issuance_counts CTEs.
CREATE INDEX IF NOT EXISTS idx_plan_issuances_plan
  ON plan_issuances (plan_id, issued_at DESC);

-- refund_credit + idempotency probes scan credit_ledger by plan_id.
-- Partial because plan_id is only populated on consumption rows.
CREATE INDEX IF NOT EXISTS idx_credit_ledger_plan
  ON credit_ledger (plan_id) WHERE plan_id IS NOT NULL;
