// SPDX-License-Identifier: MIT

pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { PTLinearDiscountMarketOracle } from "../../src/oracle/PTLinearDiscountMarketOracle.sol";
import { ILinearDiscountOracle } from "../../src/oracle/interfaces/ILinearDiscountOracle.sol";
import { TokenConfig } from "../../src/moolah/interfaces/IOracle.sol";
import { OracleMock } from "../../src/moolah/mocks/OracleMock.sol";
import { PTMock, LinearDiscountOracleMock } from "./mocks/LinearDiscountOracleMock.sol";

/// @dev Unit test against a not-yet-matured PT, so the linear discount is exercised over time.
contract PTLinearDiscountMarketOracleTest is Test {
  uint256 constant START = 1_700_000_000;
  uint256 constant DISCOUNT_PER_YEAR = 0.1e18; // 10% per year to maturity
  uint256 constant BASE_PRICE = 600e8;
  uint256 constant LOAN_PRICE = 1e8;

  PTLinearDiscountMarketOracle ptLinearDiscountOracle;
  PTMock pt;
  LinearDiscountOracleMock discountOracle;
  OracleMock multiOracle; // prices both the base token and the loan asset, as in production
  uint256 maturity;

  address baseToken = makeAddr("WBNB");
  address loanAsset = makeAddr("loanAsset");
  address admin = address(0x01);

  function setUp() public {
    vm.warp(START);
    maturity = START + 365 days;

    pt = new PTMock(maturity);
    discountOracle = new LinearDiscountOracleMock(address(pt), DISCOUNT_PER_YEAR);
    multiOracle = new OracleMock();
    multiOracle.setPrice(baseToken, BASE_PRICE);
    multiOracle.setPrice(loanAsset, LOAN_PRICE);

    PTLinearDiscountMarketOracle impl = new PTLinearDiscountMarketOracle();
    ERC1967Proxy proxy_ = new ERC1967Proxy(
      address(impl),
      _initData(address(pt), address(discountOracle), baseToken, address(multiOracle))
    );
    ptLinearDiscountOracle = PTLinearDiscountMarketOracle(address(proxy_));

    assertEq(ptLinearDiscountOracle.asset(), address(pt));
    assertEq(ptLinearDiscountOracle.discountOracle(), address(discountOracle));
    assertEq(ptLinearDiscountOracle.decimals(), 8);
    assertEq(ptLinearDiscountOracle.baseToken(), baseToken);
    assertEq(address(ptLinearDiscountOracle.baseTokenOracle()), address(multiOracle));
    assertEq(ptLinearDiscountOracle.loanAsset(), loanAsset);
    assertEq(address(ptLinearDiscountOracle.loanTokenOracle()), address(multiOracle));
    assertTrue(ptLinearDiscountOracle.hasRole(ptLinearDiscountOracle.DEFAULT_ADMIN_ROLE(), admin));
  }

  function test_peek_pt_discountDecaysLinearlyToMaturity() public {
    // a full year left: 10% below the base price
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 540e8);

    // half a year left: 5% below
    vm.warp(START + 365 days / 2);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 570e8);

    // at maturity: priced at the base token
    vm.warp(maturity);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), BASE_PRICE);

    // past maturity: stays at the base price
    vm.warp(maturity + 30 days);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), BASE_PRICE);
  }

  function test_peek_pt_followsBasePrice() public {
    multiOracle.setPrice(baseToken, 500e8);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 450e8);

    multiOracle.setPrice(baseToken, 0);
    vm.expectRevert("PTLinearDiscountOracle: Invalid pt asset price");
    ptLinearDiscountOracle.peek(address(pt));
  }

  function testFuzz_peek_pt_matchesDiscountOracle(uint256 elapsed, uint256 basePrice) public {
    elapsed = bound(elapsed, 0, 2 * 365 days);
    basePrice = bound(basePrice, 1e8, 1e14);
    vm.warp(START + elapsed);
    multiOracle.setPrice(baseToken, basePrice);

    uint256 timeLeft = maturity > block.timestamp ? maturity - block.timestamp : 0;
    uint256 discount = 1e18 - ILinearDiscountOracle(address(discountOracle)).getDiscount(timeLeft);

    uint256 price = ptLinearDiscountOracle.peek(address(pt));
    assertEq(price, (basePrice * discount) / 1e18);
    assertLe(price, basePrice);
  }

  function test_peek_loan() public {
    assertEq(ptLinearDiscountOracle.peek(loanAsset), LOAN_PRICE);

    multiOracle.setPrice(loanAsset, 0);
    vm.expectRevert("PTLinearDiscountOracle: Invalid loan asset price");
    ptLinearDiscountOracle.peek(loanAsset);
  }

  function test_peek_invalidAsset() public {
    address foo = makeAddr("foo");
    vm.expectRevert("PTLinearDiscountOracle: Invalid asset");
    ptLinearDiscountOracle.peek(foo);
  }

  function test_getTokenConfig() public {
    TokenConfig memory config = ptLinearDiscountOracle.getTokenConfig(address(pt));
    assertEq(config.asset, address(pt));
    assertEq(config.oracles[0], address(ptLinearDiscountOracle));
    assertEq(config.oracles[1], address(0));
    assertEq(config.oracles[2], address(0));
    assertEq(config.enableFlagsForOracles[0], true);
    assertEq(config.enableFlagsForOracles[1], false);
    assertEq(config.enableFlagsForOracles[2], false);
    assertEq(config.timeDeltaTolerance, 0);

    // the loan asset's config is passed through from its oracle unchanged
    TokenConfig memory loanConfig = ptLinearDiscountOracle.getTokenConfig(loanAsset);
    TokenConfig memory expectLoanConfig = multiOracle.getTokenConfig(loanAsset);
    assertEq(loanConfig.asset, expectLoanConfig.asset);
    for (uint256 i = 0; i < 3; i++) {
      assertEq(loanConfig.oracles[i], expectLoanConfig.oracles[i]);
      assertEq(loanConfig.enableFlagsForOracles[i], expectLoanConfig.enableFlagsForOracles[i]);
    }
    assertEq(loanConfig.timeDeltaTolerance, expectLoanConfig.timeDeltaTolerance);

    address foo = makeAddr("foo");
    vm.expectRevert("PTLinearDiscountOracle: Invalid asset");
    ptLinearDiscountOracle.getTokenConfig(foo);
  }

  function test_initialize_validation() public {
    address impl = address(new PTLinearDiscountMarketOracle());

    // discount oracle tracks a different PT
    address otherPt = address(new PTMock(maturity));
    address otherOracle = address(new LinearDiscountOracleMock(otherPt, DISCOUNT_PER_YEAR));
    vm.expectRevert("Asset mismatch");
    new ERC1967Proxy(impl, _initData(address(pt), otherOracle, baseToken, address(multiOracle)));

    // discount oracle must report 18 decimals
    vm.mockCall(
      address(discountOracle),
      abi.encodeWithSelector(ILinearDiscountOracle.decimals.selector),
      abi.encode(uint8(8))
    );
    vm.expectRevert("Invalid discount oracle");
    new ERC1967Proxy(impl, _initData(address(pt), address(discountOracle), baseToken, address(multiOracle)));
    vm.clearMockedCalls();

    // base token must have a price
    address unpriced = makeAddr("unpriced");
    vm.expectRevert("Invalid base token price");
    new ERC1967Proxy(impl, _initData(address(pt), address(discountOracle), unpriced, address(multiOracle)));

    // loan asset must have a price
    multiOracle.setPrice(loanAsset, 0);
    vm.expectRevert("Invalid loan asset price");
    new ERC1967Proxy(impl, _initData(address(pt), address(discountOracle), baseToken, address(multiOracle)));
  }

  function _initData(
    address _asset,
    address _discountOracle,
    address _baseToken,
    address _oracle
  ) internal view returns (bytes memory) {
    return
      abi.encodeWithSelector(
        PTLinearDiscountMarketOracle.initialize.selector,
        admin,
        _asset,
        _discountOracle,
        _baseToken,
        _oracle,
        loanAsset,
        _oracle
      );
  }
}
