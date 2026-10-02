# Aave V3 leveraged-collateral flash-loan prototype

This is an **unaudited testnet prototype**, not production-ready code. Do not
deploy it with real funds.

See [AUDIT_SCOPE.md](AUDIT_SCOPE.md) for the review scope, trust assumptions,
security properties, and reproducible test commands.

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
The Sepolia deployment is SwapRouter02. Its `exactInput` parameter tuple has no
router-side deadline field, so the contract enforces the request deadline both
before starting the flash loan and again in its callback.

## Sepolia verification snapshot

Registry and RPC checks began on 2026-09-30 at block 11,814,878. The signed
integration transaction succeeded on 2026-10-01 at 09:07:24 UTC, block
11,820,821; the account state below was read at block 11,820,833. The official
[Aave Sepolia address book](https://github.com/aave-dao/aave-address-book/blob/main/src/AaveV3Sepolia.sol)
lists Pool `0x6Ae43d3271ff6888e7Fc43Fd7321a503ff738951`, DAI
`0xFF34B3d4Aee8ddCd6F9AFFFB6Fe49bD371b8a357`, LINK
`0xf8Fb3713D459D7C1018BD0A49D19b4C44290EBE5`, DAI variable debt token
`0x22675C506A8FC26447aFFfa33640f6af5d4D4cF0`, and aLINK
`0x3FfAf50D4F4E96eB78f2407c090b72e86eCaed24`. The official
[Uniswap V3 deployments page](https://docs.uniswap.org/docs/protocols/v3/deployments/v3-ethereum-deployments)
lists Sepolia SwapRouter02 at
`0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E`. The Aave Pool and Uniswap
SwapRouter02 both returned deployed bytecode on Sepolia.

The DAI reserve was active and borrow-enabled, with a 2,000,000,000 DAI supply
cap. A 10 DAI supply attempt reverted with Aave error `51`
(`SUPPLY_CAP_EXCEEDED`); DAI was therefore used only as the debt asset. At block
11,820,833, the aDAI contract held approximately 203,271.172505 DAI underlying,
and the actual 1 DAI flash-loan/debt conversion succeeded. The LINK reserve was
active, collateral-enabled (70% LTV, 75% liquidation threshold), and had no
configured supply cap (`supplyCap = 0`). Supplying 10 LINK succeeded.

The official Uniswap V3 factory returned DAI/LINK fee-500 pool
`0x5a9cfa0ca810bdb9051e5deeb9a627c5166afc8c`. It had active liquidity
`4,092,621,011,472,362,846,694` at the check. QuoterV2 returned
`0.387952825702935099 LINK` for 1 DAI; the on-chain swap returned the same
amount. This Sepolia quote and Aave's test-oracle prices are test data, not a
fair-market price or an indication of mainnet execution quality.

### Executed test scenario

The final compatible deployment is
`0x575674377884904535ab1437d425ED9fe6116EFB`; its deployment transaction is
[0x64ceef5b…ac134af](https://sepolia.etherscan.io/tx/0x64ceef5b4ba1100cd647de02daa673d2558a9b0ba5111b3d59289414aac134af).
The test account was `0xCc57e262D591d9d93cCaffF1fC65d01a753dD82d`. It received
100 test DAI and 100 test LINK from Aave's Sepolia faucet, supplied 10 LINK,
and delegated exactly 1 DAI of variable borrowing power to the final contract.
The signed `increaseLeverage` call used DAI → LINK, fee 500, 1 DAI input, a
0.3 LINK minimum output, and a 1.5 health-factor minimum:

- DAI faucet: [0x9656a5c5…9a117c](https://sepolia.etherscan.io/tx/0x9656a5c593e3fc4d0596e11ab6a96e68f011a20a0597212acae3b1af929a117c).
- LINK faucet: [0xd711b6e5…0a68b5](https://sepolia.etherscan.io/tx/0xd711b6e537f4eb9fafd9c2bd85415450c74cd7e28526912ed03d5dcf870a68b5).
- 10 LINK approved to Aave: [0x5b7de2eb…17ca1](https://sepolia.etherscan.io/tx/0x5b7de2ebe678475fa3b5a0cd020bac8924e577fd2fac1371541ad44e8ed17ca1).
- 10 LINK supplied to Aave: [0x6889272e…38c8e7](https://sepolia.etherscan.io/tx/0x6889272efc6d34ae45b2d8ed8cc21fbb3ce353ceaba30baa2c0dae7a4638c8e7).
- 1 DAI variable borrowing delegation: [0x40db82ee…9c5db4](https://sepolia.etherscan.io/tx/0x40db82eef09d99377cc6c691192b68994ccfd88d2baffad759969cfa7c9c5db4).
- Successful leverage transaction: [0xec6144cc…f5b43](https://sepolia.etherscan.io/tx/0xec6144cc827388b212ccadaf83d209ae45fbe84a8b913d2c47dfa9b1275f5b43).
- Unused 10 DAI Pool approval reset after the capped-supply attempt:
  [0x8af26c6f…d0f5f99](https://sepolia.etherscan.io/tx/0x8af26c6f478042f06cdd97567f81ec1b440044f9e9d2fdcf8a89e405fe0d5f99).

The final contract event records 1 DAI variable debt, `0.387952825702935099`
LINK supplied as additional collateral, and a health factor of
`233.733176780000000000`. At block 11,820,833, Aave reported total collateral
base `31,164,759,014`, total debt base `100,000,360`, and health factor
`233.734851164535807671`; the variable DAI debt-token balance was
`1.000003606749988629 DAI` after interest accrual. The final contract held no
residual DAI or LINK, its variable-debt delegation was consumed, the retired
deployment's delegation was revoked, and the unused DAI approval to the Pool was
reset to zero.

An earlier Sepolia deployment at `0x67d6Ff87C9011ad03823C6587c084e55eC6ea2Ed`
([deployment tx](https://sepolia.etherscan.io/tx/0xaf7cb147f2448406131347e05fe1a9c5c784a12bfcc87ec83723aa66693cbc96))
used the legacy Uniswap `exactInput` tuple and was not used for the successful
scenario. Its DAI delegation was revoked
([tx](https://sepolia.etherscan.io/tx/0x4cc26a893ca6c876389bf8992105e7f0837e01a9c0837adc290c12db48dc3fe8)).
Sepolia SwapRouter02 omits a deadline field from `exactInput`; the contract now
enforces its deadline before starting the flash loan and again in the callback.
The constructor accepts only chain ID 11155111. **Mainnet use remains blocked
until an independent audit is completed.**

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

## Offline mock tests

The mock-based Foundry suite covers the callback flow, variable-debt delegation,
deadlines before and during the callback, swap minimum, route endpoints,
approval cleanup, and the post-transaction health-factor guard. Run it offline
with:

```sh
forge test \
  --use "$(command -v solc)" \
  --offline \
  --match-path 'test/*.t.sol'
```

## Sepolia integration checks and deployment preflight

The real-router integration test is in a separate `integration` directory.
Because this Foundry project uses the contract directory as its source root,
always select the suite explicitly with `--match-path`; the offline command
above cannot run or accidentally include the fork test. The integration test
forks Sepolia at block
11,820,820, immediately before the documented test-wallet transaction. It
deploys the current contract code only inside the local fork, invokes the
deployed Sepolia SwapRouter02 through its four-field `exactInput` tuple, checks
that an excessive minimum output reverts, then checks LINK collateral supply,
the DAI variable-debt increase, and Aave's resulting health factor. No key or
transaction broadcast is used by this test.

The same suite also checks the current Sepolia block. It confirms the Aave Pool
and SwapRouter02 addresses still contain contracts, locates the initialized
DAI/LINK Uniswap V3 pool at fee 500, requires nonzero pool liquidity, and uses
QuoterV2 to simulate a 1 DAI swap. The quoted output must meet the configured
minimum of 0.3 LINK. This check uses read-only RPC calls and does not require
the test-wallet key or send a transaction.

The historical fork regression requires an archive-enabled Sepolia RPC URL.
The Tenderly public gateway below was verified with the pinned historical
state; some public endpoints return block data but do not serve historical
contract storage. The current-block liquidity check is separate and does not
read the historical snapshot.

```sh
cd contracts
SEPOLIA_RPC_URL="https://sepolia.gateway.tenderly.co" \
  FOUNDRY_PROFILE=sepolia forge test \
  --use "$(command -v solc)" \
  --match-path 'integration/AaveV3LeverageFlashLoanSepolia.t.sol'
```

The **Monitor Sepolia DAI-LINK liquidity** GitHub Actions workflow runs this
current-block check every six hours and can also be started manually. It checks
the live pool and quote, needs only the `SEPOLIA_RPC_URL` secret in the `sepolia`
environment, and never reads the test-wallet key or invokes the deployment
script. A missing or uninitialized pool, zero active liquidity, or a quote below
0.3 LINK fails the workflow; GitHub Actions reports the failed run. Each run
appends its UTC timestamp, check status, block number, LINK received per DAI,
raw quote, and Uniswap V3 active-liquidity value to
`monitoring/sepolia-liquidity.csv` while the job runs. This working CSV keeps
the current month and the previous three calendar months; older complete months
are gzip-compressed as separate CSV archives. The workflow stores the rolling
history and monthly archives in the **Sepolia liquidity history** GitHub
release, rather than committing a new row every six hours. The release keeps
two recent rolling snapshots so an interrupted archive upload can be retried
without losing the previous state. Compare the `quote_link_per_dai` and
`active_liquidity_raw` columns across rows to track changes over time. The
monitor only needs GitHub Actions' repository-content write permission to save
this history; it does not sign or broadcast blockchain transactions. If a run
reads the block and pool liquidity but cannot obtain a quote, it still records
the liquidity and marks the quote as `unavailable`. If the check fails before
reading pool data, its run status is still recorded and the unavailable
measurements remain blank.

To consult older measurements, open the repository's **Releases** page and
download the `sepolia-liquidity-archive-YYYY-MM.csv.gz` asset for the month you
need (replace `YYYY-MM` with the month). With the GitHub CLI:

```sh
gh release download sepolia-liquidity-history \
  --pattern 'sepolia-liquidity-archive-YYYY-MM.csv.gz'
gzip -dc sepolia-liquidity-archive-YYYY-MM.csv.gz \
  > sepolia-liquidity-YYYY-MM.csv
```

The rolling snapshots are also available in that release as
`sepolia-liquidity-state-<run>-<attempt>-1.csv` assets.

To receive failed-check alerts, configure the repository variable
`TEAM_ALERT_PROVIDER` as `slack`, `teams`, or `discord`, and the repository
secret `TEAM_ALERT_WEBHOOK_URL` as the HTTPS webhook URL for the team channel.
The separate notification job runs only when the check job fails, has no
repository write permission, and does not use the `sepolia` environment or its
wallet/deployment secrets. Slack and Discord receive their standard incoming
webhook payloads; Teams receives a MessageCard payload. Missing or invalid
notification settings make the notification job fail visibly in GitHub Actions
rather than silently dropping the alert.

To verify channel delivery without waiting for a failed check, open the
**Monitor Sepolia DAI-LINK liquidity** workflow on the `main` branch, choose
**Run workflow**, and enable **Send a labeled test alert without running the
Sepolia check**. This sends a clearly labeled test message to the configured
channel and skips the Sepolia check entirely; it does not update the liquidity
CSV. Scheduled runs and successful checks do not send alerts. The test and
failure notification jobs suppress webhook request details in their logs.
The GitHub Actions regression suite checks these event conditions and confirms
that a manual test alert cannot run the Sepolia check or update its CSV. Run the
same tests locally with `cd contracts && python3 -m unittest discover -s scripts -p 'test_*.py'`.

For future testnet deployments, use the repository's **Deploy contracts to
Sepolia** GitHub Actions workflow or run `contracts/scripts/deploy-sepolia.sh`
locally. Do not invoke `forge create` directly. The workflow is manual, only
runs from `main`, and calls the guarded script as its sole publication step.
The script verifies the RPC is chain ID 11155111, refuses any signer other than
the documented test wallet, runs the historical regression test and
current-block liquidity preflight, and only then broadcasts a deployment. Any
preflight error stops the workflow before broadcast. The preflight itself does
not sign or broadcast.

For GitHub Actions, configure `SEPOLIA_RPC_URL` and
`SEPOLIA_TEST_WALLET_PRIVATE_KEY` as secrets in the `sepolia` GitHub environment.
For local use, provide those variables in the shell, with the private key
available through the Replit `SEPOLIA_TEST_WALLET_PRIVATE_KEY` secret. The key
is used only for the designated-address check and the eventual deployment. The
script is intentionally limited to Sepolia and the test wallet.

Use a testnet wallet and valueless test tokens only. Never put a seed phrase,
private key, or wallet credential in this repository or in chat. The live
Sepolia scenario is an integration check, not an audit or a substitute for one.

## References

- [Aave V3 flash loans](https://aave.com/docs/aave-v3/guides/flash-loans)
- [Aave V3 credit delegation](https://aave.com/docs/aave-v3/guides/credit-delegation)