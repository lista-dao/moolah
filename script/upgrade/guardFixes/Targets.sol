// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { DeployBase } from "../../DeployBase.sol";

/// @notice Live proxies upgraded by the guard-fixes release (IRMs, liquidators, vault manager, yield vault,
///         harvester, revenue collectors, V3 providers), per chain, and the immutable comparison run on
///         every new implementation. No constructor argument is taken from this file: every
///         immutable is read from the proxy it belongs to.
abstract contract GuardFixesTargets is DeployBase {
  enum Kind {
    Irm,
    FixedIrm,
    Liquidator,
    BrokerLiquidator,
    V3Liquidator,
    LiquidationVault,
    VaultManager,
    YieldVault,
    Harvester,
    RevenueCollector,
    StableV3,
    SlisBNBV3
  }

  struct Target {
    string name;
    address proxy;
    Kind kind;
  }

  string internal constant DIR = "/script/upgrade/guardFixes/";

  Target[] internal core;
  Target[] internal providers;

  function _loadTargets() internal {
    if (block.chainid == 56) {
      _core("InterestRateModel", 0xFe7dAe87Ebb11a7BEB9F534BB23267992d9cDe7c, Kind.Irm);
      _core("FixedRateIrm", 0x5F9f9173B405C6CEAfa7f98d09e4B8447e9797E6, Kind.FixedIrm);
      _core("Liquidator", 0x6a87C15598929B2db22cF68a9a0dDE5Bf297a59a, Kind.Liquidator);
      _core("BrokerLiquidator", 0x3AA647a1e902833b61E503DbBFbc58992daa4868, Kind.BrokerLiquidator);
      _core("V3Liquidator", 0x670004c8c63ab6A4F38e29b6876e8fE2aCf9FD71, Kind.V3Liquidator);
      _core("LiquidationVault", 0xEe3aa1AF4Ee231f2e1277A48fc4A2f29A3D7C028, Kind.LiquidationVault);
      _core("MoolahVaultManager", 0x5021319C1B8245e0680F19b7aA84a0F0F3d91AA9, Kind.VaultManager);
      _core("CollateralYieldVault", 0x4837fB5c9C84524CC0c93f066c1Ac708a758E5FD, Kind.YieldVault);
      _core("RewardHarvester", 0xA3363084BD341e6092b941052A399eDB7fCb684E, Kind.Harvester);
      _core("RevenueCollector", 0x86E09296aeDA129D3b0b4c134B3202b84Cd8945C, Kind.RevenueCollector);
      _core("RevenueCollector (LISTA)", 0xD08BE4Fe91E5786CeC1D3Bce58c2A16c3efcA179, Kind.RevenueCollector);

      _provider("USDT & USDC", 0xb8D02E032afD395310DB52A18F16f562DaE24A8C, Kind.StableV3);
      _provider("USDT & U", 0x7A725FDF906017Ca9eC5b6A91402747D615317D6, Kind.StableV3);
      _provider("USDT & USD1", 0xfc359b9fd305BF664b772F1e75E64dD7cB983b92, Kind.StableV3);
      _provider("lisUSD & USDC", 0x9f3b376f8d43E0715272c7fa12B0bA9d24CCf6dA, Kind.StableV3);
      _provider("slisBNB & BNB", 0x49621dF576bCfcf347E0935D430F46fE5078680b, Kind.SlisBNBV3);
    } else if (block.chainid == 1) {
      _core("InterestRateModel", 0x8b7d334d243b74D63C4b963893267A0F5240F990, Kind.Irm);
      _core("FixedRateIrm", 0x9A7cA2CfB886132B6024789163e770979E4222e1, Kind.FixedIrm);
      _core("Liquidator", 0x5Bf5c3B5f5c29dBC647d2557Cc22B00ED29f301C, Kind.Liquidator);
      _core("BrokerLiquidator", 0x0aEfEC58e6339c663E80306e38fFEBbAe0820C70, Kind.BrokerLiquidator);
      _core("V3Liquidator", 0x2B4A0E205f17F32fA88d850Eb728bebCAEffcC2F, Kind.V3Liquidator);
      _core("LiquidationVault", 0xC1D8F6072D8a987BCbB675dc4805E8A2dE604899, Kind.LiquidationVault);
      _core("MoolahVaultManager", 0xF33cCEb3e0321dA90097CE979897D902e69b2741, Kind.VaultManager);
      _core("RevenueCollector", 0x8a6e34A7860dD9C46770635fe3Da4073C56f8131, Kind.RevenueCollector);

      _provider("USDT & USDC", 0x40279429Cc520d3f89e9ba5B9e36b4bD58b34E7A, Kind.StableV3);
      _provider("USDS & USDT", 0x7dA19207EB5194C51C422abf0E29fa792a145688, Kind.StableV3);
      _provider("USDT & USDe", 0x8C7A157D2026215a8E6A97621D0db519194155Fd, Kind.StableV3);
    } else if (block.chainid == 4663) {
      // Robinhood: no V3 providers, no broker or V3 liquidator
      _core("InterestRateModel", 0xA2525f5d495aDfc370F5674CD39365d0233d95Fc, Kind.Irm);
      _core("Liquidator", 0x1da9CFc3d2Dd53202365D6B8e9d7D4DFAe472A33, Kind.Liquidator);
      _core("LiquidationVault", 0x30639f0dd25aca528b13a41fA1feF42aA0613CC3, Kind.LiquidationVault);
      _core("MoolahVaultManager", 0x8e627f547ab48314D699A4b097E67F3045dBaBeF, Kind.VaultManager);
      _core("RevenueCollector", 0x3127b40bd2E591BFa088CA98b92ED9a41dD370a1, Kind.RevenueCollector);
    } else {
      revert("unsupported chain");
    }
  }

  function _core(string memory name, address proxy, Kind kind) private {
    core.push(Target(name, proxy, kind));
  }

  function _provider(string memory name, address proxy, Kind kind) private {
    providers.push(Target(name, proxy, kind));
  }

  /* ───────────────────────── output files ─────────────────────────── */

  function _providerImplsPath() internal view returns (string memory) {
    return string.concat(vm.projectRoot(), DIR, "impls-", vm.toString(block.chainid), "-providers.json");
  }

  function _coreImplsPath() internal view returns (string memory) {
    return string.concat(vm.projectRoot(), DIR, "impls-", vm.toString(block.chainid), "-core.json");
  }

  function _key(uint256 i) internal pure returns (string memory) {
    return string.concat("target", vm.toString(i));
  }

  /* ─────────────────────── immutable comparison ───────────────────── */

  function _addr(address target, string memory sig) internal view returns (address) {
    (bool ok, bytes memory ret) = target.staticcall(abi.encodeWithSignature(sig));
    require(ok && ret.length == 32, string.concat(sig, " failed on ", vm.toString(target)));
    return abi.decode(ret, (address));
  }

  function _immutables() private pure returns (string[] memory g) {
    g = new string[](12);
    g[0] = "MOOLAH()";
    g[1] = "ADAPTER()";
    g[2] = "TOKEN0()";
    g[3] = "TOKEN1()";
    g[4] = "DECIMALS0()";
    g[5] = "DECIMALS1()";
    g[6] = "WRAPPED_NATIVE()";
    g[7] = "PROVIDER()";
    g[8] = "SLIS_BNB()";
    g[9] = "STAKE_MANAGER()";
    g[10] = "DISTRIBUTOR()";
    g[11] = "VAULT()";
  }

  /// @dev Every immutable the proxy serves now must read the same on the new implementation.
  function _checkImmutables(Target memory t, address impl) internal view {
    require(impl.code.length > 0, string.concat("implementation has no code: ", t.name));
    string[] memory g = _immutables();
    uint256 compared;
    for (uint256 i = 0; i < g.length; i++) {
      bytes memory data = abi.encodeWithSignature(g[i]);
      (bool okP, bytes memory retP) = t.proxy.staticcall(data);
      if (!okP || retP.length == 0) continue;
      (bool okI, bytes memory retI) = impl.staticcall(data);
      require(okI && keccak256(retI) == keccak256(retP), string.concat("immutable mismatch: ", t.name, " ", g[i]));
      compared++;
    }
    // LiquidationVault and RevenueCollector have no immutables
    bool none = t.kind == Kind.LiquidationVault || t.kind == Kind.RevenueCollector;
    require(none || compared > 0, string.concat("no immutable compared: ", t.name));
  }
}
