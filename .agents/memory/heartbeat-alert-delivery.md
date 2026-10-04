---
name: Heartbeat alert delivery
description: Delivery and persistence tradeoffs for watchdog incident transitions.
---

Treat heartbeat alerts as at-least-once notifications: keep the previous durable state unless the alert send succeeds, then persist the transition. This allows a later watchdog run to retry failed sends, but a state-storage failure after a provider accepted a message can still produce a duplicate.

**Why:** A webhook send and GitHub Actions artifact upload cannot be committed atomically. Persisting first risks losing a notification when delivery fails; persisting only after success prioritizes delivery and retryability.

**How to apply:** Preserve this ordering when changing watchdog notification or state storage. The current Actions artifact is retained for 90 days and refreshed by scheduled runs, so consider a longer-lived store if the watchdog may remain stopped beyond that period.