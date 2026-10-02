---
name: Sepolia historical fork RPC
description: Archive state is required for repeatable Foundry fork tests pinned to the pre-transaction Sepolia snapshot.
---

The Sepolia regression fixture uses an old block so the test wallet, Aave collateral, and borrowing setup match the known pre-swap state. A public RPC can return the historical block and contract bytecode while still pruning storage reads needed by Foundry. The Tenderly Sepolia gateway served the full fixture during verification; some other public endpoints did not.

Keep current-state health checks independent from this historical fixture. Routine monitoring should query live Sepolia state without requiring archived storage; only the historical regression needs the pinned block.

**Why:** A successful `eth_getCode` or block lookup does not prove a provider can serve historical contract storage, so a fork can fail during setup despite the endpoint appearing usable.

**How to apply:** Use an archive-capable Sepolia RPC and run the historical fork test when checking a provider. Keep the pinned block only while the documented account and reserve state remains available; run current-state health checks separately.