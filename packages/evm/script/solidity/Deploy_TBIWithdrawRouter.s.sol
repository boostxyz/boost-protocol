// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "./Util.s.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {TBIWithdrawRouter} from "contracts/timebased/TBIWithdrawRouter.sol";

/// @title DeployTBIWithdrawRouter
/// @notice Deploys the TBIWithdrawRouter (atomic ERC-4626 redeem + swap) and prints the timelock
///         payloads that allowlist the Relay and LI.FI routers on it.
/// @dev The router is a plain, non-upgradeable contract deployed via CREATE2 with the owner as its
///      only constructor argument, so the same (BOOST_DEPLOYMENT_SALT, owner) yields the same
///      address on every chain. The owner is the TBIForwarder TimelockController, which this
///      script cannot act as: after deploying it prints the `scheduleBatch` / `executeBatch`
///      calldata the team Safe routes through the timelock (schedule -> wait minDelay -> execute).
///      Re-running is safe: an existing deployment is reused, a router that is already allowed is
///      left out of the batch, and an in-flight batch prints only its remaining execute step (also
///      when one of its routers has been allowed separately in the meantime).
///
///      Environment variables:
///        BOOST_DEPLOYMENT_SALT            - CREATE2 salt (same as the other deploys)
///        WITHDRAW_ROUTER_OWNER            - the TBIForwarder TimelockController
///                                           (`TBIForwarderTimelock` in deploys/<chainId>.json)
///        LIFI_DIAMOND                     - LI.FI Diamond on this chain. No default: it is
///                                           0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE on most
///                                           chains but not all, so check LI.FI's deployments.
///        RELAY_APPROVAL_PROXY             - optional; Relay ApprovalProxy v3.2, default
///                                           0x5567954cd026cebfe486062cb75848e0f1c12e58
///        WITHDRAW_ROUTER_ALLOWLIST_NONCE  - optional, default 0. Part of the timelock salt; bump
///                                           it to schedule a batch identical to one the timelock
///                                           has already executed (e.g. re-allowing a router that
///                                           was removed in between).
contract DeployTBIWithdrawRouter is ScriptUtils {
    /// @dev Relay ApprovalProxy v3.2 (same address on every chain Relay lists it for).
    address internal constant DEFAULT_RELAY_APPROVAL_PROXY = 0x5567954cD026CEbFE486062cb75848e0f1c12E58;

    function run() external {
        address owner = vm.envAddress("WITHDRAW_ROUTER_OWNER");
        address relay = vm.envOr("RELAY_APPROVAL_PROXY", DEFAULT_RELAY_APPROVAL_PROXY);
        address lifi = vm.envAddress("LIFI_DIAMOND");

        require(owner.code.length > 0, "WITHDRAW_ROUTER_OWNER has no code - not a timelock?");
        require(relay.code.length > 0, "RELAY_APPROVAL_PROXY has no code on this chain");
        require(lifi.code.length > 0, "LIFI_DIAMOND has no code on this chain");
        require(relay != lifi, "RELAY_APPROVAL_PROXY == LIFI_DIAMOND");

        // Checked before deploying: the router's owner is immutable in practice (only the owner
        // can hand it over), so a non-timelock owner must stop the script here.
        TimelockController tl = TimelockController(payable(owner));
        uint256 minDelay;
        try tl.getMinDelay() returns (uint256 delay) {
            minDelay = delay;
        } catch {
            revert("WITHDRAW_ROUTER_OWNER is not a TimelockController");
        }

        console.log("========================================");
        console.log("Deploy TBIWithdrawRouter");
        console.log("========================================");
        console.log("Owner (timelock):    ", owner);
        console.log("Relay ApprovalProxy: ", relay);
        console.log("LI.FI Diamond:       ", lifi);

        bytes memory initCode = type(TBIWithdrawRouter).creationCode;
        bytes memory args = abi.encode(owner);
        address routerAddr = _getCreate2Address(initCode, args);
        console.log("TBIWithdrawRouter:   ", routerAddr);

        if (_deploy2(initCode, args)) {
            console.log("  -> Deployed");
        }

        TBIWithdrawRouter router = TBIWithdrawRouter(payable(routerAddr));
        require(routerAddr.code.length > 0, "router has no code after deploy");
        require(router.owner() == owner, "router owner != WITHDRAW_ROUTER_OWNER");

        // Only record a real deployment: a dry run must not leave a phantom address behind.
        if (vm.isContext(VmSafe.ForgeContext.ScriptBroadcast)) {
            _ensureDeploymentsFileExists();
            vm.writeJson(vm.toString(routerAddr), _buildJsonDeployPath(), ".TBIWithdrawRouter");
        }

        _printAllowlistPayloads(tl, minDelay, router, relay, lifi);
    }

    function _ensureDeploymentsFileExists() internal {
        string memory path = _buildJsonDeployPath();
        try vm.readFile(path) returns (string memory) {}
        catch {
            vm.writeJson("{}", path);
        }
    }

    /// @dev Prints paste-ready timelock payloads for one batch of
    ///      `setSwapRouterAllowed(router, true)` calls, covering the routers not yet allowed.
    ///      predecessor = 0; salt = keccak256("tbi-withdraw-router-allowlist", router, nonce).
    function _printAllowlistPayloads(
        TimelockController tl,
        uint256 minDelay,
        TBIWithdrawRouter router,
        address relay,
        address lifi
    ) internal view {
        bool needRelay = !router.isSwapRouterAllowed(relay);
        bool needLifi = !router.isSwapRouterAllowed(lifi);

        console.log("\n--- Router allowlist (route via Safe -> timelock) ---");
        console.log("Relay allowed: ", !needRelay);
        console.log("LI.FI allowed: ", !needLifi);
        if (!needRelay && !needLifi) {
            console.log("\nBoth routers already allowed. Nothing to schedule.");
            return;
        }

        // One router was allowed on its own while the two-router batch is still queued. A batch of
        // just the other router hashes to a different operation id, so check the queued one first
        // and print its execute step instead of a second schedule. Executing it is harmless for
        // the router that is already allowed.
        if (needRelay != needLifi) {
            (address[] memory bothTargets, bytes[] memory bothPayloads) =
                _allowlistBatch(router, relay, true, lifi, true);
            bytes32 bothId = tl.hashOperationBatch(
                bothTargets, new uint256[](bothTargets.length), bothPayloads, bytes32(0), _salt(address(router))
            );
            if (tl.isOperationPending(bothId)) {
                console.log("\nThe batch allowing both routers is still queued; finish that one.");
                _printBatch(tl, minDelay, address(router), bothTargets, bothPayloads);
                return;
            }
        }

        (address[] memory targets, bytes[] memory payloads) = _allowlistBatch(router, relay, needRelay, lifi, needLifi);
        _printBatch(tl, minDelay, address(router), targets, payloads);
    }

    function _salt(address router) internal view returns (bytes32) {
        return keccak256(
            abi.encodePacked(
                "tbi-withdraw-router-allowlist", router, vm.envOr("WITHDRAW_ROUTER_ALLOWLIST_NONCE", uint256(0))
            )
        );
    }

    function _allowlistBatch(TBIWithdrawRouter router, address relay, bool needRelay, address lifi, bool needLifi)
        internal
        pure
        returns (address[] memory targets, bytes[] memory payloads)
    {
        uint256 count = (needRelay ? 1 : 0) + (needLifi ? 1 : 0);
        targets = new address[](count);
        payloads = new bytes[](count);
        uint256 i;
        if (needRelay) {
            targets[i] = address(router);
            payloads[i++] = abi.encodeCall(TBIWithdrawRouter.setSwapRouterAllowed, (relay, true));
        }
        if (needLifi) {
            targets[i] = address(router);
            payloads[i++] = abi.encodeCall(TBIWithdrawRouter.setSwapRouterAllowed, (lifi, true));
        }
    }

    function _printBatch(
        TimelockController tl,
        uint256 minDelay,
        address router,
        address[] memory targets,
        bytes[] memory payloads
    ) internal view {
        uint256[] memory values = new uint256[](targets.length);
        bytes32 salt = _salt(router);
        bytes32 opId = tl.hashOperationBatch(targets, values, payloads, bytes32(0), salt);

        console.log("Timelock:      ", address(tl));
        console.log("minDelay (s):  ", minDelay);
        console.log("calls in batch:", targets.length);
        console.log("salt:          ", vm.toString(salt));
        console.log("operation id:  ", vm.toString(opId));

        if (tl.isOperationDone(opId)) {
            // Executed once, yet a router in it is not allowed now: it was removed afterwards.
            console.log("\nThis exact batch was already executed and a router has since been removed.");
            console.log("Re-run with WITHDRAW_ROUTER_ALLOWLIST_NONCE bumped to get a fresh operation id.");
            return;
        }

        bytes memory executeData = abi.encodeCall(tl.executeBatch, (targets, values, payloads, bytes32(0), salt));
        if (tl.isOperationPending(opId)) {
            console.log("\nBatch already queued. executable at (unix):", tl.getTimestamp(opId));
            console.log("executeBatch(...) calldata:");
            console.logBytes(executeData);
            return;
        }

        console.log("\n1) Safe queues on the timelock - scheduleBatch(...) calldata:");
        console.logBytes(abi.encodeCall(tl.scheduleBatch, (targets, values, payloads, bytes32(0), salt, minDelay)));
        console.log("\n2) after minDelay, anyone executes - executeBatch(...) calldata:");
        console.logBytes(executeData);
        console.log("\n3) verify: cast call", router, "'isSwapRouterAllowed(address)(bool)' <router>");
    }
}
