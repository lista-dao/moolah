// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { MarketParams, Id, IMoolah } from "moolah/interfaces/IMoolah.sol";
import { MarketParamsLib } from "moolah/libraries/MarketParamsLib.sol";
import { WAD } from "moolah/libraries/MathLib.sol";
import { IProvider } from "../../provider/interfaces/IProvider.sol";
import { IV3Provider } from "../../provider/interfaces/IV3Provider.sol";
import { IV3ProviderOracle } from "../../provider/interfaces/IV3ProviderOracle.sol";
import { IV3DexAdapter } from "../../provider/interfaces/IV3DexAdapter.sol";
import { IV3Liquidator } from "../../liquidator/IV3Liquidator.sol";
import { IBrokerLiquidator } from "../../liquidator/IBrokerLiquidator.sol";
import { ILiquidationVault } from "../../liquidator/ILiquidationVault.sol";

/// @dev `params.collateralToken` is the V3Provider share, `params.oracle` its V3ProviderOracle.
struct V3MarketParams {
  MarketParams params;
  address[] extraLiquidators;
  address[] supplyWhitelist;
}

/// @dev Getters the V3 share and its oracle expose beyond their declared interfaces.
interface IV3Binding {
  function MOOLAH() external view returns (address);

  function resilientOracle() external view returns (address);
}

/// @dev A fixed-term market's oracle is its broker; this is the oracle the broker prices with.
interface IBrokerOracle {
  function ORACLE() external view returns (address);
}

/// @dev The shared fund pool a liquidator draws from and reflows into, if any.
interface IFunded {
  function fundSource() external view returns (address);
}

/// @dev The factory's constructor-set dependencies.
interface IFactoryImmutables {
  function moolah() external view returns (address);

  function liquidator() external view returns (address);

  function revenueDistributor() external view returns (address);

  function buyBack() external view returns (address);

  function autoBuyBack() external view returns (address);

  function publicLiquidator() external view returns (address);

  function WBNB() external view returns (address);

  function sliBNB() external view returns (address);

  function BNBProvider() external view returns (address);

  function slisBNBProvider() external view returns (address);
}

/**
 * @title V3MarketLib
 * @notice MarketFactory's V3 LP share market wiring, kept out of the factory for EIP-170. Linked and
 *         DELEGATECALLed, so every call runs as the factory and writes the factory's storage.
 */
