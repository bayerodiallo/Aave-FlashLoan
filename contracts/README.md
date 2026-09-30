# Aave V3 leveraged-collateral flash-loan prototype

This is an **unaudited testnet prototype**, not production-ready code. Do not
deploy it with real funds.

## Recommended strategy

The first version increases an **existing Aave V3 position**. The caller must
already have collateral and enough unused borrowing capacity. Aave's `flashLoan`
uses variable-debt mode (`2`): during the callback, the contract swaps the
borrowed asset into collateral and supplies that collateral for the caller.
Aave then records the borrowed asset as the caller's variable-rate debt.

This is not a free loan or a way to open a fully collateralized position from
nothing. The caller must first delegate borrowing power to this contract through
the relevant Aave variable debt token. Aave's collateral and health-factor checks
can still revert the entire transaction. The contract additionally reverts if
the final health factor is below `1.5`.

## Deployment configuration

The contract takes the Aave V3 Pool and Uniswap V3 SwapRouter addresses in its
constructor. Confirm both addresses, token support, and pool liquidity using the
official deployment registries for the selected testnet:

- [Aave address book](https://github.com/aave-dao/aave-address-book)
- [Uniswap V3 deployment addresses](https://docs.uniswap.org/docs/protocols/v3/deployments/v3-ethereum-deployments)

The contract does not embed network-specific addresses. It supports ERC-20
assets and Uniswap V3 encoded swap paths; native assets and fee-on-transfer
tokens are not supported.

## Call sequence

1. Deploy this contract with the verified testnet Aave Pool and Uniswap V3
   SwapRouter addresses.
2. On Aave, the account supplies test collateral and approves this contract as a
   delegatee on the debt asset's variable debt token, for no more than the
   amount it is willing to borrow.
3. Call `increaseLeverage` from that same account. Provide the debt asset, the
   collateral asset, amount, minimum swap output, a target health factor of at
   least `1.5e18`, a short deadline, and a Uniswap V3 path.
4. The transaction reverts unless the swap meets the minimum output, the caller
   has sufficient Aave borrowing capacity, and the final health factor meets the
   requested threshold.

## Local tests

The mock-based Foundry tests cover the callback flow, variable-debt delegation,
swap minimum, route endpoints, approval cleanup, and the post-transaction health
factor guard. From the `contracts` directory, run:

```sh
forge test --use "$(command -v solc)" --offline
```

Use a testnet wallet and valueless test tokens only. Never put a seed phrase,
private key, or wallet credential in this repository or in chat. This code has
not been audited, and the local mocks do not replace a testnet integration test.

## References

- [Aave V3 flash loans](https://aave.com/docs/aave-v3/guides/flash-loans)
- [Aave V3 credit delegation](https://aave.com/docs/aave-v3/guides/credit-delegation)