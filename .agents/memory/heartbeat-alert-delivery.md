---
name: Heartbeat alert delivery
description: Delivery and persistence tradeoffs for watchdog incident transitions.
---

Treat heartbeat alerts as at-least-once notifications: keep the previous durable state unless the alert send succeeds, then persist the transition on the dedicated Git state branch. Compare the branch revision read at the start with the current revision before saving, and use a lease-guarded push so concurrent writers cannot replace a newer transition. Skip commits when the state is unchanged. A storage failure after a provider accepted a message can still produce a duplicate.

**Why:** A webhook send and GitHub state update cannot be committed atomically. Persisting first risks losing a notification when delivery fails; persisting only after success prioritizes delivery and retryability. GitHub Actions artifacts expire after 90 days, while a repository branch has no artifact-retention expiry.

**How to apply:** Preserve this ordering when changing watchdog notification or state storage. Treat the state branch revision as a compare-and-swap token; a mismatch should fail the run rather than recompute or overwrite a newer incident transition.