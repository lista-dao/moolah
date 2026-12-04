pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { DeployBase } from "../DeployBase.sol";

import { MoolahVaultManager } from "moolah-vault/MoolahVaultManager.sol";

contract MoolahVaultManagerConfigDeploy is DeployBase {
  MoolahVaultManager vaultManager = MoolahVaultManager(0x0000000000000000000000000000000000000000); // set after deploy

  address[] vaults = [
    0x2E3BbD03DbC6D890c8c7e06BE4e065c5c0EeE7e8, // ListaSafeWETH
    0x1A9BeE2F5c85F6b4a0221fB1C733246AF5306Ae3, // ListaUSD1
    0x28643FFD79256719D6AcbCF25Cb44576cAeBCf12, // ListaSafeUSDT
    0x9651Ae50a5763c6f9B883f9d50e8116281CFcab2 // ListaSafeUSDC
  ];

  function run() public {
    uint256 deployerPrivateKey = _deployerKey();
    address deployer = vm.addr(deployerPrivateKey);
    console.log("Deployer: ", deployer);
    vm.startBroadcast(deployerPrivateKey);
    vaultManager.batchSetVaultWhitelist(vaults, true);
    vm.stopBroadcast();
    console.log("set vault whitelist done!");
  }
}
