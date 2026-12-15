// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { DeployBase } from "../../DeployBase.sol";

/// @notice Live proxies touched by the V3 fixed-term release, per chain, and the on-chain immutable
///         comparison shared by the deploy and the proposal scripts. No constructor argument is taken
///         from this file: every immutable is read from the proxy it belongs to.
abstract contract V3FixedTermTargets is DeployBase {
  struct Provider {
    address proxy;
    bool slisBNB; // SlisBNBV3Provider, otherwise StableV3Provider
  }

  /// @dev A live share the factory has not registered, and the oracle its markets use.
  struct OracleBackfill {
    address share;
    address oracle;
  }

  struct Targets {
    address timelock; // DEFAULT_ADMIN of every proxy below
    address proposer; // Safe holding PROPOSER and EXECUTOR on the timelock
    address manager; // receives MANAGER on MarketFactory
    address hub; // EmergencySwitchHub that unpauses the factory, if any
    address marketFactory;
    address publicLiquidator;
    address brokerLiquidator; // address(0) when the chain has none
    address v3Liquidator; // address(0) when the chain has none
    Provider[] providers;
    OracleBackfill[] backfills;
  }

  address internal constant UPGRADE_SAFE = 0x08aE09467ff962aF105c23775B9Bc8EAa175D27F;
  address internal constant MANAGER_SAFE = 0x8d388136d578dCD791D081c6042284CED6d9B0c6;

  string internal constant DIR = "/script/upgrade/v3FixedTerm/";

  function _targets() internal view returns (Targets memory t) {
    t.proposer = UPGRADE_SAFE;
    t.manager = MANAGER_SAFE;

    if (block.chainid == 56) {
      t.timelock = 0x07D274a68393E8b8a2CCf19A2ce4Ba3518735253;
      t.marketFactory = 0xce26859127d236a61f168d2d0905f77d7E286Ab2;
      t.publicLiquidator = 0x882475d622c687b079f149B69a15683FCbeCC6D9;
      t.brokerLiquidator = 0x3AA647a1e902833b61E503DbBFbc58992daa4868;
      t.v3Liquidator = 0x670004c8c63ab6A4F38e29b6876e8fE2aCf9FD71;

      t.providers = new Provider[](5);
      t.providers[0] = Provider(0xb8D02E032afD395310DB52A18F16f562DaE24A8C, false); // USDT & USDC
      t.providers[1] = Provider(0x7A725FDF906017Ca9eC5b6A91402747D615317D6, false); // USDT & U
      t.providers[2] = Provider(0xfc359b9fd305BF664b772F1e75E64dD7cB983b92, false); // USDT & USD1
      t.providers[3] = Provider(0x9f3b376f8d43E0715272c7fa12B0bA9d24CCf6dA, false); // lisUSD & USDC
      t.providers[4] = Provider(0x49621dF576bCfcf347E0935D430F46fE5078680b, true); // slisBNB & BNB

      t.backfills = new OracleBackfill[](1);
      t.backfills[0] = OracleBackfill(
        0xb8D02E032afD395310DB52A18F16f562DaE24A8C,
        0x2Bc97712752537438743657157894cBfcf6eCa0f
      );
    } else if (block.chainid == 1) {
      t.timelock = 0xa18ae79AEDA3e711E0CD64cfe1Cd06402d400D61;
      t.marketFactory = 0xA2ff080D4c0b71B6c8796129DD4aCc0B09D7592c;
      t.publicLiquidator = 0x796302e041d1715a8b1f16Fd7d7CBA38bb031DE5;
      t.brokerLiquidator = 0x0aEfEC58e6339c663E80306e38fFEBbAe0820C70;
      t.v3Liquidator = 0x2B4A0E205f17F32fA88d850Eb728bebCAEffcC2F;

      t.providers = new Provider[](3);
      t.providers[0] = Provider(0x40279429Cc520d3f89e9ba5B9e36b4bD58b34E7A, false); // USDT & USDC
      t.providers[1] = Provider(0x7dA19207EB5194C51C422abf0E29fa792a145688, false); // USDS & USDT
      t.providers[2] = Provider(0x8C7A157D2026215a8E6A97621D0db519194155Fd, false); // USDT & USDe

      t.backfills = new OracleBackfill[](3);
      t.backfills[0] = OracleBackfill(
        0x40279429Cc520d3f89e9ba5B9e36b4bD58b34E7A,
        0xb35276210c952A4DdC955ebFB2695F462D0fFb6C
      );
      t.backfills[1] = OracleBackfill(
        0x7dA19207EB5194C51C422abf0E29fa792a145688,
        0xa5788291d84fe3ef395360A780BCd274396B0432
      );
      t.backfills[2] = OracleBackfill(
        0x8C7A157D2026215a8E6A97621D0db519194155Fd,
        0x589Ec6Ab058D40c36459590d553843308c535A57
      );
    } else if (block.chainid == 4663) {
      // Robinhood: no V3 providers, no broker or V3 liquidator
      t.timelock = 0x28C7783e9F1DD7ec9ccb1939a78D0F3c3785DB41;
      t.hub = 0xd2eCD6155AA207D77f6f0E2EE67E08eA6c09C79D;
      t.marketFactory = 0x40c34AceCFc302a1dC3C3592eCEA52e17A0818Fe;
      t.publicLiquidator = 0x65825Abf11c0C5d8e795D3FdAF6783756aa87155;
    } else {
      revert("unsupported chain");
    }
  }

  /* ───────────────────────── output files ─────────────────────────── */

  function _providerImplsPath() internal view returns (string memory) {
    return string.concat(vm.projectRoot(), DIR, "impls-", vm.toString(block.chainid), "-providers.json");
  }

  function _coreImplsPath() internal view returns (string memory) {
    return string.concat(vm.projectRoot(), DIR, "impls-", vm.toString(block.chainid), "-core.json");
  }

  function _proposalPath() internal view returns (string memory) {
    return string.concat(vm.projectRoot(), DIR, "proposal-", vm.toString(block.chainid), ".json");
  }

  function _providerKey(uint256 i) internal pure returns (string memory) {
    return string.concat("provider", vm.toString(i));
  }

  /* ─────────────────────── immutable comparison ───────────────────── */

  /// @dev `impl` must return the same value as `proxy` for the address getter `sig`.
  function _requireSame(address proxy, address impl, string memory sig) internal view {
    (bool okProxy, bytes memory a) = proxy.staticcall(abi.encodeWithSignature(sig));
    (bool okImpl, bytes memory b) = impl.staticcall(abi.encodeWithSignature(sig));
    require(okProxy && okImpl && a.length == 32, string.concat("getter failed: ", sig));
    require(keccak256(a) == keccak256(b), string.concat("immutable mismatch: ", sig));
  }

  function _checkProvider(address proxy, address impl) internal view {
    require(impl.code.length > 0, "provider impl has no code");
    _requireSame(proxy, impl, "MOOLAH()");
    _requireSame(proxy, impl, "ADAPTER()");
    _requireSame(proxy, impl, "TOKEN0()");
    _requireSame(proxy, impl, "TOKEN1()");
    _requireSame(proxy, impl, "WRAPPED_NATIVE()");
  }

  function _checkLiquidator(address proxy, address impl) internal view {
    require(impl.code.length > 0, "liquidator impl has no code");
    _requireSame(proxy, impl, "MOOLAH()");
  }

  function _checkFactory(address proxy, address impl) internal view {
    require(impl.code.length > 0, "factory impl has no code");
    _requireSame(proxy, impl, "moolah()");
    _requireSame(proxy, impl, "liquidator()");
    _requireSame(proxy, impl, "publicLiquidator()");
    _requireSame(proxy, impl, "revenueDistributor()");
    _requireSame(proxy, impl, "buyBack()");
    _requireSame(proxy, impl, "autoBuyBack()");
    _requireSame(proxy, impl, "WBNB()");
    _requireSame(proxy, impl, "sliBNB()");
    _requireSame(proxy, impl, "BNBProvider()");
    _requireSame(proxy, impl, "slisBNBProvider()");
  }
}
