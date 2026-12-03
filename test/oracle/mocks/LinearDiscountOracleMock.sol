// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { ILinearDiscountOracle } from "../../../src/oracle/interfaces/ILinearDiscountOracle.sol";

interface IPTExpiry {
  function expiry() external view returns (uint256);
}

/// @dev Minimal PT token: the discount oracle only needs its maturity.
contract PTMock is IPTExpiry {
  uint256 public immutable expiry;

  constructor(uint256 _expiry) {
    expiry = _expiry;
  }
}

/// @dev Mirrors Pendle's linear discount oracle (the feed the PT oracles read in production):
///      discount = timeLeft * baseDiscountPerYear / 365 days, answer = 1e18 - discount,
///      and the discount reaches zero at maturity.
contract LinearDiscountOracleMock is ILinearDiscountOracle {
  uint256 private constant ONE = 1e18;
  uint256 private constant SECONDS_PER_YEAR = 365 days;

  address public immutable PT;
  uint256 public immutable maturity;
  uint256 public immutable baseDiscountPerYear;

  constructor(address _pt, uint256 _baseDiscountPerYear) {
    require(_baseDiscountPerYear <= ONE, "invalid discount");
    PT = _pt;
    maturity = IPTExpiry(_pt).expiry();
    baseDiscountPerYear = _baseDiscountPerYear;
  }

  function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
    uint256 timeLeft = maturity > block.timestamp ? maturity - block.timestamp : 0;
    uint256 discount = getDiscount(timeLeft);
    require(discount <= ONE, "discount overflow");
    return (0, int256(ONE - discount), 0, 0, 0);
  }

  function decimals() external pure returns (uint8) {
    return 18;
  }

  function getDiscount(uint256 timeLeft) public view returns (uint256) {
    return (timeLeft * baseDiscountPerYear) / SECONDS_PER_YEAR;
  }
}
