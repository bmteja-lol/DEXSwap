// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ConstantProductAMM} from "../src/ConstantProductAMM.sol";
import {MockETH, MockUSDC} from "../src/MockERC20.sol";

interface ITokenLike {
    function balanceOf(address who) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function decimals() external view returns (uint8);
}

/*//////////////////////////////////////////////////////////////
                        TEST-ONLY TOKENS
//////////////////////////////////////////////////////////////*/

contract MockToken {
    string public name;
    string public symbol;
    uint8 public immutable decimals;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
            emit Approval(from, msg.sender, allowed - amount);
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal virtual {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @dev Burns a 1% fee on every transfer, so the recipient receives less than sent.
contract FeeOnTransferToken is MockToken {
    uint256 public constant FEE_BPS = 100; // 1%

    constructor() MockToken("Fee Token", "FEE", 18) {}

    function _transfer(address from, address to, uint256 amount) internal override {
        uint256 fee = (amount * FEE_BPS) / 10_000;
        uint256 net = amount - fee;

        balanceOf[from] -= amount;
        balanceOf[to] += net;
        totalSupply -= fee;

        emit Transfer(from, to, net);
        emit Transfer(from, address(0), fee);
    }
}

/// @dev On transfer, tries to re-enter the target contract once. Records whether it succeeded.
contract ReentrantToken is MockToken {
    address public target;
    bytes4 public selector;
    bool public armed;
    bool public reentrySucceeded;

    constructor() MockToken("Reentrant Token", "RE", 18) {}

    function arm(address target_, bytes4 selector_) external {
        target = target_;
        selector = selector_;
        armed = true;
        reentrySucceeded = false;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        if (armed) {
            armed = false;
            (bool ok,) = target.call(abi.encodeWithSelector(selector));
            reentrySucceeded = ok;
        }
        super._transfer(from, to, amount);
    }
}

/*//////////////////////////////////////////////////////////////
                        BATCH 4 TEST SUITE
//////////////////////////////////////////////////////////////*/

contract SafetyAndReconciliationTest is Test {
    MockETH internal eth;
    MockUSDC internal usdc;
    ConstantProductAMM internal pool;

    address internal alice = address(0xA11CE);

    uint256 internal constant ETH_LIQ = 100e18;
    uint256 internal constant USDC_LIQ = 200_000e6;

    function setUp() public {
        eth = new MockETH();
        usdc = new MockUSDC();
        pool = new ConstantProductAMM(address(eth), address(usdc));

        eth.mint(alice, 1_000e18);
        usdc.mint(alice, 1_000_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                           GENERIC HELPERS
    //////////////////////////////////////////////////////////////*/

    function _bal(address token, address who) internal view returns (uint256) {
        return ITokenLike(token).balanceOf(who);
    }

    function _reserveOf(ConstantProductAMM p, address token, uint112 r0, uint112 r1) internal view returns (uint256) {
        return token == p.token0() ? uint256(r0) : uint256(r1);
    }

    function _quoteOut(ConstantProductAMM p, address tokenIn, uint256 amountIn) internal view returns (uint256) {
        (uint112 r0, uint112 r1) = p.getReserves();
        address tokenOut = tokenIn == p.token0() ? p.token1() : p.token0();
        uint256 reserveIn = _reserveOf(p, tokenIn, r0, r1);
        uint256 reserveOut = _reserveOf(p, tokenOut, r0, r1);
        uint256 amountInWithFee = amountIn * 997;
        return (amountInWithFee * reserveOut) / (reserveIn * 1000 + amountInWithFee);
    }

    function _outs(ConstantProductAMM p, address tokenOut, uint256 amountOut)
        internal
        view
        returns (uint256 amount0Out, uint256 amount1Out)
    {
        amount0Out = tokenOut == p.token0() ? amountOut : 0;
        amount1Out = tokenOut == p.token1() ? amountOut : 0;
    }

    function _addLiquidity(ConstantProductAMM p, address tokenA, uint256 amountA, address tokenB, uint256 amountB)
        internal
        returns (uint256 liquidity)
    {
        vm.startPrank(alice);
        ITokenLike(tokenA).transfer(address(p), amountA);
        ITokenLike(tokenB).transfer(address(p), amountB);
        liquidity = p.mint(alice);
        vm.stopPrank();
    }

    function _sqrt(uint256 y) internal pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }

    /*//////////////////////////////////////////////////////////////
                      SYNC / SKIM (RECONCILIATION)
    //////////////////////////////////////////////////////////////*/

    function testSyncAbsorbsDonation() public {
        _addLiquidity(pool, address(eth), ETH_LIQ, address(usdc), USDC_LIQ);
        (uint112 r0Before, uint112 r1Before) = pool.getReserves();

        // Donate 5 METH directly to the pool, outside of mint/swap.
        uint256 donation = 5e18;
        vm.prank(alice);
        eth.transfer(address(pool), donation);

        // Reserves are stale until sync.
        (uint112 stale0, uint112 stale1) = pool.getReserves();
        assertEq(uint256(stale0), uint256(r0Before), "reserve0 should be stale");
        assertEq(uint256(stale1), uint256(r1Before), "reserve1 should be stale");

        pool.sync();

        (uint112 r0After, uint112 r1After) = pool.getReserves();
        assertEq(_reserveOf(pool, address(eth), r0After, r1After), ETH_LIQ + donation, "donation not absorbed");
        assertEq(_reserveOf(pool, address(usdc), r0After, r1After), USDC_LIQ, "unrelated reserve changed");
    }

    function testSkimRecoversStrayTokens() public {
        _addLiquidity(pool, address(eth), ETH_LIQ, address(usdc), USDC_LIQ);

        uint256 donation = 5e18;
        vm.prank(alice);
        eth.transfer(address(pool), donation);

        uint256 ethBefore = eth.balanceOf(alice);
        vm.prank(alice);
        pool.skim(alice);

        assertEq(eth.balanceOf(alice) - ethBefore, donation, "donation not recovered");

        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(_reserveOf(pool, address(eth), r0, r1), ETH_LIQ, "reserve changed by skim");
        assertEq(_reserveOf(pool, address(usdc), r0, r1), USDC_LIQ, "unrelated reserve changed");
    }

    /*//////////////////////////////////////////////////////////////
                              REENTRANCY
    //////////////////////////////////////////////////////////////*/

    function testReentrancySwapBlocked() public {
        ReentrantToken re = new ReentrantToken();
        MockUSDC usdc2 = new MockUSDC();
        ConstantProductAMM pool2 = new ConstantProductAMM(address(re), address(usdc2));

        re.mint(alice, 1_000e18);
        usdc2.mint(alice, 1_000_000e6);
        _addLiquidity(pool2, address(re), ETH_LIQ, address(usdc2), USDC_LIQ);

        // Arm the token to call pool.sync() while the pool is inside swap().
        re.arm(address(pool2), ConstantProductAMM.sync.selector);

        uint256 amountIn = 2_000e6; // USDC in
        uint256 amountOut = _quoteOut(pool2, address(usdc2), amountIn); // RE out
        (uint256 amount0Out, uint256 amount1Out) = _outs(pool2, address(re), amountOut);

        uint256 reBefore = re.balanceOf(alice);
        vm.startPrank(alice);
        usdc2.transfer(address(pool2), amountIn);
        pool2.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();

        assertFalse(re.armed(), "reentry flag should have been consumed");
        assertFalse(re.reentrySucceeded(), "reentrant call should be blocked by the lock");
        assertEq(re.balanceOf(alice) - reBefore, amountOut, "swap should still complete");
    }

    /*//////////////////////////////////////////////////////////////
                         FEE-ON-TRANSFER TOKEN
    //////////////////////////////////////////////////////////////*/

    function testFeeOnTransferTokenPool() public {
        (FeeOnTransferToken feeToken, MockUSDC usdc2, ConstantProductAMM pool2) = _deployFeePool();
        _seedFeePool(feeToken, usdc2, pool2);
        _assertFeeSwap(feeToken, usdc2, pool2);
    }

    function _deployFeePool() internal returns (FeeOnTransferToken feeToken, MockUSDC usdc2, ConstantProductAMM pool2) {
        feeToken = new FeeOnTransferToken();
        usdc2 = new MockUSDC();
        pool2 = new ConstantProductAMM(address(feeToken), address(usdc2));

        feeToken.mint(alice, 1_000e18);
        usdc2.mint(alice, 1_000_000e6);
    }

    function _seedFeePool(FeeOnTransferToken feeToken, MockUSDC usdc2, ConstantProductAMM pool2) internal {
        // Send 100 FEE + 200,000 USDC; the pool only receives 99 FEE after the 1% fee.
        vm.startPrank(alice);
        feeToken.transfer(address(pool2), 100e18);
        usdc2.transfer(address(pool2), 200_000e6);

        uint256 receivedFee = feeToken.balanceOf(address(pool2));
        uint256 receivedUsdc = usdc2.balanceOf(address(pool2));
        assertEq(receivedFee, 99e18, "pool should receive the net amount");
        assertEq(receivedUsdc, 200_000e6, "USDC should arrive untouched");

        uint256 liq = pool2.mint(alice);
        vm.stopPrank();

        // Liquidity is based on what the pool actually received, not what was sent.
        assertEq(liq, _sqrt(receivedFee * receivedUsdc) - 1000, "liquidity must use received balances");
        assertEq(liq, 4_449_719_092_256_397, "unexpected fee-token liquidity");
    }

    function _assertFeeSwap(FeeOnTransferToken feeToken, MockUSDC usdc2, ConstantProductAMM pool2) internal {
        // Swap USDC -> FEE: the recipient gets 99% of the output.
        uint256 amountIn = 2_000e6;
        uint256 amountOut = _quoteOut(pool2, address(usdc2), amountIn);
        (uint256 amount0Out, uint256 amount1Out) = _outs(pool2, address(feeToken), amountOut);

        uint256 feeBefore = feeToken.balanceOf(alice);
        vm.startPrank(alice);
        usdc2.transfer(address(pool2), amountIn);
        pool2.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();

        uint256 expectedNet = amountOut - (amountOut / 100);
        assertEq(feeToken.balanceOf(alice) - feeBefore, expectedNet, "recipient should get net output");

        // Reserves must still equal the real balances after the fee-on-transfer output.
        (uint112 r0, uint112 r1) = pool2.getReserves();
        assertEq(
            _reserveOf(pool2, address(feeToken), r0, r1), feeToken.balanceOf(address(pool2)), "FEE reserve mismatch"
        );
        assertEq(_reserveOf(pool2, address(usdc2), r0, r1), usdc2.balanceOf(address(pool2)), "USDC reserve mismatch");
    }

    /*//////////////////////////////////////////////////////////////
                        DECIMAL MISMATCH (18 / 6)
    //////////////////////////////////////////////////////////////*/

    function testDecimalMismatch() public {
        assertEq(ITokenLike(address(eth)).decimals(), 18, "METH decimals");
        assertEq(ITokenLike(address(usdc)).decimals(), 6, "USDC decimals");

        // 1 METH = 2,000 USDC
        _addLiquidity(pool, address(eth), 1e18, address(usdc), 2_000e6);

        uint256 amountIn = 0.1e18; // 0.1 METH
        uint256 expected = _quoteOut(pool, address(eth), amountIn);
        assertEq(expected, 181_322_178, "quote must use each token's own decimals");

        (uint256 amount0Out, uint256 amount1Out) = _outs(pool, address(usdc), expected);
        uint256 usdcBefore = usdc.balanceOf(alice);
        uint256 ethBefore = eth.balanceOf(alice);

        vm.startPrank(alice);
        eth.transfer(address(pool), amountIn);
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();

        assertEq(eth.balanceOf(alice), ethBefore - amountIn, "METH in wrong");
        assertEq(usdc.balanceOf(alice) - usdcBefore, expected, "USDC out wrong");

        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(_reserveOf(pool, address(eth), r0, r1), 1e18 + amountIn, "METH reserve wrong");
        assertEq(_reserveOf(pool, address(usdc), r0, r1), 2_000e6 - expected, "USDC reserve wrong");
    }
}
