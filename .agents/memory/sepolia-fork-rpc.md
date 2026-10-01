---
name: Sepolia historical fork RPC
description: Archive state is required for repeatable Foundry fork tests pinned to the pre-transaction Sepolia snapshot.
---

The Sepolia regression fixture uses an old block so the test wallet, Aave collateral, and borrowing setup match the known pre-swap state. A public RPC can return the historical block and contract bytecode while still pruning storage reads needed by Foundry. The Tenderly Sepolia gateway served the full fixture during verification; some other public endpoints did not.

**Why:** A successful `eth_getCode` or block lookup does not prove a provider can serve historical contract storage, so a fork can fail during setup despite the endpoint appearing usable.

**How to apply:** Use an archive-capable Sepolia RPC and run the complete fork test when checking a provider. Keep the pinned block only while the documented account and reserve state remains available.