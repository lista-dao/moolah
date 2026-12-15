// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Test.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { Moolah } from "../../src/moolah/Moolah.sol";
import { MarketParams, Id } from "moolah/interfaces/IMoolah.sol";
import { MarketParamsLib } from "moolah/libraries/MarketParamsLib.sol";
import { IOracle, TokenConfig } from "moolah/interfaces/IOracle.sol";
import { MoolahVault } from "../../src/moolah-vault/MoolahVault.sol";

import { StableV3Provider } from "../../src/provider/v3/StableV3Provider.sol";
import { StableV3DexAdapter } from "../../src/provider/v3/StableV3DexAdapter.sol";
import { V3Provider } from "../../src/provider/v3/V3Provider.sol";
import { V3ProviderOracle } from "../../src/provider/v3/V3ProviderOracle.sol";

import { LendingBroker } from "../../src/broker/LendingBroker.sol";
import { RateCalculator } from "../../src/broker/RateCalculator.sol";
import { BrokerInterestRelayer } from "../../src/broker/BrokerInterestRelayer.sol";
import { FixedTermAndRate } from "../../src/broker/interfaces/IBroker.sol";
import { RATE_SCALE } from "../../src/broker/libraries/BrokerMath.sol";
import { BrokerLiquidator } from "../../src/liquidator/BrokerLiquidator.sol";
import { MockOneInch } from "../liquidator/mocks/MockOneInch.sol";

contract MockResilientOracle is IOracle {
  mapping(address => uint256) public price;

  function setPrice(address token, uint256 value) external {
    price[token] = value;
  }

  function peek(address token) external view returns (uint256) {
    return price[token];
  }

  function getTokenConfig(address) external pure returns (TokenConfig memory c) {
    return c;
  }
}

interface IPoolSlot0 {
  function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint32, bool);
}

