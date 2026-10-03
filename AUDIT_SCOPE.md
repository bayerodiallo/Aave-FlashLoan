# Repository audit scope

## Target and status

This scope describes the Aave V3 flash-loan prototype in this repository. It is
a Sepolia-only, unaudited testnet project—not an Arbitrum implementation, a
security certification, or approval to use real funds. Mainnet use remains
blocked until an independent audit and remediation review are complete.

The source revision this scope describes is
`dd17568bdcd1af43d31e4f16f1d96a629354e6cc`. The follow-on commit
`81c5cf4de0c7e08be0fe307986e47cbc7b609cc1` adds only this root-level scope
document; it does not change the contract or operational source. The earlier
referenced commit `e1af59756e3802c1e7576fa0fc4785aaab2f1cf2` also contains the
Sepolia Foundry prototype. This repository revision does not contain
`AaveV3LeverageFlashLoanArbitrum.sol`, `TestFlashLoan.sol`, or a Hardhat
configuration. Arbitrum-specific assumptions and addresses from a separate
draft do not apply to this target.

## Primary review scope

- `contracts/AaveV3LeverageFlashLoan.sol` — the production contract source and
  inline protocol interfaces.
- `contracts/test/AaveV3LeverageFlashLoan.t.sol` — offline, mock-based unit
  tests.
- `contracts/integration/AaveV3LeverageFlashLoanSepolia.t.sol` — pinned
  Sepolia-fork regression and read-only liquidity/quote check.
- `contracts/foundry.toml` — compiler and test configuration.
- `contracts/scripts/deploy-sepolia.sh` — deployment guard, as operational
  security context.

The contract accepts Aave Pool and Uniswap SwapRouter addresses in its
constructor; it does not embed network addresses. Its constructor restricts
deployment to Sepolia (chain ID `11155111`) and checks that both supplied
addresses have code. Review should assess whether those checks are sufficient
for the intended testnet use.

## Behavior to review

The caller requests additional collateral for an existing Aave V3 position.
The contract asks Aave for a flash loan in variable-rate debt mode, swaps the
borrowed asset through a caller-supplied Uniswap V3 path, supplies the received
collateral for the caller, and lets Aave record the borrowed asset as the
caller's debt. The contract checks the actual collateral balance increase,
minimum swap output, callback parameters, deadline, and resulting health factor.
The caller must have delegated borrowing power and enough available capacity;
this is not a way to open a position without existing collateral.

Review attention should include callback authenticity and lifecycle state,
replay/reentrancy resistance, exact approvals and cleanup, caller-controlled
routes and intermediate assets, token behavior, deadline and slippage
enforcement, external protocol assumptions, and post-operation health-factor
checks. The complete property list and execution details are in
[`contracts/AUDIT_SCOPE.md`](contracts/AUDIT_SCOPE.md).

## Operational context

The deployment/test scripts, GitHub Actions workflows, liquidity-monitoring
workflow, history recorder, and team-alert builder are supporting operational
context rather than Solidity contract scope. Their paths, trust assumptions,
and test commands are documented in the
[contract audit scope](contracts/AUDIT_SCOPE.md). The repository's API server
and design mockup artifact are not part of this smart-contract review.

## Foundry verification on the target revision

On 2026-10-03, `forge test --use "$(command -v solc)" --offline` ran in an
isolated detached worktree pinned to
`dd17568bdcd1af43d31e4f16f1d96a629354e6cc` (`dd17568`). Result: **11 passed,
2 failed, 13 total, 0 skipped**. All 8 mock-based unit tests passed, as did 3
non-RPC checks in the Sepolia integration suite.

These two integration tests failed because `SEPOLIA_RPC_URL` was not set:

- `testCurrentSepoliaPoolQuoteMeetsMinimum()`
- `testRealSwapRouter02RouteAndAavePositionAccounting()`

The RPC-dependent checks remain incomplete. **Do not proceed to an audit until
both tests pass** with a suitable archive-capable Sepolia RPC URL. The broader
operational checks in the linked report are historical results from commit
`80e4d7f`; they were not rerun on `dd17568`. No wallet key was read and no
transaction was signed or broadcast.

For reproducible commands, external trust assumptions, and the full review
checklist, see [`contracts/AUDIT_SCOPE.md`](contracts/AUDIT_SCOPE.md). The
prototype remains unaudited and must not be deployed with real funds.
