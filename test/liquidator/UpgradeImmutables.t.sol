// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import { BrokerLiquidator } from "liquidator/BrokerLiquidator.sol";
import { V3Liquidator } from "liquidator/V3Liquidator.sol";
import { PublicLiquidator } from "liquidator/PublicLiquidator.sol";

/// @dev An upgrade must keep the proxy's immutable Moolah.
contract UpgradeImmutablesTest is Test {
  address admin = makeAddr("admin");
  address manager = makeAddr("manager");
  address bot = makeAddr("bot");
  address moolah = makeAddr("moolah");
  address otherMoolah = makeAddr("otherMoolah");

  function test_brokerLiquidator() public {
    address proxy = _proxy(
      address(new BrokerLiquidator(moolah)),
      abi.encodeWithSelector(BrokerLiquidator.initialize.selector, admin, manager, bot)
    );
    _check(
      proxy,
      address(new BrokerLiquidator(moolah)),
      address(new BrokerLiquidator(otherMoolah)),
      BrokerLiquidator.ImmutableMismatch.selector
    );
  }

  function test_v3Liquidator() public {
    address proxy = _proxy(
      address(new V3Liquidator(moolah)),
      abi.encodeWithSelector(V3Liquidator.initialize.selector, admin, manager, bot, address(0))
    );
    _check(
      proxy,
      address(new V3Liquidator(moolah)),
      address(new V3Liquidator(otherMoolah)),
      V3Liquidator.ImmutableMismatch.selector
    );
  }

  function test_publicLiquidator() public {
    address proxy = _proxy(
      address(new PublicLiquidator(moolah)),
      abi.encodeWithSelector(PublicLiquidator.initialize.selector, admin, manager, bot)
    );
    _check(
      proxy,
      address(new PublicLiquidator(moolah)),
      address(new PublicLiquidator(otherMoolah)),
      PublicLiquidator.ImmutableMismatch.selector
    );
  }

  function _proxy(address impl, bytes memory data) internal returns (address) {
    return address(new ERC1967Proxy(impl, data));
  }

  /// @dev Only DEFAULT_ADMIN upgrades, and only to an implementation built for the same Moolah.
  function _check(address proxy, address same, address other, bytes4 mismatch) internal {
    vm.prank(manager);
    vm.expectRevert();
    UUPSUpgradeable(proxy).upgradeToAndCall(same, "");

    vm.prank(admin);
    vm.expectRevert(mismatch);
    UUPSUpgradeable(proxy).upgradeToAndCall(other, "");

    vm.prank(admin);
    UUPSUpgradeable(proxy).upgradeToAndCall(same, "");
  }
}
