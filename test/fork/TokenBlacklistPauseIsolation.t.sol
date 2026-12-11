// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { Test } from "forge-std/Test.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";

import { IMoolah, MarketParams, Id } from "moolah/interfaces/IMoolah.sol";
import { IOracle } from "moolah/interfaces/IOracle.sol";
import { ErrorsLib } from "moolah/libraries/ErrorsLib.sol";
import { MarketParamsLib } from "moolah/libraries/MarketParamsLib.sol";
import { IMoolahVault } from "moolah-vault/interfaces/IMoolahVault.sol";
import { LendingRevenueDistributor } from "revenue/LendingRevenueDistributor.sol";

/// @dev USD1 on BSC (StablecoinV2 behind a proxy). Owner-only freeze and pause; `_transfer` requires
///      whenNotPaused, notFrozen(from), notFrozen(to) and notFrozen(msg.sender). BSC USDC and USDT have neither.
interface IUSD1 {
  function owner() external view returns (address);
  function frozen(address account) external view returns (bool);
  function freeze(address account) external;
  function pause() external;
}

interface IPausable {
  function pause() external;
}

/// @notice Can a frozen (blacklisted) address or a paused token block liquidations, withdrawals or payouts
///         for OTHER users? Runs against live BSC state.
contract TokenBlacklistPauseIsolationForkTest is Test {
  using MarketParamsLib for MarketParams;

  uint256 constant FORK_BLOCK = 138_677_000;

  IMoolah constant MOOLAH = IMoolah(0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C);
  address constant TIMELOCK = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253; // DEFAULT_ADMIN_ROLE on Moolah
  address constant ORACLE = 0xf3afD82A4071f272F403dC176916141f44E6c750; // multiOracle

  address constant USD1 = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
  address constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
  address constant USDT = 0x55d398326f99059fF775485246999027B3197955;
  address constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;

  bytes32 constant BTCB_USD1_ID = 0xd9c00925089bfdfa28fd1e9ee734da1461d0b1b9bed9647f6e7ec5acb9d20fc6; // LLTV 70%
  bytes32 constant BTCB_USDC_ID = 0xa35fb4f6ed75fb0909938ddb681069007fb054e44b543e608235f288fd861bb4; // LLTV 80%

  IMoolahVault constant USD1_VAULT = IMoolahVault(0xfa27f172e0b6ebcEF9c51ABf817E2cb142FbE627); // main BTCB/USD1 supplier
  LendingRevenueDistributor constant DISTRIBUTOR =
    LendingRevenueDistributor(payable(0xea55952a51ddd771d6eBc45Bd0B512276dd0b866));
  address constant DISTRIBUTOR_BOT = 0x44CA74923aA2036697a3fA7463CD0BA68AB7F677;

  uint256 constant SUPPLY = 100_000 ether;
  uint256 constant COLLATERAL = 1 ether; // 1 BTCB, borrowed against at 40% LTV

  MarketParams usd1Market;
  MarketParams usdcMarket;

  address supplier = makeAddr("supplier");
  address borrower = makeAddr("borrower");
  address liquidator = makeAddr("liquidator");
  address frozenUser = makeAddr("frozenUser");
  address depositor = makeAddr("depositor");
  address clean = makeAddr("clean");

  function setUp() public {
    vm.createSelectFork(vm.envString("BSC_RPC"), FORK_BLOCK);

    usd1Market = MOOLAH.idToMarketParams(Id.wrap(BTCB_USD1_ID));
    usdcMarket = MOOLAH.idToMarketParams(Id.wrap(BTCB_USDC_ID));
    assertEq(usd1Market.loanToken, USD1);
    assertEq(usdcMarket.loanToken, USDC);

    vm.startPrank(TIMELOCK);
    MOOLAH.grantRole(keccak256("MANAGER"), address(this));
    MOOLAH.grantRole(keccak256("PAUSER"), address(this));
    vm.stopPrank();

    // both markets keep a liquidation whitelist; frozenUser is added so its failure is the freeze, not the whitelist
    Id[] memory ids = new Id[](2);
    ids[0] = Id.wrap(BTCB_USD1_ID);
    ids[1] = Id.wrap(BTCB_USDC_ID);
    address[][] memory accounts = new address[][](2);
    accounts[0] = new address[](2);
    accounts[0][0] = liquidator;
    accounts[0][1] = frozenUser;
    accounts[1] = new address[](1);
    accounts[1][0] = liquidator;
    MOOLAH.batchToggleLiquidationWhitelist(ids, accounts, true);
  }

  /* ---------- freeze (USD1 blacklist) ---------- */

  /// A frozen borrower cannot shield its own debt: liquidation moves no USD1 to or from the borrower.
  function test_freeze_frozenBorrowerIsStillLiquidated() public {
    _supply(usd1Market, supplier, SUPPLY);
    _openBorrow(usd1Market, borrower);
    _freeze(borrower);
    _crashCollateral();

    uint256 seized = _liquidateHalf(usd1Market, liquidator, borrower);
    assertGt(seized, 0);
    assertEq(IERC20(BTCB).balanceOf(liquidator), seized);
  }

  /// Freezing one user leaves liquidation and withdrawal open to everyone else.
  function test_freeze_otherUsersCanLiquidateAndWithdraw() public {
    _supply(usd1Market, supplier, SUPPLY);
    _supply(usd1Market, frozenUser, SUPPLY);
    _openBorrow(usd1Market, borrower);
    _freeze(frozenUser);
    _crashCollateral();

    assertGt(_liquidateHalf(usd1Market, liquidator, borrower), 0);
    assertApproxEqAbs(_withdrawAll(usd1Market, supplier, supplier), SUPPLY, 1);
    assertApproxEqAbs(IERC20(USD1).balanceOf(supplier), SUPPLY, 1);
  }

  /// Only the frozen account is blocked: its own withdraw and its own liquidation call revert.
  function test_freeze_onlyFrozenAccountIsBlocked() public {
    _supply(usd1Market, frozenUser, SUPPLY);
    _openBorrow(usd1Market, borrower);
    _fundLiquidator(usd1Market, frozenUser); // approve before the freeze: USD1 blocks approve for frozen owners
    _freeze(frozenUser);
    _crashCollateral();

    uint256 shares = MOOLAH.position(Id.wrap(BTCB_USD1_ID), frozenUser).supplyShares;
    uint256 half = MOOLAH.position(Id.wrap(BTCB_USD1_ID), borrower).borrowShares / 2;

    vm.startPrank(frozenUser);
    vm.expectRevert(bytes(ErrorsLib.TRANSFER_REVERTED));
    MOOLAH.withdraw(usd1Market, 0, shares, frozenUser, frozenUser);
    vm.expectRevert(bytes(ErrorsLib.TRANSFER_FROM_REVERTED));
    MOOLAH.liquidate(usd1Market, borrower, 0, half, "");
    vm.stopPrank();

    // the position is still open to every other liquidator
    assertGt(_liquidateHalf(usd1Market, liquidator, borrower), 0);
  }

  /// Observation, not an isolation failure: on withdraw, from and msg.sender are Moolah, so the freeze does not
  /// trap supply already inside Moolah. A frozen supplier can route it to a clean address.
  function test_freeze_frozenSupplierCanWithdrawToAnotherReceiver() public {
    _supply(usd1Market, frozenUser, SUPPLY);
    _freeze(frozenUser);

    assertApproxEqAbs(_withdrawAll(usd1Market, frozenUser, clean), SUPPLY, 1);
    assertApproxEqAbs(IERC20(USD1).balanceOf(clean), SUPPLY, 1);
  }

  /// MoolahVault payouts: other depositors redeem while one depositor is frozen; the frozen one is blocked only
  /// when it is the receiver (same receiver observation as Moolah).
  function test_freeze_vaultPaysOtherDepositors() public {
    _vaultDeposit(depositor, SUPPLY);
    uint256 frozenShares = _vaultDeposit(frozenUser, SUPPLY);
    _freeze(frozenUser);

    uint256 shares = USD1_VAULT.balanceOf(depositor);
    vm.prank(depositor);
    uint256 assets = USD1_VAULT.redeem(shares, depositor, depositor);
    assertApproxEqAbs(assets, SUPPLY, 10);
    assertEq(IERC20(USD1).balanceOf(depositor), assets);

    vm.prank(frozenUser);
    vm.expectRevert("Account is frozen");
    USD1_VAULT.redeem(frozenShares, frozenUser, frozenUser);

    vm.prank(frozenUser);
    assertApproxEqAbs(USD1_VAULT.redeem(frozenShares, clean, frozenUser), SUPPLY, 10);
  }

  /* ---------- pause ---------- */

  /// FINDING (inherent): a paused loan token halts liquidations and withdrawals for every user of every market
  /// that uses it. Moolah has no path that avoids the token transfer, so the bad position stays open.
  function test_pause_pausedLoanTokenBlocksLiquidationAndWithdrawInItsMarket() public {
    _supply(usd1Market, supplier, SUPPLY);
    _openBorrow(usd1Market, borrower);
    _fundLiquidator(usd1Market, liquidator); // approve before the pause: USD1 blocks approve while paused
    _crashCollateral();
    _pauseUsd1();

    uint256 shares = MOOLAH.position(Id.wrap(BTCB_USD1_ID), supplier).supplyShares;
    uint256 half = MOOLAH.position(Id.wrap(BTCB_USD1_ID), borrower).borrowShares / 2;

    vm.prank(supplier);
    vm.expectRevert(bytes(ErrorsLib.TRANSFER_REVERTED));
    MOOLAH.withdraw(usd1Market, 0, shares, supplier, supplier);

    vm.prank(liquidator);
    vm.expectRevert(bytes(ErrorsLib.TRANSFER_FROM_REVERTED));
    MOOLAH.liquidate(usd1Market, borrower, 0, half, "");

    assertFalse(MOOLAH.isHealthy(usd1Market, Id.wrap(BTCB_USD1_ID), borrower));
  }

  /// A paused token does not spill into markets that do not use it.
  function test_pause_otherMarketsUnaffected() public {
    _supply(usdcMarket, supplier, SUPPLY);
    _openBorrow(usdcMarket, borrower);
    _crashCollateral();
    _pauseUsd1();

    assertGt(_liquidateHalf(usdcMarket, liquidator, borrower), 0);
    assertApproxEqAbs(_withdrawAll(usdcMarket, supplier, supplier), SUPPLY, 1);
  }

  /// FINDING (batch payout): distribute() is all-or-nothing, so one paused asset blocks the payout of every other
  /// asset in the same call. The BOT recovers by retrying without the paused asset.
  function test_pause_pausedAssetBlocksWholeDistributeBatch() public {
    deal(USDT, address(DISTRIBUTOR), 1_000 ether);
    deal(USD1, address(DISTRIBUTOR), 1_000 ether);
    _pauseUsd1();

    address[] memory both = new address[](2);
    both[0] = USDT;
    both[1] = USD1;
    vm.prank(DISTRIBUTOR_BOT);
    vm.expectRevert("Pausable: paused");
    DISTRIBUTOR.distribute(both);

    address receiver = DISTRIBUTOR.revenueReceiver();
    uint256 before = IERC20(USDT).balanceOf(receiver);
    address[] memory usdtOnly = new address[](1);
    usdtOnly[0] = USDT;
    vm.prank(DISTRIBUTOR_BOT);
    DISTRIBUTOR.distribute(usdtOnly);
    assertGt(IERC20(USDT).balanceOf(receiver), before);
  }

  /// By design: Moolah's own PAUSER kill switch halts liquidate and withdraw for everyone, in every market.
  function test_moolahPause_haltsLiquidationAndWithdrawByDesign() public {
    _supply(usdcMarket, supplier, SUPPLY);
    _openBorrow(usdcMarket, borrower);
    _fundLiquidator(usdcMarket, liquidator);
    _crashCollateral();
    IPausable(address(MOOLAH)).pause();

    uint256 shares = MOOLAH.position(Id.wrap(BTCB_USDC_ID), supplier).supplyShares;
    uint256 half = MOOLAH.position(Id.wrap(BTCB_USDC_ID), borrower).borrowShares / 2;

    vm.prank(supplier);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    MOOLAH.withdraw(usdcMarket, 0, shares, supplier, supplier);

    vm.prank(liquidator);
    vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
    MOOLAH.liquidate(usdcMarket, borrower, 0, half, "");
  }

  /* ---------- helpers ---------- */

  function _freeze(address account) internal {
    vm.prank(IUSD1(USD1).owner());
    IUSD1(USD1).freeze(account);
    assertTrue(IUSD1(USD1).frozen(account));
  }

  function _pauseUsd1() internal {
    vm.prank(IUSD1(USD1).owner());
    IUSD1(USD1).pause();
  }

  /// Drops BTCB to 45%: 40% LTV becomes ~89%, above both LLTVs, while a half repay still seizes < all collateral.
  function _crashCollateral() internal {
    uint256 price = IOracle(ORACLE).peek(BTCB);
    vm.mockCall(ORACLE, abi.encodeCall(IOracle.peek, (BTCB)), abi.encode((price * 45) / 100));
  }

  function _supply(MarketParams memory mp, address account, uint256 assets) internal {
    deal(mp.loanToken, account, assets);
    vm.startPrank(account);
    IERC20(mp.loanToken).approve(address(MOOLAH), assets);
    MOOLAH.supply(mp, assets, 0, account, "");
    vm.stopPrank();
  }

  function _openBorrow(MarketParams memory mp, address account) internal {
    uint256 borrowAssets = (((COLLATERAL * MOOLAH.getPrice(mp)) / 1e36) * 40) / 100;
    deal(mp.collateralToken, account, COLLATERAL);
    vm.startPrank(account);
    IERC20(mp.collateralToken).approve(address(MOOLAH), COLLATERAL);
    MOOLAH.supplyCollateral(mp, COLLATERAL, account, "");
    MOOLAH.borrow(mp, borrowAssets, 0, account, account);
    vm.stopPrank();
  }

  function _fundLiquidator(MarketParams memory mp, address account) internal {
    deal(mp.loanToken, account, SUPPLY);
    vm.prank(account);
    IERC20(mp.loanToken).approve(address(MOOLAH), type(uint256).max);
  }

  function _liquidateHalf(MarketParams memory mp, address account, address target) internal returns (uint256 seized) {
    if (IERC20(mp.loanToken).allowance(account, address(MOOLAH)) == 0) _fundLiquidator(mp, account);
    uint256 half = MOOLAH.position(mp.id(), target).borrowShares / 2;
    vm.prank(account);
    (seized, ) = MOOLAH.liquidate(mp, target, 0, half, "");
  }

  function _withdrawAll(MarketParams memory mp, address account, address receiver) internal returns (uint256 assets) {
    uint256 shares = MOOLAH.position(mp.id(), account).supplyShares;
    vm.prank(account);
    (assets, ) = MOOLAH.withdraw(mp, 0, shares, account, receiver);
  }

  function _vaultDeposit(address account, uint256 assets) internal returns (uint256 shares) {
    deal(USD1, account, assets);
    vm.startPrank(account);
    IERC20(USD1).approve(address(USD1_VAULT), assets);
    shares = USD1_VAULT.deposit(assets, account);
    vm.stopPrank();
  }
}
