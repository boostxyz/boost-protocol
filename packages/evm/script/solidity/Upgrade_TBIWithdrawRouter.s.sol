// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "./TBIWithdrawRouterOps.s.sol";

/// @title UpgradeTBIWithdrawRouter
/// @notice Deploys the current TBIWithdrawRouter implementation and points the proxy at it, and
///         allows the Relay Depository for cross-chain withdraws in the same batch.
/// @dev The implementation is deployed through CREATE2 by the broadcasting key (anyone can deploy
///      it: it cannot be initialized). The `upgradeToAndCall` itself follows the proxy's owner
///      (see TBIWithdrawRouterOps): sent directly when the broadcasting key is the owner, printed
///      as timelock `scheduleBatch` / `executeBatch` payloads when the owner is the timelock, and
///      printed as a plain call for any other owner. Re-running after a timelock batch has been
///      queued prints its execute step.
///
///      Before upgrading, check the storage layout is append-only against the deployed version:
///        forge inspect TBIWithdrawRouter storage-layout
///
///      Environment variables:
///        BOOST_DEPLOYMENT_SALT          - CREATE2 salt (same as the other deploys)
///        WITHDRAW_ROUTER_PROXY          - optional; defaults to `TBIWithdrawRouter` in
///                                         deploys/<chainId>.json
///        RELAY_DEPOSITORY               - optional; Relay Depository v2 to allow for cross-chain
///                                         withdraws, default
///                                         0x4cd00e387622c35bddb9b4c962c136462338bc31. Skipped
///                                         when it has no code on this chain or is allowed.
///        WITHDRAW_ROUTER_UPGRADE_NONCE  - optional, default 0. Part of the timelock salt; bump it
///                                         to schedule an upgrade back to an implementation the
///                                         timelock has already upgraded to once.
contract UpgradeTBIWithdrawRouter is TBIWithdrawRouterOps {
    function run() external {
        TBIWithdrawRouter router = _requireProxy();
        address proxy = address(router);
        address currentImpl = _implementationOf(proxy);
        address owner = router.owner();

        console.log("========================================");
        console.log("Upgrade TBIWithdrawRouter");
        console.log("========================================");
        console.log("Proxy:               ", proxy);
        console.log("Owner:               ", owner);
        console.log("Current impl:        ", currentImpl);

        bytes memory implCode = type(TBIWithdrawRouter).creationCode;
        address newImpl = _getCreate2Address(implCode, "");
        console.log("New impl:            ", newImpl);
        bool needUpgrade = newImpl != currentImpl;

        // Cross-chain withdraws need the Relay Depository allowed. Do it in the same batch, after
        // the upgrade, so one owner action (or one timelock operation) covers both.
        address depository = _relayDepository();
        bool needDepository = depository != address(0) && !_isDepositoryAllowed(router, depository);
        if (depository == address(0)) {
            console.log("Relay Depository:     none on this chain; cross-chain withdraws stay off");
        } else {
            console.log("Relay Depository:    ", depository);
            console.log("  -> allowed:", !needDepository);
        }

        if (!needUpgrade && !needDepository) {
            console.log("  -> Implementation unchanged. Nothing to do.");
            return;
        }
        if (needUpgrade && _deploy2(implCode, "")) console.log("  -> Deployed new implementation");

        bytes[] memory payloads = new bytes[]((needUpgrade ? 1 : 0) + (needDepository ? 1 : 0));
        uint256 i;
        if (needUpgrade) payloads[i++] = abi.encodeCall(router.upgradeToAndCall, (newImpl, ""));
        if (needDepository) {
            payloads[i++] = abi.encodeCall(router.setBridgeDepositoryAllowed, (depository, true));
        }
        uint256 nonce = vm.envOr("WITHDRAW_ROUTER_UPGRADE_NONCE", uint256(0));

        if (_ownerCall(router, payloads, "tbi-withdraw-router-upgrade", nonce)) {
            require(_implementationOf(proxy) == newImpl, "proxy implementation mismatch");
            require(router.owner() == owner, "owner changed");
            require(depository == address(0) || router.isBridgeDepositoryAllowed(depository), "depository not allowed");
            console.log("[OK] Upgraded; owner preserved");
        }
    }
}
