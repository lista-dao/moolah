// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { DeployBase } from "../DeployBase.sol";

import { MarketParams, Id, IMoolah } from "moolah/interfaces/IMoolah.sol";
import { IOracle, TokenConfig } from "moolah/interfaces/IOracle.sol";
import { MarketParamsLib } from "moolah/libraries/MarketParamsLib.sol";

interface IAggregatorV3 {
  function decimals() external view returns (uint8);
  function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice Moolah oracle for the Atlas OEV mock market: collateral from the Atlas SingleFeed (rescaled to 8 decimals),
///         loan token hard-coded to $1. Same logic as the V1 adaptor 0x21c15E291EBfa6d3172E27B2219Fdc16C8AC29eB.
/// @dev Mock market only: there is no staleness check. Kept out of src/ so it is not mistaken for a production oracle.
contract AtlasOracleAdaptor is IOracle {
  address public immutable COLLATERAL;
  address public immutable LOAN;
  IAggregatorV3 public immutable FEED;
  uint8 public immutable FEED_DECIMALS;

  constructor(address collateral, address loan, address feed) {
    require(collateral != address(0) && loan != address(0) && feed != address(0), "zero address");
    COLLATERAL = collateral;
    LOAN = loan;
    FEED = IAggregatorV3(feed);
    FEED_DECIMALS = IAggregatorV3(feed).decimals();
  }

  function peek(address asset) external view returns (uint256) {
    if (asset == LOAN) return 1e8;
    require(asset == COLLATERAL, "unsupported asset");
    (, int256 answer, , , ) = FEED.latestRoundData();
    require(answer > 0, "invalid price");
    if (FEED_DECIMALS > 8) return uint256(answer) / 10 ** (FEED_DECIMALS - 8);
    return uint256(answer) * 10 ** (8 - FEED_DECIMALS);
  }

  function getTokenConfig(address asset) external view returns (TokenConfig memory) {
    return
      TokenConfig({
        asset: asset,
        oracles: [address(this), address(0), address(0)],
        enableFlagsForOracles: [true, false, false],
        timeDeltaTolerance: 0
      });
  }
}

/// @notice Deploys the adaptor and creates the Atlas OEV V2 mock market (NVDAB / USD1, LLTV 75%) on BSC mainnet.
/// @dev The deployer must hold Moolah's OPERATOR role. An empty whitelist means open to everyone, so MANAGER must set
///      the liquidation whitelist and the market whitelist before any funds are supplied.
contract AtlasOevMarketDeploy is DeployBase {
  using MarketParamsLib for MarketParams;

  IMoolah constant MOOLAH = IMoolah(0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C);
  address constant NVDAB = 0x02Fca66C1D1aFB4E2A7884261eB00F63598a7436;
  address constant USD1 = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
  address constant ATLAS_FEED = 0x3FFed6a313e7E7a000dD6Bcfb664e5Ba6Db1f06F;
  address constant IRM = 0xFe7dAe87Ebb11a7BEB9F534BB23267992d9cDe7c;
  uint256 constant LLTV = 75 * 1e16;

  function run() public {
    require(block.chainid == 56, "BSC mainnet only");
    uint256 deployerPrivateKey = _deployerKey();
    console.log("Deployer: ", vm.addr(deployerPrivateKey));

    vm.startBroadcast(deployerPrivateKey);
    AtlasOracleAdaptor adaptor = new AtlasOracleAdaptor(NVDAB, USD1, ATLAS_FEED);
    MarketParams memory params = MarketParams({
      loanToken: USD1,
      collateralToken: NVDAB,
      oracle: address(adaptor),
      irm: IRM,
      lltv: LLTV
    });
    MOOLAH.createMarket(params);
    vm.stopBroadcast();

    console.log("AtlasOracleAdaptor: ", address(adaptor));
    console.log("market id:");
    console.logBytes32(Id.unwrap(params.id()));
  }
}
