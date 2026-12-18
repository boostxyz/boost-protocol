// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "./TBIWithdrawRouterOps.s.sol";

/// @title TransferOwnershipTBIWithdrawRouter
/// @notice Hands the TBIWithdrawRouter from its testing owner to the TBIForwarder
///         TimelockController, after which allowlist changes and upgrades wait out the timelock.
/// @dev The transfer is a single step and cannot be undone by the old owner, so the script
///      refuses a new owner that is not a TimelockController with a non-zero delay, and one that
///      differs from `TBIForwarderTimelock` in deploys/<chainId>.json when that entry exists.
///      It sends `transferOwnership` when the broadcasting key is the current owner and otherwise
///      prints the call for the owner (a Safe) to send.
///
///      Environment variables:
///        WITHDRAW_ROUTER_NEW_OWNER  - the TBIForwarder TimelockController
///        WITHDRAW_ROUTER_PROXY      - optional; defaults to `TBIWithdrawRouter` in
///                                     deploys/<chainId>.json
contract TransferOwnershipTBIWithdrawRouter is TBIWithdrawRouterOps {
    function run() external {
        TBIWithdrawRouter router = _requireProxy();
        address newOwner = vm.envAddress("WITHDRAW_ROUTER_NEW_OWNER");
        address owner = router.owner();

        console.log("========================================");
        console.log("Transfer TBIWithdrawRouter ownership");
        console.log("========================================");
        console.log("Proxy:         ", address(router));
        console.log("Current owner: ", owner);
        console.log("New owner:     ", newOwner);

        if (owner == newOwner) {
            console.log("  -> Already owned by the new owner. Nothing to do.");
            return;
        }

        (bool isTimelock, uint256 minDelay) = _timelockDelay(newOwner);
        require(isTimelock, "WITHDRAW_ROUTER_NEW_OWNER is not a TimelockController");
        require(minDelay > 0, "WITHDRAW_ROUTER_NEW_OWNER has no delay");
        console.log("  -> TimelockController, minDelay (s):", minDelay);

        address recorded = _recordedTimelock();
        require(
            recorded == address(0) || recorded == newOwner,
            "WITHDRAW_ROUTER_NEW_OWNER != TBIForwarderTimelock in deploys json"
        );

        bytes[] memory payloads = new bytes[](1);
        payloads[0] = abi.encodeCall(router.transferOwnership, (newOwner));
        if (_ownerCall(router, payloads, "tbi-withdraw-router-transfer-ownership", 0)) {
            require(router.owner() == newOwner, "ownership not transferred");
            console.log("[OK] Owner is now the timelock");
        }
    }

    function _recordedTimelock() internal view returns (address timelock) {
        try vm.readFile(_buildJsonDeployPath()) returns (string memory json) {
            if (vm.keyExistsJson(json, ".TBIForwarderTimelock")) {
                timelock = vm.parseJsonAddress(json, ".TBIForwarderTimelock");
            }
        } catch {}
    }
}
