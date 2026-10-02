# Audit handoff

See [AUDIT_PREPARATION_REPORT.html](AUDIT_PREPARATION_REPORT.html) for the
current verification results and pre-audit observations.

## Status and intended use

This document prepares the Sepolia-only prototype for an independent review. It
is not an audit, a security certification, or approval to deploy with real
funds. The contract and its test flows are explicitly unaudited; mainnet use
remains blocked until an independent audit and remediation review are complete.

## Scope

### In scope

- `AaveV3LeverageFlashLoan.sol` — production contract source and its inline
  protocol interfaces.
- `test/AaveV3LeverageFlashLoan.t.sol` — offline mock-based unit tests.
- `integration/AaveV3LeverageFlashLoanSepolia.t.sol` — pinned Sepolia fork
  regression and read-only live liquidity/quote check.
- `foundry.toml` — compiler and test configuration.
- `scripts/deploy-sepolia.sh` — testnet deployment guard, as operational
  security context.

### External trust assumptions

- The constructor-supplied Aave Pool and Uniswap SwapRouter02 addresses are the
  intended, trusted Sepolia deployments. The constructor checks chain ID and
  that both addresses contain code, but does not independently verify protocol
  identity or a registry.
- Aave enforces credit delegation, reserve rules, debt accounting, and account
  health-factor rules. The contract also checks the caller-specified minimum
  health factor after the flash-loan call completes.
- The swap router and ERC-20 implementations are external calls. Fee-on-transfer
  assets and native assets are not supported; token behavior outside the
  documented ERC-20 assumptions needs explicit review.
- A Uniswap V3 encoded path is caller-supplied. The contract checks path shape
  and its first and last token, but does not whitelist intermediate tokens,
  fee tiers, pools, or routes.

## Execution summary

1. The caller invokes `increaseLeverage` with the debt and collateral assets,
   flash-loan amount, minimum swap output, minimum health factor, deadline, and
   encoded Uniswap V3 path.
2. The contract rejects unsupported chain deployment, invalid amounts and
   addresses, same-asset swaps, too-low health-factor targets, expired or
   excessively long deadlines, and malformed route endpoints.
3. It records the active account and hash of callback parameters, then asks Aave
   for a flash loan in variable-rate debt mode on behalf of the caller.
4. The Aave callback is accepted only from the configured Pool, with this
   contract as initiator, while a request is active, and with the expected
   parameter hash, debt asset, and amount.
5. The contract approves the router for the exact debt amount, swaps with the
   requested minimum output, checks the router-reported output against the
   actual collateral balance delta, and supplies the received collateral to
   Aave on behalf of the caller.
6. After Aave creates variable-rate debt, the contract checks the caller's
   health factor, emits the position event, and clears temporary state. Any
   revert rolls back the full transaction.

## Security properties for review

- Callback authenticity and replay/reentrancy resistance across the complete
  flash-loan callback lifecycle.
- Exact matching of callback arrays, assets, amounts, initiator, account, and
  encoded request parameters.
- Approval lifecycle: zero-before-set, exact spending limits, and cleanup after
  router and Pool calls; token return-value handling.
- Swap path parsing and endpoint checks, balance-delta accounting, minimum
  output enforcement, and behavior for unusual ERC-20 implementations.
- Deadline enforcement before starting the flash loan and inside the callback;
  the five-minute maximum and the absence of a router-side deadline in
  SwapRouter02's `exactInput` ABI.
- Credit-delegation semantics, debt creation for the caller, and post-operation
  health-factor enforcement under Aave's external state and oracle behavior.
- Caller-controlled amount, route, intermediate assets, and fee tiers; whether
  unrestricted route selection is acceptable for the intended testnet use.
- Constructor trust in the supplied Pool and router beyond nonzero addresses,
  deployed code, and the Sepolia chain ID.
- Failure behavior when external calls revert, return unusual data, or invoke
  callbacks unexpectedly.

## Build and test commands

Run the deterministic offline tests without wallet keys or network access:

```sh
cd contracts
forge test \
  --use "$(command -v solc)" \
  --offline \
  --match-path 'test/*.t.sol'
```

The historical Sepolia fork regression is a separate suite and requires an
archive-capable `SEPOLIA_RPC_URL`; it does not use a private key or broadcast a
transaction:

```sh
cd contracts
SEPOLIA_RPC_URL="<archive-capable Sepolia RPC URL>" \
  FOUNDRY_PROFILE=sepolia forge test \
  --use "$(command -v solc)" \
  --match-path 'integration/AaveV3LeverageFlashLoanSepolia.t.sol'
```

Do not put an RPC credential or wallet key in this handoff document. Build
artifacts under `out/` and `cache/` are generated files, not audit source.

## Review boundary

The source review should be performed against a clean, identified repository
revision. The existing tests cover representative callback, delegation,
deadline, slippage, path-endpoint, approval-cleanup, and health-factor behavior;
they are not exhaustive proofs of the properties above. The live Sepolia check
is an operational liquidity/quote check, not a protocol security test.