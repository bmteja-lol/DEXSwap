// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ConstantProductAMM} from "../src/ConstantProductAMM.sol";
import {MockERC20, MockETH, MockUSDC} from "../src/MockERC20.sol";

/// @notice Batch 5: fuzz tests for the AMM math.
/// @dev Fresh pool + liquidity per test. `bound` keeps inputs in a range where the
///      pool cannot overflow uint112 reserves or uint256 intermediate products.
contract ConstantProductAMMFuzzTest is Test {
    MockETH internal eth;
    MockUSDC internal usdc;
    ConstantProductAMM internal pool;

    address internal alice = address(0xA11CE);

    uint256 internal constant ETH_LIQ = 100e18;
    uint256 internal constant USDC_LIQ = 200_000e6;
    uint256 internal constant MAX_AMOUNT = 1_000e18;

    function setUp() public {
        eth = new MockETH();
        usdc = new MockUSDC();
        pool = new ConstantProductAMM(address(eth), address(usdc));

        eth.mint(alice, 1e30);
        usdc.mint(alice, 1e30);
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _addLiquidity(uint256 amountEth, uint256 amountUsdc) internal returns (uint256 liquidity) {
        vm.startPrank(alice);
        eth.transfer(address(pool), amountEth);
        usdc.transfer(address(pool), amountUsdc);
        liquidity = pool.mint(alice);
        vm.stopPrank();
    }

    /// @dev token0/token1 are sorted by address; look reserves up by token address.
    function _reserveFor(uint112 reserve0_, uint112 reserve1_, address token) internal view returns (uint256) {
        return token == pool.token0() ? uint256(reserve0_) : uint256(reserve1_);
    }

    function _getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 amountInWithFee = amountIn * 997;
        return (amountInWithFee * reserveOut) / (reserveIn * 1000 + amountInWithFee);
    }

    function _direction(bool zeroForOne) internal view returns (address tokenIn, address tokenOut) {
        tokenIn = zeroForOne ? pool.token0() : pool.token1();
        tokenOut = zeroForOne ? pool.token1() : pool.token0();
    }

    function _quote(address tokenIn, address tokenOut, uint256 amountIn) internal view returns (uint256) {
        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 reserveIn = _reserveFor(r0, r1, tokenIn);
        uint256 reserveOut = _reserveFor(r0, r1, tokenOut);
        return _getAmountOut(amountIn, reserveIn, reserveOut);
    }

    function _outs(address tokenOut, uint256 amountOut) internal view returns (uint256 amount0Out, uint256 amount1Out) {
        amount0Out = tokenOut == pool.token0() ? amountOut : 0;
        amount1Out = tokenOut == pool.token1() ? amountOut : 0;
    }

    function _swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOut) internal {
        (uint256 amount0Out, uint256 amount1Out) = _outs(tokenOut, amountOut);
        vm.startPrank(alice);
        MockERC20(tokenIn).transfer(address(pool), amountIn);
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a / b + (a % b == 0 ? 0 : 1);
    }

    /// @dev Smallest LP burn that returns at least 1 raw unit of both tokens.
    function _minBurnable(MockERC20 token0, MockERC20 token1) internal view returns (uint256) {
        uint256 ts = pool.totalSupply();
        uint256 min0 = _ceilDiv(ts, token0.balanceOf(address(pool)));
        uint256 min1 = _ceilDiv(ts, token1.balanceOf(address(pool)));
        return min0 > min1 ? min0 : min1;
    }

    /*//////////////////////////////////////////////////////////////
                               FUZZ TESTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Test 28: a swap never decreases k.
    function testFuzzSwapNeverDecreasesK(uint96 rawAmountIn, bool zeroForOne) public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amountIn = bound(uint256(rawAmountIn), 1, MAX_AMOUNT);
        (address tokenIn, address tokenOut) = _direction(zeroForOne);
        uint256 amountOut = _quote(tokenIn, tokenOut, amountIn);
        vm.assume(amountOut > 0);

        (uint112 r0Before, uint112 r1Before) = pool.getReserves();
        uint256 kBefore = uint256(r0Before) * uint256(r1Before);

        _swap(tokenIn, tokenOut, amountIn, amountOut);

        (uint112 r0After, uint112 r1After) = pool.getReserves();
        uint256 kAfter = uint256(r0After) * uint256(r1After);
        assertGe(kAfter, kBefore, "k decreased after swap");
    }

    /// @notice Test 29: minting LPs and burning them back can never return more than deposited.
    function testFuzzMintBurnNeverProfits(uint96 raw0, uint96 raw1, uint16 rawBps) public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amount0 = bound(uint256(raw0), 1e15, MAX_AMOUNT);
        uint256 amount1 = bound(uint256(raw1), 1e15, MAX_AMOUNT);
        address dave = address(0xDA7E);

        MockERC20 token0 = MockERC20(pool.token0());
        MockERC20 token1 = MockERC20(pool.token1());
        token0.mint(dave, amount0);
        token1.mint(dave, amount1);

        uint256 liquidity;
        vm.startPrank(dave);
        token0.transfer(address(pool), amount0);
        token1.transfer(address(pool), amount1);
        liquidity = pool.mint(dave);
        vm.stopPrank();
        assertGt(liquidity, 0, "mint returned no LP");

        uint256 burnBps = bound(uint256(rawBps), 1, 10_000);
        uint256 burnLp = (liquidity * burnBps) / 10_000;
        uint256 minBurn = _minBurnable(token0, token1);
        if (burnLp < minBurn) burnLp = minBurn;
        assertLe(burnLp, liquidity, "burn amount exceeds minted LP");

        vm.startPrank(dave);
        pool.transfer(address(pool), burnLp);
        (uint256 out0, uint256 out1) = pool.burn(dave);
        vm.stopPrank();

        assertLe(out0, amount0, "token0 out exceeds deposit");
        assertLe(out1, amount1, "token1 out exceeds deposit");
    }

    /// @notice Test 30: output is bounded by the fee formula / reserve, and 1 unit more reverts.
    function testFuzzSwapOutputBoundedByFormula(uint96 rawAmountIn, bool zeroForOne) public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amountIn = bound(uint256(rawAmountIn), 1, MAX_AMOUNT);
        (address tokenIn, address tokenOut) = _direction(zeroForOne);

        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 reserveIn = _reserveFor(r0, r1, tokenIn);
        uint256 reserveOut = _reserveFor(r0, r1, tokenOut);
        uint256 amountOut = _getAmountOut(amountIn, reserveIn, reserveOut);
        vm.assume(amountOut > 0);

        assertLt(amountOut, reserveOut, "output cannot drain the reserve");
        uint256 noFeeOut = (amountIn * reserveOut) / (reserveIn + amountIn);
        assertLe(amountOut, noFeeOut, "fee output must not exceed no-fee bound");

        // Taking one raw unit more than the formula allows must violate k.
        (uint256 amount0Out, uint256 amount1Out) = _outs(tokenOut, amountOut + 1);
        vm.startPrank(alice);
        MockERC20(tokenIn).transfer(address(pool), amountIn);
        vm.expectRevert(bytes("AMM: K"));
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();
    }
}
