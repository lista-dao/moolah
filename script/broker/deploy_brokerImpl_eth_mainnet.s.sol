// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { DeployBase } from "../DeployBase.sol";
import { LendingBroker } from "../../src/broker/LendingBroker.sol";

/// @notice Deploy the shared LendingBroker implementation on Ethereum mainnet.
/// Constants are baked in (no env needed). The WBNB immutable is mainnet WETH so native-ETH
/// support is preserved — all Ethereum broker proxies carry this same MOOLAH and WBNB.
///   forge script script/broker/deploy_brokerImpl_eth_mainnet.s.sol \
///     --rpc-url $ETHEREUM_RPC_URL --broadcast --verify --via-ir -vvv
contract DeployLendingBrokerImplEthMainnet is DeployBase {
  address constant MOOLAH = 0xf820fB4680712CD7263a0D3D024D5b5aEA82Fd70;
  address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

  function run() public {
    require(block.chainid == 1, "not Ethereum mainnet");

    uint256 deployerPrivateKey = _deployerKey();
    console.log("Deployer:", vm.addr(deployerPrivateKey));
    console.log("MOOLAH:  ", MOOLAH);
    console.log("WETH:    ", WETH);

    vm.startBroadcast(deployerPrivateKey);
    LendingBroker impl = new LendingBroker(MOOLAH, WETH);
    vm.stopBroadcast();

    console.log("LendingBroker implementation:", address(impl));
  }
}
