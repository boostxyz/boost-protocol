// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import {Test, Vm} from "lib/forge-std/src/Test.sol";

import {Ownable} from "@solady/auth/Ownable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {TBIWithdrawRouter} from "contracts/timebased/TBIWithdrawRouter.sol";
import {DeployTBIWithdrawRouter} from "script/solidity/Deploy_TBIWithdrawRouter.s.sol";
import {UpgradeTBIWithdrawRouter} from "script/solidity/Upgrade_TBIWithdrawRouter.s.sol";
import {TransferOwnershipTBIWithdrawRouter} from "script/solidity/TransferOwnership_TBIWithdrawRouter.s.sol";

/// @dev In a test, `vm.broadcast()` sends from tx.origin, so that is the "deployer key" here. The
/// scripts are pinned to it instead of reading DEPLOYER_PRIVATE_KEY, which other script tests set.
contract DeployHarness is DeployTBIWithdrawRouter {
    function _broadcaster() internal view override returns (address) {
        return tx.origin;
    }

    function lifiDiamond() external view returns (address) {
        return _lifiDiamond();
    }
}

contract UpgradeHarness is UpgradeTBIWithdrawRouter {
    function _broadcaster() internal view override returns (address) {
        return tx.origin;
    }
}

contract TransferHarness is TransferOwnershipTBIWithdrawRouter {
    function _broadcaster() internal view override returns (address) {
        return tx.origin;
    }
}

/// @notice A stand-in for an older implementation the proxy is upgraded away from.
contract TBIWithdrawRouterOldMock is TBIWithdrawRouter {
    function legacy() external pure returns (bool) {
        return true;
    }
}

