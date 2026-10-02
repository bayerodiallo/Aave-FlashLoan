---
name: Sepolia measurement freshness
description: The CSV records failed runs even when no pool observation was obtained, so freshness must use actual observations.
---

Treat only rows with real pool data as measurements for freshness. A failed run that records no block, quote, or liquidity value does not prove that monitoring received a recent observation, even though its row timestamp is new.

**Why:** The monitoring history records failed checks with unavailable or partial measurements; using the newest row unconditionally can make stale data appear fresh.

**How to apply:** When changing the CSV schema or recorder, keep freshness logic aligned with which fields represent observations rather than run attempts.