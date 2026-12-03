# Live parity proof: shared brief (Lead, 12-03 7:40 AM CST). Deadline: evidence written by 10:30 AM CST.

Goal: prove, on the LIVE Dalan bridge, that a caller can use the dot and Muse workers the way it uses a native subagent, for the design rows assigned to you. The design is docs/design/target-architecture-v2.md section 1.1 in ~/code/dalan (read origin/main, rows 1-17; the "v2" column is the target behaviour). Rows 3, 4 and 7 are already PROVEN; see ~/code/dotfiles/ai/fleet/evidence/dalan-parity-live-2026-12-03/NATIVE-QUESTION-RESULT-REVIEW.md for the evidence standard (real request ids, timestamps, work ids, what the caller saw).

Live bridge: Dalan 0.8.3, systemd user unit dalan-8c1e92d4d7.service, HOME=/home/tnunamak/.local/share/dalan-one, port 8792, catalog profile batch-claim-v1. Workers: dot and muse. CLI: `dalan` (or `dot-worker`) on PATH talks to it; `dalan status --json`, `dalan get <id> --json`.
Requester route to prove: T3 `delegate_task` with target providerInstanceId "dot" or "muse" (this is how agents use Dalan like a subagent), plus the T3 tools task_status / task_cancel / t3_thread_send / t3_pending_request on that child. Prove each row for BOTH dot and Muse unless the row is worker-independent (then say why).

Rules:
- No secrets, tokens or keys in any job brief. Read-only or tiny synthetic tasks only (e.g. "read package.json of tnunamak/dalan and reply with the version").
- Do not edit ai/fleet/dalan-parity.json and do not merge anything. Do not restart or reconfigure the bridge unless your row says so. Never `sbx reset`. Never touch ~/.t3 databases.
- Keep dot/Muse jobs small; they are shared with the fleet.
- If a row does NOT work live, that is a valuable result: write the exact gap (what the caller saw vs the v2 target, with ids) and the smallest fix you would build. Do not build it.

Output: one evidence file per row at ~/.tmp/lead/dalan-live-1203/<your-group>/D<n>.md in the same style as the example: verdict PROVEN / GAP for dot and for Muse, the ids and timestamps, what the caller saw, limits. Then a final reply: one line per row: `D<n> dot=<PROVEN|GAP> muse=<PROVEN|GAP> <one-line reason>`.
Expect it to work because: rows 3/4/7 were proven the same way on this bridge 4 hours ago; the facade (bin/dot-acp-agent.mjs) and store already implement the v2 rows on main (all 17 merged and reviewed); what is unproven is only that they behave on the live install.
