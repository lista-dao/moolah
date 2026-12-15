// SPDX-License-Identifier: MIT
pragma solidity 0.8.34;

import "forge-std/Script.sol";
import { V3FixedTermTargets } from "./Targets.sol";

interface ITimelock {
  function getMinDelay() external view returns (uint256);

  function hasRole(bytes32 role, address account) external view returns (bool);

  function hashOperationBatch(
    address[] calldata targets,
    uint256[] calldata values,
    bytes[] calldata payloads,
    bytes32 predecessor,
    bytes32 salt
  ) external view returns (bytes32);

  function scheduleBatch(
    address[] calldata targets,
    uint256[] calldata values,
    bytes[] calldata payloads,
    bytes32 predecessor,
    bytes32 salt,
    uint256 delay
  ) external;

  function executeBatch(
    address[] calldata targets,
    uint256[] calldata values,
    bytes[] calldata payloads,
    bytes32 predecessor,
    bytes32 salt
  ) external payable;
}

interface IUpgradeable {
  function upgradeToAndCall(address newImplementation, bytes calldata data) external payable;
}

interface IRoles {
  function hasRole(bytes32 role, address account) external view returns (bool);

  function getRoleAdmin(bytes32 role) external view returns (bytes32);

  function paused() external view returns (bool);
}

interface IFactoryState {
  function v3OracleOf(address share) external view returns (address);

  function brokerLiquidator() external view returns (address);

  function liquidationVault() external view returns (address);

  function v3Liquidator() external view returns (address);

  function rateCalculator() external view returns (address);
}

interface IBrokerLiquidatorView {
  function v3Providers(address provider) external view returns (bool);
}

