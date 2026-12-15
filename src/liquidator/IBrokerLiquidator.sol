pragma solidity 0.8.34;
// import "./Interface.sol";

interface IBrokerLiquidator {
  struct MoolahLiquidateData {
    address collateralToken;
    address loanToken;
    uint256 seized;
    address collateralPair;
    bytes swapCollateralData;
    bool swapCollateral;
    bool swapSmartCollateral; // Below fields are only used for smart collateral liquidation callback
    address smartProvider;
    uint256 minToken0Amt;
    uint256 minToken1Amt;
    address token0Pair;
    address token1Pair;
    bytes swapToken0Data;
    bytes swapToken1Data;
    bool swapV3Collateral; // V3 share collateral: smartProvider is the V3Provider (the collateral token)
  }
  function withdrawERC20(address token, uint256 amount) external;
  function withdrawETH(uint256 amount) external;
  function flashLiquidate(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    address pair,
    bytes calldata swapData
  ) external;

  function liquidate(bytes32 id, address borrower, uint256 seizedAssets, uint256 repaidShares) external;

  function keeperLiquidate(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    uint256 repaidShares,
    uint256 maxRepaidAssets
  ) external returns (uint256, uint256);

  function setKeeper(address keeper, bool status) external;

  function keepers(address keeper) external view returns (bool);

  function setMarketKeeper(bytes32 id, address keeper, bool status) external;

  function marketKeepers(bytes32 id, address keeper) external view returns (bool);

  function liquidateSmartCollateral(
    bytes32 id,
    address borrower,
    address smartProvider,
    uint256 seizedAssets,
    uint256 repaidShares,
    bytes memory payload
  ) external returns (uint256, uint256);

  function flashLiquidateSmartCollateral(
    bytes32 id,
    address borrower,
    address smartProvider,
    uint256 seizedAssets,
    address token0Pair,
    address token1Pair,
    bytes calldata swapToken0Data,
    bytes calldata swapToken1Data,
    bytes memory payload
  ) external returns (uint256, uint256);

  function liquidateV3Collateral(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    uint256 repaidShares,
    uint256 minToken0Amt,
    uint256 minToken1Amt
  ) external returns (uint256, uint256);

  function flashLiquidateV3Collateral(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    address token0Pair,
    address token1Pair,
    bytes calldata swapToken0Data,
    bytes calldata swapToken1Data,
    uint256 minToken0Amt,
    uint256 minToken1Amt
  ) external returns (uint256, uint256);

  function redeemV3Shares(
    address v3Provider,
    uint256 shares,
    uint256 minToken0Amt,
    uint256 minToken1Amt
  ) external returns (uint256, uint256);

  function sellToken(
    address pair,
    address tokenIn,
    address tokenOut,
    uint256 amountIn,
    uint256 amountOutMin,
    bytes calldata swapData
  ) external;

  function sellBNB(
    address pair,
    address tokenOut,
    uint256 amountIn,
    uint256 amountOutMin,
    bytes calldata swapData
  ) external;

  function setTokenWhitelist(address token, bool status) external;

  function setMarketToBroker(bytes32 id, address broker, bool status) external;

  function batchSetMarketToBroker(bytes32[] calldata ids, address[] calldata brokers, bool status) external;

  function setPairWhitelist(address pair, bool status) external;

  function setReflowBlacklist(address token, bool status) external;

  function reflowBlacklist(address token) external view returns (bool);

  function batchSetSmartProviders(address[] calldata providers, bool status) external;

  function smartProviders(address provider) external view returns (bool);

  function batchSetV3Providers(address[] calldata providers, bool status) external;

  function v3Providers(address provider) external view returns (bool);

  function marketIdToBroker(bytes32 id) external view returns (address);

  function brokerToMarketId(address broker) external view returns (bytes32);

  function tokenWhitelist(address token) external view returns (bool);
}
