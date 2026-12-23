// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "forge-std/Test.sol";

import "interest-rate-model/FixedRateIrm.sol";

contract FixedRateIrmTest is Test {
  using MarketParamsLib for MarketParams;

  event SetBorrowRate(Id indexed id, int256 newBorrowRate);

  FixedRateIrm public fixedRateIrm;

  address admin = makeAddr("admin");
  address manager = makeAddr("manager");
  address bot = makeAddr("bot");

  function setUp() external {
    // this contract stands in as MOOLAH; see the `market` stub below
    FixedRateIrm impl = new FixedRateIrm(address(this));
    ERC1967Proxy proxy = new ERC1967Proxy(
      address(impl),
      abi.encodeWithSelector(impl.initialize.selector, admin, manager)
    );

    fixedRateIrm = FixedRateIrm(address(proxy));

    vm.startPrank(manager);
    fixedRateIrm.grantRole(fixedRateIrm.BOT(), bot);
    vm.stopPrank();
  }

  function testInitializeSetsBotRoleAdmin() external view {
    assertEq(fixedRateIrm.getRoleAdmin(fixedRateIrm.BOT()), fixedRateIrm.MANAGER());
  }

  function testSetBotRoleAdmin() external {
    bytes32 botRole = fixedRateIrm.BOT();
    bytes32 managerRole = fixedRateIrm.MANAGER();
    address newBot = makeAddr("newBot");

    // simulate a proxy initialized before initialize set the BOT role admin
    _resetBotRoleAdmin(address(fixedRateIrm), botRole);
    assertEq(fixedRateIrm.getRoleAdmin(botRole), bytes32(0));

    // before: only DEFAULT_ADMIN manages BOT
    vm.prank(manager);
    vm.expectRevert();
    fixedRateIrm.grantRole(botRole, newBot);

    vm.prank(manager);
    vm.expectRevert();
    fixedRateIrm.setBotRoleAdmin();

    vm.prank(admin);
    fixedRateIrm.setBotRoleAdmin();
    assertEq(fixedRateIrm.getRoleAdmin(botRole), managerRole);

    // after: MANAGER rotates the BOT key, DEFAULT_ADMIN no longer can
    vm.startPrank(manager);
    fixedRateIrm.revokeRole(botRole, bot);
    fixedRateIrm.grantRole(botRole, newBot);
    vm.stopPrank();
    assertFalse(fixedRateIrm.hasRole(botRole, bot));
    assertTrue(fixedRateIrm.hasRole(botRole, newBot));

    vm.prank(admin);
    vm.expectRevert();
    fixedRateIrm.grantRole(botRole, bot);
  }

  function testUpgradeAcceptsSameMoolah() external {
    FixedRateIrm implementation = new FixedRateIrm(address(this));

    vm.expectEmit(true, false, false, false, address(fixedRateIrm));
    emit IERC1967.Upgraded(address(implementation));
    vm.prank(admin);
    fixedRateIrm.upgradeToAndCall(address(implementation), "");
  }

  function testUpgradeRejectsDifferentMoolah() external {
    FixedRateIrm implementation = new FixedRateIrm(makeAddr("otherMoolah"));

    vm.expectRevert(ErrorsLib.MoolahMismatch.selector);
    vm.prank(admin);
    fixedRateIrm.upgradeToAndCall(address(implementation), "");
  }

  function testSetBorrowRate(Id id, int256 newBorrowRate) external {
    newBorrowRate = bound(newBorrowRate, 1, fixedRateIrm.MAX_BORROW_RATE());

    vm.prank(bot);
    fixedRateIrm.setBorrowRate(id, newBorrowRate);
    assertEq(fixedRateIrm.borrowRateStored(id), int256(newBorrowRate));
  }

  function testSetBorrowRateEvent(Id id, int256 newBorrowRate) external {
    newBorrowRate = bound(newBorrowRate, 1, fixedRateIrm.MAX_BORROW_RATE());

    vm.expectEmit(true, true, true, true, address(fixedRateIrm));
    emit SetBorrowRate(id, int256(newBorrowRate));
    vm.startPrank(bot);
    fixedRateIrm.setBorrowRate(id, newBorrowRate);
  }

  function testSetBorrowRateAlreadySet(Id id, int256 newBorrowRate1) external {
    newBorrowRate1 = fixedRateIrm.MAX_BORROW_RATE() / 2;

    vm.startPrank(bot);
    fixedRateIrm.setBorrowRate(id, newBorrowRate1);
    vm.expectRevert(bytes(RATE_SET));
    fixedRateIrm.setBorrowRate(id, newBorrowRate1);
  }

  function testSetBorrowRateRateZero(Id id) external {
    vm.expectRevert(bytes(RATE_SET));
    vm.prank(bot);
    fixedRateIrm.setBorrowRate(id, 0);
  }

  function testSetBorrowRateTooHigh(Id id, int256 newBorrowRate) external {
    newBorrowRate = bound(newBorrowRate, fixedRateIrm.MAX_BORROW_RATE() + 1, type(int256).max);
    vm.expectRevert(bytes(RATE_TOO_HIGH));
    vm.prank(bot);
    fixedRateIrm.setBorrowRate(id, newBorrowRate);
  }

  function testBorrowRate(MarketParams memory marketParams, Market memory market, int256 newBorrowRate) external {
    newBorrowRate = bound(newBorrowRate, 1, fixedRateIrm.MAX_BORROW_RATE());
    vm.prank(bot);
    fixedRateIrm.setBorrowRate(marketParams.id(), newBorrowRate);
    assertEq(fixedRateIrm.borrowRate(marketParams, market), uint256(newBorrowRate));
  }

  function testBorrowRateRateNotSet(MarketParams memory marketParams, Market memory market) external {
    fixedRateIrm.borrowRate(marketParams, market);
  }

  function testBorrowRateView(MarketParams memory marketParams, Market memory market, int256 newBorrowRate) external {
    newBorrowRate = bound(newBorrowRate, 1, fixedRateIrm.MAX_BORROW_RATE());
    vm.prank(bot);
    fixedRateIrm.setBorrowRate(marketParams.id(), newBorrowRate);
    assertEq(fixedRateIrm.borrowRateView(marketParams, market), uint256(newBorrowRate));
  }

  function testBorrowRateViewRateNotSet(MarketParams memory marketParams, Market memory market) external {
    fixedRateIrm.borrowRateView(marketParams, market);
  }

  function testUpdateMinCap(Id id) external {
    uint256 newCap = uint256(1 ether) / uint256(365 days);
    vm.startPrank(manager);
    fixedRateIrm.updateMinCap(newCap);
    vm.stopPrank();
    assertEq(fixedRateIrm.minCap(), newCap);
  }

  function testUpdateRateCap(Id id) external {
    uint256 newCap = uint256(1 ether) / uint256(365 days);
    vm.startPrank(bot);
    fixedRateIrm.updateRateCap(id, newCap);
    vm.stopPrank();
    assertEq(fixedRateIrm.rateCap(id), newCap);
  }

  function testUpdateRateFloor(Id id) external {
    uint256 newFloor = uint256(1 ether) / uint256(365 days);
    vm.startPrank(bot);
    fixedRateIrm.updateRateFloor(id, newFloor);
    vm.stopPrank();
    assertEq(fixedRateIrm.rateFloor(id), newFloor);
  }

  function testBorrowRateWithCapAndFloor(MarketParams memory marketPrams, Market memory market) external {
    Id id = marketPrams.id();
    uint256 newCap = uint256(0.1 ether) / uint256(365 days);
    uint256 newFloor = uint256(0.01 ether) / uint256(365 days);
    int256 newBorrowRate = int256(0.001 ether) / int256(365 days);
    uint256 newMinCap = uint256(0.2 ether) / uint256(365 days);
    vm.startPrank(bot);
    fixedRateIrm.updateRateCap(id, newCap);
    fixedRateIrm.updateRateFloor(id, newFloor);
    vm.expectRevert("rate below floor");
    fixedRateIrm.setBorrowRate(id, newBorrowRate);

    newBorrowRate = int256(0.2 ether) / int256(365 days);
    vm.expectRevert("rate exceeds cap");
    fixedRateIrm.setBorrowRate(id, newBorrowRate);
    vm.stopPrank();

    vm.startPrank(manager);
    fixedRateIrm.updateMinCap(newMinCap);
    vm.stopPrank();

    vm.startPrank(bot);
    newBorrowRate = int256(0.05 ether) / int256(365 days);
    fixedRateIrm.setBorrowRate(id, newBorrowRate);
    vm.stopPrank();

    assertEq(fixedRateIrm.borrowRateView(marketPrams, market), uint256(newBorrowRate));
  }

  function testSetBorrowRateRespectsMinCap(MarketParams memory marketParams, Market memory market) external {
    Id id = marketParams.id();
    uint256 lowCap = uint256(0.1 ether) / uint256(365 days);
    uint256 higherMinCap = uint256(0.2 ether) / uint256(365 days);
    uint256 midRate = uint256(0.15 ether) / uint256(365 days);

    vm.prank(bot);
    fixedRateIrm.updateRateCap(id, lowCap);

    vm.prank(manager);
    fixedRateIrm.updateMinCap(higherMinCap);

    vm.startPrank(bot);
    // Floor above raw rateCap but <= minCap is valid under effective cap.
    fixedRateIrm.updateRateFloor(id, midRate);

    // setBorrowRate must allow rates up to effective cap (minCap), not revert against raw rateCap.
    fixedRateIrm.setBorrowRate(id, int256(midRate));
    assertEq(fixedRateIrm.borrowRateView(marketParams, market), midRate);

    fixedRateIrm.setBorrowRate(id, int256(higherMinCap));
    assertEq(fixedRateIrm.borrowRateView(marketParams, market), higherMinCap);

    vm.expectRevert(bytes("rate exceeds cap"));
    fixedRateIrm.setBorrowRate(id, int256(higherMinCap) + 1);
    vm.stopPrank();
  }

  function testBorrowRateViewClampsFloorToCapAfterMinCapLowered(
    MarketParams memory marketParams,
    Market memory market
  ) external {
    Id id = marketParams.id();
    uint256 lowCap = uint256(0.1 ether) / uint256(365 days);
    uint256 higherMinCap = uint256(0.2 ether) / uint256(365 days);
    uint256 midRate = uint256(0.15 ether) / uint256(365 days);

    vm.prank(bot);
    fixedRateIrm.updateRateCap(id, lowCap);

    vm.prank(manager);
    fixedRateIrm.updateMinCap(higherMinCap);

    // floor above the raw rateCap is accepted while minCap lifts the effective cap
    vm.startPrank(bot);
    fixedRateIrm.updateRateFloor(id, midRate);
    fixedRateIrm.setBorrowRate(id, int256(midRate));
    vm.stopPrank();

    // lowering minCap drops the effective cap back to rateCap, now below the stored floor
    vm.prank(manager);
    fixedRateIrm.updateMinCap(1);
    assertGt(fixedRateIrm.rateFloor(id), lowCap);

    // the floor is clamped to the cap, matching InterestRateModel
    assertEq(fixedRateIrm.borrowRateView(marketParams, market), lowCap);
  }

  /// @dev A floor left above the cap must not block rate updates: it counts as the cap.
  function testSetBorrowRateClampsFloorToCapAfterMinCapLowered(
    MarketParams memory marketParams,
    Market memory market
  ) external {
    Id id = marketParams.id();
    uint256 lowCap = uint256(0.1 ether) / uint256(365 days);
    uint256 higherMinCap = uint256(0.2 ether) / uint256(365 days);
    uint256 midRate = uint256(0.15 ether) / uint256(365 days);

    vm.prank(bot);
    fixedRateIrm.updateRateCap(id, lowCap);
    vm.prank(manager);
    fixedRateIrm.updateMinCap(higherMinCap);
    vm.startPrank(bot);
    fixedRateIrm.updateRateFloor(id, midRate);
    fixedRateIrm.setBorrowRate(id, int256(midRate));
    vm.stopPrank();

    // effective cap falls back to rateCap, below the stored floor
    vm.prank(manager);
    fixedRateIrm.updateMinCap(1);

    vm.startPrank(bot);
    vm.expectRevert(bytes("rate exceeds cap"));
    fixedRateIrm.setBorrowRate(id, int256(lowCap) + 1);
    vm.expectRevert(bytes("rate below floor"));
    fixedRateIrm.setBorrowRate(id, int256(lowCap) - 1);

    fixedRateIrm.setBorrowRate(id, int256(lowCap));
    vm.stopPrank();
    assertEq(fixedRateIrm.borrowRateStored(id), int256(lowCap));
    assertEq(fixedRateIrm.borrowRateView(marketParams, market), lowCap);
  }

  /// @dev Resets the BOT role admin to DEFAULT_ADMIN_ROLE, as on proxies deployed before initialize set it.
  ///      OZ v5 AccessControl keeps RoleData in an ERC-7201 namespace; adminRole is the slot after hasRole.
  function _resetBotRoleAdmin(address target, bytes32 botRole) internal {
    bytes32 accessControlStorage = 0x02dd7bc7dec4dceedda775e58dd541e08a116c6c53815c0bd028192f7b626800;
    bytes32 roleDataSlot = keccak256(abi.encode(botRole, accessControlStorage));
    vm.store(target, bytes32(uint256(roleDataSlot) + 1), bytes32(0));
  }

  /* MOOLAH STUB */

  /// @dev This contract is deployed as the IRM's MOOLAH. `updateRateCap`/`updateRateFloor` probe the market
  /// before accruing interest; returning an empty market (lastUpdate == 0) makes the accrual a no-op.
  function market(Id) external pure returns (Market memory m) {}
}
