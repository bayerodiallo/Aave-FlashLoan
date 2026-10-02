---
name: Foundry fork telemetry
description: How to expose integration-test metrics without triggering a console-call revert after selecting a fork.
---

For metrics emitted after `vm.createSelectFork`, use named logging events such as `log_named_uint` rather than calling the Foundry console address through a handwritten external interface.

**Why:** In the Sepolia integration suite, pool discovery and liquidity reads succeeded, but the custom console call reverted before the QuoterV2 call. Emitting the recognized named event produced parseable Foundry output and let the test continue.

**How to apply:** When a fork test reverts immediately after a custom console call, inspect the trace and prefer recognized `log_named_*` events for machine-parsed measurements.