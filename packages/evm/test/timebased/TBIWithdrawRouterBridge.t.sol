// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import {Test} from "lib/forge-std/src/Test.sol";

import {ERC20} from "@solady/tokens/ERC20.sol";
import {Ownable} from "@solady/auth/Ownable.sol";
import {ReentrancyGuard} from "@solady/utils/ReentrancyGuard.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MockERC20} from "contracts/shared/Mocks.sol";
import {
    TBIWithdrawRouter,
    WithdrawBridgeParams,
    WithdrawSwapParams,
    SharePermit
} from "contracts/timebased/TBIWithdrawRouter.sol";
import {MockRedeemVault, MockSenderFeeToken, MockFeeOnTransferToken, MockAggregator} from "./TBIWithdrawRouter.t.sol";

/// @notice Asset anyone can make debit a holder, standing in for a token whose balances can be
/// moved down from outside (a rebase the caller can trigger).
contract MockDebitableToken is ERC20 {
    function name() public pure override returns (string memory) {
        return "Debitable Token";
    }

    function symbol() public pure override returns (string memory) {
        return "DEBIT";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function debit(address from, uint256 amount) external {
        _burn(from, amount);
    }
}

/// @notice A caller whose native-currency receive hook debits the router's asset balance.
contract DebitOnReceiveCaller {
    TBIWithdrawRouter internal immutable router;
    MockDebitableToken internal immutable token;

    constructor(TBIWithdrawRouter router_, MockDebitableToken token_) {
        router = router_;
        token = token_;
    }

    receive() external payable {
        token.debit(address(router), 1);
    }

    function bridge(WithdrawBridgeParams calldata p) external {
        ERC20(p.vault).approve(address(router), p.shares);
        router.withdrawERC4626AndBridge(p);
    }

    function swap(WithdrawSwapParams calldata p) external {
        ERC20(p.vault).approve(address(router), p.shares);
        router.withdrawERC4626AndSwap(p);
    }
}

/// @notice Stand-in for Relay's Depository: `depositErc20` pulls from its caller and records the
/// deposit. Knobs make it misbehave: pull a share of the amount, hand tokens or native currency
/// back, revert, or re-enter the router.
contract MockDepository {
    struct Deposit {
        address depositor;
        address token;
        uint256 amount;
        bytes32 id;
    }

    Deposit[] public deposits;
    /// @dev Share of `amount` actually pulled (10_000 = honest).
    uint256 public pullBps = 10_000;
    uint256 public giveBack;
    uint256 public nativeBack;
    bool public fail;
    address public hookTarget;
    bytes public hookData;

    error DepositRejected();

    receive() external payable {}

    function setPullBps(uint256 bps) external {
        pullBps = bps;
    }

    function setGiveBack(uint256 amount) external {
        giveBack = amount;
    }

    function setNativeBack(uint256 amount) external {
        nativeBack = amount;
    }

    function setFail(bool fail_) external {
        fail = fail_;
    }

    function setHook(address target, bytes calldata data) external {
        hookTarget = target;
        hookData = data;
    }

    function depositCount() external view returns (uint256) {
        return deposits.length;
    }

    function depositErc20(address depositor, address token, uint256 amount, bytes32 id) external {
        if (fail) revert DepositRejected();
        if (hookTarget != address(0)) {
            (bool ok, bytes memory ret) = hookTarget.call(hookData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
        ERC20(token).transferFrom(msg.sender, address(this), amount * pullBps / 10_000);
        if (giveBack != 0) ERC20(token).transfer(msg.sender, giveBack);
        if (nativeBack != 0) {
            (bool sent,) = msg.sender.call{value: nativeBack}("");
            require(sent, "native send failed");
        }
        deposits.push(Deposit(depositor, token, amount, id));
    }
}

contract TBIWithdrawRouterBridgeTest is Test {
    TBIWithdrawRouter router;
    MockERC20 asset;
    MockRedeemVault vault;
    MockDepository depository;
    MockAggregator aggregator;

    address constant OWNER = address(0xA11CE);
    address constant USER = address(0xCAFE);
    address constant VICTIM = address(0xB0B);
    address constant ATTACKER = address(0xBAD);

    uint256 constant SHARES = 100e6;
    bytes32 constant ORDER_ID = keccak256("relay-order");
    uint256 constant SIGNER_KEY = 0xA11CE5;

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
    event BridgeDepositoryAllowedSet(address indexed depository, bool allowed);

    function setUp() public {
        asset = new MockERC20();
        vault = new MockRedeemVault(address(asset));
        depository = new MockDepository();
        aggregator = new MockAggregator();

        address impl = address(new TBIWithdrawRouter());
        router = TBIWithdrawRouter(
            payable(address(new ERC1967Proxy(impl, abi.encodeCall(TBIWithdrawRouter.initialize, (OWNER)))))
        );
        vm.startPrank(OWNER);
        router.setBridgeDepositoryAllowed(address(depository), true);
        router.setSwapRouterAllowed(address(aggregator), true);
        vm.stopPrank();

        _fund(USER, SHARES);
    }

    function _fund(address user, uint256 shares) internal {
        vault.mintShares(user, shares);
        asset.mint(address(vault), vault.previewRedeem(shares));
        vm.prank(user);
        vault.approve(address(router), shares);
    }

    function _params(uint256 shares, uint256 amountIn) internal view returns (WithdrawBridgeParams memory) {
        return WithdrawBridgeParams({
            vault: address(vault),
            shares: shares,
            depository: address(depository),
            bridgeAmountIn: amountIn,
            orderId: ORDER_ID,
            deadline: block.timestamp + 1 hours
        });
    }

    function _assertRouterEmpty() internal view {
        assertEq(asset.balanceOf(address(router)), 0, "router asset");
        assertEq(vault.balanceOf(address(router)), 0, "router shares");
        assertEq(address(router).balance, 0, "router native");
        assertEq(asset.allowance(address(router), address(depository)), 0, "router allowance");
    }

    function _assertDeposit(uint256 index, address depositor, uint256 amount) internal view {
        (address gotDepositor, address token, uint256 gotAmount, bytes32 id) = depository.deposits(index);
        assertEq(gotDepositor, depositor, "depositor");
        assertEq(token, address(asset), "token");
        assertEq(gotAmount, amount, "amount");
        assertEq(id, ORDER_ID, "order id");
    }

    // ---------------------------------------------------------------- happy paths

    function test_WithdrawAndBridge_DepositsForCaller() public {
        vm.expectEmit(true, true, true, true, address(router));
        emit WithdrawBridge(USER, address(vault), address(depository), address(asset), SHARES, SHARES, SHARES, ORDER_ID);
        vm.prank(USER);
        uint256 bridged = router.withdrawERC4626AndBridge(_params(SHARES, SHARES));

        assertEq(bridged, SHARES);
        assertEq(depository.depositCount(), 1);
        _assertDeposit(0, USER, SHARES);
        assertEq(asset.balanceOf(address(depository)), SHARES);
        assertEq(asset.balanceOf(USER), 0);
        assertEq(vault.balanceOf(USER), 0);
        assertEq(vault.allowance(USER, address(router)), 0);
        _assertRouterEmpty();
    }

    function test_WithdrawAndBridge_ExactDeadline() public {
        WithdrawBridgeParams memory p = _params(SHARES, SHARES);
        p.deadline = block.timestamp;
        vm.prank(USER);
        assertEq(router.withdrawERC4626AndBridge(p), SHARES);
    }

    /// The redeem pays more than the order was quoted for: the order gets exactly its amount and
    /// the caller gets the rest back as the asset.
    function test_WithdrawAndBridge_RefundsAssetSurplus() public {
        vault.setRate(1.05e18);
        asset.mint(address(vault), 5e6);

        vm.prank(USER);
        assertEq(router.withdrawERC4626AndBridge(_params(SHARES, 100e6)), 100e6);

        _assertDeposit(0, USER, 100e6);
        assertEq(asset.balanceOf(address(depository)), 100e6);
        assertEq(asset.balanceOf(USER), 5e6);
        _assertRouterEmpty();
    }

    function test_WithdrawAndBridge_PartialShares() public {
        vm.prank(USER);
        router.withdrawERC4626AndBridge(_params(40e6, 40e6));

        assertEq(vault.balanceOf(USER), 60e6);
        assertEq(vault.allowance(USER, address(router)), 60e6);
        assertEq(asset.balanceOf(address(depository)), 40e6);
        _assertRouterEmpty();
    }

    /// Tokens and native currency that sat in the router before the call belong to no caller.
    function test_WithdrawAndBridge_PreExistingBalancesAreNotPaidOut() public {
        asset.mint(address(router), 7e6);
        vm.deal(address(router), 1 ether);
        vault.setRate(1.05e18);
        asset.mint(address(vault), 5e6);

        vm.prank(USER);
        router.withdrawERC4626AndBridge(_params(SHARES, 100e6));

        assertEq(asset.balanceOf(USER), 5e6);
        assertEq(USER.balance, 0);
        assertEq(asset.balanceOf(address(router)), 7e6);
        assertEq(address(router).balance, 1 ether);
        assertEq(asset.balanceOf(address(depository)), 100e6);
    }

    /// Dust in the router cannot stand in for assets the redeem did not deliver.
    function test_Revert_PreExistingDustDoesNotCoverShortfall() public {
        asset.mint(address(router), 50e6);
        vault.setPayoutBps(9_000);

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, 90e6, 100e6));
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
    }

    /// A depository that sends native currency back does not strand it: the caller receives it.
    function test_WithdrawAndBridge_NativeSentBackGoesToCaller() public {
        vm.deal(address(depository), 1 ether);
        depository.setNativeBack(0.25 ether);

        vm.prank(USER);
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));

        assertEq(USER.balance, 0.25 ether);
        _assertRouterEmpty();
    }

    function testFuzz_WithdrawAndBridge_ExactAccounting(uint256 shares, uint256 rateWad, uint256 amountIn, uint256 dust)
        public
    {
        shares = bound(shares, 1, 1e30);
        rateWad = bound(rateWad, 0.5e18, 3e18);
        dust = bound(dust, 0, 1e30);
        vault.setRate(rateWad);
        uint256 assets = vault.previewRedeem(shares);
        vm.assume(assets > 0);
        amountIn = bound(amountIn, 1, assets);

        address user = address(0xF00D);
        _fund(user, shares);
        asset.mint(address(router), dust);

        vm.prank(user);
        uint256 bridged = router.withdrawERC4626AndBridge(_params(shares, amountIn));

        assertEq(bridged, amountIn);
        assertEq(asset.balanceOf(address(depository)), amountIn);
        assertEq(asset.balanceOf(user), assets - amountIn);
        assertEq(asset.balanceOf(address(router)), dust);
        assertEq(asset.allowance(address(router), address(depository)), 0);
        assertEq(vault.balanceOf(user), 0);
    }

    // ---------------------------------------------------------------- permit

    function _signPermit(uint256 key, uint256 value, uint256 deadline) internal view returns (SharePermit memory) {
        address owner = vm.addr(key);
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner,
                address(router),
                value,
                vault.nonces(owner),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash)));
        return SharePermit(deadline, v, r, s);
    }

    function test_WithPermit_NoPriorApproval() public {
        address signer = vm.addr(SIGNER_KEY);
        vault.mintShares(signer, SHARES);
        asset.mint(address(vault), SHARES);
        SharePermit memory permit = _signPermit(SIGNER_KEY, SHARES, block.timestamp + 1 hours);

        vm.prank(signer);
        assertEq(router.withdrawERC4626AndBridgeWithPermit(_params(SHARES, SHARES), permit), SHARES);

        _assertDeposit(0, signer, SHARES);
        assertEq(vault.allowance(signer, address(router)), 0);
        _assertRouterEmpty();
    }

    function test_WithPermit_InvalidPermitAndNoAllowanceReverts() public {
        address signer = vm.addr(SIGNER_KEY);
        vault.mintShares(signer, SHARES);
        asset.mint(address(vault), SHARES);
        SharePermit memory permit = _signPermit(SIGNER_KEY, SHARES, block.timestamp + 1 hours);
        permit.s = bytes32(uint256(permit.s) ^ 1);

        vm.prank(signer);
        vm.expectRevert();
        router.withdrawERC4626AndBridgeWithPermit(_params(SHARES, SHARES), permit);
        assertEq(vault.balanceOf(signer), SHARES);
    }

    /// A permit signed by one wallet cannot be used to bridge that wallet's shares by another.
    function test_WithPermit_AnotherWalletsPermitIsUseless() public {
        address signer = vm.addr(SIGNER_KEY);
        vault.mintShares(signer, SHARES);
        asset.mint(address(vault), SHARES);
        SharePermit memory permit = _signPermit(SIGNER_KEY, SHARES, block.timestamp + 1 hours);

        vm.prank(ATTACKER);
        vm.expectRevert();
        router.withdrawERC4626AndBridgeWithPermit(_params(SHARES, SHARES), permit);
        assertEq(vault.balanceOf(signer), SHARES);
        assertEq(depository.depositCount(), 0);
    }

    // ---------------------------------------------------------------- input validation

    function test_Revert_DeadlineExpired() public {
        WithdrawBridgeParams memory p = _params(SHARES, SHARES);
        p.deadline = block.timestamp - 1;
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.DeadlineExpired.selector);
        router.withdrawERC4626AndBridge(p);
    }

    function test_Revert_DepositoryNotAllowlisted() public {
        MockDepository other = new MockDepository();
        WithdrawBridgeParams memory p = _params(SHARES, SHARES);
        p.depository = address(other);
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.BridgeDepositoryNotWhitelisted.selector, address(other))
        );
        router.withdrawERC4626AndBridge(p);
    }

    function test_Revert_DepositoryDisallowedAgain() public {
        vm.prank(OWNER);
        router.setBridgeDepositoryAllowed(address(depository), false);
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.BridgeDepositoryNotWhitelisted.selector, address(depository))
        );
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
    }

    /// The two allowlists are separate: a swap router cannot take a bridge deposit, and a
    /// depository cannot be the target of a swap's arbitrary call.
    function test_Revert_AllowlistsDoNotCross() public {
        assertFalse(router.isBridgeDepositoryAllowed(address(aggregator)));
        assertFalse(router.isSwapRouterAllowed(address(depository)));

        WithdrawBridgeParams memory p = _params(SHARES, SHARES);
        p.depository = address(aggregator);
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.BridgeDepositoryNotWhitelisted.selector, address(aggregator))
        );
        router.withdrawERC4626AndBridge(p);

        WithdrawSwapParams memory s = WithdrawSwapParams({
            vault: address(vault),
            shares: SHARES,
            swapRouter: address(depository),
            swapAmountIn: SHARES,
            swapCalldata: abi.encodeCall(MockDepository.depositErc20, (ATTACKER, address(asset), SHARES, ORDER_ID)),
            tokenOut: address(0),
            minAmountOut: 1,
            deadline: block.timestamp + 1 hours
        });
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.SwapRouterNotWhitelisted.selector, address(depository))
        );
        router.withdrawERC4626AndSwap(s);
    }

    function test_Revert_EmptyBridge() public {
        WithdrawBridgeParams memory p = _params(0, SHARES);
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.EmptyBridge.selector);
        router.withdrawERC4626AndBridge(p);

        p = _params(SHARES, 0);
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.EmptyBridge.selector);
        router.withdrawERC4626AndBridge(p);

        p = _params(SHARES, SHARES);
        p.orderId = bytes32(0);
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.EmptyBridge.selector);
        router.withdrawERC4626AndBridge(p);
    }

    function test_Revert_DepositoryIsVaultAssetOrSelf() public {
        address[3] memory bad = [address(vault), address(asset), address(router)];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(OWNER);
            router.setBridgeDepositoryAllowed(bad[i], true);
            WithdrawBridgeParams memory p = _params(SHARES, SHARES);
            p.depository = bad[i];
            vm.prank(USER);
            vm.expectRevert(TBIWithdrawRouter.InvalidWithdrawBridge.selector);
            router.withdrawERC4626AndBridge(p);
        }
    }

    function test_Revert_InsufficientAssets() public {
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, SHARES, SHARES + 1));
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES + 1));
    }

    function test_Revert_NoShareAllowance() public {
        vm.prank(USER);
        vault.approve(address(router), 0);
        vm.prank(USER);
        vm.expectRevert();
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
        assertEq(vault.balanceOf(USER), SHARES);
    }

    // ---------------------------------------------------------------- misbehaving depository

    /// The order would be credited with the quoted amount while less left the router.
    function test_Revert_DepositoryPullsLess() public {
        depository.setPullBps(9_000);
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.BridgeAmountMismatch.selector, SHARES, 10e6, SHARES));
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
        assertEq(vault.balanceOf(USER), SHARES);
    }

    function test_Revert_DepositoryPullsNothing() public {
        depository.setPullBps(0);
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.BridgeAmountMismatch.selector, SHARES, SHARES, SHARES));
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
    }

    function test_Revert_DepositoryHandsTokensBack() public {
        asset.mint(address(depository), 1e6);
        depository.setGiveBack(1e6);
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.BridgeAmountMismatch.selector, SHARES, 1e6, SHARES));
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
    }

    function test_Revert_DepositoryRevertBubbles() public {
        depository.setFail(true);
        vm.prank(USER);
        vm.expectRevert(MockDepository.DepositRejected.selector);
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
        assertEq(vault.balanceOf(USER), SHARES);
        assertEq(asset.allowance(address(router), address(depository)), 0);
    }

    function test_Revert_DepositoryReenters() public {
        _fund(address(depository), SHARES);
        depository.setHook(address(router), abi.encodeCall(router.withdrawERC4626AndBridge, (_params(SHARES, SHARES))));
        vm.prank(USER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
    }

    function test_Revert_VaultReentersDuringRedeem() public {
        vault.setHook(address(router), abi.encodeCall(router.withdrawERC4626AndBridge, (_params(SHARES, SHARES))));
        vm.prank(USER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));
    }

    /// An asset that debits its sender more than it transfers would make the order's credited
    /// amount and the router's spend disagree.
    function test_Revert_AssetDebitsMoreThanItSends() public {
        MockSenderFeeToken fee = new MockSenderFeeToken();
        MockRedeemVault feeVault = new MockRedeemVault(address(fee));
        feeVault.mintShares(USER, SHARES);
        // The vault pays the 1% sender fee on its own payout.
        fee.mint(address(feeVault), SHARES + SHARES / 100);
        vm.prank(USER);
        feeVault.approve(address(router), SHARES);

        WithdrawBridgeParams memory p = _params(SHARES, 50e6);
        p.vault = address(feeVault);
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.BridgeAmountMismatch.selector, SHARES, 49.5e6, 50e6));
        router.withdrawERC4626AndBridge(p);
    }

    /// Relay credits the nominal amount. An asset that charges a transfer fee would leave the
    /// depository holding less than the order was credited, so the order could not be filled.
    function test_Revert_DepositoryReceivesLessThanCredited() public {
        MockFeeOnTransferToken fee = new MockFeeOnTransferToken();
        MockRedeemVault feeVault = new MockRedeemVault(address(fee));
        feeVault.mintShares(USER, SHARES);
        fee.mint(address(feeVault), SHARES);
        // Deposits from earlier orders: what counts is what this deposit adds, not the total.
        fee.mint(address(depository), SHARES);
        vm.prank(USER);
        feeVault.approve(address(router), SHARES);

        // The redeem lands 99e6 here; 50e6 leaves this contract in full and 49.5e6 arrives.
        WithdrawBridgeParams memory p = _params(SHARES, 50e6);
        p.vault = address(feeVault);
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.BridgeDepositShortfall.selector, 49.5e6, 50e6));
        router.withdrawERC4626AndBridge(p);

        assertEq(feeVault.balanceOf(USER), SHARES);
        assertEq(depository.depositCount(), 0);
    }

    /// The asset balance is read after the last payout: a caller whose receive hook makes the
    /// asset debit this contract must not walk away with a balance that predates the call.
    function test_Revert_NativeRefundHookDebitsPreExistingAsset() public {
        (MockDebitableToken debitable, MockRedeemVault debitVault, DebitOnReceiveCaller caller) = _debitSetup();
        vm.deal(address(depository), 1 ether);
        depository.setNativeBack(1);

        WithdrawBridgeParams memory p = _params(SHARES, SHARES);
        p.vault = address(debitVault);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.AssetBalanceDecreased.selector, 10e6 - 1, 10e6));
        caller.bridge(p);

        assertEq(debitable.balanceOf(address(router)), 10e6);
        assertEq(debitVault.balanceOf(address(caller)), SHARES);
    }

    /// The same hook on the swap entry point, where the native payout is the swap's output.
    function test_Revert_NativePayoutHookDebitsPreExistingAsset() public {
        (MockDebitableToken debitable, MockRedeemVault debitVault, DebitOnReceiveCaller caller) = _debitSetup();
        vm.deal(address(aggregator), 1 ether);

        MockAggregator.Plan memory plan = MockAggregator.Plan(address(debitable), SHARES, 0, address(0), 1e9, 0);
        WithdrawSwapParams memory p = WithdrawSwapParams({
            vault: address(debitVault),
            shares: SHARES,
            swapRouter: address(aggregator),
            swapAmountIn: SHARES,
            swapCalldata: abi.encodeCall(MockAggregator.swap, (plan)),
            tokenOut: address(0),
            minAmountOut: 1e9,
            deadline: block.timestamp + 1 hours
        });
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.AssetBalanceDecreased.selector, 10e6 - 1, 10e6));
        caller.swap(p);

        assertEq(debitable.balanceOf(address(router)), 10e6);
        assertEq(debitVault.balanceOf(address(caller)), SHARES);
    }

    /// @dev A debitable asset, its vault, a caller holding SHARES, and 10e6 stray in the router.
    function _debitSetup()
        internal
        returns (MockDebitableToken debitable, MockRedeemVault debitVault, DebitOnReceiveCaller caller)
    {
        debitable = new MockDebitableToken();
        debitVault = new MockRedeemVault(address(debitable));
        caller = new DebitOnReceiveCaller(router, debitable);
        debitVault.mintShares(address(caller), SHARES);
        debitable.mint(address(debitVault), SHARES);
        debitable.mint(address(router), 10e6);
    }

    // ---------------------------------------------------------------- custody

    /// A wallet with a standing share allowance to the router is not exposed to other callers:
    /// the redeem always burns from msg.sender.
    function test_CannotBridgeAnotherWalletsShares() public {
        _fund(VICTIM, SHARES);

        vm.prank(ATTACKER);
        vm.expectRevert();
        router.withdrawERC4626AndBridge(_params(SHARES, SHARES));

        assertEq(vault.balanceOf(VICTIM), SHARES);
        assertEq(vault.allowance(VICTIM, address(router)), SHARES);
        assertEq(depository.depositCount(), 0);
    }

    /// The deposit is always credited to the caller: there is no parameter to name anyone else.
    function test_AttackerDepositIsCreditedToAttacker() public {
        _fund(VICTIM, SHARES);
        _fund(ATTACKER, 10e6);

        vm.prank(ATTACKER);
        router.withdrawERC4626AndBridge(_params(10e6, 10e6));

        _assertDeposit(0, ATTACKER, 10e6);
        assertEq(vault.balanceOf(VICTIM), SHARES);
        assertEq(vault.balanceOf(ATTACKER), 0);
    }

    // ---------------------------------------------------------------- admin and layout

    function test_SetBridgeDepositoryAllowed_OnlyOwner() public {
        vm.prank(ATTACKER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.setBridgeDepositoryAllowed(address(0x7777), true);
        assertFalse(router.isBridgeDepositoryAllowed(address(0x7777)));

        vm.prank(ATTACKER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.setBridgeDepositoryAllowed(address(depository), false);
        assertTrue(router.isBridgeDepositoryAllowed(address(depository)));
    }

    function test_SetBridgeDepositoryAllowed_EmitsAndToggles() public {
        address target = address(0x7777);

        vm.expectEmit(true, false, false, true, address(router));
        emit BridgeDepositoryAllowedSet(target, true);
        vm.prank(OWNER);
        router.setBridgeDepositoryAllowed(target, true);
        assertTrue(router.isBridgeDepositoryAllowed(target));

        vm.expectEmit(true, false, false, true, address(router));
        emit BridgeDepositoryAllowedSet(target, false);
        vm.prank(OWNER);
        router.setBridgeDepositoryAllowed(target, false);
        assertFalse(router.isBridgeDepositoryAllowed(target));
    }

    /// The depository allowlist was appended after the swap allowlist: slot 1, with the swap
    /// allowlist still at slot 0, so a proxy deployed before bridge mode upgrades in place.
    function test_StorageLayout_DepositoriesAppendedAtSlotOne() public view {
        bytes32 swapSlot = keccak256(abi.encode(address(aggregator), uint256(0)));
        bytes32 depositorySlot = keccak256(abi.encode(address(depository), uint256(1)));
        assertEq(uint256(vm.load(address(router), swapSlot)), 1);
        assertEq(uint256(vm.load(address(router), depositorySlot)), 1);
    }
}
