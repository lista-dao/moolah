// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { GuardFixesTargets } from "./Targets.sol";

import { InterestRateModel } from "../../../src/interest-rate-model/InterestRateModel.sol";
import { FixedRateIrm } from "../../../src/interest-rate-model/FixedRateIrm.sol";
import { Liquidator } from "../../../src/liquidator/Liquidator.sol";
import { BrokerLiquidator } from "../../../src/liquidator/BrokerLiquidator.sol";
import { V3Liquidator } from "../../../src/liquidator/V3Liquidator.sol";
import { LiquidationVault } from "../../../src/liquidator/LiquidationVault.sol";
import { MoolahVaultManager } from "../../../src/moolah-vault/MoolahVaultManager.sol";
import { CollateralYieldVault } from "../../../src/moolah-vault/CollateralYieldVault.sol";
import { RewardHarvester } from "../../../src/utils/RewardHarvester.sol";
import { RevenueCollector } from "../../../src/revenue/RevenueCollector.sol";
import { StableV3Provider } from "../../../src/provider/v3/StableV3Provider.sol";
import { SlisBNBV3Provider } from "../../../src/provider/v3/SlisBNBV3Provider.sol";

/// @notice One implementation per V3Provider proxy (their Moolah and adapter are immutable), each
///         built from what its own proxy reports. Skips chains without V3 providers.
///   forge script script/upgrade/guardFixes/01_DeployImpls.s.sol:DeployProviderImpls \
///     --rpc-url <rpc> --broadcast --verify
contract DeployProviderImpls is GuardFixesTargets {
  function run() public {
    _loadTargets();
    uint256 n = providers.length;
    if (n == 0) {
      console.log("no V3 providers on this chain");
      return;
    }

    string memory json;
    vm.startBroadcast(_deployerKey());
    for (uint256 i = 0; i < n; i++) {
      Target memory t = providers[i];
      address moolah = _addr(t.proxy, "MOOLAH()");
      address adapter = _addr(t.proxy, "ADAPTER()");
      address impl = t.kind == Kind.SlisBNBV3
        ? address(new SlisBNBV3Provider(moolah, adapter))
        : address(new StableV3Provider(moolah, adapter));
      _checkImmutables(t, impl);
      console.log(t.name, t.proxy, "-> impl", impl);
      json = vm.serializeAddress("providers", _key(i), impl);
    }
    vm.stopBroadcast();

    vm.writeJson(json, _providerImplsPath());
    console.log("written", _providerImplsPath());
  }
}

/// @notice Implementations of the IRMs, liquidators, vault manager, yield vault, harvester and revenue
///         collectors, built from what their proxies report.
///   forge script script/upgrade/guardFixes/01_DeployImpls.s.sol:DeployCoreImpls \
///     --rpc-url <rpc> --broadcast --verify
contract DeployCoreImpls is GuardFixesTargets {
  function run() public {
    _loadTargets();
    string memory json;

    vm.startBroadcast(_deployerKey());
    for (uint256 i = 0; i < core.length; i++) {
      Target memory t = core[i];
      address impl = _deploy(t);
      _checkImmutables(t, impl);
      console.log(t.name, t.proxy, "-> impl", impl);
      json = vm.serializeAddress("core", _key(i), impl);
    }
    vm.stopBroadcast();

    vm.writeJson(json, _coreImplsPath());
    console.log("written", _coreImplsPath());
  }

  function _deploy(Target memory t) private returns (address) {
    address p = t.proxy;
    if (t.kind == Kind.Irm) return address(new InterestRateModel(_addr(p, "MOOLAH()")));
    if (t.kind == Kind.FixedIrm) return address(new FixedRateIrm(_addr(p, "MOOLAH()")));
    if (t.kind == Kind.Liquidator) return address(new Liquidator(_addr(p, "MOOLAH()")));
    if (t.kind == Kind.BrokerLiquidator) return address(new BrokerLiquidator(_addr(p, "MOOLAH()")));
    if (t.kind == Kind.V3Liquidator) return address(new V3Liquidator(_addr(p, "MOOLAH()")));
    if (t.kind == Kind.LiquidationVault) return address(new LiquidationVault());
    if (t.kind == Kind.VaultManager) return address(new MoolahVaultManager(_addr(p, "MOOLAH()")));
    if (t.kind == Kind.YieldVault) return address(new CollateralYieldVault(_addr(p, "PROVIDER()")));
    if (t.kind == Kind.Harvester) {
      return address(new RewardHarvester(_addr(p, "DISTRIBUTOR()"), _addr(p, "VAULT()")));
    }
    if (t.kind == Kind.RevenueCollector) return address(new RevenueCollector());
    revert("not a core kind");
  }
}
