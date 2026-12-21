// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ConstantProductAMM} from "../src/ConstantProductAMM.sol";
import {MockERC20, MockETH, MockUSDC} from "../src/MockERC20.sol";

/// @notice Random action driver for the invariant tests.
/// @dev All token/LP custody stays with this contract, so the LP holders are always a
///      known set: address(0) (locked), the handler, and the pool (zero after a burn).
contract Handler {
    ConstantProductAMM public immutable pool;
    MockERC20 public immutable token0;
    MockERC20 public immutable token1;

    /// @notice k and supply captured at the start of the most recent action.
    uint256 public prevK;
    uint256 public prevSupply;
    /// @notice True when the most recent action was a successful burn.
    bool public burned;

    uint256 internal constant MIN_ADD = 1e6;
    uint256 internal constant MAX_ADD = 1_000e18;
    uint256 internal constant MIN_SWAP = 1e3;
    uint256 internal constant MAX_SWAP = 1_000e18;
    uint256 internal constant MAX_DONATE = 1_000e18;

    constructor(ConstantProductAMM pool_) {
        pool = pool_;
        token0 = MockERC20(pool_.token0());
        token1 = MockERC20(pool_.token1());

        // Seed the pool so it never starts empty. Match decimals so the pool looks
        // like a normal 100 METH + 200k USDC pool regardless of address sorting.
        uint256 seed0 = token0.decimals() == 18 ? 100e18 : 200_000e6;
        uint256 seed1 = token1.decimals() == 18 ? 100e18 : 200_000e6;
        token0.mint(address(this), seed0);
        token1.mint(address(this), seed1);
        token0.transfer(address(pool), seed0);
        token1.transfer(address(pool), seed1);
        pool.mint(address(this));

        prevK = _k();
        prevSupply = pool.totalSupply();
    }

    modifier record() {
        prevK = _k();
        prevSupply = pool.totalSupply();
        burned = false;
        _;
    }

    /// @notice Add liquidity at a random ratio; the pool may credit only the limiting side.
    function addLiquidity(uint256 amount0Seed, uint256 amount1Seed) external record {
        uint256 amount0 = _bound(amount0Seed, MIN_ADD, MAX_ADD);
        uint256 amount1 = _bound(amount1Seed, MIN_ADD, MAX_ADD);
        uint256 ts = pool.totalSupply();
        uint256 reserve0 = token0.balanceOf(address(pool));
        uint256 reserve1 = token1.balanceOf(address(pool));
        if (ts == 0 || reserve0 == 0 || reserve1 == 0) return;
        // Avoid a mint that would round to zero LP.
        if ((amount0 * ts) / reserve0 == 0 || (amount1 * ts) / reserve1 == 0) return;

        token0.mint(address(this), amount0);
        token1.mint(address(this), amount1);
        token0.transfer(address(pool), amount0);
        token1.transfer(address(pool), amount1);
        pool.mint(address(this));
    }

    /// @notice Burn a random fraction of the handler's LP tokens.
    function removeLiquidity(uint256 bpsSeed) external record {
        uint256 lp = pool.balanceOf(address(this));
        if (lp == 0) return;

        uint256 bps = _bound(bpsSeed, 1, 10_000);
        uint256 amount = (lp * bps) / 10_000;
        if (amount == 0) amount = 1;
        if (amount == lp && lp > 1) amount = lp - 1;

        uint256 ts = pool.totalSupply();
        uint256 b0 = token0.balanceOf(address(pool));
        uint256 b1 = token1.balanceOf(address(pool));
        if ((amount * b0) / ts == 0 || (amount * b1) / ts == 0) return;

        pool.transfer(address(pool), amount);
        pool.burn(address(this));
        burned = true;
    }

    /// @notice Swap a random amount in one direction at the exact quoted output.
    function swap(uint256 amountInSeed, bool zeroForOne) external record {
        uint256 amountIn = _bound(amountInSeed, MIN_SWAP, MAX_SWAP);
        (uint112 r0, uint112 r1) = pool.getReserves();
        if (r0 == 0 || r1 == 0) return;

        uint256 reserveIn = zeroForOne ? uint256(r0) : uint256(r1);
        uint256 reserveOut = zeroForOne ? uint256(r1) : uint256(r0);
        uint256 amountOut = _getAmountOut(amountIn, reserveIn, reserveOut);
        if (amountOut == 0 || amountOut >= reserveOut) return;

        MockERC20 tokenIn = zeroForOne ? token0 : token1;
        tokenIn.mint(address(this), amountIn);
        tokenIn.transfer(address(pool), amountIn);
        if (zeroForOne) {
            pool.swap(0, amountOut, address(this));
        } else {
            pool.swap(amountOut, 0, address(this));
        }
    }

    /// @notice Donate tokens and absorb them with sync().
    function donate(uint256 amount0Seed, uint256 amount1Seed) external record {
        uint256 amount0 = _bound(amount0Seed, 0, MAX_DONATE);
        uint256 amount1 = _bound(amount1Seed, 0, MAX_DONATE);
        if (amount0 > 0) {
            token0.mint(address(this), amount0);
            token0.transfer(address(pool), amount0);
        }
        if (amount1 > 0) {
            token1.mint(address(this), amount1);
            token1.transfer(address(pool), amount1);
        }
        pool.sync();
    }

    function _k() internal view returns (uint256) {
        (uint112 r0, uint112 r1) = pool.getReserves();
        return uint256(r0) * uint256(r1);
    }

    function _bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return lo + (x % (hi - lo + 1));
    }

    function _getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 amountInWithFee = amountIn * 997;
        return (amountInWithFee * reserveOut) / (reserveIn * 1000 + amountInWithFee);
    }
}

