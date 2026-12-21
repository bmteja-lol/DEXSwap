// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {ConstantProductAMM} from "../src/ConstantProductAMM.sol";
import {MockETH, MockUSDC} from "../src/MockERC20.sol";

/// @notice Deploys the mock tokens + pool and seeds initial liquidity.
/// @dev Run with a funded sender, e.g. on Anvil:
///      forge script script/Deploy.s.sol:Deploy \
///        --rpc-url http://127.0.0.1:8545 \
///        --private-key <anvil-key> --broadcast
contract Deploy is Script {
    uint256 internal constant INITIAL_ETH = 100e18;
    uint256 internal constant INITIAL_USDC = 200_000e6;

    function run() external returns (MockETH eth, MockUSDC usdc, ConstantProductAMM pool) {
        vm.startBroadcast();
        address deployer = msg.sender;

        eth = new MockETH();
        usdc = new MockUSDC();
        pool = new ConstantProductAMM(address(eth), address(usdc));

        // Seed 100 METH / 200,000 USDC from the deployer.
        eth.mint(deployer, INITIAL_ETH);
        usdc.mint(deployer, INITIAL_USDC);
        eth.transfer(address(pool), INITIAL_ETH);
        usdc.transfer(address(pool), INITIAL_USDC);
        uint256 liquidity = pool.mint(deployer);

        vm.stopBroadcast();

        console2.log("MockETH", address(eth));
        console2.log("MockUSDC", address(usdc));
        console2.log("ConstantProductAMM", address(pool));
        console2.log("LP minted to deployer", liquidity);
    }
}
