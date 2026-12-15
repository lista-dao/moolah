// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "./helpers/IntegrationTest.sol";

import { ERC4626Upgradeable } from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import { BrokerInterestLockBuffer } from "../../src/utils/BrokerInterestLockBuffer.sol";

/// @notice How `MoolahVault.totalAssets()` behaves when a Moolah loss lands while brokered interest is still locked:
/// the unvested interest absorbs the loss first, the reported value stays within `[real - locked, real]`, and
/// deposits are refused only when shares are outstanding against a zero reported value.
contract LockBufferLossTest is IntegrationTest {
  using MoolahBalancesLib for IMoolah;

  uint64 internal constant DURATION = 10 days;
  uint256 internal constant DEPOSIT = 1_000 ether;
  uint256 internal constant FLUSH = 100 ether;
  uint256 internal constant PERFORMANCE_FEE = 0.1 ether; // 10%
  // Moolah and vault share conversions round by a few wei.
  uint256 internal constant DUST = 1e3;

  address internal RELAYER = makeAddr("Relayer");
  address internal LIQUIDATOR = makeAddr("Liquidator");
  address internal LATECOMER = makeAddr("Latecomer");

  BrokerInterestLockBuffer internal buffer;
  MarketParams internal lossMarket;

  function setUp() public override {
    super.setUp();

    // No Moolah interest: every move of the reported value below comes from the buffer or from bad debt.
    irm.setApr(0);

    lossMarket = allMarkets[0];
    _setCap(lossMarket, CAP);
    _sortSupplyQueueIdleLast();

    BrokerInterestLockBuffer impl = new BrokerInterestLockBuffer();
    ERC1967Proxy proxy = new ERC1967Proxy(
      address(impl),
      abi.encodeCall(BrokerInterestLockBuffer.initialize, (OWNER, OWNER, address(vault), address(loanToken), DURATION))
    );
    buffer = BrokerInterestLockBuffer(address(proxy));
    bytes32 relayerRole = buffer.RELAYER();

    vm.startPrank(OWNER);
    buffer.grantRole(relayerRole, RELAYER);
    vault.setLockBuffer(address(buffer));
    vm.stopPrank();

    vm.prank(RELAYER);
    loanToken.approve(address(moolah), type(uint256).max);

    vm.prank(LATECOMER);
    loanToken.approve(address(vault), type(uint256).max);

    loanToken.setBalance(SUPPLIER, DEPOSIT);
    vm.prank(SUPPLIER);
    vault.deposit(DEPOSIT, ONBEHALF);
  }

  /* HELPERS */

  /// @dev The vault's real Moolah position, before the buffer is taken into account.
  function _real() internal view returns (uint256) {
    return moolah.expectedSupplyAssets(lossMarket, address(vault)) + _idle();
  }

  /// @dev Mirrors the interest relayers: supply to Moolah on behalf of the vault, then notify the buffer.
  function _flush(MarketParams memory marketParams, uint256 amount) internal {
    loanToken.setBalance(RELAYER, amount);

    vm.startPrank(RELAYER);
    moolah.supply(marketParams, amount, 0, address(vault), hex"");
    buffer.notifyBrokerInterest(amount);
    vm.stopPrank();
  }

  /// @dev Socializes `amount` of bad debt on `lossMarket`: a borrower takes `amount`, its collateral becomes
  /// worthless, and seizing all of it leaves the whole debt to the suppliers (the vault is the only one).
  function _realizeBadDebt(uint256 amount) internal {
    uint256 collateral = amount * 2;
    collateralToken.setBalance(BORROWER, collateral);

    vm.startPrank(BORROWER);
    moolah.supplyCollateral(lossMarket, collateral, BORROWER, hex"");
    moolah.borrow(lossMarket, amount, 0, BORROWER, BORROWER);
    vm.stopPrank();

    oracle.setPrice(address(collateralToken), 0);

    vm.prank(LIQUIDATOR);
    moolah.liquidate(lossMarket, BORROWER, collateral, 0, hex"");

    oracle.setPrice(address(collateralToken), ORACLE_PRICE_SCALE);
  }

  function _depositAs(address depositor, uint256 assets) internal returns (uint256 shares) {
    loanToken.setBalance(depositor, assets);

    vm.prank(depositor);
    shares = vault.deposit(assets, depositor);
  }

  function _assertWithinBounds(string memory label) internal view {
    uint256 real = _real();
    uint256 locked = buffer.currentLocked();
    uint256 reported = vault.totalAssets();

    assertLe(reported, real, string.concat(label, ": reported above real"));
    assertGe(reported, real > locked ? real - locked : 0, string.concat(label, ": reported below real - locked"));
  }

  /* NO LOSS: SMOOTHING UNCHANGED */

  function testFlushStaysHiddenAndVestsLinearlyWithoutLoss() public {
    _flush(lossMarket, FLUSH);

    assertApproxEqAbs(_real(), DEPOSIT + FLUSH, DUST, "real");
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT, DUST, "hidden at flush");

    skip(DURATION / 2);
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT + FLUSH / 2, DUST, "half vested");

    skip(DURATION / 2);
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT + FLUSH, DUST, "fully vested");
  }

  function testFlushStaysHiddenAcrossCheckpoints() public {
    _flush(lossMarket, FLUSH);
    _depositAs(LATECOMER, 1 ether);

    // The deposit checkpointed `lastTotalAssets`; the next flush must still be fully hidden.
    uint256 reportedBefore = vault.totalAssets();
    _flush(lossMarket, FLUSH);

    assertApproxEqAbs(vault.totalAssets(), reportedBefore, DUST, "second flush hidden");
    _assertWithinBounds("after second flush");
  }

  /* LOSS WHILE LOCKED */

  function testLossWithinLockIsAbsorbedByUnvestedInterest() public {
    uint256 loss = 60 ether;

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(loss);

    assertApproxEqAbs(_real(), DEPOSIT + FLUSH - loss, DUST, "real");
    // The subtract-only formula reported DEPOSIT - loss here.
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT, DUST, "principal untouched");
    _assertWithinBounds("after loss");

    // Flat while the nominal lock still exceeds the surviving hidden interest (FLUSH - loss).
    skip(DURATION / 2);
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT, DUST, "still flat");
    _assertWithinBounds("half way");

    // locked = 20 < 40 surviving: vesting resumes.
    skip((DURATION * 3) / 10);
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT + 20 ether, DUST, "vesting resumed");

    skip(DURATION);
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT + FLUSH - loss, DUST, "ends at real");
  }

  function testLossBeyondLockIsRealizedNetOfLock() public {
    uint256 loss = 250 ether;

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(loss);

    uint256 expected = DEPOSIT + FLUSH - loss;
    // The subtract-only formula reported `expected - FLUSH`, then crept back up as the lock decayed.
    assertApproxEqAbs(vault.totalAssets(), expected, DUST, "real, lock fully consumed");
    _assertWithinBounds("after loss");

    // Checkpoint, then let the lock run out: no dip, no rebound.
    _depositAs(LATECOMER, 1 ether);
    assertApproxEqAbs(vault.totalAssets(), expected + 1 ether, DUST, "after checkpoint");

    skip(DURATION / 2);
    assertApproxEqAbs(vault.totalAssets(), expected + 1 ether, DUST, "no rebound half way");

    skip(DURATION);
    assertApproxEqAbs(vault.totalAssets(), expected + 1 ether, DUST, "no rebound at expiry");
  }

  function testEntrantAfterLossGetsNoDiscount() public {
    _flush(lossMarket, FLUSH);
    _realizeBadDebt(FLUSH);

    // Hidden interest is gone, so a fair entry is one that neither gains nor loses once the lock expires.
    uint256 shares = _depositAs(LATECOMER, 100 ether);

    skip(DURATION);

    assertApproxEqAbs(vault.convertToAssets(shares), 100 ether, DUST, "entrant value");
    assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(ONBEHALF)), DEPOSIT, DUST, "existing holder value");
  }

  function testExitAfterAbsorbedLossIsPaidAtCheckpointedValue() public {
    uint256 loss = 60 ether;

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(loss);

    uint256 halfShares = vault.balanceOf(ONBEHALF) / 2;
    vm.prank(ONBEHALF);
    uint256 received = vault.redeem(halfShares, RECEIVER, ONBEHALF);

    // The subtract-only formula paid (DEPOSIT - loss) / 2 here.
    assertApproxEqAbs(received, DEPOSIT / 2, DUST, "exit value");
    assertEq(loanToken.balanceOf(RECEIVER), received, "received");
    assertApproxEqAbs(vault.totalAssets(), DEPOSIT / 2, DUST, "reported value after exit");
    _assertWithinBounds("after exit");

    // The holder who stays collects all the interest that survived the loss.
    skip(DURATION);

    uint256 stayerValue = vault.convertToAssets(vault.balanceOf(ONBEHALF));
    assertApproxEqAbs(stayerValue, DEPOSIT / 2 + FLUSH - loss, DUST, "stayer value");
  }

  function testExitOrderDoesNotMatterAfterAbsorbedLoss() public {
    uint256 loss = 60 ether;

    uint256 secondShares = _depositAs(LATECOMER, DEPOSIT);
    uint256 firstShares = vault.balanceOf(ONBEHALF);

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(loss);

    uint256 realBeforeExits = _real();

    vm.prank(ONBEHALF);
    uint256 firstOut = vault.redeem(firstShares, ONBEHALF, ONBEHALF);
    _assertWithinBounds("after first exit");

    vm.prank(LATECOMER);
    uint256 secondOut = vault.redeem(secondShares, LATECOMER, LATECOMER);

    assertApproxEqAbs(firstOut, DEPOSIT, DUST, "first exit");
    assertApproxEqAbs(secondOut, firstOut, DUST, "second exit gets the same price");
    assertLe(firstOut + secondOut, realBeforeExits, "never pays out more than the real position");

    // Only the surviving hidden interest is left behind.
    assertEq(vault.totalSupply(), 0, "totalSupply");
    assertApproxEqAbs(_real(), FLUSH - loss, DUST, "left in the vault");
  }

  function testPerformanceFeeOnlyOnSurvivingInterest() public {
    uint256 loss = 60 ether;
    _setFee(PERFORMANCE_FEE);

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(loss);

    // Checkpoint right after the loss. Under the subtract-only formula this recorded the understated value, and
    // the fee was then charged on the whole FLUSH as it "recovered".
    _depositAs(LATECOMER, 1 ether);

    skip(DURATION);
    _depositAs(LATECOMER, 1 ether);

    uint256 feeAssets = vault.convertToAssets(vault.balanceOf(FEE_RECIPIENT));
    assertApproxEqAbs(feeAssets, ((FLUSH - loss) * PERFORMANCE_FEE) / WAD, DUST, "fee on surviving interest only");
  }

  function testNoPerformanceFeeWhenLossConsumesLock() public {
    _setFee(PERFORMANCE_FEE);

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(FLUSH);
    _depositAs(LATECOMER, 1 ether);

    skip(DURATION);
    _depositAs(LATECOMER, 1 ether);

    assertEq(vault.balanceOf(FEE_RECIPIENT), 0, "no fee");
  }

  /* LOSS LEAVING LESS THAN THE LOCK */

  function testReportedValueDoesNotClampToZeroWhenRealBelowLocked() public {
    uint256 loss = 1_050 ether;

    _flush(lossMarket, FLUSH);
    _realizeBadDebt(loss);

    uint256 survivors = DEPOSIT + FLUSH - loss; // 50, below the 100 still locked.
    assertLt(_real(), buffer.currentLocked(), "real below locked");
    // The subtract-only formula reported 0 here.
    assertApproxEqAbs(vault.totalAssets(), survivors, DUST, "reports the real position");
    _assertWithinBounds("after loss");

    uint256 shares = _depositAs(LATECOMER, 1 ether);

    skip(DURATION);

    assertApproxEqAbs(vault.convertToAssets(shares), 1 ether, DUST, "entrant value");
    assertApproxEqAbs(vault.convertToAssets(vault.balanceOf(ONBEHALF)), survivors, DUST, "survivors keep their value");
  }

  /* WIPE-OUT GUARD */

  function testDepositAndMintRevertWhenWipedOut() public {
    _realizeBadDebt(DEPOSIT);

    assertEq(vault.totalAssets(), 0, "totalAssets");
    assertGt(vault.totalSupply(), 0, "totalSupply");
    assertEq(vault.maxDeposit(LATECOMER), 0, "maxDeposit");
    assertEq(vault.maxMint(LATECOMER), 0, "maxMint");

    loanToken.setBalance(LATECOMER, 1 ether);

    vm.expectRevert(
      abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, LATECOMER, 1 ether, 0)
    );
    vm.prank(LATECOMER);
    vault.deposit(1 ether, LATECOMER);

    vm.expectRevert(abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxMint.selector, LATECOMER, 1 ether, 0));
    vm.prank(LATECOMER);
    vault.mint(1 ether, LATECOMER);
  }

  function testDepositRevertsWhileFlushAfterWipeOutIsFullyLocked() public {
    _realizeBadDebt(DEPOSIT);

    // Checkpoint the wipe-out so `lastTotalAssets` is zero.
    _setFee(PERFORMANCE_FEE);
    assertEq(vault.lastTotalAssets(), 0, "lastTotalAssets");

    // New brokered interest lands in a healthy market and is entirely locked.
    _flush(idleParams, FLUSH);

    assertEq(vault.totalAssets(), 0, "totalAssets");
    assertEq(vault.maxDeposit(LATECOMER), 0, "maxDeposit");

    loanToken.setBalance(LATECOMER, 1 ether);

    vm.expectRevert(
      abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, LATECOMER, 1 ether, 0)
    );
    vm.prank(LATECOMER);
    vault.deposit(1 ether, LATECOMER);

    // The guard is not a permanent lock-out: it lifts once a non-zero value is reported again.
    skip(DURATION / 2);
    assertApproxEqAbs(vault.totalAssets(), FLUSH / 2, DUST, "half vested");

    vm.prank(LATECOMER);
    uint256 shares = vault.deposit(1 ether, LATECOMER);
    assertGt(shares, 0, "deposit reopened");
  }

  function testFirstDepositUnaffectedByGuard() public {
    uint256 allShares = vault.balanceOf(ONBEHALF);
    vm.prank(ONBEHALF);
    vault.redeem(allShares, ONBEHALF, ONBEHALF);

    assertEq(vault.totalSupply(), 0, "totalSupply");
    assertEq(vault.totalAssets(), 0, "totalAssets");

    assertEq(_depositAs(LATECOMER, 1 ether), 1 ether, "shares");
  }

  /* BOUNDS */

  function testFuzzReportedValueStaysWithinBounds(uint256 flushed, uint256 loss, uint256 elapsed) public {
    flushed = bound(flushed, 1 ether, DEPOSIT);
    loss = bound(loss, 1, DEPOSIT + flushed);
    elapsed = bound(elapsed, 0, 2 * DURATION);

    _flush(lossMarket, flushed);
    uint256 reportedBeforeLoss = vault.totalAssets();

    _realizeBadDebt(loss);

    _assertWithinBounds("after loss");
    assertLe(vault.totalAssets(), reportedBeforeLoss, "a loss never raises the reported value");

    skip(elapsed);
    _assertWithinBounds("after elapsed");

    if (elapsed >= DURATION) assertEq(vault.totalAssets(), _real(), "reports real once the lock expires");
  }
}
