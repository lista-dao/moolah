// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { IIrm } from "moolah/interfaces/IIrm.sol";
import { Id } from "moolah/interfaces/IMoolah.sol";

/// @title IFixedRateIrm
/// @dev Effective cap of a market: max(rateCap, minCap), where an unset rateCap (0) counts as
///      MAX_BORROW_RATE. The floor is clamped to the effective cap when the rate is read.
interface IFixedRateIrm is IIrm {
  /* EVENTS */

  /// @notice Emitted when a borrow rate is set.
  event SetBorrowRate(Id indexed id, int256 newBorrowRate);

  /// @notice Emitted when the minimum cap is updated.
  event MinCapUpdate(uint256 oldMinCap, uint256 newMinCap);

  /// @notice Emitted when the borrow rate cap for a market is updated.
  event BorrowRateCapUpdate(Id indexed id, uint256 oldRateCap, uint256 newRateCap);

  /// @notice Emitted when the borrow rate floor for a market is updated.
  event BorrowRateFloorUpdate(Id indexed id, uint256 oldRateFloor, uint256 newRateFloor);

  /* EXTERNAL */

  /// @notice The address of the Moolah contract.
  function MOOLAH() external view returns (address);

  /// @notice Max settable borrow rate (800%).
  function MAX_BORROW_RATE() external view returns (int256);

  /// @notice Fixed borrow rates.
  function borrowRateStored(Id id) external view returns (int256);

  /// @notice Sets the borrow rate for a market.
  /// @dev A rate can only be set or updated by BOT, within the market's floor and effective cap.
  /// @dev As interest are rounded down in Moolah, for markets with a low total borrow, setting a rate too low could
  /// prevent interest from accruing if interactions are frequent.
  function setBorrowRate(Id id, int256 newBorrowRate) external;

  /// @notice Rate cap for the given market. 0 means unset.
  function rateCap(Id id) external view returns (uint256);

  /// @notice Minimum borrow rate for the given market. 0 means unset.
  function rateFloor(Id id) external view returns (uint256);

  /// @notice Minimum borrow rate cap for all markets.
  function minCap() external view returns (uint256);

  /// @notice Updates the borrow rate cap for a market. BOT only.
  function updateRateCap(Id id, uint256 newRateCap) external;

  /// @notice Updates the borrow rate floor for a market. BOT only.
  function updateRateFloor(Id id, uint256 newRateFloor) external;

  /// @notice Updates the minimum borrow rate cap for all markets. MANAGER only.
  function updateMinCap(uint256 newMinCap) external;

  /// @notice Makes MANAGER the admin of the BOT role. DEFAULT_ADMIN_ROLE only.
  function setBotRoleAdmin() external;
}
