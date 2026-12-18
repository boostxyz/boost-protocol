// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "./Util.s.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {TBIWithdrawRouter} from "contracts/timebased/TBIWithdrawRouter.sol";

/// @title TBIWithdrawRouterOps
/// @notice Shared plumbing for the TBIWithdrawRouter scripts: finding the proxy, and getting an
///         owner-only call executed whoever the owner currently is.
/// @dev The router starts out owned by a plain account (an EOA or Safe) and is handed to the
///      TBIForwarder TimelockController after testing. An owner call therefore takes one of three
///      routes, picked from the on-chain owner:
///        - the broadcasting key is the owner: the script sends the call itself;
///        - the owner is a TimelockController: the script prints the `schedule` / `execute`
///          calldata the team Safe routes through it (schedule -> wait minDelay -> execute);
///        - anything else (a Safe): the script prints the call for the owner to send.
abstract contract TBIWithdrawRouterOps is ScriptUtils {
    bytes32 internal constant ERC1967_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev Relay Depository v2, the contract cross-chain withdraws pay Relay through. Relay
    ///      `/chains` lists it under `protocol.v2.depository`; it has this address on Ethereum,
    ///      Optimism, Polygon, Worldchain, HyperEVM, Robinhood, Base and Arbitrum (the address the
    ///      TBI backend pins). Confirm it against `/chains` for any other chain.
    address internal constant DEFAULT_RELAY_DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;

    string internal constant DEPOSITORY_LABEL = "tbi-withdraw-router-depository";

    /// @dev The Relay Depository to allow for cross-chain withdraws: RELAY_DEPOSITORY when set,
    ///      else the default. Returns address(0) when it has no code on this chain, which leaves
    ///      cross-chain withdraws off there.
    function _relayDepository() internal view returns (address depository) {
        depository = vm.envOr("RELAY_DEPOSITORY", DEFAULT_RELAY_DEPOSITORY);
        if (depository.code.length == 0) depository = address(0);
    }

    /// @dev False also for a proxy still on an implementation from before bridge mode.
    function _isDepositoryAllowed(TBIWithdrawRouter router, address depository) internal view returns (bool) {
        try router.isBridgeDepositoryAllowed(depository) returns (bool allowed) {
            return allowed;
        } catch {
            return false;
        }
    }

    /// @dev The key forge broadcasts with: DEPLOYER_PRIVATE_KEY when set, else the script sender.
    function _broadcaster() internal view virtual returns (address) {
        uint256 key = vm.envOr("DEPLOYER_PRIVATE_KEY", uint256(0));
        return key == 0 ? msg.sender : vm.addr(key);
    }

    /// @dev The router proxy: WITHDRAW_ROUTER_PROXY when set, else `TBIWithdrawRouter` in
    ///      deploys/<chainId>.json. Returns address(0) when there is no override and the recorded
    ///      address is missing or has no code (a reset or forked chain).
    function _recordedProxy() internal view returns (address proxy) {
        proxy = vm.envOr("WITHDRAW_ROUTER_PROXY", address(0));
        // A router named explicitly must exist: a mistyped address must not read as "none".
        require(proxy == address(0) || proxy.code.length > 0, "WITHDRAW_ROUTER_PROXY has no code on this chain");
        if (proxy == address(0)) {
            try vm.readFile(_buildJsonDeployPath()) returns (string memory json) {
                if (vm.keyExistsJson(json, ".TBIWithdrawRouter")) {
                    proxy = vm.parseJsonAddress(json, ".TBIWithdrawRouter");
                }
            } catch {}
        }
        if (proxy.code.length == 0) proxy = address(0);
    }

    function _requireProxy() internal view returns (TBIWithdrawRouter router) {
        address proxy = _recordedProxy();
        require(proxy != address(0), "No TBIWithdrawRouter proxy: set WITHDRAW_ROUTER_PROXY");
        router = TBIWithdrawRouter(payable(proxy));
    }

    function _implementationOf(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))));
    }

    /// @dev (true, minDelay) when `account` answers `getMinDelay()` like a TimelockController.
    function _timelockDelay(address account) internal view returns (bool isTimelock, uint256 minDelay) {
        if (account.code.length == 0) return (false, 0);
        try TimelockController(payable(account)).getMinDelay() returns (uint256 delay) {
            return (true, delay);
        } catch {
            return (false, 0);
        }
    }

    function _ensureDeploymentsFileExists() internal {
        string memory path = _buildJsonDeployPath();
        try vm.readFile(path) returns (string memory) {}
        catch {
            vm.writeJson("{}", path);
        }
    }

    /// @dev Gets `payloads[i]` called on `target` as the router's owner, by whichever route the
    ///      current owner allows. `label` names the operation and is part of the timelock salt;
    ///      `nonce` lets an identical batch be scheduled again after it has been executed once.
    /// @return sent True when the calls were broadcast by this script.
    function _ownerCall(TBIWithdrawRouter router, bytes[] memory payloads, string memory label, uint256 nonce)
        internal
        returns (bool sent)
    {
        address owner = router.owner();
        address target = address(router);

        if (owner == _broadcaster()) {
            for (uint256 i; i < payloads.length; ++i) {
                // Signed by the owner itself, so a CLI signer that differs from the key this route
                // was chosen for fails in forge instead of as an Unauthorized revert.
                vm.broadcast(owner);
                (bool ok, bytes memory ret) = target.call(payloads[i]);
                if (!ok) {
                    assembly ("memory-safe") {
                        revert(add(ret, 0x20), mload(ret))
                    }
                }
            }
            console.log("  -> Sent by the owner key:", owner);
            return true;
        }

        (bool isTimelock,) = _timelockDelay(owner);
        if (isTimelock) {
            _printTimelockBatch(
                TimelockController(payable(owner)), target, payloads, _timelockSalt(target, label, nonce)
            );
            return false;
        }

        console.log("\nThe owner is not the broadcasting key. Send from the owner:", owner);
        for (uint256 i; i < payloads.length; ++i) {
            console.log("to:  ", target);
            console.log("data:");
            console.logBytes(payloads[i]);
        }
        return false;
    }

    function _timelockSalt(address target, string memory label, uint256 nonce) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(label, target, nonce));
    }

    function _batchId(TimelockController tl, address target, bytes[] memory payloads, bytes32 salt)
        internal
        view
        returns (bytes32)
    {
        (address[] memory targets, uint256[] memory values) = _batchShape(target, payloads.length);
        return tl.hashOperationBatch(targets, values, payloads, bytes32(0), salt);
    }

    function _batchShape(address target, uint256 count)
        internal
        pure
        returns (address[] memory targets, uint256[] memory values)
    {
        targets = new address[](count);
        values = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            targets[i] = target;
        }
    }

    /// @dev Prints paste-ready `scheduleBatch` / `executeBatch` calldata. predecessor = 0.
    function _printTimelockBatch(TimelockController tl, address target, bytes[] memory payloads, bytes32 salt)
        internal
        view
    {
        (address[] memory targets, uint256[] memory values) = _batchShape(target, payloads.length);
        bytes32 opId = tl.hashOperationBatch(targets, values, payloads, bytes32(0), salt);

        console.log("\n--- Route via Safe -> timelock ---");
        console.log("Timelock:      ", address(tl));
        console.log("minDelay (s):  ", tl.getMinDelay());
        console.log("calls in batch:", targets.length);
        console.log("salt:          ", vm.toString(salt));
        console.log("operation id:  ", vm.toString(opId));

        if (tl.isOperationDone(opId)) {
            console.log("\nThis exact batch was already executed.");
            console.log("To run it again, re-run with the script's nonce variable bumped.");
            return;
        }

        if (tl.isOperationPending(opId)) {
            console.log("\nBatch already queued. executable at (unix):", tl.getTimestamp(opId));
        } else {
            console.log("\n1) Safe queues on the timelock - scheduleBatch(...) calldata:");
            console.logBytes(
                abi.encodeCall(tl.scheduleBatch, (targets, values, payloads, bytes32(0), salt, tl.getMinDelay()))
            );
            console.log("\n2) after minDelay, anyone executes:");
        }
        console.log("executeBatch(...) calldata:");
        console.logBytes(abi.encodeCall(tl.executeBatch, (targets, values, payloads, bytes32(0), salt)));
    }

    function _isBroadcast() internal view returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
    }
}
