// SPDX-License-Identifier: MIT

pragma solidity ^0.8.10;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { OracleAdaptor } from "../../src/oracle/OracleAdaptor.sol";
import { TokenConfig } from "../../src/moolah/interfaces/IOracle.sol";
import { OracleMock } from "../../src/moolah/mocks/OracleMock.sol";

contract StakeManagerMock {
  uint256 public rate; // BNB per slisBNB, 18 decimals

  function setRate(uint256 _rate) external {
    rate = _rate;
  }

  function convertSnBnbToBnb(uint256 amount) external view returns (uint256) {
    return (amount * rate) / 1e18;
  }
}

/// @dev OracleAdaptor hard-codes the resilient oracle and StakeManager addresses, so mocks are
///      etched there instead of forking BSC.
contract OracleAdaptorTest is Test {
  OracleAdaptor oracleAdaptor;
  OracleMock resilientOracle;
  StakeManagerMock stakeManager;

  address wBNB;
  address slisBnb;
  address ptClisBnb = makeAddr("ptClisBnb");
  address admin = address(0x01);

  function setUp() public {
    OracleAdaptor impl = new OracleAdaptor();
    wBNB = impl.WBNB();
    slisBnb = impl.SLISBNB();

    vm.etch(impl.RESILIENT_ORACLE(), address(new OracleMock()).code);
    vm.etch(impl.STAKE_MANAGER(), address(new StakeManagerMock()).code);
    resilientOracle = OracleMock(impl.RESILIENT_ORACLE());
    stakeManager = StakeManagerMock(impl.STAKE_MANAGER());

    address[] memory srcAsset = new address[](1);
    address[] memory targetAsset = new address[](1);
    srcAsset[0] = ptClisBnb;
    targetAsset[0] = wBNB;

    ERC1967Proxy proxy_ = new ERC1967Proxy(
      address(impl),
      abi.encodeWithSelector(OracleAdaptor.initialize.selector, admin, srcAsset, targetAsset)
    );
    oracleAdaptor = OracleAdaptor(address(proxy_));

    assertEq(oracleAdaptor.assetMap(ptClisBnb), wBNB);
    assertTrue(oracleAdaptor.hasRole(oracleAdaptor.DEFAULT_ADMIN_ROLE(), admin));
  }

  function test_peek_slisBnb() public {
    resilientOracle.setPrice(wBNB, 62377900546); // $623.77900546
    stakeManager.setRate(1.027e18);

    uint256 expected = uint256(62377900546 * 10270000000) / 1e10;
    assertEq(oracleAdaptor.peek(slisBnb), expected);
  }

  function test_peek_mappedAsset() public {
    resilientOracle.setPrice(wBNB, 62377900546);

    assertEq(oracleAdaptor.peek(wBNB), 62377900546);
    assertEq(oracleAdaptor.peek(ptClisBnb), 62377900546);
  }

  function test_peek_unmappedAsset() public {
    address token = makeAddr("token");
    resilientOracle.setPrice(token, 1e8);

    assertEq(oracleAdaptor.peek(token), 1e8);
  }

  function test_getTokenConfig() public {
    // slisBNB uses WBNB's config with this adaptor as the primary oracle
    TokenConfig memory config = oracleAdaptor.getTokenConfig(slisBnb);
    assertEq(config.oracles[0], address(oracleAdaptor));
    assertTrue(config.enableFlagsForOracles[0]);
    assertEq(config.oracles[1], address(resilientOracle));

    // a mapped asset resolves to its target's config
    config = oracleAdaptor.getTokenConfig(ptClisBnb);
    assertEq(config.asset, wBNB);
    assertEq(config.oracles[0], address(resilientOracle));

    // anything else passes straight through
    address token = makeAddr("token");
    config = oracleAdaptor.getTokenConfig(token);
    assertEq(config.asset, token);
  }

  function test_updateAssetMap() public {
    address newAsset = makeAddr("newAsset");
    vm.expectRevert();
    oracleAdaptor.updateAssetMap(ptClisBnb, newAsset);

    vm.startPrank(admin);
    oracleAdaptor.updateAssetMap(ptClisBnb, newAsset);
    assertEq(oracleAdaptor.assetMap(ptClisBnb), newAsset);

    vm.expectRevert("OracleAdaptor: Invalid mapping");
    oracleAdaptor.updateAssetMap(newAsset, newAsset);

    vm.expectRevert("OracleAdaptor: Target asset cannot be zero address");
    oracleAdaptor.updateAssetMap(ptClisBnb, address(0));
    vm.stopPrank();
  }

  function test_initialize_validation() public {
    address impl = address(new OracleAdaptor());
    address[] memory one = new address[](1);
    address[] memory two = new address[](2);
    one[0] = ptClisBnb;

    vm.expectRevert("Invalid admin address");
    new ERC1967Proxy(impl, abi.encodeWithSelector(OracleAdaptor.initialize.selector, address(0), one, one));

    vm.expectRevert("OracleAdaptor: Invalid asset length");
    new ERC1967Proxy(impl, abi.encodeWithSelector(OracleAdaptor.initialize.selector, admin, one, two));

    vm.expectRevert("OracleAdaptor: Invalid asset");
    new ERC1967Proxy(impl, abi.encodeWithSelector(OracleAdaptor.initialize.selector, admin, one, one));

    address[] memory zero = new address[](1);
    vm.expectRevert("OracleAdaptor: Target asset cannot be zero address");
    new ERC1967Proxy(impl, abi.encodeWithSelector(OracleAdaptor.initialize.selector, admin, one, zero));
  }
}
