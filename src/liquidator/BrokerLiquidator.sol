// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { AccessControlUpgradeable } from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { PausableUpgradeable } from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/interfaces/IERC20.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { MarketParamsLib } from "moolah/libraries/MarketParamsLib.sol";
import { IBrokerBase } from "../broker/interfaces/IBroker.sol";
import { Id, MarketParams, IMoolah } from "moolah/interfaces/IMoolah.sol";
import { IBrokerLiquidator } from "./IBrokerLiquidator.sol";
import { ISmartProvider } from "../provider/interfaces/IProvider.sol";
import { IV3Provider } from "../provider/interfaces/IV3Provider.sol";
import { IWBNB } from "../provider/interfaces/IWBNB.sol";
import { ILiquidationVault } from "./ILiquidationVault.sol";

/// @dev PausableUpgradeable (OZ v5) keeps its state in an ERC-7201 namespaced slot, so adding it to
///      the live proxy moves no existing storage; the proxy starts unpaused.
contract BrokerLiquidator is UUPSUpgradeable, AccessControlUpgradeable, PausableUpgradeable, IBrokerLiquidator {
  using MarketParamsLib for MarketParams;

  /// @dev Thrown when passing the zero address.
  string internal constant ZERO_ADDRESS = "zero address";
  error NoProfit();
  error OnlyBroker();
  error ExceedAmount();
  error WhitelistSameStatus();
  error NotWhitelisted();
  error SwapFailed();
  error BrokerMarketIdMismatch();
  error SmartCollateralMustUseDedicatedFunction();
  error NotAuthorized();
  error InvalidFundSource();
  error Reentrancy();
  error ExceedMaxRepaid();
  error InsufficientRepayment();
  error ImmutableMismatch();

  address public immutable MOOLAH;
  mapping(address => bool) public tokenWhitelist;
  mapping(address => bool) public pairWhitelist;
  /// @dev market id => broker address
  // zero address means market not whitelisted
  mapping(bytes32 => address) public marketIdToBroker;
  /// @dev broker address => market id
  // then we will know broker is whitelisted or not
  // by checking broker address => marketIdToBroker[market id] == broker address
  mapping(address => bytes32) public brokerToMarketId;
  // @dev smart collateral provider whitelist
  mapping(address => bool) public smartProviders;
  /// @dev repaidAssets from the last onMoolahLiquidate callback. Regular storage, not transient:
  ///      liquidate / flashLiquidate do not clear it.
  uint256 internal _lastRepaidAssets;
  /// @dev Shared liquidation fund pool (LiquidationVault). 0 => legacy behavior. Appended for the
  ///      UUPS upgrade; no existing slot is moved.
  address public fundSource;
  /// @dev Local reentrancy lock. This contract does not inherit ReentrancyGuard; the lock is
  ///      a single appended slot (0/1 = not entered, 2 = entered). Guards the BOT entry points and
  ///      keeperLiquidate.
  uint256 private _reentrancyLock;
  /// @dev Smart-collateral LP tokens. They are never reflowed to the vault (it cannot sell them), and
  ///      liquidate / keeperLiquidate / setMarketKeeper reject markets using them as collateral. An LP
  ///      token must be listed here before its market is registered. Storage appended.
  mapping(address => bool) public reflowBlacklist;
  /// @dev market id => keeper => assigned, for keeperLiquidate. Set by BOT or MANAGER; only effective
  ///      while the keeper is approved in `keepers`. Not cleared when the market is deregistered, so
  ///      assignments apply again if the same id is re-registered. Storage appended.
  mapping(bytes32 => mapping(address => bool)) public marketKeepers;
  /// @dev Approved keepers (MANAGER). Second layer over marketKeepers: BOT can only assign markets to
  ///      addresses listed here, and delisting a keeper disables it on every market at once.
  mapping(address => bool) public keepers;
  /// @dev Set for the duration of a keeperLiquidate call: the address the callback pulls the
  ///      repayment from. Non-zero means the vault (fundSource) and local balance must not be used.
  address private _keeper;
  /// @dev V3Providers the V3 entry points may use. The provider is its own share token; listing one
  ///      also puts it in reflowBlacklist, which keeps marking the token after a delisting. Storage
  ///      appended.
  mapping(address => bool) public v3Providers;
  /// @dev The broker being liquidated, set for the duration of the broker's liquidate call. Only this
  ///      broker may call onMoolahLiquidate. Storage appended.
  address private _activeBroker;

  bytes32 public constant MANAGER = keccak256("MANAGER"); // manager role
  bytes32 public constant BOT = keccak256("BOT"); // bot role
  bytes32 public constant PAUSER = keccak256("PAUSER"); // pauser role
  /// @dev sentinel address representing native BNB
  address public constant BNB_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  event TokenWhitelistChanged(address indexed token, bool added);
  event MarketWhitelistChanged(bytes32 id, address broker, bool added);
  event PairWhitelistChanged(address pair, bool added);
  event SellToken(address pair, address tokenIn, address tokenOut, uint256 amountIn, uint256 amountOutMin);
  event SmartProvidersChanged(address provider, bool added);
  event V3ProvidersChanged(address provider, bool added);
  event FundSourceChanged(address indexed oldFundSource, address indexed newFundSource);
  event FundReflowed(address indexed token, uint256 amount);
  event ReflowBlacklistChanged(address indexed token, bool blacklisted);
  event KeeperChanged(address indexed keeper, bool added);
  event MarketKeeperChanged(bytes32 indexed id, address indexed keeper, bool added);
  event KeeperLiquidated(
    bytes32 indexed id,
    address indexed borrower,
    address indexed keeper,
    uint256 seizedAssets,
    uint256 repaidAssets
  );
  event SmartLiquidation(
    bytes32 indexed id,
    address indexed lpToken,
    address indexed collateralToken,
    uint256 lpAmount,
    uint256 minToken0Amt,
    uint256 minToken1Amt,
    uint256 amount0,
    uint256 amount1
  );

  event V3Liquidation(
    bytes32 indexed id,
    address indexed v3Provider,
    uint256 shares,
    uint256 minToken0Amt,
    uint256 minToken1Amt,
    uint256 amount0,
    uint256 amount1
  );

  /// @custom:oz-upgrades-unsafe-allow constructor
  /// @param moolah The address of the Moolah contract.
  constructor(address moolah) {
    require(moolah != address(0), ZERO_ADDRESS);
    _disableInitializers();
    MOOLAH = moolah;
  }

  /// @dev initializes the contract.
  /// @param admin The address of the admin.
  /// @param manager The address of the manager.
  /// @param bot The address of the bot.
  function initialize(address admin, address manager, address bot) public initializer {
    require(admin != address(0), ZERO_ADDRESS);
    require(manager != address(0), ZERO_ADDRESS);
    require(bot != address(0), ZERO_ADDRESS);
    __AccessControl_init();
    __Pausable_init();
    _grantRole(DEFAULT_ADMIN_ROLE, admin);
    _grantRole(MANAGER, manager);
    _grantRole(BOT, bot);
    _setRoleAdmin(BOT, MANAGER);
  }

  /// @dev Post-upgrade step for the live proxy: make MANAGER the admin of the BOT role so BOT hot-key
  ///      rotation is a MANAGER (multisig) action rather than a DEFAULT_ADMIN one. New deployments
  ///      already set this in initialize; call this via upgradeToAndCall for existing ones.
  function setBotRoleAdmin() external onlyRole(DEFAULT_ADMIN_ROLE) {
    _setRoleAdmin(BOT, MANAGER);
  }

  /// @dev Emergency kill switch (PAUSER). Halts every BOT entry point (liquidations, smart-collateral
  ///      redemption and token sales) and keeperLiquidate. withdraw* and admin setters stay callable.
  ///      Pausing LiquidationVault does not stop keeperLiquidate.
  function pause() external onlyRole(PAUSER) {
    _pause();
  }

  function unpause() external onlyRole(MANAGER) {
    _unpause();
  }

  /// @dev Local reentrancy lock. Guards the BOT entry points and keeperLiquidate; deliberately NOT
  ///      applied to onMoolahLiquidate (legal same-tx re-entry from the broker) or withdraw* (must stay
  ///      callable by the vault's collect* outside the lock).
  modifier nonReentrant() {
    require(_reentrancyLock != 2, Reentrancy());
    _reentrancyLock = 2;
    _;
    _reentrancyLock = 1;
  }

  /// @dev withdraws ERC20 tokens. Gate relaxed for the shared fund pool: MANAGER or fundSource
  ///      (the vault's collectERC20 call). Transfer target stays msg.sender, so the vault collects.
  /// @param token The address of the token.
  /// @param amount The amount to withdraw.
  function withdrawERC20(address token, uint256 amount) external {
    require(hasRole(MANAGER, msg.sender) || msg.sender == fundSource, NotAuthorized());
    SafeTransferLib.safeTransfer(token, msg.sender, amount);
  }
  /// @dev withdraws ETH. Gate relaxed as withdrawERC20.
  /// @param amount The amount to withdraw.
  function withdrawETH(uint256 amount) external {
    require(hasRole(MANAGER, msg.sender) || msg.sender == fundSource, NotAuthorized());
    SafeTransferLib.safeTransferETH(msg.sender, amount);
  }

  /// @dev Sets the shared liquidation fund pool. Allows 0 (grey-scale rollback). A non-zero
  ///      fundSource gains withdraw* pull rights, so it must be a contract that has already registered
  ///      this liquidator.
  /// @param _fundSource The address of the LiquidationVault, or 0 to disable.
  function setFundSource(address _fundSource) external onlyRole(MANAGER) {
    if (_fundSource != address(0)) {
      require(
        _fundSource.code.length > 0 && ILiquidationVault(_fundSource).liquidators(address(this)),
        InvalidFundSource()
      );
    }
    emit FundSourceChanged(fundSource, _fundSource);
    fundSource = _fundSource;
  }

  /// @dev Adds/removes a smart-collateral LP token. Listed tokens are never pushed to the vault (they
  ///      remain here to be redeemed via redeemSmartCollateral) and their markets are rejected by
  ///      liquidate / flashLiquidate / keeperLiquidate / setMarketKeeper.
  function setReflowBlacklist(address token, bool status) external onlyRole(MANAGER) {
    require(token != address(0), ZERO_ADDRESS);
    reflowBlacklist[token] = status;
    emit ReflowBlacklistChanged(token, status);
  }

  /// @dev sets the token whitelist.
  /// @param token The address of the token.
  /// @param status The status of the token.
  function setTokenWhitelist(address token, bool status) external onlyRole(MANAGER) {
    require(tokenWhitelist[token] != status, WhitelistSameStatus());
    tokenWhitelist[token] = status;
    emit TokenWhitelistChanged(token, status);
  }

  /// @dev sets the market whitelist.
  /// @param id The id of the market.
  /// @param broker The address of the broker.
  /// @param status The status of the market.
  function setMarketToBroker(bytes32 id, address broker, bool status) external onlyRole(MANAGER) {
    _setMarketToBroker(id, broker, status);
  }

  /// @dev batch sets the market whitelist.
  /// @param ids The array of market ids.
  /// @param brokers The array of broker addresses.
  /// @param status The status to set for all markets.
  function batchSetMarketToBroker(
    bytes32[] calldata ids,
    address[] calldata brokers,
    bool status
  ) external onlyRole(MANAGER) {
    require(ids.length == brokers.length, "ids and brokers length mismatch");
    for (uint256 i = 0; i < ids.length; i++) {
      bytes32 id = ids[i];
      address broker = brokers[i];
      _setMarketToBroker(id, broker, status);
    }
  }

  function _setMarketToBroker(bytes32 id, address broker, bool status) internal {
    require(IMoolah(MOOLAH).idToMarketParams(Id.wrap(id)).loanToken != address(0), "Invalid market");
    require(Id.unwrap(IBrokerBase(broker).MARKET_ID()) == id, BrokerMarketIdMismatch());
    // add market and broker to whitelist
    if (status) {
      require(marketIdToBroker[id] != broker, WhitelistSameStatus());
      require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
      marketIdToBroker[id] = broker;
      brokerToMarketId[broker] = id;
    } else {
      marketIdToBroker[id] = address(0);
      brokerToMarketId[broker] = bytes32(0);
    }
    emit MarketWhitelistChanged(id, broker, status);
  }

  function _checkBrokerMarketId(address broker, bytes32 id) internal view returns (bool) {
    IMoolah moolah = IMoolah(MOOLAH);
    return moolah.brokers(Id.wrap(id)) == broker;
  }

  /// @dev Approves/removes a keeper (MANAGER). Approval alone grants nothing: the keeper must also be
  ///      assigned to a market via setMarketKeeper. Removal disables the keeper on every market; its
  ///      marketKeepers entries are kept and become effective again if it is re-approved.
  /// @param keeper The address of the keeper.
  /// @param status The status of the keeper.
  function setKeeper(address keeper, bool status) external onlyRole(MANAGER) {
    require(keeper != address(0), ZERO_ADDRESS);
    require(keepers[keeper] != status, WhitelistSameStatus());
    keepers[keeper] = status;
    emit KeeperChanged(keeper, status);
  }

  /// @dev Assigns/unassigns an approved keeper to market `id` (BOT or MANAGER). When adding, the keeper
  ///      must be approved (setKeeper) and the market must pass the same checks as keeperLiquidate.
  ///      Removal is always allowed.
  /// @param id The id of the market.
  /// @param keeper The address of the keeper.
  /// @param status The status of the keeper on this market.
  function setMarketKeeper(bytes32 id, address keeper, bool status) external {
    require(hasRole(BOT, msg.sender) || hasRole(MANAGER, msg.sender), NotAuthorized());
    require(keeper != address(0), ZERO_ADDRESS);
    require(marketKeepers[id][keeper] != status, WhitelistSameStatus());
    if (status) {
      require(keepers[keeper], NotWhitelisted());
      // same market checks as keeperLiquidate
      address broker = marketIdToBroker[id];
      require(broker != address(0), NotWhitelisted());
      require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
      require(
        !_isSmartCollateral(IMoolah(MOOLAH).idToMarketParams(Id.wrap(id)).collateralToken),
        SmartCollateralMustUseDedicatedFunction()
      );
    }
    marketKeepers[id][keeper] = status;
    emit MarketKeeperChanged(id, keeper, status);
  }

  /// @dev sets the pair whitelist.
  /// @param pair The address of the pair.
  /// @param status The status of the pair.
  function setPairWhitelist(address pair, bool status) external onlyRole(MANAGER) {
    require(pair != address(0), ZERO_ADDRESS);
    require(pairWhitelist[pair] != status, WhitelistSameStatus());
    pairWhitelist[pair] = status;
    emit PairWhitelistChanged(pair, status);
  }

  /// @dev sell tokens.
  /// @param pair The address of the pair.
  /// @param tokenIn The address of the input token.
  /// @param tokenOut The address of the output token.
  /// @param amountIn The amount to sell.
  /// @param amountOutMin The minimum amount to receive.
  /// @param swapData The swap data.
  function sellToken(
    address pair,
    address tokenIn,
    address tokenOut,
    uint256 amountIn,
    uint256 amountOutMin,
    bytes calldata swapData
  ) external onlyRole(BOT) whenNotPaused nonReentrant {
    require(tokenWhitelist[tokenIn], NotWhitelisted());
    require(tokenWhitelist[tokenOut], NotWhitelisted());
    require(pairWhitelist[pair], NotWhitelisted());
    require(amountIn > 0, "amountIn zero");

    require(SafeTransferLib.balanceOf(tokenIn, address(this)) >= amountIn, ExceedAmount());

    uint256 beforeTokenIn = SafeTransferLib.balanceOf(tokenIn, address(this));
    uint256 beforeTokenOut = SafeTransferLib.balanceOf(tokenOut, address(this));

    SafeTransferLib.safeApprove(tokenIn, pair, amountIn);
    (bool success, ) = pair.call(swapData);
    require(success, SwapFailed());

    uint256 actualAmountIn = beforeTokenIn - SafeTransferLib.balanceOf(tokenIn, address(this));
    uint256 actualAmountOut = SafeTransferLib.balanceOf(tokenOut, address(this)) - beforeTokenOut;

    require(actualAmountIn <= amountIn, ExceedAmount());
    require(actualAmountOut >= amountOutMin, NoProfit());

    // reset allowance to zero
    SafeTransferLib.safeApprove(tokenIn, pair, 0);

    emit SellToken(pair, tokenIn, tokenOut, actualAmountIn, actualAmountOut);
  }

  /// @dev sell native BNB for a token.
  /// @param pair The address of the pair.
  /// @param tokenOut The address of the output token.
  /// @param amountIn The amount of BNB to sell.
  /// @param amountOutMin The minimum amount to receive.
  /// @param swapData The swap data.
  function sellBNB(
    address pair,
    address tokenOut,
    uint256 amountIn,
    uint256 amountOutMin,
    bytes calldata swapData
  ) external onlyRole(BOT) whenNotPaused nonReentrant {
    require(tokenWhitelist[BNB_ADDRESS], NotWhitelisted());
    require(tokenWhitelist[tokenOut], NotWhitelisted());
    require(pairWhitelist[pair], NotWhitelisted());
    require(amountIn > 0, "amountIn zero");

    require(address(this).balance >= amountIn, ExceedAmount());

    uint256 beforeTokenIn = address(this).balance;
    uint256 beforeTokenOut = SafeTransferLib.balanceOf(tokenOut, address(this));

    (bool success, ) = pair.call{ value: amountIn }(swapData);
    require(success, SwapFailed());

    uint256 actualAmountIn = beforeTokenIn - address(this).balance;
    uint256 actualAmountOut = SafeTransferLib.balanceOf(tokenOut, address(this)) - beforeTokenOut;

    require(actualAmountIn <= amountIn, ExceedAmount());
    require(actualAmountOut >= amountOutMin, NoProfit());

    emit SellToken(pair, BNB_ADDRESS, tokenOut, actualAmountIn, actualAmountOut);
  }

  /// @dev flash liquidates a position.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param seizedAssets The amount of assets to seize.
  /// @param pair The address of the pair.
  /// @param swapCollateralData The swap data to swap collateral to loan token.
  function flashLiquidate(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    address pair,
    bytes calldata swapCollateralData
  ) external onlyRole(BOT) whenNotPaused nonReentrant {
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    require(pairWhitelist[pair], NotWhitelisted());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(!_isSmartCollateral(params.collateralToken), SmartCollateralMustUseDedicatedFunction());
    _brokerLiquidate(
      broker,
      params,
      borrower,
      seizedAssets,
      0,
      abi.encode(
        MoolahLiquidateData(
          params.collateralToken,
          params.loanToken,
          seizedAssets,
          pair,
          swapCollateralData,
          true,
          // --- below fields are only used for smart collateral liquidation callback ---
          false,
          address(0),
          0,
          0,
          address(0),
          address(0),
          "",
          "",
          false
        )
      )
    );
    // reflow the arbitrage profit residue to the vault (no-op when fundSource == 0).
    _reflow(params.loanToken);
    _reflow(params.collateralToken);
  }

  /// @dev liquidates a position.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param seizedAssets The amount of assets to seize.
  /// @param repaidShares The amount of shares to repay.
  function liquidate(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    uint256 repaidShares
  ) external onlyRole(BOT) whenNotPaused nonReentrant {
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(!_isSmartCollateral(params.collateralToken), SmartCollateralMustUseDedicatedFunction());
    _brokerLiquidate(
      broker,
      params,
      borrower,
      seizedAssets,
      repaidShares,
      abi.encode(
        MoolahLiquidateData(
          params.collateralToken,
          params.loanToken,
          seizedAssets,
          address(0),
          "",
          false,
          // --- below fields are only used for smart collateral liquidation callback ---
          false,
          address(0),
          0,
          0,
          address(0),
          address(0),
          "",
          "",
          false
        )
      )
    );
    // reflow leftover balances to the vault (no-op when fundSource == 0).
    _reflow(params.loanToken);
    _reflow(params.collateralToken);
  }

  /// @dev Self-funded liquidation of a fixed-term (broker) market. The caller pays the full repayment
  ///      (principal + interestToBroker) from its own balance and receives the seized collateral; the
  ///      vault (fundSource) and this contract's own balances are never touched. Requires an approved
  ///      keeper assigned to the market; the BOT role is not needed. No size limit is enforced: a
  ///      keeper's exposure is its own balance/allowance. Smart-collateral markets and fee-on-transfer
  ///      loan tokens are not supported.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param seizedAssets The amount of assets to seize.
  /// @param repaidShares The amount of shares to repay.
  /// @param maxRepaidAssets Upper bound on the loan token pulled from the caller.
  /// @return The seized collateral sent to the caller and the loan token pulled from the caller.
  function keeperLiquidate(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    uint256 repaidShares,
    uint256 maxRepaidAssets
  ) external whenNotPaused nonReentrant returns (uint256, uint256) {
    require(keepers[msg.sender] && marketKeepers[id][msg.sender], NotWhitelisted());
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(!_isSmartCollateral(params.collateralToken), SmartCollateralMustUseDedicatedFunction());

    uint256 collBefore = SafeTransferLib.balanceOf(params.collateralToken, address(this));
    _keeper = msg.sender;
    _brokerLiquidate(
      broker,
      params,
      borrower,
      seizedAssets,
      repaidShares,
      abi.encode(
        MoolahLiquidateData(
          params.collateralToken,
          params.loanToken,
          seizedAssets,
          address(0),
          "",
          false,
          false,
          address(0),
          0,
          0,
          address(0),
          address(0),
          "",
          "",
          false
        )
      )
    );
    _keeper = address(0);
    uint256 repaidAssets = _lastRepaidAssets;
    _lastRepaidAssets = 0;
    require(repaidAssets <= maxRepaidAssets, ExceedMaxRepaid());

    uint256 collAmount = SafeTransferLib.balanceOf(params.collateralToken, address(this)) - collBefore;
    require(collAmount > 0, "No collateral seized");
    SafeTransferLib.safeTransfer(params.collateralToken, msg.sender, collAmount);

    emit KeeperLiquidated(id, borrower, msg.sender, collAmount, repaidAssets);
    return (collAmount, repaidAssets);
  }

  /// @dev liquidates a position with smart collateral.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param smartProvider The address of the smart collateral provider.
  /// @param seizedAssets The amount of assets to seize.
  /// @param repaidShares The amount of shares to repay.
  /// @param payload The payload for the liquidation (min amounts for SmartProvider liquidation).
  /// @return The actual seized assets and repaid assets.
  function liquidateSmartCollateral(
    bytes32 id,
    address borrower,
    address smartProvider,
    uint256 seizedAssets,
    uint256 repaidShares,
    bytes memory payload
  ) external onlyRole(BOT) whenNotPaused nonReentrant returns (uint256, uint256) {
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    require(smartProviders[smartProvider], NotWhitelisted());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(ISmartProvider(smartProvider).TOKEN() == params.collateralToken, "Invalid smart provider");
    address lpToken = ISmartProvider(smartProvider).dexLP();

    uint256 collBalanceBefore = IERC20(params.collateralToken).balanceOf(address(this));
    (uint256 minAmount0, uint256 minAmount1) = abi.decode(payload, (uint256, uint256));
    _brokerLiquidate(
      broker,
      params,
      borrower,
      seizedAssets,
      repaidShares,
      abi.encode(
        MoolahLiquidateData(
          params.collateralToken,
          params.loanToken,
          seizedAssets,
          address(0),
          "",
          false,
          // --- below fields are only used for smart collateral liquidation callback ---
          false,
          address(0),
          0,
          0,
          address(0),
          address(0),
          "",
          "",
          false
        )
      )
    );
    uint256 collAmount = IERC20(params.collateralToken).balanceOf(address(this)) - collBalanceBefore;
    // with the vault pull, the pulled funds are transferred out to the broker in the same tx,
    // so the local loan-balance delta no longer equals the repaid amount. Read the value written by
    // the callback (works in both fund-source and legacy modes), then clear it.
    uint256 repaidAssets = _lastRepaidAssets;
    _lastRepaidAssets = 0;
    require(collAmount > 0, "No collateral seized");

    (uint256 amount0, uint256 amount1) = ISmartProvider(smartProvider).redeemLpCollateral(
      collAmount,
      minAmount0,
      minAmount1
    );

    emit SmartLiquidation(id, lpToken, params.collateralToken, collAmount, minAmount0, minAmount1, amount0, amount1);
    // this entry redeemed token0/token1 in the same tx — reflow them plus any loanToken.
    _reflow(params.loanToken);
    _reflow(ISmartProvider(smartProvider).token(0));
    _reflow(ISmartProvider(smartProvider).token(1));
    return (collAmount, repaidAssets);
  }

  /// @dev flash liquidates a position with smart collateral.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param smartProvider The address of the smart collateral provider.
  /// @param seizedAssets The amount of assets to seize.
  /// @param token0Pair The address of the token0 pair.
  /// @param token1Pair The address of the token1 pair.
  /// @param swapToken0Data The swap data for token0 swapping to loan token.
  /// @param swapToken1Data The swap data for token1 swapping to loan token.
  /// @param payload The payload for the liquidation (min amounts for SmartProvider liquidation).
  /// @return The actual seized assets and repaid assets.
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
  ) external onlyRole(BOT) whenNotPaused nonReentrant returns (uint256, uint256) {
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    require(smartProviders[smartProvider], NotWhitelisted());
    require(pairWhitelist[token0Pair], NotWhitelisted());
    require(pairWhitelist[token1Pair], NotWhitelisted());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(ISmartProvider(smartProvider).TOKEN() == params.collateralToken, "Invalid smart provider");
    (uint256 minAmount0, uint256 minAmount1) = abi.decode(payload, (uint256, uint256));

    MoolahLiquidateData memory callback = MoolahLiquidateData(
      params.collateralToken,
      params.loanToken,
      seizedAssets,
      address(0),
      "",
      false,
      true,
      smartProvider,
      minAmount0,
      minAmount1,
      token0Pair,
      token1Pair,
      swapToken0Data,
      swapToken1Data,
      false
    );

    _brokerLiquidate(broker, params, borrower, seizedAssets, 0, abi.encode(callback));
    uint256 repaidAssets = _lastRepaidAssets;
    _lastRepaidAssets = 0;
    // reflow token0/token1/loanToken to the vault (native leg handled by _reflow).
    _reflow(params.loanToken);
    _reflow(ISmartProvider(smartProvider).token(0));
    _reflow(ISmartProvider(smartProvider).token(1));
    return (seizedAssets, repaidAssets);
  }

  /// @dev liquidates a position with V3 share collateral and redeems the seized shares.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param seizedAssets The amount of shares to seize.
  /// @param repaidShares The amount of shares to repay.
  /// @param minToken0Amt The minimum amount of token0 to redeem.
  /// @param minToken1Amt The minimum amount of token1 to redeem.
  /// @return The actual seized shares and repaid assets.
  function liquidateV3Collateral(
    bytes32 id,
    address borrower,
    uint256 seizedAssets,
    uint256 repaidShares,
    uint256 minToken0Amt,
    uint256 minToken1Amt
  ) external onlyRole(BOT) whenNotPaused nonReentrant returns (uint256, uint256) {
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    address v3Provider = params.collateralToken;
    require(v3Providers[v3Provider], NotWhitelisted());

    uint256 collBalanceBefore = IERC20(v3Provider).balanceOf(address(this));
    _brokerLiquidate(
      broker,
      params,
      borrower,
      seizedAssets,
      repaidShares,
      abi.encode(
        MoolahLiquidateData(
          v3Provider,
          params.loanToken,
          seizedAssets,
          address(0),
          "",
          false,
          false,
          address(0),
          0,
          0,
          address(0),
          address(0),
          "",
          "",
          false
        )
      )
    );
    uint256 collAmount = IERC20(v3Provider).balanceOf(address(this)) - collBalanceBefore;
    uint256 repaidAssets = _lastRepaidAssets;
    _lastRepaidAssets = 0;
    require(collAmount > 0, "No collateral seized");

    (uint256 amount0, uint256 amount1) = IV3Provider(v3Provider).redeemShares(
      collAmount,
      minToken0Amt,
      minToken1Amt,
      address(this)
    );

    emit V3Liquidation(id, v3Provider, collAmount, minToken0Amt, minToken1Amt, amount0, amount1);
    _reflowV3Legs(params.loanToken, v3Provider);
    return (collAmount, repaidAssets);
  }

  /// @dev flash liquidates a position with V3 share collateral: redeems the seized shares in the
  ///      callback and swaps the legs to the loan token.
  /// @param id The id of the market.
  /// @param borrower The address of the borrower.
  /// @param seizedAssets The amount of shares to seize.
  /// @param token0Pair The pair for token0; address(0) to skip the swap.
  /// @param token1Pair The pair for token1; address(0) to skip the swap.
  /// @param swapToken0Data The swap data for token0 swapping to loan token.
  /// @param swapToken1Data The swap data for token1 swapping to loan token.
  /// @param minToken0Amt The minimum amount of token0 to redeem; also the msg.value of a native-leg swap.
  /// @param minToken1Amt The minimum amount of token1 to redeem; also the msg.value of a native-leg swap.
  /// @return The seized shares and repaid assets.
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
  ) external onlyRole(BOT) whenNotPaused nonReentrant returns (uint256, uint256) {
    address broker = marketIdToBroker[id];
    require(broker != address(0), NotWhitelisted());
    require(_checkBrokerMarketId(broker, id), BrokerMarketIdMismatch());
    require(token0Pair == address(0) || pairWhitelist[token0Pair], NotWhitelisted());
    require(token1Pair == address(0) || pairWhitelist[token1Pair], NotWhitelisted());
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(v3Providers[params.collateralToken], NotWhitelisted());

    MoolahLiquidateData memory callback = MoolahLiquidateData(
      params.collateralToken,
      params.loanToken,
      seizedAssets,
      address(0),
      "",
      false,
      false,
      params.collateralToken,
      minToken0Amt,
      minToken1Amt,
      token0Pair,
      token1Pair,
      swapToken0Data,
      swapToken1Data,
      true
    );

    _brokerLiquidate(broker, params, borrower, seizedAssets, 0, abi.encode(callback));
    uint256 repaidAssets = _lastRepaidAssets;
    _lastRepaidAssets = 0;
    _reflowV3Legs(params.loanToken, params.collateralToken);
    return (seizedAssets, repaidAssets);
  }

  /// @dev Calls the broker's liquidate with the broker marked active, so its callback is accepted.
  function _brokerLiquidate(
    address broker,
    MarketParams memory params,
    address borrower,
    uint256 seizedAssets,
    uint256 repaidShares,
    bytes memory data
  ) private {
    _activeBroker = broker;
    IBrokerBase(broker).liquidate(params, borrower, seizedAssets, repaidShares, data);
    _activeBroker = address(0);
  }

  /// @dev the function will be called by the the Broker, when Broker's onMoolahLiquidate is called by Moolah.
  /// @param repaidAssets The amount of assets repaid.
  /// @param data The callback data.
  function onMoolahLiquidate(uint256 repaidAssets, bytes calldata data) external {
    // only the broker this contract is liquidating: a registered broker cannot call in on its own
    require(msg.sender == _activeBroker, OnlyBroker());
    bytes32 id = brokerToMarketId[msg.sender];
    require(marketIdToBroker[id] == msg.sender, OnlyBroker());
    MoolahLiquidateData memory arb = abi.decode(data, (MoolahLiquidateData));
    if (arb.swapCollateral) {
      require(!arb.swapSmartCollateral, "only swap collateral or smart collateral");
      uint256 before = SafeTransferLib.balanceOf(arb.loanToken, address(this));

      SafeTransferLib.safeApprove(arb.collateralToken, arb.collateralPair, arb.seized);
      (bool success, ) = arb.collateralPair.call(arb.swapCollateralData);
      require(success, SwapFailed());

      uint256 out = SafeTransferLib.balanceOf(arb.loanToken, address(this)) - before;

      if (out < repaidAssets) revert NoProfit();

      SafeTransferLib.safeApprove(arb.collateralToken, arb.collateralPair, 0);
    } else if (arb.swapSmartCollateral) {
      uint256 before = SafeTransferLib.balanceOf(arb.loanToken, address(this));
      // redeem lp
      (uint256 amount0, uint256 amount1) = ISmartProvider(arb.smartProvider).redeemLpCollateral(
        arb.seized,
        arb.minToken0Amt,
        arb.minToken1Amt
      );

      address token0 = ISmartProvider(arb.smartProvider).token(0);
      address token1 = ISmartProvider(arb.smartProvider).token(1);

      // swap token0 and token1 to loanToken if needed
      if (amount0 > 0 && token0 != arb.loanToken) {
        if (token0 != BNB_ADDRESS) SafeTransferLib.safeApprove(token0, arb.token0Pair, amount0);
        uint256 _value = token0 == BNB_ADDRESS ? arb.minToken0Amt : 0;
        (bool success, ) = arb.token0Pair.call{ value: _value }(arb.swapToken0Data);
        require(success, SwapFailed());
      }

      if (amount1 > 0 && token1 != arb.loanToken) {
        if (token1 != BNB_ADDRESS) SafeTransferLib.safeApprove(token1, arb.token1Pair, amount1);
        uint256 _value = token1 == BNB_ADDRESS ? arb.minToken1Amt : 0;
        (bool success, ) = arb.token1Pair.call{ value: _value }(arb.swapToken1Data);
        require(success, SwapFailed());
      }
      uint256 out = SafeTransferLib.balanceOf(arb.loanToken, address(this)) - before;

      if (out < repaidAssets) revert NoProfit();
      if (token0 != BNB_ADDRESS) SafeTransferLib.safeApprove(token0, arb.token0Pair, 0);
      if (token1 != BNB_ADDRESS) SafeTransferLib.safeApprove(token1, arb.token1Pair, 0);
    } else if (arb.swapV3Collateral) {
      _swapV3Collateral(id, arb, repaidAssets);
    } else if (_keeper != address(0)) {
      // self-funded path: the caller of keeperLiquidate pays the whole amount. Neither the local
      // balance nor the vault is used; revert if less than repaidAssets arrives (fee-on-transfer).
      uint256 before = SafeTransferLib.balanceOf(arb.loanToken, address(this));
      SafeTransferLib.safeTransferFrom(arb.loanToken, _keeper, address(this), repaidAssets);
      require(
        SafeTransferLib.balanceOf(arb.loanToken, address(this)) - before >= repaidAssets,
        InsufficientRepayment()
      );
    } else if (fundSource != address(0)) {
      // normal pre-funded path. Pull the exact shortfall from the vault. `repaidAssets` already
      // includes interestToBroker (the broker sums it before invoking this callback), so it is the
      // full amount the broker will transferFrom afterward. Local balance is consumed first.
      uint256 bal = SafeTransferLib.balanceOf(arb.loanToken, address(this));
      if (bal < repaidAssets) {
        ILiquidationVault(fundSource).provideFund(arb.loanToken, repaidAssets - bal);
      }
    }

    _lastRepaidAssets = repaidAssets;
    SafeTransferLib.safeApprove(arb.loanToken, msg.sender, repaidAssets);
  }

  /// @dev redeems smart collateral LP tokens.
  /// @param smartProvider The address of the smart collateral provider.
  /// @param lpAmount The amount of LP collateral tokens to redeem.
  /// @notice Redeems LP collateral that is already held by this contract (seized during a prior liquidation step).
  ///         The SmartProvider burns LP tokens from msg.sender (this contract), so the LP must already be in custody.
  /// @param minToken0Amt The minimum amount of token0 to receive.
  /// @param minToken1Amt The minimum amount of token1 to receive.
  /// @return The amount of token0 and token1 redeemed.
  function redeemSmartCollateral(
    address smartProvider,
    uint256 lpAmount,
    uint256 minToken0Amt,
    uint256 minToken1Amt
  ) external onlyRole(BOT) whenNotPaused nonReentrant returns (uint256, uint256) {
    require(smartProviders[smartProvider], NotWhitelisted());
    (uint256 amount0, uint256 amount1) = ISmartProvider(smartProvider).redeemLpCollateral(
      lpAmount,
      minToken0Amt,
      minToken1Amt
    );
    // reflow redeemed token0/token1 to the vault (native leg handled by _reflow).
    _reflow(ISmartProvider(smartProvider).token(0));
    _reflow(ISmartProvider(smartProvider).token(1));
    return (amount0, amount1);
  }

  /// @dev sets the smart collateral providers.
  /// @param providers The array of smart collateral providers.
  /// @param status The status of the providers.
  function batchSetSmartProviders(address[] calldata providers, bool status) external onlyRole(MANAGER) {
    for (uint256 i = 0; i < providers.length; i++) {
      address provider = providers[i];
      require(provider != address(0), ZERO_ADDRESS);
      smartProviders[provider] = status;
      emit SmartProvidersChanged(provider, status);
    }
  }

  /// @dev redeems V3 shares held by this contract.
  /// @param v3Provider The address of the V3Provider.
  /// @param shares The amount of shares to redeem.
  /// @param minToken0Amt The minimum amount of token0 to receive.
  /// @param minToken1Amt The minimum amount of token1 to receive.
  /// @return The amount of token0 and token1 redeemed.
  function redeemV3Shares(
    address v3Provider,
    uint256 shares,
    uint256 minToken0Amt,
    uint256 minToken1Amt
  ) external onlyRole(BOT) whenNotPaused nonReentrant returns (uint256, uint256) {
    require(v3Providers[v3Provider], NotWhitelisted());
    (uint256 amount0, uint256 amount1) = IV3Provider(v3Provider).redeemShares(
      shares,
      minToken0Amt,
      minToken1Amt,
      address(this)
    );
    _reflowV3Legs(address(0), v3Provider);
    return (amount0, amount1);
  }

  /// @dev sets the V3 providers. Listing also reflow-blacklists the share. Delisting is a kill switch:
  ///      it only closes the V3 entry points, so the share's markets cannot be liquidated here until
  ///      it is listed again. The share stays in reflowBlacklist (clear it with setReflowBlacklist),
  ///      so the plain entry points keep rejecting its markets.
  /// @param providers The array of V3Providers.
  /// @param status The status of the providers.
  function batchSetV3Providers(address[] calldata providers, bool status) external onlyRole(MANAGER) {
    for (uint256 i = 0; i < providers.length; i++) {
      address provider = providers[i];
      require(provider != address(0), ZERO_ADDRESS);
      v3Providers[provider] = status;
      emit V3ProvidersChanged(provider, status);
      if (status && !reflowBlacklist[provider]) {
        reflowBlacklist[provider] = true;
        emit ReflowBlacklistChanged(provider, true);
      }
    }
  }

  /// @dev Flash callback for V3 share collateral: redeem the seized shares, then swap each leg to the
  ///      loan token. The provider pays its wrapped-native leg as the native coin.
  function _swapV3Collateral(bytes32 id, MoolahLiquidateData memory arb, uint256 repaidAssets) private {
    address v3Provider = arb.smartProvider;
    // nothing is taken on the broker's word: the provider and loan token are its market's, the pairs
    // are whitelisted
    MarketParams memory params = IMoolah(MOOLAH).idToMarketParams(Id.wrap(id));
    require(
      v3Providers[v3Provider] &&
        v3Provider == params.collateralToken &&
        arb.loanToken == params.loanToken &&
        (arb.token0Pair == address(0) || pairWhitelist[arb.token0Pair]) &&
        (arb.token1Pair == address(0) || pairWhitelist[arb.token1Pair]),
      NotWhitelisted()
    );
    address token0 = IV3Provider(v3Provider).TOKEN0();
    address token1 = IV3Provider(v3Provider).TOKEN1();
    address wrappedNative = IV3Provider(v3Provider).WRAPPED_NATIVE();

    uint256 before = SafeTransferLib.balanceOf(arb.loanToken, address(this));
    if (arb.loanToken == wrappedNative) before += address(this).balance;

    (uint256 amount0, uint256 amount1) = IV3Provider(v3Provider).redeemShares(
      arb.seized,
      arb.minToken0Amt,
      arb.minToken1Amt,
      address(this)
    );
    emit V3Liquidation(id, v3Provider, arb.seized, arb.minToken0Amt, arb.minToken1Amt, amount0, amount1);

    if (arb.token0Pair != address(0) && amount0 > 0 && token0 != arb.loanToken) {
      _swapV3Leg(token0 == wrappedNative, arb.token0Pair, token0, amount0, arb.minToken0Amt, arb.swapToken0Data);
    }
    if (arb.token1Pair != address(0) && amount1 > 0 && token1 != arb.loanToken) {
      _swapV3Leg(token1 == wrappedNative, arb.token1Pair, token1, amount1, arb.minToken1Amt, arb.swapToken1Data);
    }

    // a wrapped-native loan leg arrives as native: wrap it so the broker can pull it
    if (arb.loanToken == wrappedNative && address(this).balance > 0) {
      IWBNB(wrappedNative).deposit{ value: address(this).balance }();
    }

    uint256 out = SafeTransferLib.balanceOf(arb.loanToken, address(this)) - before;
    if (out < repaidAssets) revert NoProfit();
  }

  /// @dev A native leg is sold with msg.value = `nativeValue` (the amount swapData was built for).
  function _swapV3Leg(
    bool isNativeLeg,
    address pair,
    address token,
    uint256 amount,
    uint256 nativeValue,
    bytes memory swapData
  ) private {
    if (isNativeLeg) {
      (bool success, ) = pair.call{ value: nativeValue }(swapData);
      require(success, SwapFailed());
    } else {
      SafeTransferLib.safeApprove(token, pair, amount);
      (bool success, ) = pair.call(swapData);
      require(success, SwapFailed());
      SafeTransferLib.safeApprove(token, pair, 0);
    }
  }

  /// @dev Reflow the loan token (if any), both V3 legs and native to the vault.
  function _reflowV3Legs(address loanToken, address v3Provider) private {
    if (loanToken != address(0)) _reflow(loanToken);
    _reflow(IV3Provider(v3Provider).TOKEN0());
    _reflow(IV3Provider(v3Provider).TOKEN1());
    _reflow(BNB_ADDRESS);
  }

  /// @dev Whether a collateral token is a smart-collateral LP or a V3 share. Reads the whitelists
  ///      instead of probing the token: a probe burns 63/64 of the gas on tokens whose fallback writes
  ///      state (e.g. WBNB).
  function _isSmartCollateral(address collateralToken) internal view returns (bool) {
    return reflowBlacklist[collateralToken] || v3Providers[collateralToken];
  }

  /// @dev Reflow (push) the full balance of `token` to the vault. No-op when fundSource is unset or
  ///      the balance is zero. `token == BNB_ADDRESS` reflows native BNB via safeTransferETH.
  function _reflow(address token) private {
    address _fundSource = fundSource;
    if (_fundSource == address(0)) return;
    // Never push blacklisted tokens (smart-collateral LP) to the vault — it cannot sell them. They
    // stay here as a process holding, recoverable via redeemSmartCollateral.
    if (reflowBlacklist[token] || v3Providers[token]) return;
    if (token == BNB_ADDRESS) {
      uint256 bal = address(this).balance;
      if (bal > 0) {
        SafeTransferLib.safeTransferETH(_fundSource, bal);
        emit FundReflowed(token, bal);
      }
    } else {
      uint256 bal = SafeTransferLib.balanceOf(token, address(this));
      if (bal > 0) {
        SafeTransferLib.safeTransfer(token, _fundSource, bal);
        emit FundReflowed(token, bal);
      }
    }
  }

  /// @dev A new implementation must keep this proxy's Moolah.
  function _authorizeUpgrade(address newImplementation) internal override onlyRole(DEFAULT_ADMIN_ROLE) {
    require(BrokerLiquidator(payable(newImplementation)).MOOLAH() == MOOLAH, ImmutableMismatch());
  }

  /// @dev allows the contract to receive native BNB, e.g. when redeeming slisBNB/BNB LP.
  receive() external payable {}
}
