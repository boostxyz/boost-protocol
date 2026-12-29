// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import {Ownable} from "@solady/auth/Ownable.sol";
import {Initializable} from "@solady/utils/Initializable.sol";
import {UUPSUpgradeable} from "@solady/utils/UUPSUpgradeable.sol";
import {ReentrancyGuard} from "@solady/utils/ReentrancyGuard.sol";
import {SafeTransferLib} from "@solady/utils/SafeTransferLib.sol";

/// @notice The ERC-4626 surface the router depends on.
interface IERC4626Redeem {
    function asset() external view returns (address);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
}

/// @notice EIP-2612 permit, as implemented by ERC-4626 share tokens such as Morpho vaults.
interface IERC20Permit {
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
}

/// @notice The ERC-20 surface the router reads balances through.
interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice Parameters for `withdrawERC4626AndSwap`. There is deliberately no owner and no receiver:
/// the shares redeemed are always `msg.sender`'s and every payout goes to `msg.sender`.
/// @param vault        The ERC-4626 vault to redeem from (the campaign target)
/// @param shares       Vault shares redeemed from msg.sender
/// @param swapRouter   Allowlisted aggregator contract: both the approval spender and the call target
/// @param swapAmountIn Amount of `vault.asset()` the swap consumes (the amount the aggregator quote
///                     was built for). The redeem must pay out at least this much; any excess is
///                     returned to msg.sender as the asset.
/// @param swapCalldata Aggregator calldata, built with this contract as sender and recipient
/// @param tokenOut     Token msg.sender receives; address(0) = native
/// @param minAmountOut Minimum `tokenOut` this contract must receive for msg.sender, measured by
///                     balance delta. Must be non-zero.
/// @param deadline     Unix time (seconds) after which the call reverts
struct WithdrawSwapParams {
    address vault;
    uint256 shares;
    address swapRouter;
    uint256 swapAmountIn;
    bytes swapCalldata;
    address tokenOut;
    uint256 minAmountOut;
    uint256 deadline;
}

/// @notice The Relay Depository surface the router depends on. `depositErc20` pulls `amount` of
/// `token` from its caller and credits it to order `id` on behalf of `depositor`.
interface IRelayDepository {
    function depositErc20(address depositor, address token, uint256 amount, bytes32 id) external;
}

/// @notice Parameters for `withdrawERC4626AndBridge`. As with a swap there is no owner and no
/// receiver: the shares redeemed are always `msg.sender`'s, the deposit is always credited to
/// `msg.sender`, and anything not bridged is returned to `msg.sender`.
/// @param vault          The ERC-4626 vault to redeem from (the campaign target)
/// @param shares         Vault shares redeemed from msg.sender
/// @param depository     Allowlisted Relay Depository on this chain
/// @param bridgeAmountIn Amount of `vault.asset()` deposited for the order (the amount the Relay
///                       quote was built for). The redeem must pay out at least this much; any
///                       excess is returned to msg.sender as the asset.
/// @param orderId        Relay's id for the cross-chain order this deposit pays for. Must be
///                       non-zero. It is opaque to this contract: see the bridge notes below.
/// @param deadline       Unix time (seconds) after which the call reverts
struct WithdrawBridgeParams {
    address vault;
    uint256 shares;
    address depository;
    uint256 bridgeAmountIn;
    bytes32 orderId;
    uint256 deadline;
}

/// @notice An EIP-2612 signature over (owner = msg.sender, spender = this contract, value = shares).
struct SharePermit {
    uint256 deadline;
    uint8 v;
    bytes32 r;
    bytes32 s;
}

