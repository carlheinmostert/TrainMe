# Sandbox credit grants in production ledger (pre-prod cutover)

Between **2026-04-18 and 2026-04-28**, the production `credit_ledger` accumulated **9 `purchase`-type rows totalling 440 credits across 3 Carl-owned practices**, all with `payfast_payment_id IS NULL`. These are sandbox-optimistic test grants from the `/credits/return` flow while `PAYFAST_SANDBOX=true`. **No third-party PayFast payment occurred; no real-money exposure.**

| practice_id | practice name | owner | total credits |
| --- | --- | --- | --- |
| `00000000-0000-0000-0000-0000000ca71e` | Carl's Practice (sentinel) | mcarlhein@gmail.com | 270 |
| `98d0dbdd-6f94-4c92-94b2-094b9effab4e` | Big Boss Physio's | carlhein@icloud.com | 110 |
| `d0d3ea08-8354-4c5a-baae-16664773726a` | CHM Physio Inc | carlhein@me.com | 60 |

Discovered during the security/perf audit on 2026-04-29 (`docs/security-perf-audit-2026-04-29.md`) — flagged because the `pending_payments` join was empty, but ownership traces back to Carl across all three practices.

**Status:** intentionally retained, not cleaned up. They distort the per-practice "credits used to date" analytics number but cost nothing to anyone.

**Action when going prod (`PAYFAST_SANDBOX=false`):**

1. Make one real-money smoke purchase (smallest bundle, ~R250) end-to-end to confirm the live ITN webhook before opening the gate to other practitioners.
2. If a future audit asks why those 9 rows have no PayFast id, point at this note.
3. If clean-ledger analytics ever matter (e.g. business-case sharing), zero them via a compensating `adjustment`-type row keyed to this audit, not via `DELETE`.

Source forensic queries: `.claude/audit-2026-04-29/forensic-c4*.sql`.