/// @notice Invariant suite: random sequences of add, burn, swap and donate.
contract ConstantProductAMMInvariantTest is Test {
    MockETH internal eth;
    MockUSDC internal usdc;
    ConstantProductAMM internal pool;
    Handler internal handler;

    function setUp() public {
        eth = new MockETH();
        usdc = new MockUSDC();
        pool = new ConstantProductAMM(address(eth), address(usdc));
        handler = new Handler(pool);
        targetContract(address(handler));
    }

    /// @notice Reserves always equal the pool's actual token balances.
    function invariant_ReservesMatchBalances() public view {
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(uint256(r0), MockERC20(pool.token0()).balanceOf(address(pool)), "reserve0 != balance0");
        assertEq(uint256(r1), MockERC20(pool.token1()).balanceOf(address(pool)), "reserve1 != balance1");
    }

    /// @notice Reserves can never be completely drawn down.
    function invariant_PoolNeverDrained() public view {
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertGt(uint256(r0), 0, "reserve0 drained");
        assertGt(uint256(r1), 0, "reserve1 drained");
    }

    /// @notice Locked minimum liquidity is always present and still owned by address(0).
    function invariant_LpSupplyBacked() public view {
        assertGe(pool.totalSupply(), pool.MINIMUM_LIQUIDITY(), "supply below locked liquidity");
        assertEq(pool.balanceOf(address(0)), pool.MINIMUM_LIQUIDITY(), "locked LP mismatch");
    }

    /// @notice Every LP token in existence sits in a known holder (no hidden issuance).
    function invariant_LpBalancesSumToSupply() public view {
        uint256 sum = pool.balanceOf(address(0)) + pool.balanceOf(address(handler)) + pool.balanceOf(address(pool));
        assertEq(sum, pool.totalSupply(), "LP balances do not sum to totalSupply");
    }

    /// @notice k grows on mints/swaps/donations; on burn, k/supply^2 must not decrease.
    function invariant_KNeverDecreases() public view {
        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 k = uint256(r0) * uint256(r1);
        if (handler.burned()) {
            uint256 supply = pool.totalSupply();
            uint256 prevSupply = handler.prevSupply();
            // Burning liquidity shrinks reserves and supply proportionally; the
            // meaningful monotonic quantity is k / totalSupply^2.
            assertGe(
                (k * 1e18) / (supply * supply),
                (handler.prevK() * 1e18) / (prevSupply * prevSupply),
                "k per LP share decreased on burn"
            );
        } else {
            assertGe(k, handler.prevK(), "k decreased");
        }
    }
}
