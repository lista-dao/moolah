// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

/// @title ErrorsLib
/// @author Lista DAO
/// @notice Errors used by the interest rate models.
library ErrorsLib {
  /// @dev Thrown when the new implementation is bound to a different Moolah contract.
  error MoolahMismatch();

  /// @dev Thrown when passing the zero address.
  string internal constant ZERO_ADDRESS = "zero address";

  /// @dev Thrown when the caller is not Moolah.
  string internal constant NOT_MOOLAH = "not Moolah";

  /// @notice Thrown when the caller is not the admin.
  string internal constant NOT_ADMIN = "not admin";
}