/// @dev Fixed-term (broker) markets with a V3Provider share as collateral, liquidated through
///      BrokerLiquidator. Real pool, Moolah and V3 stack on a BSC fork.
contract LendingBrokerV3CollateralTest is Test {
  using MarketParamsLib for MarketParams;

  address constant POOL = 0xe1B404Aaf60eEc5c8A1FEDE7dcDC0EAb9C69662F;
  address constant NPM = 0x46A15B0b27311cedF172AB29E4f4766fbE7F4364;
  uint24 constant FEE = 100;
  address constant TOKEN0 = 0xB0b84D294e0C75A6abe60171b70edEb2EFd14A1B;
  address constant TOKEN1 = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c; // WBNB (wrapped native)
  address constant BNB_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  address constant MOOLAH_PROXY = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;
  address constant TIMELOCK = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;
  address constant OPERATOR = 0xd7e38800201D6a42C408Bf79d8723740C4E7f631;
  address constant MOOLAH_MANAGER = 0x8d388136d578dCD791D081c6042284CED6d9B0c6;
  address constant LISUSD = 0x0782b6d8c4551B9760e74c0545a9bCD90bdc41E5;
  address constant IRM = 0xFe7dAe87Ebb11a7BEB9F534BB23267992d9cDe7c;
  uint256 constant LLTV = 70 * 1e16;

  struct Mkt {
    LendingBroker broker;
    MarketParams params;
    bytes32 id;
  }

  Moolah moolah;
  MockResilientOracle oracle;
  StableV3DexAdapter adapter;
  StableV3Provider provider;
  V3ProviderOracle providerOracle;
  RateCalculator rateCalc;
  BrokerLiquidator liquidator;
  MockOneInch pair;
  Mkt usdMkt; // loan lisUSD
  Mkt bnbMkt; // loan WBNB = the provider's wrapped-native leg

  address admin = makeAddr("admin");
  address manager = makeAddr("manager");
  address bot = makeAddr("bot");
  address pauser = makeAddr("pauser");
  address user = makeAddr("user");

  function setUp() public {
    vm.createSelectFork(vm.envString("BSC_RPC"), 60541406);

    address newImpl = address(new Moolah());
    vm.prank(TIMELOCK);
    UUPSUpgradeable(MOOLAH_PROXY).upgradeToAndCall(newImpl, bytes(""));
    moolah = Moolah(MOOLAH_PROXY);

    // oracle ratio = pool spot, so the position holds both legs
    (uint160 sqrtP, , , , , , ) = IPoolSlot0(POOL).slot0();
    oracle = new MockResilientOracle();
    oracle.setPrice(TOKEN0, Math.mulDiv(uint256(sqrtP) * 1e8, sqrtP, 1 << 192));
    oracle.setPrice(TOKEN1, 1e8);
    oracle.setPrice(LISUSD, 1e8);

    StableV3DexAdapter adapterImpl = new StableV3DexAdapter(NPM, TOKEN0, TOKEN1, FEE, 1800, TOKEN1, address(oracle));
    adapter = StableV3DexAdapter(
      payable(
        new ERC1967Proxy(
          address(adapterImpl),
          abi.encodeCall(StableV3DexAdapter.initialize, (admin, manager, 10, 10, 10))
        )
      )
    );
    StableV3Provider provImpl = new StableV3Provider(MOOLAH_PROXY, address(adapter));
    provider = StableV3Provider(
      payable(
        new ERC1967Proxy(
          address(provImpl),
          abi.encodeCall(
            StableV3Provider.initialize,
            (admin, manager, bot, address(oracle), TOKEN1, "Stable V3 LP", "sv3LP")
          )
        )
      )
    );
    vm.prank(admin);
    adapter.setProvider(address(provider));
    V3ProviderOracle oImpl = new V3ProviderOracle(address(adapter), address(provider), TOKEN0, TOKEN1);
    providerOracle = V3ProviderOracle(
      payable(
        new ERC1967Proxy(
          address(oImpl),
          abi.encodeCall(V3ProviderOracle.initialize, (admin, manager, address(oracle), 0))
        )
      )
    );

    rateCalc = RateCalculator(
      address(
        new ERC1967Proxy(
          address(new RateCalculator()),
          abi.encodeCall(RateCalculator.initialize, (admin, manager, bot))
        )
      )
    );
    liquidator = BrokerLiquidator(
      payable(
        new ERC1967Proxy(
          address(new BrokerLiquidator(MOOLAH_PROXY)),
          abi.encodeCall(BrokerLiquidator.initialize, (admin, manager, bot))
        )
      )
    );
    pair = new MockOneInch();

    _deployMarket(usdMkt, LISUSD, address(0));
    _deployMarket(bnbMkt, TOKEN1, TOKEN1);

    address[] memory providers = new address[](1);
    providers[0] = address(provider);
    vm.startPrank(manager);
    liquidator.batchSetV3Providers(providers, true);
    liquidator.setPairWhitelist(address(pair), true);
    vm.stopPrank();
  }

  /* ─────────────────────────── upgrade ────────────────────────── */

  /// @dev An upgrade must keep the vault's Moolah and adapter.
  function test_upgradeKeepsImmutables() public {
    address other = address(new StableV3Provider(makeAddr("otherMoolah"), address(adapter)));
    vm.prank(admin);
    vm.expectRevert(V3Provider.ImmutableMismatch.selector);
    provider.upgradeToAndCall(other, "");

    address same = address(new StableV3Provider(MOOLAH_PROXY, address(adapter)));
    vm.prank(admin);
    provider.upgradeToAndCall(same, "");
  }

  /* ─────────────────────── share transfers ────────────────────── */

  /// @dev Besides Moolah, only the broker Moolah registered on a market of this share moves shares.
  function test_onlyRegisteredBrokerMovesShares() public {
    address broker = address(usdMkt.broker);
    address to = makeAddr("to");
    Id id = Id.wrap(usdMkt.id);
    uint256 shares = _deposit(usdMkt, 10 ether, 10 ether) / 2;
    vm.prank(user);
    provider.withdrawShares(usdMkt.params, shares, user, user);

    // not a broker at all
    vm.prank(user);
    vm.expectRevert(V3Provider.OnlyMoolahOrBroker.selector);
    provider.transfer(to, shares);

    // claims the market, but Moolah registered another broker
    vm.mockCall(user, abi.encodeWithSignature("MARKET_ID()"), abi.encode(id));
    vm.prank(user);
    vm.expectRevert(V3Provider.OnlyMoolahOrBroker.selector);
    provider.transfer(to, shares);
    vm.clearMockedCalls();

    // the registered broker can transfer its own balance
    vm.prank(user);
    provider.withdrawShares(usdMkt.params, shares, user, broker);
    vm.prank(broker);
    provider.transfer(to, shares);
    assertEq(provider.balanceOf(to), shares);

    // transferFrom stays Moolah-only, even within an allowance
    vm.prank(to);
    provider.approve(broker, shares);
    vm.prank(broker);
    vm.expectRevert(V3Provider.OnlyMoolah.selector);
    provider.transferFrom(to, broker, shares);

    // registered on a market of another collateral
    vm.mockCall(
      MOOLAH_PROXY,
      abi.encodeCall(moolah.idToMarketParams, (id)),
      abi.encode(MarketParams(LISUSD, TOKEN0, broker, IRM, LLTV))
    );
    vm.prank(broker);
    vm.expectRevert(V3Provider.OnlyMoolahOrBroker.selector);
    provider.transfer(to, shares);
    vm.clearMockedCalls();

    // deregistered in Moolah: the right is gone
    vm.mockCall(MOOLAH_PROXY, abi.encodeCall(moolah.brokers, (id)), abi.encode(address(0)));
    vm.prank(broker);
    vm.expectRevert(V3Provider.OnlyMoolahOrBroker.selector);
    provider.transfer(to, shares);
  }

  /* ───────────────────── liquidateV3Collateral ────────────────── */

  function test_liquidateV3Collateral_seizesAndRedeems() public {
    _openUnhealthyPosition(usdMkt);
    deal(LISUSD, address(liquidator), 1_000 ether);
    uint256 sharesBefore = _borrowShares(usdMkt);
    uint256 collBefore = _collateral(usdMkt);

    vm.prank(bot);
    (uint256 seized, uint256 repaid) = liquidator.liquidateV3Collateral(usdMkt.id, user, 0, sharesBefore / 10, 0, 0);

    assertGt(seized, 0, "seized");
    assertEq(_collateral(usdMkt), collBefore - seized, "collateral seized from the borrower");
    assertLt(_borrowShares(usdMkt), sharesBefore, "debt repaid");
    assertEq(IERC20(LISUSD).balanceOf(address(liquidator)), 1_000 ether - repaid, "repaid from own balance");
    assertEq(provider.balanceOf(address(liquidator)), 0, "shares redeemed");
    assertEq(provider.balanceOf(address(usdMkt.broker)), 0, "broker keeps no shares");
    assertGt(IERC20(TOKEN0).balanceOf(address(liquidator)), 0, "token0 leg");
    assertGt(address(liquidator).balance, 0, "wrapped-native leg arrives as native");
  }

  function test_liquidateV3Collateral_minAmountsEnforced() public {
    _openUnhealthyPosition(usdMkt);
    deal(LISUSD, address(liquidator), 1_000 ether);
    uint256 repayShares = _borrowShares(usdMkt) / 10;

    vm.prank(bot);
    vm.expectRevert();
    liquidator.liquidateV3Collateral(usdMkt.id, user, 0, repayShares, type(uint256).max, 0);
  }

  /* ─────────────────── flashLiquidateV3Collateral ─────────────── */

  /// @dev Both legs are sold for the loan token: token0 by approve + call, the native leg by msg.value.
  function test_flashLiquidateV3Collateral_swapsBothLegs() public {
    _openUnhealthyPosition(usdMkt);
    uint256 sharesBefore = _borrowShares(usdMkt);
    uint256 seize = _collateral(usdMkt) / 10;
    (uint256 min0, uint256 min1) = _mins(seize);
    assertGt(min0, 0, "two-sided position");
    assertGt(min1, 0, "two-sided position");
    uint256 out0 = _usd(TOKEN0, min0);
    uint256 out1 = _usd(TOKEN1, min1);

    vm.prank(bot);
    (uint256 seized, uint256 repaid) = liquidator.flashLiquidateV3Collateral(
      usdMkt.id,
      user,
      seize,
      address(pair),
      address(pair),
      abi.encodeCall(MockOneInch.swap, (TOKEN0, LISUSD, min0, out0)),
      abi.encodeCall(MockOneInch.swap, (BNB_ADDRESS, LISUSD, min1, out1)),
      min0,
      min1
    );

    assertEq(seized, seize);
    assertLt(_borrowShares(usdMkt), sharesBefore, "debt repaid");
    assertEq(provider.balanceOf(address(liquidator)), 0, "shares redeemed");
    assertEq(IERC20(LISUSD).balanceOf(address(liquidator)), out0 + out1 - repaid, "profit stays");
    assertEq(IERC20(TOKEN0).allowance(address(liquidator), address(pair)), 0, "allowance cleared");
  }

  /// @dev Loan token == the wrapped-native leg: that leg is not swapped, it is wrapped back.
  function test_flashLiquidateV3Collateral_wrappedNativeLoan() public {
    _openUnhealthyPosition(bnbMkt);
    uint256 sharesBefore = _borrowShares(bnbMkt);
    uint256 seize = _collateral(bnbMkt) / 10;
    (uint256 min0, uint256 min1) = _mins(seize);
    uint256 out0 = _usd(TOKEN0, min0);

    vm.prank(bot);
    liquidator.flashLiquidateV3Collateral(
      bnbMkt.id,
      user,
      seize,
      address(pair),
      address(0),
      abi.encodeCall(MockOneInch.swap, (TOKEN0, TOKEN1, min0, out0)),
      "",
      min0,
      min1
    );

    assertLt(_borrowShares(bnbMkt), sharesBefore, "debt repaid");
    assertEq(address(liquidator).balance, 0, "native wrapped");
    assertGt(IERC20(TOKEN1).balanceOf(address(liquidator)), 0, "profit in WBNB");
  }

  function test_flashLiquidateV3Collateral_revertsNoProfit() public {
    _openUnhealthyPosition(usdMkt);
    uint256 seize = _collateral(usdMkt) / 10;
    (uint256 min0, uint256 min1) = _mins(seize);

    vm.prank(bot);
    vm.expectRevert(BrokerLiquidator.NoProfit.selector);
    liquidator.flashLiquidateV3Collateral(
      usdMkt.id,
      user,
      seize,
      address(pair),
      address(pair),
      abi.encodeCall(MockOneInch.swap, (TOKEN0, LISUSD, min0, 1)),
      abi.encodeCall(MockOneInch.swap, (BNB_ADDRESS, LISUSD, min1, 1)),
      min0,
      min1
    );
  }

  function test_flashLiquidateV3Collateral_revertsOnUnlistedPairOrProvider() public {
    _openUnhealthyPosition(usdMkt);

    vm.prank(bot);
    vm.expectRevert(BrokerLiquidator.NotWhitelisted.selector);
    liquidator.flashLiquidateV3Collateral(usdMkt.id, user, 1 ether, makeAddr("badPair"), address(0), "", "", 0, 0);

    address[] memory providers = new address[](1);
    providers[0] = address(provider);
    vm.prank(manager);
    liquidator.batchSetV3Providers(providers, false);

    vm.prank(bot);
    vm.expectRevert(BrokerLiquidator.NotWhitelisted.selector);
    liquidator.flashLiquidateV3Collateral(usdMkt.id, user, 1 ether, address(0), address(0), "", "", 0, 0);
    vm.prank(bot);
    vm.expectRevert(BrokerLiquidator.NotWhitelisted.selector);
    liquidator.liquidateV3Collateral(usdMkt.id, user, 1 ether, 0, 0, 0);
  }

  /* ───────────────────── other entry points ───────────────────── */

  /// @dev V3 share markets must use the V3 entry points.
  function test_plainEntriesRejectV3Collateral() public {
    _openUnhealthyPosition(usdMkt);

    vm.prank(bot);
    vm.expectRevert(BrokerLiquidator.SmartCollateralMustUseDedicatedFunction.selector);
    liquidator.liquidate(usdMkt.id, user, 1 ether, 0);
    vm.prank(bot);
    vm.expectRevert(BrokerLiquidator.SmartCollateralMustUseDedicatedFunction.selector);
    liquidator.flashLiquidate(usdMkt.id, user, 1 ether, address(pair), "");

    address keeper = makeAddr("keeper");
    vm.startPrank(manager);
    liquidator.setKeeper(keeper, true);
    vm.expectRevert(BrokerLiquidator.SmartCollateralMustUseDedicatedFunction.selector);
    liquidator.setMarketKeeper(usdMkt.id, keeper, true);
    vm.stopPrank();
  }

  function test_redeemV3Shares() public {
    uint256 shares = _deposit(usdMkt, 10 ether, 10 ether);
    vm.prank(user);
    provider.withdrawShares(usdMkt.params, shares, user, address(liquidator));

    vm.expectRevert();
    liquidator.redeemV3Shares(address(provider), shares, 0, 0);

    vm.prank(bot);
    (uint256 amount0, uint256 amount1) = liquidator.redeemV3Shares(address(provider), shares, 0, 0);
    assertEq(provider.balanceOf(address(liquidator)), 0);
    assertEq(IERC20(TOKEN0).balanceOf(address(liquidator)), amount0);
    assertEq(address(liquidator).balance, amount1);
  }

  /* ─────────────────────────── helpers ────────────────────────── */

  function _deployMarket(Mkt storage m, address loanToken, address brokerWbnb) internal {
    MoolahVault vault = MoolahVault(
      address(
        new ERC1967Proxy(
          address(new MoolahVault(MOOLAH_PROXY, loanToken)),
          abi.encodeWithSelector(MoolahVault.initialize.selector, admin, manager, loanToken, "Vault", "V")
        )
      )
    );
    BrokerInterestRelayer relayer = BrokerInterestRelayer(
      address(
        new ERC1967Proxy(
          address(new BrokerInterestRelayer()),
          abi.encodeWithSelector(
            BrokerInterestRelayer.initialize.selector,
            admin,
            manager,
            MOOLAH_PROXY,
            address(vault),
            loanToken
          )
        )
      )
    );
    // broker.ORACLE = the V3ProviderOracle; the market's oracle is the broker
    m.broker = LendingBroker(
      payable(
        new ERC1967Proxy(
          address(new LendingBroker(MOOLAH_PROXY, brokerWbnb)),
          abi.encodeWithSelector(
            LendingBroker.initialize.selector,
            admin,
            manager,
            bot,
            pauser,
            address(rateCalc),
            10,
            address(relayer),
            address(providerOracle)
          )
        )
      )
    );
    m.params = MarketParams({
      loanToken: loanToken,
      collateralToken: address(provider),
      oracle: address(m.broker),
      irm: IRM,
      lltv: LLTV
    });
    Id id = m.params.id();
    m.id = Id.unwrap(id);
    vm.prank(OPERATOR);
    moolah.createMarket(m.params);

    Id[] memory ids = new Id[](1);
    ids[0] = id;
    address[][] memory accounts = new address[][](1);
    accounts[0] = new address[](1);
    accounts[0][0] = address(m.broker);

    vm.prank(manager);
    m.broker.setMarketId(id);
    vm.startPrank(MOOLAH_MANAGER);
    moolah.setMarketBroker(id, address(m.broker), true);
    moolah.setProvider(id, address(provider), true);
    moolah.batchToggleLiquidationWhitelist(ids, accounts, true);
    vm.stopPrank();
    vm.startPrank(manager);
    rateCalc.registerBroker(address(m.broker), RATE_SCALE + 1, RATE_SCALE + 2);
    relayer.addBroker(address(m.broker));
    m.broker.toggleLiquidationWhitelist(address(liquidator), true);
    liquidator.setMarketToBroker(m.id, address(m.broker), true);
    vm.stopPrank();

    deal(loanToken, address(this), 1_000_000 ether);
    IERC20(loanToken).approve(MOOLAH_PROXY, 1_000_000 ether);
    moolah.supply(m.params, 1_000_000 ether, 0, address(this), "");
  }

  function _deposit(Mkt storage m, uint256 a0, uint256 a1) internal returns (uint256 shares) {
    deal(TOKEN0, user, a0);
    deal(TOKEN1, user, a1);
    vm.startPrank(user);
    IERC20(TOKEN0).approve(address(provider), a0);
    IERC20(TOKEN1).approve(address(provider), a1);
    (shares, , ) = provider.deposit(m.params, a0, a1, 0, 0, 0, user);
    vm.stopPrank();
  }

  /// @dev Borrow 95% of the limit, half fixed-term and half dynamic, then let broker interest push the
  ///      position past the LLTV.
  function _openUnhealthyPosition(Mkt storage m) internal {
    uint256 shares = _deposit(m, 300 ether, 300 ether);
    // loan tokens are priced at $1
    uint256 half = (((shares * providerOracle.peek(address(provider))) / 1e8) * LLTV * 95) / 100 / 1e18 / 2;

    vm.prank(bot);
    m.broker.updateFixedTermAndRate(FixedTermAndRate({ termId: 1, duration: 30 days, apr: 105 * 1e25 }), false);
    vm.startPrank(user);
    m.broker.borrow(half);
    m.broker.borrow(half, 1);
    vm.stopPrank();

    vm.prank(manager);
    rateCalc.setMaxRatePerSecond(address(m.broker), RATE_SCALE + 1e20);
    vm.prank(bot);
    rateCalc.setRatePerSecond(address(m.broker), RATE_SCALE + 1e20);
    skip(20 days);
  }

  function _mins(uint256 shares) internal view returns (uint256 min0, uint256 min1) {
    (uint256 p0, uint256 p1) = provider.previewRedeemUnderlying(shares);
    return ((p0 * 99) / 100, (p1 * 99) / 100);
  }

  /// @dev Oracle value of `amount` of an 18-decimal token, in 18-decimal $1 loan tokens.
  function _usd(address token, uint256 amount) internal view returns (uint256) {
    return (amount * oracle.price(token)) / 1e8;
  }

  function _borrowShares(Mkt storage m) internal view returns (uint256 s) {
    (, s, ) = moolah.position(Id.wrap(m.id), user);
  }

  function _collateral(Mkt storage m) internal view returns (uint256 c) {
    (, , c) = moolah.position(Id.wrap(m.id), user);
  }
}