/// @title TBIWithdrawRouter
/// @notice Redeems a caller's ERC-4626 vault shares and, in one transaction, either swaps the
/// proceeds into a token of the caller's choice through an allowlisted aggregator, or deposits
/// them with Relay for delivery on another chain.
/// @dev A standalone UUPS proxy. It lives outside the TBIForwarder because the forwarder has no
/// room left under the EIP-170 size limit.
///
/// Trust model. The owner can do two things: change the allowlists (swap routers and bridge
/// depositories) and upgrade the implementation. The upgrade is the power that matters: a new implementation runs with this
/// proxy's address, so it could spend any vault-share allowance a wallet has left standing to the
/// proxy. Users are therefore safe from the owner only to the extent that (a) they grant no
/// standing allowance (`withdrawERC4626AndSwapWithPermit` signs for the exact shares and spends
/// them in the same transaction, and an `approve` for the exact shares is used up by the call), and
/// (b) the owner cannot upgrade without notice. The owner is meant to be the TBIForwarder
/// TimelockController, whose delay gives users time to revoke before an upgrade lands. While the
/// owner is any other account (an EOA or Safe during testing), that account can upgrade
/// immediately and must be trusted like a custodian of every standing allowance.
///
/// Custody properties of THIS implementation. The contract holds funds only inside a call and has
/// no function that moves tokens other than the withdraw entry points. The swap entry points pay
/// `msg.sender` only; the bridge entry points pay `msg.sender` and an allowlisted Relay Depository
/// (see "Bridge mode" below):
///  - There is no rescue or sweep function. Anything sent to this contract outside a withdraw
///    call (a mistaken transfer, a stray aggregator refund) stays locked unless a later
///    implementation adds a way out.
///  - Shares are always redeemed from `msg.sender` and every payout goes to `msg.sender`. No
///    parameter names another owner or recipient, so a share allowance granted to this contract
///    can only ever be spent by the wallet that granted it.
///  - Each call ends with this contract holding exactly the asset, output-token and native
///    balances it held before the call: all three are snapshotted up front and only the amounts
///    above the snapshots are paid out. Balances that predate a call can therefore not be claimed
///    by any caller, and a call cannot leave anything behind.
///  - The aggregator is approved for exactly `swapAmountIn` of the asset for the duration of the
///    swap and the approval is reset to zero right after, so no allowance from this contract
///    survives a call.
///
/// Bridge mode (`withdrawERC4626AndBridge`). The output of a cross-chain withdraw arrives on
/// another chain, so this contract cannot measure it and there is no `minAmountOut`. What it
/// enforces instead is where the redeemed asset goes: only into an owner-allowlisted Relay
/// Depository, through the typed `depositErc20(msg.sender, asset, amount, orderId)` call, never
/// through caller-supplied calldata. The deposit is credited to `msg.sender`, exactly
/// `bridgeAmountIn` leaves this contract, and the rest of the redeem is returned. What this
/// contract can NOT check is what `orderId` stands for: the destination chain, token, amount and
/// recipient, and the refund address, are terms of an order agreed with Relay off-chain and
/// committed to by that id. A caller who passes the id of an order they did not request, or a
/// made-up id, has still only moved their own funds into Relay under their own address as
/// depositor, but getting them back out is then up to Relay. Filling the order, or refunding it
/// on this chain if it cannot be filled, is likewise Relay's solver's job: the same trust any
/// Relay bridge asks for. An allowlisted depository must (a) only pull from its direct caller and
/// (b) be Relay's audited Depository for this chain.
///
/// Upgrade rules. State variables are append-only (shrink `__gap` by what is added); Solady's
/// Ownable, Initializable, UUPS and ReentrancyGuard all keep their state in fixed pseudo-random
/// slots, outside the sequential layout. Native output reaches this contract through the proxy's
/// delegatecall, which needs more than the 2300 gas of `transfer`/`send`: an aggregator must pay
/// native with a plain call (Relay and LI.FI do).
///
/// The allowlist is the trust boundary for the swap, which is an arbitrary call with
/// caller-supplied calldata. An allowlisted router must (a) only ever pull tokens from its direct
/// caller, never from an address named in calldata, and (b) give this contract no standing
/// privileges. Relay's ApprovalProxy and the LI.FI Diamond both satisfy this. The vault, by
/// contrast, is NOT allowlisted and may be hostile: a hostile vault can only waste its caller's
/// gas, because everything paid out is a balance delta this very call produced.
contract TBIWithdrawRouter is Initializable, UUPSUpgradeable, Ownable, ReentrancyGuard {
    using SafeTransferLib for address;

    /// @notice Emitted when `user` redeems vault shares and swaps the proceeds in one transaction.
    /// `assets` is what the redeem paid this contract (by balance delta); `amountOut` is the
    /// `tokenOut` (address(0) = native) paid to `user`. The shares are burned from `user` directly
    /// by the vault, so reward indexing sees an ordinary withdrawal.
    event WithdrawSwap(
        address indexed user,
        address indexed vault,
        address indexed tokenOut,
        uint256 shares,
        uint256 assets,
        uint256 amountOut,
        address swapRouter
    );

    /// @notice Emitted when the owner allows or disallows an aggregator router.
    event SwapRouterAllowedSet(address indexed router, bool allowed);

    /// @notice Emitted when `user` redeems vault shares and deposits the proceeds into a Relay
    /// Depository for a cross-chain order, in one transaction. `assets` is what the redeem paid
    /// this contract (by balance delta); `bridged` of `asset` went to `depository` for `orderId`,
    /// credited to `user`. The remainder of `assets` was returned to `user`.
    event WithdrawBridge(
        address indexed user,
        address indexed vault,
        address indexed depository,
        address asset,
        uint256 shares,
        uint256 assets,
        uint256 bridged,
        bytes32 orderId
    );

    /// @notice Emitted when the owner allows or disallows a Relay Depository.
    event BridgeDepositoryAllowedSet(address indexed depository, bool allowed);

    /// @notice Thrown when a withdraw-and-swap is executed after its deadline
    error DeadlineExpired();

    /// @notice Thrown when `swapRouter` is not on the owner-managed allowlist
    error SwapRouterNotWhitelisted(address router);

    /// @notice Thrown when `shares` or `swapAmountIn` is zero, or `swapCalldata` is empty
    error EmptySwap();

    /// @notice Thrown when `minAmountOut` is zero, when `tokenOut` is the vault's own asset or its
    /// share token (use a plain redeem), or when `swapRouter` is the vault, the asset, `tokenOut` or
    /// this contract
    error InvalidWithdrawSwap();

    /// @notice Thrown when the redeem pays out less of the asset than the swap was quoted for
    error InsufficientAssets(uint256 assets, uint256 swapAmountIn);

    /// @notice Thrown when the swap leaves this contract holding less of the vault's asset than it
    /// held before the call, i.e. the asset debited more than the approved `swapAmountIn`
    error AssetBalanceDecreased(uint256 balance, uint256 baseline);

    /// @notice Thrown when a call would end with a balance other than the one it started with:
    /// the payout debited `token` below what this contract held before the call (an output token
    /// that charges its sender), or native currency (`token` = address(0)) arrived during the
    /// payouts and would be left behind
    error SettlementImbalance(address token, uint256 balance, uint256 baseline);

    /// @notice Thrown when the swap delivers less than `minAmountOut`
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);

    /// @notice Thrown when `depository` is not on the owner-managed depository allowlist
    error BridgeDepositoryNotWhitelisted(address depository);

    /// @notice Thrown when `shares`, `bridgeAmountIn` or `orderId` is zero
    error EmptyBridge();

    /// @notice Thrown when `depository` is the vault, the asset or this contract
    error InvalidWithdrawBridge();

    /// @notice Thrown when the depository did not take exactly `bridgeAmountIn` of the asset:
    /// `left` is what remained of the redeemed `assets` after the deposit
    error BridgeAmountMismatch(uint256 assets, uint256 left, uint256 bridgeAmountIn);

    /// @notice Thrown when the depository ended up holding less of the asset than the deposit it
    /// recorded for the order (an asset that charges a transfer fee)
    error BridgeDepositShortfall(uint256 received, uint256 bridgeAmountIn);

    /// @dev Aggregator routers the owner has approved as swap targets.
    mapping(address router => bool allowed) private _allowedSwapRouters;

    /// @dev Relay Depositories the owner has approved as bridge deposit targets. Kept apart from
    /// the swap routers: a depository is only ever called through `depositErc20`, and a swap
    /// router must never be usable for an output this contract cannot measure.
    mapping(address depository => bool allowed) private _allowedBridgeDepositories;

    /// @dev Reserved for future state variables.
    uint256[48] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Set the owner of a freshly deployed proxy. Must run in the proxy's deployment
    /// transaction (as the proxy constructor's init call) so nobody else can claim ownership.
    /// @param owner_ The account that manages the allowlist and authorizes upgrades. Ownership
    /// moves through Solady's `transferOwnership` or its two-step handover.
    function initialize(address owner_) external initializer {
        require(owner_ != address(0), "Zero address owner");
        _initializeOwner(owner_);
    }

    /// @notice Accept native currency so an aggregator can deliver native output. Native currency
    /// sent outside a withdraw call is locked: no function pays out a pre-existing balance.
    receive() external payable {}

    // --- Router allowlist ---

    /// @notice Allow or disallow `router` as a swap target.
    /// @dev The allowlist is the trust boundary for the swap's arbitrary external call. Only add a
    /// router that pulls tokens from its direct caller alone and grants this contract no standing
    /// privileges; never add a token, a vault or a generic multicall contract.
    /// @param router  The aggregator contract (approval spender and call target)
    /// @param allowed Whether the router may be used
    function setSwapRouterAllowed(address router, bool allowed) external onlyOwner {
        _allowedSwapRouters[router] = allowed;
        emit SwapRouterAllowedSet(router, allowed);
    }

    /// @notice Whether `router` is currently permitted as a swap target.
    function isSwapRouterAllowed(address router) external view returns (bool) {
        return _allowedSwapRouters[router];
    }

    /// @notice Allow or disallow `depository` as the deposit target of a cross-chain withdraw.
    /// @dev Only ever add Relay's Depository for this chain. The redeemed asset is approved to it
    /// and handed over by `depositErc20`; nothing on this chain comes back.
    /// @param depository The Relay Depository contract
    /// @param allowed    Whether the depository may be used
    function setBridgeDepositoryAllowed(address depository, bool allowed) external onlyOwner {
        _allowedBridgeDepositories[depository] = allowed;
        emit BridgeDepositoryAllowedSet(depository, allowed);
    }

    /// @notice Whether `depository` is currently permitted as a bridge deposit target.
    function isBridgeDepositoryAllowed(address depository) external view returns (bool) {
        return _allowedBridgeDepositories[depository];
    }

    // --- Upgrades ---

    /// @dev Only the owner may upgrade. See the trust model in the contract docs.
    function _authorizeUpgrade(address) internal override onlyOwner {}

    // --- Withdraw and swap ---

    /// @notice Redeem `p.shares` of an ERC-4626 vault from msg.sender and swap the proceeds into
    /// `p.tokenOut` through an allowlisted aggregator, paying msg.sender, in one transaction.
    /// msg.sender must have approved this contract for `p.shares` of the vault's share token (the
    /// vault address), or use `withdrawERC4626AndSwapWithPermit`.
    /// @dev Security properties:
    ///  - Owner and recipient are fixed to msg.sender: the redeem is
    ///    `redeem(shares, address(this), msg.sender)` and every transfer out goes to msg.sender.
    ///  - `assets` is the asset balance delta across the redeem, never the vault's return value,
    ///    so a vault that over-reports (or an asset that charges a transfer fee) cannot make the
    ///    swap spend more than actually arrived. `assets < swapAmountIn` reverts.
    ///  - The router is approved for exactly `p.swapAmountIn` and the approval is zeroed after the
    ///    call. A router that pulls less leaves the remainder here, and it is refunded.
    ///  - `amountOut` is the `tokenOut` balance delta across the redeem and the swap, never router
    ///    return data. Below `minAmountOut` reverts, so a hostile or stale route can at worst fail
    ///    the caller's own transaction.
    ///  - Snapshots of the asset, `tokenOut` and native balances are taken before the redeem. The
    ///    call pays out exactly what sits above them: the full `tokenOut` delta, any asset the
    ///    swap did not consume (redeem surplus, an under-pull, or an input refund from the
    ///    router), and any native currency a router returned as dust. Balances that predate the
    ///    call are never touched.
    ///  - `nonReentrant` blocks the vault, the router and token hooks from re-entering either
    ///    entry point. All amounts are fixed and the event is emitted before the first payout.
    ///  - A `tokenOut` that charges a transfer fee delivers less than `amountOut` to msg.sender:
    ///    `minAmountOut` bounds what this contract receives, not what such a token passes on.
    /// @param p The withdraw-and-swap parameters
    /// @return amountOut The amount of `p.tokenOut` paid to msg.sender
    function withdrawERC4626AndSwap(WithdrawSwapParams calldata p) external nonReentrant returns (uint256 amountOut) {
        return _withdrawERC4626AndSwap(p);
    }

    /// @notice `withdrawERC4626AndSwap` preceded by an EIP-2612 permit for exactly `p.shares`, so
    /// no separate approval transaction and no standing allowance is needed.
    /// @dev The permit is best-effort (try/catch): a permit is public once broadcast, and anyone
    /// can submit it first to consume the nonce. If that happens the allowance it granted is
    /// already in place and the call proceeds on it. Swallowing the failure is safe because the
    /// vault's `redeem` enforces the allowance itself: with no valid permit and no allowance the
    /// redeem reverts. The permit owner is always msg.sender, so a signature cannot be replayed
    /// here on behalf of another wallet.
    /// @param p      The withdraw-and-swap parameters
    /// @param permit Signature over (owner = msg.sender, spender = this contract, value = p.shares)
    /// @return amountOut The amount of `p.tokenOut` paid to msg.sender
    function withdrawERC4626AndSwapWithPermit(WithdrawSwapParams calldata p, SharePermit calldata permit)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        try IERC20Permit(p.vault)
            .permit(msg.sender, address(this), p.shares, permit.deadline, permit.v, permit.r, permit.s) {}
            catch {}
        return _withdrawERC4626AndSwap(p);
    }

    function _withdrawERC4626AndSwap(WithdrawSwapParams calldata p) internal returns (uint256 amountOut) {
        if (block.timestamp > p.deadline) revert DeadlineExpired();
        if (!_allowedSwapRouters[p.swapRouter]) revert SwapRouterNotWhitelisted(p.swapRouter);
        if (p.shares == 0 || p.swapAmountIn == 0 || p.swapCalldata.length == 0) revert EmptySwap();

        address asset = IERC4626Redeem(p.vault).asset();
        if (p.minAmountOut == 0 || p.tokenOut == asset || p.tokenOut == p.vault) revert InvalidWithdrawSwap();
        // The allowlist should never hold a token, a vault or this contract; refuse them anyway so
        // the arbitrary call can never be aimed at a contract this call also treats as a token.
        if (
            p.swapRouter == p.vault || p.swapRouter == asset || p.swapRouter == p.tokenOut
                || p.swapRouter == address(this)
        ) revert InvalidWithdrawSwap();

        // Snapshot pre-existing balances so payouts only ever return this call's own proceeds.
        uint256 baseAsset = IERC20Balance(asset).balanceOf(address(this));
        uint256 baseOut = _balanceOf(p.tokenOut);
        uint256 baseNative = address(this).balance;

        // Burns the shares straight from msg.sender (the vault spends msg.sender's allowance to
        // this contract). The return value is ignored in favour of the balance delta.
        IERC4626Redeem(p.vault).redeem(p.shares, address(this), msg.sender);
        uint256 assets = _above(IERC20Balance(asset).balanceOf(address(this)), baseAsset);
        if (assets < p.swapAmountIn) revert InsufficientAssets(assets, p.swapAmountIn);

        _executeSwap(p.swapRouter, asset, p.swapAmountIn, p.swapCalldata);

        // The exact approval caps the router at `swapAmountIn`, which the redeem delivered on top
        // of the snapshot, so the asset balance cannot end below it. An asset that debits its
        // holder beyond the transferred amount (or rebases down) could break that; refuse it
        // rather than let a swap consume a balance that predates this call.
        // What is left above the snapshot goes back to the caller: redeem surplus, an under-pull
        // or an input refund from the router.
        uint256 assetRefund = IERC20Balance(asset).balanceOf(address(this));
        if (assetRefund < baseAsset) revert AssetBalanceDecreased(assetRefund, baseAsset);
        assetRefund -= baseAsset;

        amountOut = _above(_balanceOf(p.tokenOut), baseOut);
        if (amountOut < p.minAmountOut) revert InsufficientOutput(amountOut, p.minAmountOut);

        // Every payout amount is fixed and the event emitted before the first transfer out.
        // With native output `amountOut` already is the whole native delta.
        uint256 nativeRefund = p.tokenOut == address(0) ? 0 : _above(address(this).balance, baseNative);

        emit WithdrawSwap(msg.sender, p.vault, p.tokenOut, p.shares, assets, amountOut, p.swapRouter);

        if (assetRefund != 0) asset.safeTransfer(msg.sender, assetRefund);
        if (p.tokenOut == address(0)) {
            msg.sender.safeTransferETH(amountOut);
        } else {
            p.tokenOut.safeTransfer(msg.sender, amountOut);
            if (nativeRefund != 0) msg.sender.safeTransferETH(nativeRefund);
        }
        _requireAssetKept(asset, baseAsset);
        _requireSettled(p.tokenOut, baseOut, baseNative);
    }

    // --- Withdraw and bridge ---

    /// @notice Redeem `p.shares` of an ERC-4626 vault from msg.sender and deposit `p.bridgeAmountIn`
    /// of the proceeds into an allowlisted Relay Depository for order `p.orderId`, credited to
    /// msg.sender, in one transaction. Relay then delivers the order's output on its destination
    /// chain. msg.sender must have approved this contract for `p.shares` of the vault's share
    /// token, or use `withdrawERC4626AndBridgeWithPermit`.
    /// @dev Security properties:
    ///  - Owner and depositor are fixed to msg.sender: the redeem is
    ///    `redeem(shares, address(this), msg.sender)` and the deposit is
    ///    `depositErc20(msg.sender, asset, bridgeAmountIn, orderId)`.
    ///  - There is no caller-supplied calldata. The only external calls are the vault's `asset`
    ///    and `redeem`, the asset's own ERC-20 functions, and `depositErc20` on an allowlisted
    ///    depository.
    ///  - `assets` is the asset balance delta across the redeem. `assets < bridgeAmountIn` reverts.
    ///  - The depository is approved for exactly `p.bridgeAmountIn` and the approval is zeroed
    ///    after the call. The call reverts unless exactly that amount left this contract, so the
    ///    amount Relay credits to the order is the amount the caller agreed to.
    ///  - The call also reverts unless the depository's own asset balance grew by at least that
    ///    amount. Relay credits the nominal amount, so an asset that charges a transfer fee would
    ///    otherwise leave the order funded short of what it was credited, and unfilled.
    ///  - Everything else the redeem paid out is returned to msg.sender as the asset, and the
    ///    call ends with the asset and native balances this contract started with.
    ///  - NOT enforced here: what the order pays out, where and to whom. See the bridge notes in
    ///    the contract docs. A caller must only pass an `orderId` Relay quoted for their own wallet
    ///    as recipient and refund address, for this asset and amount.
    /// @param p The withdraw-and-bridge parameters
    /// @return bridged The amount of the vault's asset deposited for the order
    function withdrawERC4626AndBridge(WithdrawBridgeParams calldata p) external nonReentrant returns (uint256 bridged) {
        return _withdrawERC4626AndBridge(p);
    }

    /// @notice `withdrawERC4626AndBridge` preceded by an EIP-2612 permit for exactly `p.shares`.
    /// @dev The permit is best-effort for the same reason as in
    /// `withdrawERC4626AndSwapWithPermit`: without a valid permit or an allowance the redeem
    /// reverts.
    /// @param p      The withdraw-and-bridge parameters
    /// @param permit Signature over (owner = msg.sender, spender = this contract, value = p.shares)
    /// @return bridged The amount of the vault's asset deposited for the order
    function withdrawERC4626AndBridgeWithPermit(WithdrawBridgeParams calldata p, SharePermit calldata permit)
        external
        nonReentrant
        returns (uint256 bridged)
    {
        try IERC20Permit(p.vault)
            .permit(msg.sender, address(this), p.shares, permit.deadline, permit.v, permit.r, permit.s) {}
            catch {}
        return _withdrawERC4626AndBridge(p);
    }

    function _withdrawERC4626AndBridge(WithdrawBridgeParams calldata p) internal returns (uint256 bridged) {
        if (block.timestamp > p.deadline) revert DeadlineExpired();
        if (!_allowedBridgeDepositories[p.depository]) revert BridgeDepositoryNotWhitelisted(p.depository);
        if (p.shares == 0 || p.bridgeAmountIn == 0 || p.orderId == bytes32(0)) revert EmptyBridge();

        address asset = IERC4626Redeem(p.vault).asset();
        // The allowlist should never hold a token, a vault or this contract; refuse them anyway.
        if (p.depository == p.vault || p.depository == asset || p.depository == address(this)) {
            revert InvalidWithdrawBridge();
        }

        // Snapshot pre-existing balances so the refund only ever returns this call's own proceeds.
        uint256 baseAsset = IERC20Balance(asset).balanceOf(address(this));
        uint256 baseNative = address(this).balance;

        IERC4626Redeem(p.vault).redeem(p.shares, address(this), msg.sender);
        uint256 assets = _above(IERC20Balance(asset).balanceOf(address(this)), baseAsset);
        if (assets < p.bridgeAmountIn) revert InsufficientAssets(assets, p.bridgeAmountIn);

        uint256 left = _depositForOrder(asset, p, baseAsset, assets);
        bridged = p.bridgeAmountIn;

        // A depository has no reason to send native currency here; return any that arrived
        // rather than strand it.
        uint256 nativeRefund = _above(address(this).balance, baseNative);

        emit WithdrawBridge(msg.sender, p.vault, p.depository, asset, p.shares, assets, bridged, p.orderId);

        if (left != 0) asset.safeTransfer(msg.sender, left);
        if (nativeRefund != 0) msg.sender.safeTransferETH(nativeRefund);
        _requireAssetKept(asset, baseAsset);
        uint256 nativeLeft = address(this).balance;
        if (nativeLeft != baseNative) revert SettlementImbalance(address(0), nativeLeft, baseNative);
    }

    /// @dev Deposits `p.bridgeAmountIn` of `asset` for the order under an exact approval that is
    /// zeroed again, crediting msg.sender, and checks both ends of the transfer.
    /// @param baseAsset This contract's asset balance before the redeem
    /// @param assets    What the redeem delivered on top of it
    /// @return left What remains of `assets` here, to be refunded
    function _depositForOrder(address asset, WithdrawBridgeParams calldata p, uint256 baseAsset, uint256 assets)
        internal
        returns (uint256 left)
    {
        uint256 baseDeposited = IERC20Balance(asset).balanceOf(p.depository);
        asset.safeApproveWithRetry(p.depository, p.bridgeAmountIn);
        IRelayDepository(p.depository).depositErc20(msg.sender, asset, p.bridgeAmountIn, p.orderId);
        asset.safeApproveWithRetry(p.depository, 0);

        // Exactly `bridgeAmountIn` must have left: less would credit the order with an amount
        // other than the one quoted, more is impossible under the exact approval unless the
        // asset debits its holder beyond the transferred amount.
        left = IERC20Balance(asset).balanceOf(address(this));
        if (left < baseAsset) revert AssetBalanceDecreased(left, baseAsset);
        left -= baseAsset;
        if (left > assets || assets - left != p.bridgeAmountIn) {
            revert BridgeAmountMismatch(assets, left, p.bridgeAmountIn);
        }
        // And it must have arrived in full: the depository credits the amount it was told, not
        // the amount it received.
        uint256 received = _above(IERC20Balance(asset).balanceOf(p.depository), baseDeposited);
        if (received < p.bridgeAmountIn) revert BridgeDepositShortfall(received, p.bridgeAmountIn);
    }

    /// @dev Read after the last payout, so it covers the asset refund and anything a payout's
    /// recipient does while it runs: an asset that debits more than it sends, or that the
    /// recipient can make debit this contract, must not be paid for out of the balance this
    /// contract held before the call.
    function _requireAssetKept(address asset, uint256 baseAsset) internal view {
        uint256 assetLeft = IERC20Balance(asset).balanceOf(address(this));
        if (assetLeft < baseAsset) revert AssetBalanceDecreased(assetLeft, baseAsset);
    }

    /// @dev The payouts must leave the balances this contract held before the call. An output
    /// token that debits more than it sends must not be paid for out of a pre-existing balance,
    /// and native currency that arrives while paying out (from a recipient's hook) was not
    /// counted in any payout, so it would be locked here: both revert.
    function _requireSettled(address tokenOut, uint256 baseOut, uint256 baseNative) internal view {
        if (tokenOut != address(0)) {
            uint256 outLeft = IERC20Balance(tokenOut).balanceOf(address(this));
            if (outLeft < baseOut) revert SettlementImbalance(tokenOut, outLeft, baseOut);
        }
        uint256 nativeLeft = address(this).balance;
        if (nativeLeft != baseNative) revert SettlementImbalance(address(0), nativeLeft, baseNative);
    }

    /// @dev Approves the allowlisted router for exactly `amountIn`, relays the aggregator calldata
    /// with no value, then resets the approval. Bubbles the router's revert data.
    function _executeSwap(address router, address inputToken, uint256 amountIn, bytes calldata data) internal {
        inputToken.safeApproveWithRetry(router, amountIn);
        (bool ok, bytes memory ret) = router.call(data);
        inputToken.safeApproveWithRetry(router, 0);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    /// @dev This contract's balance of `token`; address(0) = native.
    function _balanceOf(address token) internal view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20Balance(token).balanceOf(address(this));
    }

    /// @dev `balance - base`, floored at zero so a balance that fell below its snapshot (a rebasing
    /// token) reads as "nothing received" instead of an arithmetic panic.
    function _above(uint256 balance, uint256 base) internal pure returns (uint256) {
        return balance > base ? balance - base : 0;
    }
}