library V3MarketLib {
  using MarketParamsLib for MarketParams;

  address private constant BNB_ADDRESS = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

  struct Deps {
    IMoolah moolah;
    address liquidator;
    address publicLiquidator;
    address brokerLiquidator;
    ILiquidationVault liquidationVault;
    IV3Liquidator v3Liquidator;
  }

  error V3LiquidatorNotSet();
  error InvalidV3Liquidator();
  error InvalidV3Share();
  error InvalidV3Oracle();
  error V3DepositUnguarded();
  error InvalidLiquidator();
  error V3ShareMarket();
  error InvalidLltv();
  error InvalidBrokerLiquidator();
  error ImmutableMismatch();

  event V3ProviderRegistered(address indexed share, address indexed oracle);

  /// @dev The V3-specific part of a V3 market: pin, per-provider wiring, the market, its provider, its
  ///      liquidation whitelist and the V3Liquidator side. The factory adds the loan-token wiring.
  function createV3Market(
    mapping(address => address) storage v3OracleOf,
    Deps memory d,
    V3MarketParams calldata m
  ) external returns (Id id) {
    require(m.params.lltv < WAD, InvalidLltv());
    IV3Liquidator v3Liq = d.v3Liquidator;
    require(address(v3Liq) != address(0), V3LiquidatorNotSet());
    // reflow into the factory's vault (or nowhere), and draw from it only if registered there
    address fund = v3Liq.fundSource();
    require(
      fund == address(0) || (fund == address(d.liquidationVault) && d.liquidationVault.liquidators(address(v3Liq))),
      InvalidV3Liquidator()
    );

    address share = m.params.collateralToken;
    _pin(v3OracleOf, address(d.moolah), share, m.params.oracle);
    // set on every market, like a smart provider: a replacement liquidator or vault gets wired, and a
    // switch MANAGER turned off is turned back on
    _wireProvider(d, share);
    // deposits open with the market: require the seed or the deposit whitelist first
    require(IERC20(share).totalSupply() > 0 || IV3Provider(share).depositWhitelistEnabled(), V3DepositUnguarded());

    MarketParams memory param = m.params;
    id = param.id();
    d.moolah.createMarket(param);
    // the share is its own provider
    d.moolah.setProvider(id, share, true);

    // liquidation whitelist: V3Liquidator plus extras; the generic liquidators cannot move the share
    address[] calldata extras = m.extraLiquidators;
    address[][] memory whitelist = new address[][](1);
    whitelist[0] = new address[](extras.length + 1);
    whitelist[0][0] = address(v3Liq);
    for (uint256 i = 0; i < extras.length; i++) {
      address extra = extras[i];
      require(
        extra != address(0) &&
          extra != d.liquidator &&
          extra != d.publicLiquidator &&
          extra != d.brokerLiquidator &&
          extra != address(v3Liq),
        InvalidLiquidator()
      );
      whitelist[0][i + 1] = extra;
    }
    Id[] memory ids = new Id[](1);
    ids[0] = id;
    d.moolah.batchToggleLiquidationWhitelist(ids, whitelist, true);
    v3Liq.setMarketWhitelist(Id.unwrap(id), true);
    // the share itself is never whitelisted
    _whitelist(d, param.loanToken, false);
  }

  /// @dev The V3-specific part of a fixed-term market. A market is a V3 share market when its broker
  ///      prices with a V3ProviderOracle of the collateral: pin, preconditions and the BrokerLiquidator
  ///      wiring happen here, and the factory registers the provider. Any other market returns false.
  ///      The share lets the broker move seized collateral once the factory calls setMarketBroker.
  function wireV3FixedTerm(
    mapping(address => address) storage v3OracleOf,
    Deps memory d,
    address share,
    address broker
  ) external returns (bool) {
    // the market's oracle is the broker, so the broker's own oracle decides how the share is priced
    address oracle = _probe(broker, IBrokerOracle.ORACLE.selector);
    if (oracle == address(0) || _probe(oracle, IV3ProviderOracle.PROVIDER_SHARE.selector) != share) {
      // a registered share cannot be listed behind another oracle
      require(v3OracleOf[share] == address(0), V3ShareMarket());
      return false;
    }
    _pin(v3OracleOf, address(d.moolah), share, oracle);
    require(IERC20(share).totalSupply() > 0 || IV3Provider(share).depositWhitelistEnabled(), V3DepositUnguarded());
    // reflow into the factory's vault (or nowhere), and draw from it only if registered there
    IBrokerLiquidator brokerLiq = IBrokerLiquidator(d.brokerLiquidator);
    address fund = IFunded(address(brokerLiq)).fundSource();
    require(
      fund == address(0) || (fund == address(d.liquidationVault) && d.liquidationVault.liquidators(address(brokerLiq))),
      InvalidBrokerLiquidator()
    );

    if (!d.moolah.flashLoanTokenBlacklist(share)) {
      d.moolah.setFlashLoanTokenBlacklist(share, true);
    }
    // marks the share on the BrokerLiquidator: V3 entry points only, never reflowed
    if (!brokerLiq.v3Providers(share)) {
      address[] memory providers = new address[](1);
      providers[0] = share;
      brokerLiq.batchSetV3Providers(providers, true);
    }
    address token0 = IV3Provider(share).TOKEN0();
    address token1 = IV3Provider(share).TOKEN1();
    address wrappedNative = IV3Provider(share).WRAPPED_NATIVE();
    _whitelistBrokerLeg(brokerLiq, d.liquidationVault, token0);
    _whitelistBrokerLeg(brokerLiq, d.liquidationVault, token1);
    if (token0 == wrappedNative || token1 == wrappedNative) {
      _whitelistBrokerLeg(brokerLiq, d.liquidationVault, BNB_ADDRESS);
    }
    return true;
  }

  /// @dev An upgrade must keep every immutable of the factory. address(this) is the factory proxy,
  ///      still on its current implementation.
  function requireSameImmutables(address newImplementation) external view {
    IFactoryImmutables current = IFactoryImmutables(address(this));
    IFactoryImmutables next = IFactoryImmutables(newImplementation);
    require(
      next.moolah() == current.moolah() &&
        next.liquidator() == current.liquidator() &&
        next.revenueDistributor() == current.revenueDistributor() &&
        next.buyBack() == current.buyBack() &&
        next.autoBuyBack() == current.autoBuyBack() &&
        next.publicLiquidator() == current.publicLiquidator() &&
        next.WBNB() == current.WBNB() &&
        next.sliBNB() == current.sliBNB() &&
        next.BNBProvider() == current.BNBProvider() &&
        next.slisBNBProvider() == current.slisBNBProvider(),
      ImmutableMismatch()
    );
  }

  /// @dev Bind share, adapter and oracle. Any oracle proxy can claim a share, so the oracle
  ///      must also use the share's own adapter and resilient oracle.
  function validate(address moolah, address share, address oracle) public view {
    require(
      IProvider(share).TOKEN() == share &&
        IV3Binding(share).MOOLAH() == moolah &&
        IV3DexAdapter(IV3Provider(share).ADAPTER()).provider() == share,
      InvalidV3Share()
    );
    require(
      IV3ProviderOracle(oracle).PROVIDER_SHARE() == share &&
        IV3ProviderOracle(oracle).ADAPTER() == IV3Provider(share).ADAPTER() &&
        IV3Binding(oracle).resilientOracle() == IV3Provider(share).resilientOracle(),
      InvalidV3Oracle()
    );
  }

  /// @dev Read an address getter that `target` may not implement; address(0) when it does not.
  function _probe(address target, bytes4 selector) private view returns (address) {
    (bool ok, bytes memory ret) = target.staticcall(abi.encodeWithSelector(selector));
    return ok && ret.length == 32 ? abi.decode(ret, (address)) : address(0);
  }

  /// @dev A share's first market pins its oracle; later markets must use the pinned one.
  function _pin(mapping(address => address) storage v3OracleOf, address moolah, address share, address oracle) private {
    address pinned = v3OracleOf[share];
    if (pinned == address(0)) {
      validate(moolah, share, oracle);
      v3OracleOf[share] = oracle;
      emit V3ProviderRegistered(share, oracle);
    } else {
      require(oracle == pinned, InvalidV3Oracle());
    }
  }

  /// @dev Per-provider switches: flash-loan blacklist, V3Liquidator provider whitelist and reflow blacklist,
  ///      and the legs.
  function _wireProvider(Deps memory d, address share) private {
    if (!d.moolah.flashLoanTokenBlacklist(share)) {
      d.moolah.setFlashLoanTokenBlacklist(share, true);
    }
    if (!d.v3Liquidator.v3Providers(share)) {
      d.v3Liquidator.setV3ProviderWhitelist(share, true);
    }
    // the share never leaves the V3Liquidator; it is redeemed there
    if (!d.v3Liquidator.reflowBlacklist(share)) {
      d.v3Liquidator.setReflowBlacklist(share, true);
    }
    // redeemed legs are sold by the V3Liquidator or reflowed to the vault; the wrapped-native leg exits as native
    address token0 = IV3Provider(share).TOKEN0();
    address token1 = IV3Provider(share).TOKEN1();
    address wrappedNative = IV3Provider(share).WRAPPED_NATIVE();
    _whitelist(d, token0, true);
    _whitelist(d, token1, true);
    if (token0 == wrappedNative || token1 == wrappedNative) {
      _whitelist(d, BNB_ADDRESS, true);
    }
  }

  /// @dev Whitelist `token` on the V3Liquidator and, when `includeVault`, the LiquidationVault. Both setters
  ///      reject a no-op, so read first.
  function _whitelist(Deps memory d, address token, bool includeVault) private {
    if (!d.v3Liquidator.tokenWhitelist(token)) {
      d.v3Liquidator.setTokenWhitelist(token, true);
    }
    if (includeVault && address(d.liquidationVault) != address(0) && !d.liquidationVault.tokenWhitelist(token)) {
      d.liquidationVault.setTokenWhitelist(token, true);
    }
  }

  /// @dev Redeemed legs are sold by the BrokerLiquidator or reflowed to the vault.
  function _whitelistBrokerLeg(IBrokerLiquidator brokerLiq, ILiquidationVault vault, address token) private {
    if (!brokerLiq.tokenWhitelist(token)) {
      brokerLiq.setTokenWhitelist(token, true);
    }
    if (address(vault) != address(0) && !vault.tokenWhitelist(token)) {
      vault.setTokenWhitelist(token, true);
    }
  }
}