/// @notice Runs the deploy, ownership-transfer and upgrade scripts end to end: deploy under a
/// testing owner, hand the router to the timelock, then upgrade through the timelock.
/// @dev One test on purpose: the scripts read process-wide environment variables, and tests of
/// one contract run concurrently.
contract TBIWithdrawRouterScriptsTest is Test {
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address internal constant RELAY = 0x5567954cD026CEbFE486062cb75848e0f1c12E58;
    address internal constant LIFI = 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
    address internal constant DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;
    address internal constant SAFE = address(0x5AFE);
    uint256 internal constant DELAY = 1 days;

    function _impl(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }

    function _timelock() internal returns (TimelockController) {
        address[] memory proposers = new address[](1);
        proposers[0] = SAFE;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        return new TimelockController(DELAY, proposers, executors, address(0));
    }

    function test_DeployTransferUpgradeLifecycle() public {
        address deployer = tx.origin;
        vm.etch(RELAY, hex"00");
        vm.etch(LIFI, hex"00");
        // Same label as the other script tests, so a concurrent one cannot change it under us.
        vm.setEnv("BOOST_DEPLOYMENT_SALT", "streaming-v1-feb-2-2026");
        vm.setEnv("WITHDRAW_ROUTER_OWNER", vm.toString(deployer));
        vm.setEnv("WITHDRAW_ROUTER_PROXY", vm.toString(address(0)));

        DeployHarness deploy = new DeployHarness();

        // --- the LI.FI Diamond is picked by chain, and it is not the same address everywhere
        vm.setEnv("LIFI_DIAMOND", vm.toString(address(0)));
        uint256 testChain = block.chainid;
        uint256[7] memory shared = [uint256(1), 10, 137, 480, 8453, 42161, 42220];
        for (uint256 i; i < shared.length; ++i) {
            vm.chainId(shared[i]);
            assertEq(deploy.lifiDiamond(), LIFI);
        }
        vm.chainId(999);
        assertEq(deploy.lifiDiamond(), 0x0a0758d937d1059c356D4714e57F5df0239bce1A);
        vm.chainId(4663);
        assertEq(deploy.lifiDiamond(), 0xB477751B76CF82d00a686A1232f5fCD772414Af3);
        vm.chainId(57073);
        assertEq(deploy.lifiDiamond(), 0x864b314D4C5a0399368609581d3E8933a63b9232);

        // A chain with no known Diamond stops the script instead of falling back to a guess...
        vm.chainId(testChain);
        vm.expectRevert("No LI.FI Diamond known for this chain: set LIFI_DIAMOND");
        deploy.run();
        // ...unless the operator names one, which also overrides the lookup on a known chain.
        vm.setEnv("LIFI_DIAMOND", vm.toString(LIFI));
        vm.chainId(57073);
        assertEq(deploy.lifiDiamond(), LIFI);
        vm.chainId(testChain);

        // --- deploy under the testing owner: owned and allowlisted in one run
        vm.recordLogs();
        deploy.run();
        address proxy = _findProxy(vm.getRecordedLogs());
        TBIWithdrawRouter router = TBIWithdrawRouter(payable(proxy));

        assertEq(router.owner(), deployer);
        assertTrue(router.isSwapRouterAllowed(RELAY));
        assertTrue(router.isSwapRouterAllowed(LIFI));
        address impl = _impl(proxy);
        assertGt(impl.code.length, 0);
        // The implementation is locked: nobody owns it.
        assertEq(TBIWithdrawRouter(payable(impl)).owner(), address(0));

        // --- an explicit proxy override that names no contract stops the script
        vm.setEnv("WITHDRAW_ROUTER_PROXY", vm.toString(address(0xDEAD0001)));
        vm.expectRevert("WITHDRAW_ROUTER_PROXY has no code on this chain");
        deploy.run();

        // --- re-running reuses the proxy and changes nothing
        vm.setEnv("WITHDRAW_ROUTER_PROXY", vm.toString(proxy));
        deploy.run();
        assertEq(_impl(proxy), impl);
        assertEq(router.owner(), deployer);

        _assertFreshDeploy(deploy, proxy, impl);

        // --- no Relay Depository on this chain yet, so cross-chain withdraws were left off
        assertFalse(router.isBridgeDepositoryAllowed(DEPOSITORY));

        // --- with a Depository present, the upgrade script upgrades and allows it in one run
        vm.setEnv("RELAY_DEPOSITORY", vm.toString(DEPOSITORY));
        vm.etch(DEPOSITORY, hex"00");
        address previous = address(new TBIWithdrawRouterOldMock());
        vm.prank(deployer);
        router.upgradeToAndCall(previous, "");
        UpgradeHarness ownerUpgrade = new UpgradeHarness();
        ownerUpgrade.run();
        assertEq(_impl(proxy), impl);
        assertTrue(router.isBridgeDepositoryAllowed(DEPOSITORY));
        assertEq(router.owner(), deployer);

        // --- the deploy script allows it too, on a proxy that is already current
        vm.prank(deployer);
        router.setBridgeDepositoryAllowed(DEPOSITORY, false);
        deploy.run();
        assertTrue(router.isBridgeDepositoryAllowed(DEPOSITORY));

        // --- the handover refuses anything that is not a timelock
        TransferHarness transfer = new TransferHarness();
        vm.setEnv("WITHDRAW_ROUTER_NEW_OWNER", vm.toString(SAFE));
        vm.expectRevert("WITHDRAW_ROUTER_NEW_OWNER is not a TimelockController");
        transfer.run();
        assertEq(router.owner(), deployer);

        // --- hand over to the timelock
        TimelockController tl = _timelock();
        vm.setEnv("WITHDRAW_ROUTER_NEW_OWNER", vm.toString(address(tl)));
        transfer.run();
        assertEq(router.owner(), address(tl));

        // --- the old owner is out: neither the scripts nor a direct call can change anything
        vm.prank(deployer);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.setSwapRouterAllowed(RELAY, false);

        // Put the proxy on an "old" implementation so the upgrade script has work to do.
        address old = address(new TBIWithdrawRouterOldMock());
        vm.prank(address(tl));
        router.upgradeToAndCall(old, "");

        UpgradeHarness upgrade = new UpgradeHarness();
        upgrade.run();
        assertEq(_impl(proxy), old, "the script must not upgrade a timelock-owned router itself");

        // --- the batch the script prints, run through the timelock, performs the upgrade
        address[] memory targets = new address[](1);
        targets[0] = proxy;
        uint256[] memory values = new uint256[](1);
        bytes[] memory payloads = new bytes[](1);
        payloads[0] = abi.encodeCall(router.upgradeToAndCall, (impl, ""));
        bytes32 salt = keccak256(abi.encodePacked("tbi-withdraw-router-upgrade", proxy, uint256(0)));

        vm.prank(SAFE);
        tl.scheduleBatch(targets, values, payloads, bytes32(0), salt, DELAY);
        vm.expectRevert();
        tl.executeBatch(targets, values, payloads, bytes32(0), salt);

        vm.warp(block.timestamp + DELAY);
        tl.executeBatch(targets, values, payloads, bytes32(0), salt);
        assertEq(_impl(proxy), impl);
        assertEq(router.owner(), address(tl));
        assertTrue(router.isSwapRouterAllowed(RELAY));
        assertTrue(router.isSwapRouterAllowed(LIFI));
        assertTrue(router.isBridgeDepositoryAllowed(DEPOSITORY));

        // --- nothing left to do
        upgrade.run();
        assertEq(_impl(proxy), impl);
    }

    /// @dev A second router beside the existing one, and the address pin that guards it.
    function _assertFreshDeploy(DeployHarness deploy, address proxy, address impl) internal {
        address deployer = tx.origin;
        TBIWithdrawRouter router = TBIWithdrawRouter(payable(proxy));

        // --- a pinned address stops a deploy that would land anywhere else, before it sends
        address otherOwner = address(0xB0B);
        vm.setEnv("WITHDRAW_ROUTER_OWNER", vm.toString(otherOwner));
        vm.setEnv("WITHDRAW_ROUTER_FRESH", "true");
        vm.setEnv("WITHDRAW_ROUTER_EXPECTED_PROXY", vm.toString(proxy));
        vm.recordLogs();
        vm.expectRevert("proxy address != WITHDRAW_ROUTER_EXPECTED_PROXY");
        deploy.run();
        assertEq(vm.getRecordedLogs().length, 0);

        // --- a fresh deploy ignores the existing router and leaves it exactly as it was
        vm.setEnv("WITHDRAW_ROUTER_EXPECTED_PROXY", vm.toString(address(0)));
        vm.recordLogs();
        deploy.run();
        address second = _findProxy(vm.getRecordedLogs());
        assertTrue(second != proxy);
        assertEq(TBIWithdrawRouter(payable(second)).owner(), otherOwner);
        assertEq(_impl(second), impl);
        assertEq(_impl(proxy), impl);
        assertEq(router.owner(), deployer);
        assertTrue(router.isSwapRouterAllowed(RELAY));

        // --- the same build, salt and owner give that address again, so the pin passes
        vm.setEnv("WITHDRAW_ROUTER_EXPECTED_PROXY", vm.toString(second));
        deploy.run();
        assertEq(TBIWithdrawRouter(payable(second)).owner(), otherOwner);

        // --- the flag ignores WITHDRAW_ROUTER_PROXY outright, even one that names no contract
        vm.setEnv("WITHDRAW_ROUTER_PROXY", vm.toString(address(0xDEAD0001)));
        deploy.run();
        assertEq(TBIWithdrawRouter(payable(second)).owner(), otherOwner);
        vm.setEnv("WITHDRAW_ROUTER_PROXY", vm.toString(proxy));

        // --- without the flag the named router is the one the script works on again
        vm.setEnv("WITHDRAW_ROUTER_FRESH", "false");
        vm.setEnv("WITHDRAW_ROUTER_EXPECTED_PROXY", vm.toString(address(0)));
        vm.setEnv("WITHDRAW_ROUTER_OWNER", vm.toString(deployer));
    }

    /// @dev The proxy is the contract that emitted Solady's OwnershipTransferred on initialize.
    function _findProxy(Vm.Log[] memory logs) internal pure returns (address proxy) {
        bytes32 topic = keccak256("OwnershipTransferred(address,address)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == topic) return logs[i].emitter;
        }
        revert("no proxy deployed");
    }
}
