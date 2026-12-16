// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import "interest-rate-model/InterestRateModel.sol";

import "forge-std/Test.sol";
import "forge-std/console.sol";

contract InterestRateModelTest is Test {
  using MathLib for int256;
  using MathLib for uint256;
  using UtilsLib for int256;
  using MoolahMathLib for uint128;
  using MoolahMathLib for uint256;
  using MarketParamsLib for MarketParams;

  bytes32 constant MANAGER = keccak256("MANAGER");
  bytes32 constant BOT = keccak256("BOT");

  event BorrowRateUpdate(Id indexed id, uint256 avgBorrowRate, uint256 rateAtTarget);

  InterestRateModel internal irm;
  MarketParams internal marketParams = MarketParams(address(0), address(0), address(0), address(0), 0);

  function setUp() public {
    irm = new InterestRateModel(address(this));
    address admin = makeAddr("admin");
    address manager = makeAddr("manager");
    address bot = makeAddr("bot");
    ERC1967Proxy proxy_ = new ERC1967Proxy(
      address(irm),
      abi.encodeWithSelector(InterestRateModel.initialize.selector, admin)
    );
    irm = InterestRateModel(address(proxy_));
    vm.prank(admin);
    irm.grantRole(MANAGER, manager);
    vm.prank(manager);
    irm.grantRole(BOT, bot);

    assertTrue(irm.hasRole(MANAGER, manager));
    assertTrue(irm.hasRole(BOT, bot));

    vm.warp(90 days);

    bytes4[] memory selectors = new bytes4[](1);
    selectors[0] = InterestRateModelTest.handleBorrowRate.selector;
    targetSelector(FuzzSelector({ addr: address(this), selectors: selectors }));
    targetContract(address(this));
  }

  /* TESTS */

  function testInitializeSetsBotRoleAdmin() external view {
    assertEq(irm.getRoleAdmin(BOT), MANAGER);
  }

  function testSetBotRoleAdmin() external {
    address admin = makeAddr("admin");
    address manager = makeAddr("manager");
    address bot = makeAddr("bot");
    address newBot = makeAddr("newBot");

    // simulate a proxy initialized before initialize set the BOT role admin
    _resetBotRoleAdmin(address(irm));
    assertEq(irm.getRoleAdmin(BOT), bytes32(0));

    // before: only DEFAULT_ADMIN manages BOT
    vm.prank(manager);
    vm.expectRevert();
    irm.grantRole(BOT, newBot);

    vm.prank(manager);
    vm.expectRevert();
    irm.setBotRoleAdmin();

    vm.prank(admin);
    irm.setBotRoleAdmin();
    assertEq(irm.getRoleAdmin(BOT), MANAGER);

    // after: MANAGER rotates the BOT key, DEFAULT_ADMIN no longer can
    vm.startPrank(manager);
    irm.revokeRole(BOT, bot);
    irm.grantRole(BOT, newBot);
    vm.stopPrank();
    assertFalse(irm.hasRole(BOT, bot));
    assertTrue(irm.hasRole(BOT, newBot));

    vm.prank(admin);
    vm.expectRevert();
    irm.grantRole(BOT, bot);
  }

  /// @dev Resets the BOT role admin to DEFAULT_ADMIN_ROLE, as on proxies deployed before initialize set it.
  ///      OZ v5 AccessControl keeps RoleData in an ERC-7201 namespace; adminRole is the slot after hasRole.
  function _resetBotRoleAdmin(address target) internal {
    bytes32 accessControlStorage = 0x02dd7bc7dec4dceedda775e58dd541e08a116c6c53815c0bd028192f7b626800;
    bytes32 roleDataSlot = keccak256(abi.encode(BOT, accessControlStorage));
    vm.store(target, bytes32(uint256(roleDataSlot) + 1), bytes32(0));
  }

  function testUpgradeAcceptsSameMoolah() external {
    InterestRateModel implementation = new InterestRateModel(address(this));
    address upgrader = makeAddr("admin");

    vm.expectEmit(true, false, false, false, address(irm));
    emit IERC1967.Upgraded(address(implementation));
    vm.prank(upgrader);
    irm.upgradeToAndCall(address(implementation), "");
  }

  function testUpgradeRejectsDifferentMoolah() external {
    InterestRateModel implementation = new InterestRateModel(makeAddr("otherMoolah"));
    address upgrader = makeAddr("admin");

    vm.expectRevert(ErrorsLib.MoolahMismatch.selector);
    vm.prank(upgrader);
    irm.upgradeToAndCall(address(implementation), "");
  }

  function testDeployment() public {
    vm.expectRevert(bytes(ErrorsLib.ZERO_ADDRESS));
    new InterestRateModel(address(0));
  }

  function testFirstBorrowRateUtilizationZero() public {
    Market memory market;

    assertApproxEqRel(
      irm.borrowRate(marketParams, market),
      uint256(ConstantsLib.INITIAL_RATE_AT_TARGET / 4),
      0.0001 ether,
      "avgBorrowRate"
    );
    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET, "rateAtTarget");
  }

  function testFirstBorrowRateUtilizationOne() public {
    Market memory market;
    market.totalBorrowAssets = 1 ether;
    market.totalSupplyAssets = 1 ether;

    assertEq(irm.borrowRate(marketParams, market), uint256(ConstantsLib.INITIAL_RATE_AT_TARGET * 4), "avgBorrowRate");
    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET, "rateAtTarget");
  }

  function testRateAfterUtilizationOne() public {
    vm.warp(365 days * 2);
    Market memory market;
    uint256 _cap = uint256(0.3 ether) / 365 days;

    assertApproxEqRel(
      irm.borrowRate(marketParams, market),
      uint256(ConstantsLib.INITIAL_RATE_AT_TARGET / 4) > _cap ? _cap : uint256(ConstantsLib.INITIAL_RATE_AT_TARGET / 4),
      0.001 ether
    );

    market.totalBorrowAssets = 1 ether;
    market.totalSupplyAssets = 1 ether;
    market.lastUpdate = uint128(block.timestamp - 5 days);

    // (exp((50/365)*5) ~= 1.9836.
    assertApproxEqRel(
      irm.borrowRateView(marketParams, market),
      uint256(
        (ConstantsLib.INITIAL_RATE_AT_TARGET * 4).wMulToZero(
          ((1.9836 ether - 1 ether) * WAD) / (ConstantsLib.ADJUSTMENT_SPEED * 5 days)
        )
      ) > _cap
        ? _cap
        : uint256(
          (ConstantsLib.INITIAL_RATE_AT_TARGET * 4).wMulToZero(
            ((1.9836 ether - 1 ether) * WAD) / (ConstantsLib.ADJUSTMENT_SPEED * 5 days)
          )
        ),
      0.1 ether
    );
    // The average value of exp((50/365)*x) between 0 and 5 is approx. 1.4361.
    assertApproxEqRel(
      irm.borrowRateView(marketParams, market),
      uint256((ConstantsLib.INITIAL_RATE_AT_TARGET * 4).wMulToZero(1.4361 ether)) > _cap
        ? _cap
        : uint256((ConstantsLib.INITIAL_RATE_AT_TARGET * 4).wMulToZero(1.4361 ether)),
      0.1 ether
    );
    // Expected rate: 22.976%.
    uint256 expectRate = uint256(0.22976 ether) / 365 days;
    assertApproxEqRel(irm.borrowRateView(marketParams, market), expectRate > _cap ? _cap : expectRate, 0.1 ether);
  }

  function testRateAfterUtilizationZero() public {
    vm.warp(365 days * 2);
    Market memory market;
    assertApproxEqRel(
      irm.borrowRate(marketParams, market),
      uint256(ConstantsLib.INITIAL_RATE_AT_TARGET / 4),
      0.001 ether
    );

    market.totalBorrowAssets = 0 ether;
    market.totalSupplyAssets = 1 ether;
    market.lastUpdate = uint128(block.timestamp - 5 days);

    // (exp((-50/365)*5) ~= 0.5041.
    assertApproxEqRel(
      irm.borrowRateView(marketParams, market),
      uint256(
        (ConstantsLib.INITIAL_RATE_AT_TARGET / 4).wMulToZero(
          ((0.5041 ether - 1 ether) * WAD) / (-ConstantsLib.ADJUSTMENT_SPEED * 5 days)
        )
      ),
      0.1 ether
    );
    // The average value of exp((-50/365*x)) between 0 and 5 is approx. 0.7240.
    assertApproxEqRel(
      irm.borrowRateView(marketParams, market),
      uint256((ConstantsLib.INITIAL_RATE_AT_TARGET / 4).wMulToZero(0.724 ether)),
      0.1 ether
    );
    // Expected rate: 0.7240%.
    assertApproxEqRel(irm.borrowRateView(marketParams, market), uint256(0.00724 ether) / 365 days, 0.1 ether);
  }

  function testRateAfter45DaysUtilizationAboveTargetNoPing() public {
    Market memory market;
    market.totalSupplyAssets = 1 ether;
    market.totalBorrowAssets = uint128(uint256(ConstantsLib.TARGET_UTILIZATION));
    assertEq(irm.borrowRate(marketParams, market), uint256(ConstantsLib.INITIAL_RATE_AT_TARGET));
    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET);

    market.lastUpdate = uint128(block.timestamp);
    vm.warp(block.timestamp + 45 days);

    market.totalBorrowAssets = uint128(uint256(ConstantsLib.TARGET_UTILIZATION + 1 ether) / 2); // Error = 50%
    irm.borrowRate(marketParams, market);

    // Expected rate: 30% / 4 = 7.5%.
    assertApproxEqRel(irm.rateAtTarget(marketParams.id()), int256(0.3 ether) / 4 / 365 days, 0.005 ether);
  }

  function testRateAfter45DaysUtilizationAboveTargetPingEveryMinute() public {
    Market memory market;
    market.totalSupplyAssets = 1 ether;
    market.totalBorrowAssets = uint128(uint256(ConstantsLib.TARGET_UTILIZATION));
    assertEq(irm.borrowRate(marketParams, market), uint256(ConstantsLib.INITIAL_RATE_AT_TARGET));
    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET);

    uint128 initialBorrowAssets = uint128(uint256(ConstantsLib.TARGET_UTILIZATION + 1 ether) / 2); // Error = 50%

    market.totalBorrowAssets = initialBorrowAssets;

    for (uint256 i; i < 45 days / 1 minutes; ++i) {
      market.lastUpdate = uint128(block.timestamp);
      vm.warp(block.timestamp + 1 minutes);

      uint256 avgBorrowRate = irm.borrowRate(marketParams, market);
      uint256 interest = market.totalBorrowAssets.wMulDown(avgBorrowRate.wTaylorCompounded(1 minutes));
      market.totalSupplyAssets += uint128(interest);
      market.totalBorrowAssets += uint128(interest);
    }

    assertApproxEqRel(
      market.totalBorrowAssets.wDivDown(market.totalSupplyAssets),
      0.95 ether,
      0.01 ether,
      "utilization"
    );

    int256 rateAtTarget = irm.rateAtTarget(marketParams.id());
    // Expected rate: 30% / 4 = 7.5%.
    int256 expectedRateAtTarget = int256(0.3 ether) / 4 / 365 days;
    assertGe(rateAtTarget, expectedRateAtTarget);
    // The rate is tolerated to be +8% (relatively) because of the pings every minute.
    assertApproxEqRel(rateAtTarget, expectedRateAtTarget, 0.08 ether, "expectedRateAtTarget");

    // Expected growth: exp(87.22% * 3.5 * 45 / 365) = +45.70%.
    // The growth is tolerated to be +30% (relatively) because of the pings every minute.
    assertApproxEqRel(
      market.totalBorrowAssets,
      initialBorrowAssets.wMulDown(1.457 ether),
      0.3 ether,
      "totalBorrowAssets"
    );
  }

  function testRateAfterUtilizationTargetNoPing(uint256 elapsed) public {
    elapsed = bound(elapsed, 0, type(uint48).max);

    Market memory market;
    market.totalSupplyAssets = 1 ether;
    market.totalBorrowAssets = uint128(uint256(ConstantsLib.TARGET_UTILIZATION));
    assertEq(irm.borrowRate(marketParams, market), uint256(ConstantsLib.INITIAL_RATE_AT_TARGET));
    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET);

    market.lastUpdate = uint128(block.timestamp);
    vm.warp(block.timestamp + elapsed);

    irm.borrowRate(marketParams, market);

    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET);
  }

  function testRateAfter3WeeksUtilizationTargetPingEveryMinute() public {
    irm = new InterestRateModel(address(this));

    Market memory market;
    market.totalSupplyAssets = 1 ether;
    market.totalBorrowAssets = uint128(uint256(ConstantsLib.TARGET_UTILIZATION));
    assertEq(irm.borrowRate(marketParams, market), uint256(ConstantsLib.INITIAL_RATE_AT_TARGET));
    assertEq(irm.rateAtTarget(marketParams.id()), ConstantsLib.INITIAL_RATE_AT_TARGET);

    for (uint256 i; i < 3 weeks / 1 minutes; ++i) {
      market.lastUpdate = uint128(block.timestamp);
      vm.warp(block.timestamp + 1 minutes);

      uint256 avgBorrowRate = irm.borrowRate(marketParams, market);
      uint256 interest = market.totalBorrowAssets.wMulDown(avgBorrowRate.wTaylorCompounded(1 minutes));
      market.totalSupplyAssets += uint128(interest);
      market.totalBorrowAssets += uint128(interest);
    }

    assertApproxEqRel(
      market.totalBorrowAssets.wDivDown(market.totalSupplyAssets),
      uint256(ConstantsLib.TARGET_UTILIZATION),
      0.01 ether
    );

    int256 rateAtTarget = irm.rateAtTarget(marketParams.id());
    assertGe(rateAtTarget, ConstantsLib.INITIAL_RATE_AT_TARGET);
    // The rate is tolerated to be +10% (relatively) because of the pings every minute.
    assertApproxEqRel(rateAtTarget, ConstantsLib.INITIAL_RATE_AT_TARGET, 0.1 ether);
  }

  function testFirstBorrowRate(Market memory market) public {
    vm.assume(market.totalBorrowAssets > 0);
    vm.assume(market.totalSupplyAssets >= market.totalBorrowAssets);

    uint256 avgBorrowRate = irm.borrowRate(marketParams, market);
    int256 rateAtTarget = irm.rateAtTarget(marketParams.id());

    assertEq(avgBorrowRate, _curve(int256(ConstantsLib.INITIAL_RATE_AT_TARGET), _err(market)), "avgBorrowRate");
    assertEq(rateAtTarget, ConstantsLib.INITIAL_RATE_AT_TARGET, "rateAtTarget");
  }

  function testBorrowRateEventEmission(Market memory market) public {
    vm.assume(market.totalBorrowAssets > 0);
    vm.assume(market.totalSupplyAssets >= market.totalBorrowAssets);

    vm.expectEmit(true, true, true, true, address(irm));
    emit BorrowRateUpdate(
      marketParams.id(),
      _curve(int256(ConstantsLib.INITIAL_RATE_AT_TARGET), _err(market)),
      uint256(_expectedRateAtTarget(marketParams.id(), market))
    );
    irm.borrowRate(marketParams, market);
  }

  function testFirstBorrowRateView(Market memory market) public view {
    vm.assume(market.totalBorrowAssets > 0);
    vm.assume(market.totalSupplyAssets >= market.totalBorrowAssets);

    uint256 avgBorrowRate = irm.borrowRateView(marketParams, market);
    int256 rateAtTarget = irm.rateAtTarget(marketParams.id());

    assertEq(avgBorrowRate, _curve(int256(ConstantsLib.INITIAL_RATE_AT_TARGET), _err(market)), "avgBorrowRate");
    assertEq(rateAtTarget, 0, "prevBorrowRate");
  }

  function testBorrowRate(Market memory market0, Market memory market1) public {
    vm.assume(market0.totalBorrowAssets > 0);
    vm.assume(market0.totalSupplyAssets >= market0.totalBorrowAssets);
    irm.borrowRate(marketParams, market0);

    vm.assume(market1.totalBorrowAssets > 0);
    vm.assume(market1.totalSupplyAssets >= market1.totalBorrowAssets);
    market1.lastUpdate = uint128(bound(market1.lastUpdate, block.timestamp - 5 days, block.timestamp - 1));

    int256 expectedRateAtTarget = _expectedRateAtTarget(marketParams.id(), market1);
    uint256 expectedAvgRate = _expectedAvgRate(marketParams.id(), market1);

    uint256 borrowRateView = irm.borrowRateView(marketParams, market1);
    uint256 borrowRate = irm.borrowRate(marketParams, market1);

    assertEq(borrowRateView, borrowRate, "borrowRateView");
    assertApproxEqRel(borrowRate, expectedAvgRate, 0.15 ether, "avgBorrowRate");
    assertApproxEqRel(irm.rateAtTarget(marketParams.id()), expectedRateAtTarget, 0.001 ether, "rateAtTarget");
  }

  function testBorrowRateNoTimeElapsed(Market memory market0, Market memory market1) public {
    vm.assume(market0.totalBorrowAssets > 0);
    vm.assume(market0.totalSupplyAssets >= market0.totalBorrowAssets);
    irm.borrowRate(marketParams, market0);

    vm.assume(market1.totalBorrowAssets > 0);
    vm.assume(market1.totalSupplyAssets >= market1.totalBorrowAssets);
    market1.lastUpdate = uint128(block.timestamp);

    int256 expectedRateAtTarget = _expectedRateAtTarget(marketParams.id(), market1);
    uint256 expectedAvgRate = _expectedAvgRate(marketParams.id(), market1);

    uint256 borrowRateView = irm.borrowRateView(marketParams, market1);
    uint256 borrowRate = irm.borrowRate(marketParams, market1);

    assertEq(borrowRateView, borrowRate, "borrowRateView");
    assertApproxEqRel(borrowRate, expectedAvgRate, 0.01 ether, "avgBorrowRate");
    assertApproxEqRel(irm.rateAtTarget(marketParams.id()), expectedRateAtTarget, 0.001 ether, "rateAtTarget");
  }

  function testBorrowRateNoUtilizationChange(Market memory market0, Market memory market1) public {
    vm.assume(market0.totalBorrowAssets > 0);
    vm.assume(market0.totalSupplyAssets >= market0.totalBorrowAssets);
    irm.borrowRate(marketParams, market0);

    market1.totalBorrowAssets = market0.totalBorrowAssets;
    market1.totalSupplyAssets = market0.totalSupplyAssets;
    market1.lastUpdate = uint128(bound(market1.lastUpdate, block.timestamp - 5 days, block.timestamp - 1));

    int256 expectedRateAtTarget = _expectedRateAtTarget(marketParams.id(), market1);
    uint256 expectedAvgRate = _expectedAvgRate(marketParams.id(), market1);

    uint256 borrowRateView = irm.borrowRateView(marketParams, market1);
    uint256 borrowRate = irm.borrowRate(marketParams, market1);

    assertEq(borrowRateView, borrowRate, "borrowRateView");
    assertApproxEqRel(borrowRate, expectedAvgRate, 0.15 ether, "avgBorrowRate");
    assertApproxEqRel(irm.rateAtTarget(marketParams.id()), expectedRateAtTarget, 0.001 ether, "rateAtTarget");
  }

  function testUpdateRateCap(Id id, uint256 newCap) public {
    newCap = bound(newCap, 1, uint256(ConstantsLib.MAX_RATE_AT_TARGET));
    vm.prank(makeAddr("bot"));
    irm.updateRateCap(id, newCap);
    assertEq(irm.rateCap(id), newCap);
  }

  function testUpdateMinCap(uint256 newMinCap) public {
    // minCap = uint256(0.05 ether) / 365 days; // 5%
    newMinCap = bound(newMinCap, 1, uint256(0.05 ether) / 365 days);
    vm.prank(makeAddr("manager"));
    irm.updateMinCap(newMinCap);
    assertEq(irm.minCap(), newMinCap);
  }

  function testUpdateRateFloor(Id id, uint256 newFloor) public {
    newFloor = bound(newFloor, 1, uint256(ConstantsLib.INITIAL_RATE_AT_TARGET));
    vm.prank(makeAddr("bot"));
    irm.updateRateFloor(id, newFloor);
    assertEq(irm.rateFloor(id), newFloor);
  }

  /* MOOLAH STUB */

  /// @dev This contract is deployed as the IRM's MOOLAH. `updateRateCap`/`updateRateFloor` probe the market
  /// before accruing interest; returning an empty market (lastUpdate == 0) makes the accrual a no-op.
  function market(Id) external pure returns (Market memory m) {}

  /* HANDLERS */

  function handleBorrowRate(uint256 totalSupplyAssets, uint256 totalBorrowAssets, uint256 elapsed) external {
    elapsed = bound(elapsed, 0, type(uint48).max);
    totalSupplyAssets = bound(totalSupplyAssets, 0, type(uint128).max);
    totalBorrowAssets = bound(totalBorrowAssets, 0, totalSupplyAssets);

    Market memory market;
    market.lastUpdate = uint128(block.timestamp);
    market.totalBorrowAssets = uint128(totalSupplyAssets);
    market.totalSupplyAssets = uint128(totalBorrowAssets);

    vm.warp(block.timestamp + elapsed);
    irm.borrowRate(marketParams, market);
  }

  /* INVARIANTS */

  function invariantGeMinRateAtTarget() public {
    Market memory market;
    market.totalBorrowAssets = 9 ether;
    market.totalSupplyAssets = 10 ether;

    assertGe(
      irm.borrowRateView(marketParams, market),
      uint256(ConstantsLib.MIN_RATE_AT_TARGET.wDivToZero(ConstantsLib.CURVE_STEEPNESS))
    );
    assertGe(
      irm.borrowRate(marketParams, market),
      uint256(ConstantsLib.MIN_RATE_AT_TARGET.wDivToZero(ConstantsLib.CURVE_STEEPNESS))
    );
  }

  function invariantLeMaxRateAtTarget() public {
    Market memory market;
    market.totalBorrowAssets = 9 ether;
    market.totalSupplyAssets = 10 ether;

    assertLe(
      irm.borrowRateView(marketParams, market),
      uint256(ConstantsLib.MAX_RATE_AT_TARGET.wMulToZero(ConstantsLib.CURVE_STEEPNESS))
    );
    assertLe(
      irm.borrowRate(marketParams, market),
      uint256(ConstantsLib.MAX_RATE_AT_TARGET.wMulToZero(ConstantsLib.CURVE_STEEPNESS))
    );
  }

  function testConstants() public pure {
    assertGe(ConstantsLib.CURVE_STEEPNESS, 1 ether, "curveSteepness too small");
    assertLe(ConstantsLib.CURVE_STEEPNESS, 100 ether, "curveSteepness too big");
    assertGe(ConstantsLib.ADJUSTMENT_SPEED, 0, "adjustmentSpeed too small");
    assertLe(ConstantsLib.ADJUSTMENT_SPEED, int256(1_000 ether) / 365 days, "adjustmentSpeed too big");
    assertGt(ConstantsLib.TARGET_UTILIZATION, 0, "targetUtilization too small");
    assertLt(ConstantsLib.TARGET_UTILIZATION, 1 ether, "targetUtilization too big");
    assertGe(ConstantsLib.INITIAL_RATE_AT_TARGET, ConstantsLib.MIN_RATE_AT_TARGET, "initialRateAtTarget too small");
    assertLe(ConstantsLib.INITIAL_RATE_AT_TARGET, ConstantsLib.MAX_RATE_AT_TARGET, "initialRateAtTarget too large");
    assertEq(ConstantsLib.DEFAULT_RATE_CAP, uint256(0.3 ether) / 365 days, "default cap should be 30%");
    assertEq(
      ConstantsLib.MAX_RATE_CAP / 4,
      uint256(ConstantsLib.MAX_RATE_AT_TARGET),
      "max cap should preserve the maximum rate at target"
    );
    assertLe(ConstantsLib.DEFAULT_RATE_CAP, ConstantsLib.MAX_RATE_CAP, "default cap exceeds max cap");
  }

  /* HELPERS */

  function _expectedRateAtTarget(Id id, Market memory market) internal view returns (int256) {
    return min(__expectedRateAtTarget(id, market), ConstantsLib.DEFAULT_RATE_CAP / 4);
  }

  function __expectedRateAtTarget(Id id, Market memory market) internal view returns (int256) {
    int256 rateAtTarget = irm.rateAtTarget(id);
    int256 speed = ConstantsLib.ADJUSTMENT_SPEED.wMulToZero(_err(market));
    uint256 elapsed = (rateAtTarget > 0) ? block.timestamp - market.lastUpdate : 0;
    int256 linearAdaptation = speed * int256(elapsed);
    int256 adaptationMultiplier = ExpLib.wExp(linearAdaptation);
    return
      (rateAtTarget > 0)
        ? rateAtTarget.wMulToZero(adaptationMultiplier).bound(
          ConstantsLib.MIN_RATE_AT_TARGET,
          ConstantsLib.MAX_RATE_AT_TARGET
        )
        : ConstantsLib.INITIAL_RATE_AT_TARGET;
  }

  function _expectedAvgRate(Id id, Market memory market) internal view returns (uint256) {
    uint256 cap = irm.rateCap(id) != 0 ? irm.rateCap(id) : ConstantsLib.DEFAULT_RATE_CAP;
    int256 rateAtTarget = irm.rateAtTarget(id);
    int256 err = _err(market);
    int256 speed = ConstantsLib.ADJUSTMENT_SPEED.wMulToZero(err);
    uint256 elapsed = (rateAtTarget > 0) ? block.timestamp - market.lastUpdate : 0;
    int256 linearAdaptation = speed * int256(elapsed);
    int256 endRateAtTarget = int256(__expectedRateAtTarget(id, market));
    uint256 newBorrowRate = _curve(endRateAtTarget, err);

    uint256 avgBorrowRate;
    if (linearAdaptation == 0 || rateAtTarget == 0) {
      avgBorrowRate = newBorrowRate;
    } else {
      // Safe "unchecked" cast to uint256 because linearAdaptation < 0 <=> newBorrowRate <= borrowRateAfterJump.
      avgBorrowRate = uint256((int256(newBorrowRate) - int256(_curve(rateAtTarget, err))).wDivToZero(linearAdaptation));
    }
    if (avgBorrowRate > cap) avgBorrowRate = cap;

    return avgBorrowRate;
  }

  function _curve(int256 rateAtTarget, int256 err) internal pure returns (uint256) {
    // Safe "unchecked" cast because err >= -1 (in WAD).
    if (err < 0) {
      return
        uint256(((WAD - WAD.wDivToZero(ConstantsLib.CURVE_STEEPNESS)).wMulToZero(err) + WAD).wMulToZero(rateAtTarget));
    } else {
      return uint256(((ConstantsLib.CURVE_STEEPNESS - WAD).wMulToZero(err) + WAD).wMulToZero(rateAtTarget));
    }
  }

  function _err(Market memory market) internal pure returns (int256 err) {
    if (market.totalSupplyAssets == 0) return -1 ether;

    int256 utilization = int256(market.totalBorrowAssets.wDivDown(market.totalSupplyAssets));

    if (utilization > ConstantsLib.TARGET_UTILIZATION) {
      err = (utilization - ConstantsLib.TARGET_UTILIZATION).wDivToZero(WAD - ConstantsLib.TARGET_UTILIZATION);
    } else {
      err = (utilization - ConstantsLib.TARGET_UTILIZATION).wDivToZero(ConstantsLib.TARGET_UTILIZATION);
    }
  }

  function min(int256 a, uint256 b) internal pure returns (int256) {
    return a < int256(b) ? a : int256(b);
  }

  function testBorrowRateUpdateRateAtTargetFloorGreaterOrEqualThanCap() public {
    uint256 cap = uint256(4 ether) / 365 days;
    uint256 floor = uint256(4 ether) / 365 days;
    Market memory market;

    vm.startPrank(makeAddr("bot"));
    irm.updateRateCap(marketParams.id(), cap);
    irm.updateRateFloor(marketParams.id(), floor);
    vm.stopPrank();
    Id id = marketParams.id();
    irm.borrowRate(marketParams, market);
    assertEq(irm.rateAtTarget(id), int256(cap / 4), "initial rateAtTarget");
  }

  function testBorrowRateUpdateRateAtTargetFloorLessThanCap() public {
    uint256 cap = ConstantsLib.MAX_RATE_CAP;
    uint256 floor = uint256(0.1 ether) / 365 days;
    Market memory market;

    vm.startPrank(makeAddr("bot"));
    irm.updateRateCap(marketParams.id(), cap);
    irm.updateRateFloor(marketParams.id(), floor);
    vm.stopPrank();
    Id id = marketParams.id();
    irm.borrowRate(marketParams, market);
    assertEq(irm.rateAtTarget(id), int256(floor * 4), "initial rateAtTarget");
  }

  function testUpdateRateCapExceedsMaxReverts(Id id, uint256 newCap) public {
    newCap = bound(newCap, ConstantsLib.MAX_RATE_CAP + 1, type(uint256).max);
    vm.prank(makeAddr("bot"));
    vm.expectRevert(bytes("invalid rate cap"));
    irm.updateRateCap(id, newCap);
  }

  function testUpdateRateCapAndFloorAtMaxBound() public {
    Id id = marketParams.id();
    Market memory market;
    market.totalSupplyAssets = 10 ether;
    market.totalBorrowAssets = 10 ether;

    vm.startPrank(makeAddr("bot"));
    uint256 operationalCap = 253_678_335_870; // 800% APR in wei/s
    irm.updateRateCap(id, operationalCap);
    assertEq(irm.rateCap(id), operationalCap);

    vm.expectRevert(bytes("invalid rate cap"));
    irm.updateRateCap(id, operationalCap + 1);

    vm.expectRevert(bytes("invalid rate floor vs cap"));
    irm.updateRateFloor(id, ConstantsLib.MAX_RATE_CAP + 1);

    irm.updateRateFloor(id, ConstantsLib.MAX_RATE_CAP);
    assertEq(irm.rateFloor(id), ConstantsLib.MAX_RATE_CAP);
    vm.stopPrank();

    uint256 rateView = irm.borrowRateView(marketParams, market);
    uint256 rate = irm.borrowRate(marketParams, market);
    assertEq(rateView, ConstantsLib.MAX_RATE_CAP);
    assertEq(rate, ConstantsLib.MAX_RATE_CAP);
    assertEq(irm.rateAtTarget(id), int256(ConstantsLib.MAX_RATE_CAP) / 4);
  }

  function testBorrowRateClampsLegacyExcessiveCapAndFloor() public {
    Id id = marketParams.id();
    Market memory market;
    market.totalSupplyAssets = 10 ether;
    market.totalBorrowAssets = 10 ether;

    // Simulate pre-upgrade storage with an unbounded rateCap (2^255) and rateFloor (> int256.max / 4).
    // Storage layout: slot 0 = rateAtTarget, slot 1 = rateCap, slot 2 = minCap, slot 3 = rateFloor.
    bytes32 capSlot = keccak256(abi.encode(id, uint256(1)));
    bytes32 floorSlot = keccak256(abi.encode(id, uint256(3)));
    vm.store(address(irm), capSlot, bytes32(uint256(1) << 255));
    vm.store(address(irm), floorSlot, bytes32(uint256(type(int256).max)));

    assertEq(irm.rateCap(id), uint256(1) << 255);
    assertEq(irm.rateFloor(id), uint256(type(int256).max));

    // Read-time clamping prevents negative rateAtTarget wrap and signed overflow.
    uint256 rateView = irm.borrowRateView(marketParams, market);
    uint256 rate = irm.borrowRate(marketParams, market);
    assertEq(rateView, ConstantsLib.MAX_RATE_CAP);
    assertEq(rate, ConstantsLib.MAX_RATE_CAP);
    assertEq(irm.rateAtTarget(id), int256(ConstantsLib.MAX_RATE_CAP) / 4);

    // updateRateFloor is also bounded by MAX_RATE_CAP even when stored rateCap exceeds it.
    vm.prank(makeAddr("bot"));
    vm.expectRevert(bytes("invalid rate floor vs cap"));
    irm.updateRateFloor(id, ConstantsLib.MAX_RATE_CAP + 1);
  }
}
