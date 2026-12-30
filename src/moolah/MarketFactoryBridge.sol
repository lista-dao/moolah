// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { MarketFactory } from "./MarketFactory.sol";

/// @title MarketFactoryBridge
/// @notice MarketFactory without the immutables check on upgrade: a one-off step between two
///         implementations whose immutables differ.
/// @dev Deployed with the proxy's current immutables, so the live MarketFactory accepts it. The proxy
///      leaves it in the same transaction for the implementation with the new immutables.
contract MarketFactoryBridge is MarketFactory {
  constructor(
    address _moolah,
    address _liquidator,
    address _publicLiquidator,
    address _revenueDistributor,
    address _buyBack,
    address _autoBuyBack,
    address _WBNB,
    address _sliBNB,
    address _BNBProvider,
    address _slisBNBProvider
  )
    MarketFactory(
      _moolah,
      _liquidator,
      _publicLiquidator,
      _revenueDistributor,
      _buyBack,
      _autoBuyBack,
      _WBNB,
      _sliBNB,
      _BNBProvider,
      _slisBNBProvider
    )
  {}

  /// @dev The only change from MarketFactory: the new implementation's immutables are not compared.
  function _authorizeUpgrade(address) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}
}
