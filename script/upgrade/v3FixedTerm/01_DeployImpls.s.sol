// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { V3FixedTermTargets } from "./Targets.sol";

import { StableV3Provider } from "../../../src/provider/v3/StableV3Provider.sol";
import { SlisBNBV3Provider } from "../../../src/provider/v3/SlisBNBV3Provider.sol";
import { BrokerLiquidator } from "../../../src/liquidator/BrokerLiquidator.sol";
import { V3Liquidator } from "../../../src/liquidator/V3Liquidator.sol";
import { PublicLiquidator } from "../../../src/liquidator/PublicLiquidator.sol";
import { MarketFactory } from "../../../src/moolah/MarketFactory.sol";

interface IProviderImmutables {
  function MOOLAH() external view returns (address);

  function ADAPTER() external view returns (address);
}

interface IMoolahImmutable {
  function MOOLAH() external view returns (address);
}

interface IFactoryGetters {
  function moolah() external view returns (address);

  function liquidator() external view returns (address);

  function publicLiquidator() external view returns (address);

  function revenueDistributor() external view returns (address);

  function buyBack() external view returns (address);

  function autoBuyBack() external view returns (address);

  function WBNB() external view returns (address);

  function sliBNB() external view returns (address);

  function BNBProvider() external view returns (address);

  function slisBNBProvider() external view returns (address);
}

/// @notice One implementation per V3Provider proxy (their Moolah and adapter are immutable), each
///         built from what its own proxy reports. Skips chains without V3 providers.
///   forge script script/upgrade/v3FixedTerm/01_DeployImpls.s.sol:DeployProviderImpls \
///     --rpc-url <rpc> --broadcast --verify
contract DeployProviderImpls is V3FixedTermTargets {
  function run() public {
    Targets memory t = _targets();
    uint256 n = t.providers.length;
    if (n == 0) {
      console.log("no V3 providers on this chain");
      return;
    }

    string memory json;
    vm.startBroadcast(_deployerKey());
    for (uint256 i = 0; i < n; i++) {
      address proxy = t.providers[i].proxy;
      address moolah = IProviderImmutables(proxy).MOOLAH();
      address adapter = IProviderImmutables(proxy).ADAPTER();
      address impl = t.providers[i].slisBNB
        ? address(new SlisBNBV3Provider(moolah, adapter))
        : address(new StableV3Provider(moolah, adapter));
      _checkProvider(proxy, impl);
      console.log("provider proxy", proxy, "-> impl", impl);
      json = vm.serializeAddress("providers", _providerKey(i), impl);
    }
    vm.stopBroadcast();

    vm.writeJson(json, _providerImplsPath());
    console.log("written", _providerImplsPath());
  }
}

/// @notice Implementations of the liquidators and the factory, built from what their proxies report.
///   forge script script/upgrade/v3FixedTerm/01_DeployImpls.s.sol:DeployCoreImpls \
///     --rpc-url <rpc> --broadcast --verify
contract DeployCoreImpls is V3FixedTermTargets {
  function run() public {
    Targets memory t = _targets();
    string memory json;

    vm.startBroadcast(_deployerKey());

    address publicLiquidator = address(new PublicLiquidator(IMoolahImmutable(t.publicLiquidator).MOOLAH()));
    _checkLiquidator(t.publicLiquidator, publicLiquidator);
    console.log("PublicLiquidator impl", publicLiquidator);
    json = vm.serializeAddress("core", "publicLiquidator", publicLiquidator);

    if (t.brokerLiquidator != address(0)) {
      address brokerLiquidator = address(new BrokerLiquidator(IMoolahImmutable(t.brokerLiquidator).MOOLAH()));
      _checkLiquidator(t.brokerLiquidator, brokerLiquidator);
      console.log("BrokerLiquidator impl", brokerLiquidator);
      json = vm.serializeAddress("core", "brokerLiquidator", brokerLiquidator);
    }

    if (t.v3Liquidator != address(0)) {
      address v3Liquidator = address(new V3Liquidator(IMoolahImmutable(t.v3Liquidator).MOOLAH()));
      _checkLiquidator(t.v3Liquidator, v3Liquidator);
      console.log("V3Liquidator impl", v3Liquidator);
      json = vm.serializeAddress("core", "v3Liquidator", v3Liquidator);
    }

    address marketFactory = _deployFactory(t.marketFactory);
    _checkFactory(t.marketFactory, marketFactory);
    console.log("MarketFactory impl", marketFactory);
    json = vm.serializeAddress("core", "marketFactory", marketFactory);

    vm.stopBroadcast();

    vm.writeJson(json, _coreImplsPath());
    console.log("written", _coreImplsPath());
  }

  function _deployFactory(address proxy) private returns (address) {
    IFactoryGetters f = IFactoryGetters(proxy);
    return
      address(
        new MarketFactory(
          f.moolah(),
          f.liquidator(),
          f.publicLiquidator(),
          f.revenueDistributor(),
          f.buyBack(),
          f.autoBuyBack(),
          f.WBNB(),
          f.sliBNB(),
          f.BNBProvider(),
          f.slisBNBProvider()
        )
      );
  }
}
