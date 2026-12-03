// SPDX-License-Identifier: MIT

pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { PTLinearDiscountOracle } from "../../src/oracle/PTLinearDiscountOracle.sol";
import { ILinearDiscountOracle } from "../../src/oracle/interfaces/ILinearDiscountOracle.sol";
import { TokenConfig } from "../../src/moolah/interfaces/IOracle.sol";
import { OracleMock } from "../../src/moolah/mocks/OracleMock.sol";
import { PTMock, LinearDiscountOracleMock } from "./mocks/LinearDiscountOracleMock.sol";

/// @dev Unit test against a not-yet-matured PT, so the linear discount is exercised over time.
contract PTLinearDiscountOracleTest is Test {
  uint256 constant START = 1_700_000_000;
  uint256 constant DISCOUNT_PER_YEAR = 0.1e18; // 10% per year to maturity
  uint256 constant LOAN_PRICE = 1e8;

  PTLinearDiscountOracle ptLinearDiscountOracle;
  PTMock pt;
  LinearDiscountOracleMock discountOracle;
  OracleMock loanTokenOracle;
  uint256 maturity;

  address loanAsset = makeAddr("loanAsset");
  address admin = address(0x01);

  function setUp() public {
    vm.warp(START);
    maturity = START + 365 days;

    pt = new PTMock(maturity);
    discountOracle = new LinearDiscountOracleMock(address(pt), DISCOUNT_PER_YEAR);
    loanTokenOracle = new OracleMock();
    loanTokenOracle.setPrice(loanAsset, LOAN_PRICE);

    ptLinearDiscountOracle = PTLinearDiscountOracle(_deploy());

    assertEq(ptLinearDiscountOracle.asset(), address(pt));
    assertEq(ptLinearDiscountOracle.discountOracle(), address(discountOracle));
    assertEq(ptLinearDiscountOracle.decimals(), 8);
    assertEq(ptLinearDiscountOracle.loanAsset(), loanAsset);
    assertEq(address(ptLinearDiscountOracle.loanTokenOracle()), address(loanTokenOracle));
    assertTrue(ptLinearDiscountOracle.hasRole(ptLinearDiscountOracle.DEFAULT_ADMIN_ROLE(), admin));
  }

  function test_peek_discountDecaysLinearlyToMaturity() public {
    // a full year left: 10% discount
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 0.9e8);

    // half a year left: 5% discount
    vm.warp(START + 365 days / 2);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 0.95e8);

    // at maturity: no discount
    vm.warp(maturity);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 1e8);

    // past maturity: stays at par
    vm.warp(maturity + 30 days);
    assertEq(ptLinearDiscountOracle.peek(address(pt)), 1e8);
  }

  function testFuzz_peek_matchesDiscountOracle(uint256 elapsed) public {
    elapsed = bound(elapsed, 0, 2 * 365 days);
    vm.warp(START + elapsed);

    uint256 timeLeft = maturity > block.timestamp ? maturity - block.timestamp : 0;
    uint256 expected = (1e18 - ILinearDiscountOracle(address(discountOracle)).getDiscount(timeLeft)) / 1e10;

    uint256 price = ptLinearDiscountOracle.peek(address(pt));
    assertEq(price, expected);
    assertLe(price, 1e8);
  }

  function test_peek_loan() public {
    assertEq(ptLinearDiscountOracle.peek(loanAsset), LOAN_PRICE);

    loanTokenOracle.setPrice(loanAsset, 0);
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
    TokenConfig memory expectLoanConfig = loanTokenOracle.getTokenConfig(loanAsset);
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
    address impl = address(new PTLinearDiscountOracle());

    // discount oracle tracks a different PT
    address otherPt = address(new PTMock(maturity));
    address otherOracle = address(new LinearDiscountOracleMock(otherPt, DISCOUNT_PER_YEAR));
    vm.expectRevert("Asset mismatch");
    new ERC1967Proxy(impl, _initData(otherOracle));

    // discount oracle must report 18 decimals
    vm.mockCall(
      address(discountOracle),
      abi.encodeWithSelector(ILinearDiscountOracle.decimals.selector),
      abi.encode(uint8(8))
    );
    vm.expectRevert("Invalid discount oracle");
    new ERC1967Proxy(impl, _initData(address(discountOracle)));
    vm.clearMockedCalls();

    // loan asset must have a price
    loanTokenOracle.setPrice(loanAsset, 0);
    vm.expectRevert("Invalid loan asset price");
    new ERC1967Proxy(impl, _initData(address(discountOracle)));
  }

  function _deploy() internal returns (address) {
    PTLinearDiscountOracle impl = new PTLinearDiscountOracle();
    return address(new ERC1967Proxy(address(impl), _initData(address(discountOracle))));
  }

  function _initData(address _discountOracle) internal view returns (bytes memory) {
    return
      abi.encodeWithSelector(
        PTLinearDiscountOracle.initialize.selector,
        admin,
        address(pt),
        _discountOracle,
        loanAsset,
        address(loanTokenOracle)
      );
  }
}
