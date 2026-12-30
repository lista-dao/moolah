// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { DeployBase } from "./DeployBase.sol";
import { MarketFactory } from "../src/moolah/MarketFactory.sol";
import { MarketFactoryBridge } from "../src/moolah/MarketFactoryBridge.sol";

/// @notice Deploy the two implementations that move a MarketFactory to the ListaRevenueDistributor
///         proxy of its chain (Ethereum, Robinhood): the bridge (the proxy's current immutables, no
///         check on upgrade) and the MarketFactory that follows it (new revenueDistributor).
///         The other nine immutables are read from the live proxy. No proxy is touched; the
///         TimeLock upgrades proxy -> bridge -> MarketFactory in one batch.
///   forge script script/deploy_marketFactory_revenueDistributor_impl.sol \
///     --rpc-url <ETHEREUM_RPC_URL | ROBINHOOD_RPC> --broadcast --verify --via-ir -vvv
contract DeployMarketFactoryRevenueDistributorImpl is DeployBase {
  function run() public {
    address marketFactory;
    address oldRevenueDistributor;
    address newRevenueDistributor;
    if (block.chainid == 1) {
      marketFactory = 0xA2ff080D4c0b71B6c8796129DD4aCc0B09D7592c;
      oldRevenueDistributor = 0x0fe5741e8dFe53618c4056F745fad531118640D9;
      newRevenueDistributor = 0x39D5348B0363AC9D0d4168Bac9A5B8A1E9DBd511;
    } else if (block.chainid == 4663) {
      marketFactory = 0x40c34AceCFc302a1dC3C3592eCEA52e17A0818Fe;
      oldRevenueDistributor = address(0);
      newRevenueDistributor = 0xFf890B89E1B886CD8233D60918CFbCF9B9bc91Ca;
    } else {
      revert("unsupported chain");
    }

    MarketFactory factory = MarketFactory(marketFactory);
    require(address(factory.revenueDistributor()) == oldRevenueDistributor, "unexpected revenueDistributor");
    require(newRevenueDistributor.code.length > 0, "new revenueDistributor has no code");

    address moolah = address(factory.moolah());
    address liquidator = address(factory.liquidator());
    address publicLiquidator = address(factory.publicLiquidator());
    address buyBack = address(factory.buyBack());
    address autoBuyBack = address(factory.autoBuyBack());
    address wrappedNative = factory.WBNB();
    address sliBNB = factory.sliBNB();
    address nativeProvider = factory.BNBProvider();
    address slisBNBProvider = factory.slisBNBProvider();

    uint256 deployerPrivateKey = _deployerKey();
    console.log("Deployer:               ", vm.addr(deployerPrivateKey));
    console.log("MarketFactory proxy:    ", marketFactory);
    console.log("moolah:                 ", moolah);
    console.log("liquidator:             ", liquidator);
    console.log("publicLiquidator:       ", publicLiquidator);
    console.log("revenueDistributor old: ", oldRevenueDistributor);
    console.log("revenueDistributor new: ", newRevenueDistributor);
    console.log("buyBack:                ", buyBack);
    console.log("autoBuyBack:            ", autoBuyBack);
    console.log("WBNB:                   ", wrappedNative);
    console.log("sliBNB:                 ", sliBNB);
    console.log("BNBProvider:            ", nativeProvider);
    console.log("slisBNBProvider:        ", slisBNBProvider);

    vm.startBroadcast(deployerPrivateKey);
    // same immutables as the proxy: the live factory accepts it
    MarketFactoryBridge bridge = new MarketFactoryBridge(
      moolah,
      liquidator,
      publicLiquidator,
      oldRevenueDistributor,
      buyBack,
      autoBuyBack,
      wrappedNative,
      sliBNB,
      nativeProvider,
      slisBNBProvider
    );
    MarketFactory impl = new MarketFactory(
      moolah,
      liquidator,
      publicLiquidator,
      newRevenueDistributor,
      buyBack,
      autoBuyBack,
      wrappedNative,
      sliBNB,
      nativeProvider,
      slisBNBProvider
    );
    vm.stopBroadcast();

    _requireImmutables(bridge, factory, oldRevenueDistributor);
    // the bridge does not compare the new implementation's immutables: checked here
    _requireImmutables(impl, factory, newRevenueDistributor);

    console.log("MarketFactoryBridge:          ", address(bridge));
    console.log("MarketFactory implementation: ", address(impl));
  }

  /// @dev `impl` keeps every immutable of `factory`, with `revenueDistributor` as its revenueDistributor.
  function _requireImmutables(MarketFactory impl, MarketFactory factory, address revenueDistributor) internal view {
    require(
      impl.moolah() == factory.moolah() &&
        impl.liquidator() == factory.liquidator() &&
        address(impl.revenueDistributor()) == revenueDistributor &&
        impl.buyBack() == factory.buyBack() &&
        impl.autoBuyBack() == factory.autoBuyBack() &&
        impl.publicLiquidator() == factory.publicLiquidator() &&
        impl.WBNB() == factory.WBNB() &&
        impl.sliBNB() == factory.sliBNB() &&
        impl.BNBProvider() == factory.BNBProvider() &&
        impl.slisBNBProvider() == factory.slisBNBProvider(),
      "immutables"
    );
  }
}
