// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import "./TBIWithdrawRouterOps.s.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @title DeployTBIWithdrawRouter
/// @notice Deploys the TBIWithdrawRouter (atomic ERC-4626 redeem + swap or bridge) as a UUPS proxy
///         and allowlists the Relay and LI.FI routers and the Relay Depository on it.
/// @dev Deploys the implementation and an ERC-1967 proxy through CREATE2. The proxy's constructor
///      runs `initialize(WITHDRAW_ROUTER_OWNER)`, so ownership is set in the deployment
///      transaction and cannot be claimed by anyone else.
///
///      The owner manages the allowlist and authorizes upgrades. It does not have to be the
///      timelock: deploy with a testing owner (ideally a Safe, or the deployer key) and hand the
///      router to the TBIForwarder TimelockController with TransferOwnership_TBIWithdrawRouter
///      once testing is done. Until then that owner can upgrade without delay.
///
///      Allowlisting follows the current owner (see TBIWithdrawRouterOps): sent directly when the
///      broadcasting key owns the router, printed as timelock payloads when a timelock does, and
///      printed as plain calls for any other owner.
///
///      Re-running is safe. An existing proxy (WITHDRAW_ROUTER_PROXY, or `TBIWithdrawRouter` in
///      deploys/<chainId>.json) is reused and never redeployed, routers already allowed are left
///      alone, and a queued timelock batch prints only its execute step. To change the code of an
///      existing proxy use Upgrade_TBIWithdrawRouter: the proxy address depends on the
///      implementation it was first deployed with, so a fresh deploy after a code change would
///      create a second, unrelated router.
///
///      Same address on every chain. The proxy address is a function of the CREATE2 factory
///      (forge's 0x4e59...956C), BOOST_DEPLOYMENT_SALT, the ERC1967Proxy creation code, the
///      implementation address (itself the salt plus the implementation's creation code,
///      compiler metadata included) and WITHDRAW_ROUTER_OWNER. Nothing chain-specific goes in:
///      the Relay and LI.FI addresses are allowlisted afterwards. So one salt, one owner and one
///      build (the same commit and foundry.toml; even a comment edit in the contract changes its
///      metadata hash) give one address everywhere. Use an owner that is the same account on
///      every chain, such as the deployer EOA; a Safe is a different contract per chain. A chain
///      added after the router has been upgraded gets the shared address only by deploying from
///      the commit of the first deployment and then running Upgrade_TBIWithdrawRouter. Pin the
///      address with WITHDRAW_ROUTER_EXPECTED_PROXY so a run that would land elsewhere stops
///      before it sends anything.
///
///      Replacing a router instead of upgrading it: WITHDRAW_ROUTER_FRESH=true deploys the
///      current build at its own address even though a router is already recorded. The old
///      router is not touched: it keeps its owner and allowlist, and nothing points the backend
///      away from it until TBI_WITHDRAW_ROUTER_ADDRESS is changed.
///
///      Environment variables:
///        BOOST_DEPLOYMENT_SALT            - CREATE2 salt (same as the other deploys)
///        WITHDRAW_ROUTER_OWNER            - initial owner; only read when deploying a new proxy
///        LIFI_DIAMOND                     - optional; overrides the LI.FI Diamond. By default
///                                           the script picks the Diamond LI.FI publishes for
///                                           the chain it runs on (see `_lifiDiamond`) and
///                                           refuses a chain it has no address for.
///        RELAY_APPROVAL_PROXY             - optional; Relay ApprovalProxy v3.2, default
///                                           0x5567954cd026cebfe486062cb75848e0f1c12e58
///        RELAY_DEPOSITORY                 - optional; Relay Depository v2 for cross-chain
///                                           withdraws, default
///                                           0x4cd00e387622c35bddb9b4c962c136462338bc31. Skipped
///                                           when it has no code on this chain.
///        WITHDRAW_ROUTER_PROXY            - optional; an existing proxy to reuse
///        WITHDRAW_ROUTER_FRESH            - optional, default false. Ignore WITHDRAW_ROUTER_PROXY
///                                           and the recorded proxy, and deploy the current
///                                           build (or reuse it where it is already deployed).
///                                           Unset it again afterwards.
///        WITHDRAW_ROUTER_EXPECTED_PROXY   - optional; the address a new proxy must get. The
///                                           script stops before deploying if this build, salt
///                                           and owner give any other address.
///        WITHDRAW_ROUTER_ALLOWLIST_NONCE  - optional, default 0. Part of the timelock salt; bump
///                                           it to schedule a batch identical to one the timelock
///                                           has already executed (e.g. re-allowing a router that
///                                           was removed in between).
contract DeployTBIWithdrawRouter is TBIWithdrawRouterOps {
    /// @dev Relay ApprovalProxy v3.2 (same address on every chain Relay lists it for).
    address internal constant DEFAULT_RELAY_APPROVAL_PROXY = 0x5567954cD026CEbFE486062cb75848e0f1c12E58;

    string internal constant ALLOWLIST_LABEL = "tbi-withdraw-router-allowlist";

    function run() external {
        address relay = vm.envOr("RELAY_APPROVAL_PROXY", DEFAULT_RELAY_APPROVAL_PROXY);
        address lifi = _lifiDiamond();

        require(relay.code.length > 0, "RELAY_APPROVAL_PROXY has no code on this chain");
        require(lifi.code.length > 0, "LI.FI Diamond has no code on this chain");
        require(relay != lifi, "RELAY_APPROVAL_PROXY == LIFI_DIAMOND");

        console.log("========================================");
        console.log("Deploy TBIWithdrawRouter");
        console.log("========================================");
        console.log("Relay ApprovalProxy: ", relay);
        console.log("LI.FI Diamond:       ", lifi);

        // The flag is read first: a fresh deploy ignores WITHDRAW_ROUTER_PROXY entirely, so it
        // must not fail on one that names no contract here.
        address existing;
        if (vm.envOr("WITHDRAW_ROUTER_FRESH", false)) {
            console.log("WITHDRAW_ROUTER_FRESH: any existing router is ignored and left as it is.");
        } else {
            existing = _recordedProxy();
        }
        TBIWithdrawRouter router = TBIWithdrawRouter(payable(existing));
        if (address(router) == address(0)) {
            router = _deployProxy(vm.envAddress("WITHDRAW_ROUTER_OWNER"));
        } else {
            console.log("TBIWithdrawRouter:    ", address(router));
            console.log("  -> Existing proxy reused");
        }

        address owner = router.owner();
        (bool isTimelock, uint256 minDelay) = _timelockDelay(owner);
        console.log("Implementation:      ", _implementationOf(address(router)));
        console.log("Owner:               ", owner);
        if (isTimelock) {
            console.log("  -> TimelockController, minDelay (s):", minDelay);
        } else {
            console.log("  -> NOT a timelock: this owner can upgrade without delay.");
            console.log("     Hand over with TransferOwnership_TBIWithdrawRouter after testing.");
        }

        // Only record a real deployment: a dry run must not leave a phantom address behind.
        if (_isBroadcast()) {
            _ensureDeploymentsFileExists();
            vm.writeJson(vm.toString(address(router)), _buildJsonDeployPath(), ".TBIWithdrawRouter");
        }

        _allowlist(router, relay, lifi);
        _allowDepository(router);
    }

    /// @dev Allows the Relay Depository for cross-chain withdraws, unless it is already allowed
    ///      or absent on this chain. A proxy still on an implementation from before bridge mode
    ///      is left to Upgrade_TBIWithdrawRouter, which upgrades and allows in one batch.
    function _allowDepository(TBIWithdrawRouter router) internal {
        address depository = _relayDepository();
        console.log("\n--- Bridge depository ---");
        if (depository == address(0)) {
            console.log("No Relay Depository on this chain: cross-chain withdraws stay off.");
            return;
        }
        console.log("Relay Depository: ", depository);
        try router.isBridgeDepositoryAllowed(depository) returns (bool allowed) {
            if (allowed) {
                console.log("Already allowed. Nothing to do.");
                return;
            }
        } catch {
            console.log("This proxy predates bridge mode: run Upgrade_TBIWithdrawRouter.");
            return;
        }

        bytes[] memory payloads = new bytes[](1);
        payloads[0] = abi.encodeCall(TBIWithdrawRouter.setBridgeDepositoryAllowed, (depository, true));
        uint256 nonce = vm.envOr("WITHDRAW_ROUTER_ALLOWLIST_NONCE", uint256(0));
        if (_ownerCall(router, payloads, DEPOSITORY_LABEL, nonce) && _isBroadcast()) {
            require(router.isBridgeDepositoryAllowed(depository), "depository not allowed");
        }
    }

    /// @dev The LI.FI Diamond for the chain the script runs on. LI.FI deploys it to
    ///      0x1231DEB6...4EaE on most chains but not all, so the address is looked up by chain id
    ///      rather than assumed. Source: `LiFiDiamond` in lifinance/contracts
    ///      deployments/<network>.json (read 2026-12-16), the list behind
    ///      https://docs.li.fi/introduction/lifi-architecture/smart-contract-addresses.
    ///      A chain missing here reverts: add it from that list, or pass LIFI_DIAMOND.
    function _lifiDiamond() internal view returns (address lifi) {
        lifi = vm.envOr("LIFI_DIAMOND", address(0));
        if (lifi != address(0)) return lifi;

        uint256 id = block.chainid;
        if (id == 1 || id == 10 || id == 137 || id == 480 || id == 8453 || id == 42161 || id == 42220) {
            return 0x1231DEB6f5749EF6cE6943a275A1D3E7486F4EaE;
        }
        if (id == 999) return 0x0a0758d937d1059c356D4714e57F5df0239bce1A; // HyperEVM
        if (id == 4663) return 0xB477751B76CF82d00a686A1232f5fCD772414Af3; // Robinhood
        if (id == 57073) return 0x864b314D4C5a0399368609581d3E8933a63b9232; // Ink
        revert("No LI.FI Diamond known for this chain: set LIFI_DIAMOND");
    }

    function _deployProxy(address owner) internal returns (TBIWithdrawRouter router) {
        require(owner != address(0), "WITHDRAW_ROUTER_OWNER is zero");

        bytes memory implCode = type(TBIWithdrawRouter).creationCode;
        address impl = _getCreate2Address(implCode, "");

        // The init call is a constructor argument, so the proxy is owned from its first block.
        bytes memory proxyCode = type(ERC1967Proxy).creationCode;
        bytes memory proxyArgs = abi.encode(impl, abi.encodeCall(TBIWithdrawRouter.initialize, (owner)));
        address proxy = _getCreate2Address(proxyCode, proxyArgs);
        console.log("TBIWithdrawRouter:    ", proxy);

        // Checked before anything is sent: a different build, salt or owner must not quietly
        // put this chain's router at an address of its own.
        address expected = vm.envOr("WITHDRAW_ROUTER_EXPECTED_PROXY", address(0));
        require(expected == address(0) || expected == proxy, "proxy address != WITHDRAW_ROUTER_EXPECTED_PROXY");

        if (_deploy2(implCode, "")) console.log("  -> Deployed implementation");
        if (_deploy2(proxyCode, proxyArgs)) console.log("  -> Deployed proxy");

        require(proxy.code.length > 0, "proxy has no code after deploy");
        router = TBIWithdrawRouter(payable(proxy));
        require(_implementationOf(proxy) == impl, "proxy implementation mismatch");
        require(router.owner() == owner, "router owner != WITHDRAW_ROUTER_OWNER");
    }

    /// @dev Allows the routers that are not allowed yet, as one batch of
    ///      `setSwapRouterAllowed(router, true)` calls.
    function _allowlist(TBIWithdrawRouter router, address relay, address lifi) internal {
        bool needRelay = !router.isSwapRouterAllowed(relay);
        bool needLifi = !router.isSwapRouterAllowed(lifi);

        console.log("\n--- Router allowlist ---");
        console.log("Relay allowed: ", !needRelay);
        console.log("LI.FI allowed: ", !needLifi);
        if (!needRelay && !needLifi) {
            console.log("\nBoth routers already allowed. Nothing to do.");
            return;
        }

        uint256 nonce = vm.envOr("WITHDRAW_ROUTER_ALLOWLIST_NONCE", uint256(0));
        bytes[] memory payloads = _allowlistPayloads(relay, needRelay, lifi, needLifi);

        // One router was allowed on its own while the two-router timelock batch is still queued.
        // A batch of just the other router hashes to a different operation id, so finish the
        // queued one instead of scheduling a second. Executing it is harmless for the router
        // that is already allowed.
        (bool isTimelock,) = _timelockDelay(router.owner());
        if (isTimelock && needRelay != needLifi) {
            bytes[] memory both = _allowlistPayloads(relay, true, lifi, true);
            TimelockController tl = TimelockController(payable(router.owner()));
            bytes32 bothId = _batchId(tl, address(router), both, _timelockSalt(address(router), ALLOWLIST_LABEL, nonce));
            if (tl.isOperationPending(bothId)) {
                console.log("\nThe batch allowing both routers is still queued; finish that one.");
                payloads = both;
            }
        }

        if (_ownerCall(router, payloads, ALLOWLIST_LABEL, nonce) && _isBroadcast()) {
            require(router.isSwapRouterAllowed(relay) && router.isSwapRouterAllowed(lifi), "allowlist not applied");
        }
        console.log("\nverify: cast call", address(router), "'isSwapRouterAllowed(address)(bool)' <router>");
    }

    function _allowlistPayloads(address relay, bool needRelay, address lifi, bool needLifi)
        internal
        pure
        returns (bytes[] memory payloads)
    {
        payloads = new bytes[]((needRelay ? 1 : 0) + (needLifi ? 1 : 0));
        uint256 i;
        if (needRelay) payloads[i++] = abi.encodeCall(TBIWithdrawRouter.setSwapRouterAllowed, (relay, true));
        if (needLifi) payloads[i++] = abi.encodeCall(TBIWithdrawRouter.setSwapRouterAllowed, (lifi, true));
    }
}