/// @notice Builds the timelock batch of the V3 fixed-term release for the current chain from the
///         implementations recorded by 01_DeployImpls, re-checks every implementation against its
///         proxy, then rehearses schedule -> wait -> execute on the fork and checks the result.
///         Nothing is broadcast. Run without --broadcast:
///   SALT=0x... forge script script/upgrade/v3FixedTerm/02_ProposeUpgrade.s.sol:ProposeUpgrade --rpc-url <rpc>
///         The schedule and execute calldata are printed and written to proposal-<chainid>.json.
contract ProposeUpgrade is V3FixedTermTargets {
  bytes32 constant MANAGER = keccak256("MANAGER");
  bytes32 constant BOT = keccak256("BOT");
  bytes32 constant PROPOSER_ROLE = keccak256("PROPOSER_ROLE");
  bytes32 constant EXECUTOR_ROLE = keccak256("EXECUTOR_ROLE");
  bytes32 constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

  struct Impls {
    address[] providers;
    address publicLiquidator;
    address brokerLiquidator;
    address v3Liquidator;
    address marketFactory;
  }

  struct Before {
    address brokerLiquidator;
    address liquidationVault;
    address v3Liquidator;
    address rateCalculator;
    bool factoryPaused;
    bool publicLiquidatorPaused;
  }

  function run() public {
    Targets memory t = _targets();
    Impls memory impls = _readImpls(t);
    _checkImmutables(t, impls);

    (address[] memory targets, bytes[] memory payloads) = _batch(t, impls);
    uint256[] memory values = new uint256[](targets.length);
    bytes32 salt = vm.envBytes32("SALT");

    ITimelock timelock = ITimelock(t.timelock);
    uint256 delay = timelock.getMinDelay();
    require(timelock.hasRole(PROPOSER_ROLE, t.proposer), "Safe is not a proposer");
    require(timelock.hasRole(EXECUTOR_ROLE, t.proposer), "Safe is not an executor");

    bytes32 id = timelock.hashOperationBatch(targets, values, payloads, bytes32(0), salt);
    bytes memory scheduleData = abi.encodeCall(
      ITimelock.scheduleBatch,
      (targets, values, payloads, bytes32(0), salt, delay)
    );
    bytes memory executeData = abi.encodeCall(ITimelock.executeBatch, (targets, values, payloads, bytes32(0), salt));

    Before memory b = _snapshot(t);

    // rehearsal on the fork
    vm.prank(t.proposer);
    timelock.scheduleBatch(targets, values, payloads, bytes32(0), salt, delay);
    vm.warp(block.timestamp + delay + 1);
    vm.prank(t.proposer);
    timelock.executeBatch(targets, values, payloads, bytes32(0), salt);

    _checkResult(t, impls, b);

    console.log("calls in the batch:", targets.length);
    console.log("timelock:", t.timelock);
    console.log("proposer / executor Safe:", t.proposer);
    console.log("delay (s):", delay);
    console.log("operation id:");
    console.logBytes32(id);
    console.log("scheduleBatch calldata:");
    console.logBytes(scheduleData);
    console.log("executeBatch calldata:");
    console.logBytes(executeData);

    string memory json = vm.serializeAddress("proposal", "timelock", t.timelock);
    json = vm.serializeAddress("proposal", "safe", t.proposer);
    json = vm.serializeUint("proposal", "delay", delay);
    json = vm.serializeBytes32("proposal", "salt", salt);
    json = vm.serializeBytes32("proposal", "operationId", id);
    json = vm.serializeAddress("proposal", "targets", targets);
    json = vm.serializeBytes("proposal", "payloads", payloads);
    json = vm.serializeBytes("proposal", "scheduleBatch", scheduleData);
    json = vm.serializeBytes("proposal", "executeBatch", executeData);
    vm.writeJson(json, _proposalPath());
    console.log("rehearsal passed, written", _proposalPath());
  }

  /* ───────────────────────────── inputs ───────────────────────────── */

  function _readImpls(Targets memory t) private view returns (Impls memory impls) {
    uint256 n = t.providers.length;
    impls.providers = new address[](n);
    if (n > 0) {
      string memory providers = vm.readFile(_providerImplsPath());
      for (uint256 i = 0; i < n; i++) {
        impls.providers[i] = vm.parseJsonAddress(providers, string.concat(".", _providerKey(i)));
      }
    }
    string memory core = vm.readFile(_coreImplsPath());
    impls.publicLiquidator = vm.parseJsonAddress(core, ".publicLiquidator");
    impls.marketFactory = vm.parseJsonAddress(core, ".marketFactory");
    if (t.brokerLiquidator != address(0)) impls.brokerLiquidator = vm.parseJsonAddress(core, ".brokerLiquidator");
    if (t.v3Liquidator != address(0)) impls.v3Liquidator = vm.parseJsonAddress(core, ".v3Liquidator");
  }

  /// @dev The live implementations have no upgrade guard, so this is the check for this release.
  function _checkImmutables(Targets memory t, Impls memory impls) private view {
    for (uint256 i = 0; i < t.providers.length; i++) _checkProvider(t.providers[i].proxy, impls.providers[i]);
    _checkLiquidator(t.publicLiquidator, impls.publicLiquidator);
    if (t.brokerLiquidator != address(0)) _checkLiquidator(t.brokerLiquidator, impls.brokerLiquidator);
    if (t.v3Liquidator != address(0)) _checkLiquidator(t.v3Liquidator, impls.v3Liquidator);
    _checkFactory(t.marketFactory, impls.marketFactory);
  }

  /* ────────────────────────────── batch ───────────────────────────── */

  function _batch(
    Targets memory t,
    Impls memory impls
  ) private pure returns (address[] memory targets, bytes[] memory payloads) {
    uint256 n = t.providers.length + t.backfills.length + 2;
    if (t.brokerLiquidator != address(0)) n++;
    if (t.v3Liquidator != address(0)) n++;
    if (t.hub != address(0)) n++;
    targets = new address[](n);
    payloads = new bytes[](n);
    uint256 k;

    bytes memory setBotRoleAdmin = abi.encodeWithSignature("setBotRoleAdmin()");

    for (uint256 i = 0; i < t.providers.length; i++) {
      targets[k] = t.providers[i].proxy;
      payloads[k++] = abi.encodeCall(IUpgradeable.upgradeToAndCall, (impls.providers[i], ""));
    }
    if (t.brokerLiquidator != address(0)) {
      targets[k] = t.brokerLiquidator;
      payloads[k++] = abi.encodeCall(IUpgradeable.upgradeToAndCall, (impls.brokerLiquidator, ""));
    }
    if (t.v3Liquidator != address(0)) {
      // BOT's role admin becomes MANAGER on the live proxy
      targets[k] = t.v3Liquidator;
      payloads[k++] = abi.encodeCall(IUpgradeable.upgradeToAndCall, (impls.v3Liquidator, setBotRoleAdmin));
    }
    targets[k] = t.publicLiquidator;
    payloads[k++] = abi.encodeCall(IUpgradeable.upgradeToAndCall, (impls.publicLiquidator, setBotRoleAdmin));

    // unpause moves to MANAGER, which has no member yet
    targets[k] = t.marketFactory;
    payloads[k++] = abi.encodeCall(
      IUpgradeable.upgradeToAndCall,
      (impls.marketFactory, abi.encodeWithSignature("grantRole(bytes32,address)", MANAGER, t.manager))
    );
    if (t.hub != address(0)) {
      // the hub unpauses the factory, through OPERATOR until now
      targets[k] = t.marketFactory;
      payloads[k++] = abi.encodeWithSignature("grantRole(bytes32,address)", MANAGER, t.hub);
    }
    // only the new factory implementation registers a share it has not seen
    for (uint256 i = 0; i < t.backfills.length; i++) {
      targets[k] = t.marketFactory;
      payloads[k++] = abi.encodeWithSignature(
        "setV3Oracle(address,address)",
        t.backfills[i].share,
        t.backfills[i].oracle
      );
    }
    require(k == n, "batch size");
  }

  /* ───────────────────────────── checks ───────────────────────────── */

  function _snapshot(Targets memory t) private view returns (Before memory b) {
    IFactoryState f = IFactoryState(t.marketFactory);
    b.brokerLiquidator = f.brokerLiquidator();
    b.liquidationVault = f.liquidationVault();
    b.v3Liquidator = f.v3Liquidator();
    b.rateCalculator = f.rateCalculator();
    b.factoryPaused = IRoles(t.marketFactory).paused();
    b.publicLiquidatorPaused = IRoles(t.publicLiquidator).paused();
  }

  function _checkResult(Targets memory t, Impls memory impls, Before memory b) private {
    for (uint256 i = 0; i < t.providers.length; i++) _requireImpl(t.providers[i].proxy, impls.providers[i]);
    _requireImpl(t.publicLiquidator, impls.publicLiquidator);
    _requireImpl(t.marketFactory, impls.marketFactory);

    IFactoryState f = IFactoryState(t.marketFactory);
    require(IRoles(t.marketFactory).hasRole(MANAGER, t.manager), "factory MANAGER not granted");
    if (t.hub != address(0)) require(IRoles(t.marketFactory).hasRole(MANAGER, t.hub), "hub MANAGER not granted");
    require(IRoles(t.publicLiquidator).getRoleAdmin(BOT) == MANAGER, "PublicLiquidator BOT admin");
    require(
      f.brokerLiquidator() == b.brokerLiquidator &&
        f.liquidationVault() == b.liquidationVault &&
        f.v3Liquidator() == b.v3Liquidator &&
        f.rateCalculator() == b.rateCalculator,
      "factory wiring changed"
    );
    require(
      IRoles(t.marketFactory).paused() == b.factoryPaused &&
        IRoles(t.publicLiquidator).paused() == b.publicLiquidatorPaused,
      "pause state changed"
    );

    if (t.v3Liquidator != address(0)) {
      _requireImpl(t.v3Liquidator, impls.v3Liquidator);
      require(IRoles(t.v3Liquidator).getRoleAdmin(BOT) == MANAGER, "V3Liquidator BOT admin");
    }
    if (t.brokerLiquidator != address(0)) {
      _requireImpl(t.brokerLiquidator, impls.brokerLiquidator);
      // the new getter exists and no share is listed yet
      for (uint256 i = 0; i < t.providers.length; i++) {
        require(!IBrokerLiquidatorView(t.brokerLiquidator).v3Providers(t.providers[i].proxy), "share already listed");
      }
    }
    for (uint256 i = 0; i < t.backfills.length; i++) {
      require(f.v3OracleOf(t.backfills[i].share) == t.backfills[i].oracle, "share not registered");
    }
    for (uint256 i = 0; i < t.providers.length; i++) {
      require(f.v3OracleOf(t.providers[i].proxy) != address(0), "a live share is unregistered");
    }

    // from now on a provider refuses another provider's implementation
    if (t.providers.length > 1 && !t.providers[0].slisBNB) {
      vm.prank(t.timelock);
      try IUpgradeable(t.providers[0].proxy).upgradeToAndCall(impls.providers[1], "") {
        revert("upgrade guard missing");
      } catch {}
    }
  }

  function _requireImpl(address proxy, address impl) private view {
    require(address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == impl, "implementation not set");
  }
}
