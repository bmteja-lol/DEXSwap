# ubiquitous

A single-pair constant-product AMM (`x * y = k`) in Solidity, Uniswap V2 style, built and tested with Foundry.

The pool is deliberately minimal: one trading pair, no factory, no router, no protocol fee, no TWAP oracle.

## Design

- **One pair per pool.** `token0` / `token1` are immutable and sorted by address in the constructor (`token0 < token1`).
- **The pool is its own LP token.** It implements the ERC-20 surface it needs (`balanceOf`, `transfer`, `transferFrom`, `approve`, `allowance`, `totalSupply`) directly.
- **Transfer-in liquidity flow.** There are no `transferFrom` calls inside the pool:
  - add liquidity: transfer both tokens to the pool, then call `mint(to)`
  - remove liquidity: transfer LP tokens to the pool, then call `burn(to)`
- **0.3% swap fee** (`997 / 1000`), kept in the pool for LPs.
- **`MINIMUM_LIQUIDITY = 1000`** is locked to `address(0)` on the first mint (first-depositor protection).
- **`k` is checked after every swap**, including the fee adjustment:
  `(b0 * 1000 - in0 * 3) * (b1 * 1000 - in1 * 3) >= r0 * r1 * 1000^2`
- **Reconciliation:** `sync()` forces reserves to match real balances; `skim(to)` recovers tokens sent to the pool outside normal accounting.
- **Reentrancy lock** on `mint`, `burn`, `swap`, `sync`, `skim`.

## Layout

```
src/
  ConstantProductAMM.sol   the AMM
  MockERC20.sol            MockERC20 + MockETH (18 dec) + MockUSDC (6 dec), test-only
test/
  ConstantProductAMM.t.sol      constructor, mint, swap
  BurnAndLPToken.t.sol          burn, LP ERC-20 behaviour
  SafetyAndReconciliation.t.sol sync/skim, reentrancy, fee-on-transfer tokens, decimals
  Fuzz.t.sol                    fuzz tests (k, mint/burn solvency, output bounds)
  Invariant.t.sol               handler-driven invariant tests
script/
  Deploy.s.sol             deploy mocks + pool and seed liquidity
```

## Requirements

- [Foundry](https://book.getfoundry.sh/getting-started/installation)
- The compiler is pinned to `solc = "0.8.35"` in `foundry.toml` so local and CI builds match.

## Build and test

```bash
forge build
forge test            # 35 tests
forge fmt --check     # formatting check (what CI runs)
```

Run one suite at a time:

```bash
forge test --match-path test/Fuzz.t.sol -vv
forge test --match-path test/Invariant.t.sol -vv
```

### Test coverage

| Suite | Tests | What it covers |
|---|---:|---|
| `ConstantProductAMM.t.sol` | 16 | constructor validation/sorting, first + proportional mints, swap math, fees, reverts, events |
| `BurnAndLPToken.t.sol` | 6 | proportional burn, rounding down, full burn dust, LP transfer/approve/transferFrom |
| `SafetyAndReconciliation.t.sol` | 5 | `sync`/`skim`, reentrancy lock, fee-on-transfer tokens, 18/6 decimal mismatch |
| `Fuzz.t.sol` | 3 | `k` never decreases, mint+burn never profits, output bounded by the fee formula |
| `Invariant.t.sol` | 5 | reserves match balances, pool never drained, LP supply backed, LP balances sum to supply, `k` monotonic |

## Deploy locally

Start Anvil:

```bash
anvil
```

Then, in another terminal:

```bash
forge script script/Deploy.s.sol:Deploy \
  --rpc-url http://127.0.0.1:8545 \
  --private-key <anvil-private-key> \
  --broadcast
```

The script deploys `MockETH`, `MockUSDC` and the pool, then seeds 100 METH / 200,000 USDC and mints the LP tokens to the deployer. On a fresh Anvil instance the addresses are deterministic:

```
MockETH            0x5FbDB2315678afecb367f032d93F642f64180aa3
MockUSDC           0xe7f1725E7734CE288F8367e1Bb143E90bb3F0512
ConstantProductAMM 0x9fE46736679d2D9a65F0992F2272dE9f3c7fa6e0
```

Anvil keeps state in memory: restarting it loses the deployment.

## Security notes

This is an educational implementation, **not audited, and not for production funds**.

- The mocks (`MockERC20` and friends) have an open `mint`; they are test-only.
- `swap` takes explicit output amounts and only enforces `k`; there are no slippage or deadline parameters (a router would normally add them).
- Fee-on-transfer tokens work for swaps but distort the accounting, as the tests show.
- Known limitations: no factory/router, no protocol fee, no oracle, no flash-loan callback.

## License

MIT (see the SPDX headers in each source file).
