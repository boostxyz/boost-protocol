// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import {Test, Vm} from "lib/forge-std/src/Test.sol";

import {ERC20} from "@solady/tokens/ERC20.sol";
import {Ownable} from "@solady/auth/Ownable.sol";
import {ReentrancyGuard} from "@solady/utils/ReentrancyGuard.sol";
import {SafeTransferLib} from "@solady/utils/SafeTransferLib.sol";
import {Initializable} from "@solady/utils/Initializable.sol";
import {UUPSUpgradeable} from "@solady/utils/UUPSUpgradeable.sol";
import {CallContextChecker} from "@solady/utils/CallContextChecker.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {MockERC20} from "contracts/shared/Mocks.sol";
import {TBIWithdrawRouter, WithdrawSwapParams, SharePermit} from "contracts/timebased/TBIWithdrawRouter.sol";

/// @notice ERC-4626 mock whose share token is an EIP-2612 ERC-20 (Solady). `redeem` burns from
/// `owner`, spending `owner`'s allowance to the caller exactly as a real vault does, and pays
/// `shares * rateWad / 1e18` of the asset. Two knobs make it misbehave: `payoutBps` pays out less
/// than it reports, and `hook` re-enters a target mid-redeem.
contract MockRedeemVault is ERC20 {
    address public immutable underlying;
    uint256 public rateWad = 1e18;
    /// @dev Share of the reported assets actually transferred (10_000 = honest).
    uint256 public payoutBps = 10_000;
    address public hookTarget;
    bytes public hookData;

    constructor(address underlying_) {
        underlying = underlying_;
    }

    function name() public pure override returns (string memory) {
        return "Mock Vault Shares";
    }

    function symbol() public pure override returns (string memory) {
        return "mVAULT";
    }

    function asset() external view returns (address) {
        return underlying;
    }

    function setRate(uint256 rateWad_) external {
        rateWad = rateWad_;
    }

    function setPayoutBps(uint256 bps) external {
        payoutBps = bps;
    }

    function setHook(address target, bytes calldata data) external {
        hookTarget = target;
        hookData = data;
    }

    function mintShares(address to, uint256 shares) external {
        _mint(to, shares);
    }

    function previewRedeem(uint256 shares) public view returns (uint256) {
        return shares * rateWad / 1e18;
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        if (msg.sender != owner) _spendAllowance(owner, msg.sender, shares);
        _burn(owner, shares);
        assets = previewRedeem(shares);
        if (hookTarget != address(0)) {
            (bool ok, bytes memory ret) = hookTarget.call(hookData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
        ERC20(underlying).transfer(receiver, assets * payoutBps / 10_000);
    }
}

/// @notice Asset that burns 1% of every transfer.
contract MockFeeOnTransferToken is ERC20 {
    function name() public pure override returns (string memory) {
        return "Fee Token";
    }

    function symbol() public pure override returns (string memory) {
        return "FEE";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _afterTokenTransfer(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0)) _burn(to, amount / 100);
    }
}

/// @notice Asset that debits the sender 1% on top of every transfer (the reverse of a
/// fee-on-transfer token: the recipient gets the full amount, the sender loses more).
contract MockSenderFeeToken is ERC20 {
    function name() public pure override returns (string memory) {
        return "Sender Fee Token";
    }

    function symbol() public pure override returns (string memory) {
        return "SFEE";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _afterTokenTransfer(address from, address to, uint256 amount) internal override {
        if (from != address(0) && to != address(0)) _burn(from, amount / 100);
    }
}

interface ITokenReceiver {
    function onTokenReceived() external;
}

/// @notice ERC-777-style output token: calls a hook on any recipient that has code.
contract MockHookToken is ERC20 {
    function name() public pure override returns (string memory) {
        return "Hook Token";
    }

    function symbol() public pure override returns (string memory) {
        return "HOOK";
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function _afterTokenTransfer(address from, address to, uint256) internal override {
        if (from != address(0) && to.code.length != 0) ITokenReceiver(to).onTokenReceived();
    }
}

/// @notice Aggregator mock. `swap` pulls `pull` of `tokenIn` from its caller (like Relay's
/// ApprovalProxy, never from a third party), optionally hands `refundIn` of it back, and delivers
/// `out` of `tokenOut` (address(0) = native) plus `nativeDust` to its caller.
contract MockAggregator {
    struct Plan {
        address tokenIn;
        uint256 pull;
        uint256 refundIn;
        address tokenOut;
        uint256 out;
        uint256 nativeDust;
    }

    function swap(Plan calldata s) external {
        if (s.pull != 0) ERC20(s.tokenIn).transferFrom(msg.sender, address(this), s.pull);
        if (s.refundIn != 0) ERC20(s.tokenIn).transfer(msg.sender, s.refundIn);
        if (s.tokenOut == address(0)) {
            _sendNative(msg.sender, s.out);
        } else if (s.out != 0) {
            MockERC20(s.tokenOut).mint(msg.sender, s.out);
        }
        _sendNative(msg.sender, s.nativeDust);
    }

    function fail() external pure {
        revert("aggregator: no route");
    }

    function _sendNative(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "native send failed");
    }

    receive() external payable {}
}

/// @notice The worst router one could allowlist: relays an arbitrary call. Used to show that even
/// then a victim's share allowance (granted to the TBIWithdrawRouter, not to this contract) is out
/// of reach.
contract MockArbitraryCallRouter {
    function exec(address target, bytes calldata data) external {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

/// @notice Router that re-enters the withdraw router during the swap.
contract MockReentrantAggregator {
    TBIWithdrawRouter public immutable router;
    bool public usePermit;

    constructor(TBIWithdrawRouter router_) {
        router = router_;
    }

    function setUsePermit(bool usePermit_) external {
        usePermit = usePermit_;
    }

    function swap(WithdrawSwapParams calldata p) external {
        if (usePermit) {
            SharePermit memory permit;
            router.withdrawERC4626AndSwapWithPermit(p, permit);
        } else {
            router.withdrawERC4626AndSwap(p);
        }
    }
}

/// @notice A caller contract that re-enters when it is paid (token hook or native receive).
contract ReentrantCaller is ITokenReceiver {
    TBIWithdrawRouter public immutable router;
    WithdrawSwapParams internal _params;
    bool public reenter;
    /// @dev When set, the hook swallows the nested call's failure and records its revert data, so
    /// a test can check that it was the guard's `Reentrancy()` and nothing else.
    bool public catchInner;
    bytes public innerRevert;

    constructor(TBIWithdrawRouter router_) {
        router = router_;
    }

    function approveShares(address vault) external {
        ERC20(vault).approve(address(router), type(uint256).max);
    }

    function run(WithdrawSwapParams calldata p, bool reenter_) external returns (uint256) {
        _params = p;
        reenter = reenter_;
        return router.withdrawERC4626AndSwap(p);
    }

    /// @dev Like `run` with re-entry, but the hook catches the nested call instead of bubbling it.
    function runCatchingInner(WithdrawSwapParams calldata p) external returns (uint256) {
        _params = p;
        reenter = true;
        catchInner = true;
        return router.withdrawERC4626AndSwap(p);
    }

    function onTokenReceived() external {
        if (reenter) _reenter();
    }

    receive() external payable {
        if (reenter) _reenter();
    }

    function _reenter() internal {
        if (!catchInner) {
            router.withdrawERC4626AndSwap(_params);
            return;
        }
        try router.withdrawERC4626AndSwap(_params) {
            innerRevert = "re-entry succeeded";
        } catch (bytes memory reason) {
            innerRevert = reason;
        }
    }
}

/// @notice A caller whose token hook sends native currency to the router while it is being paid.
contract NativeDonatingCaller is ITokenReceiver {
    TBIWithdrawRouter internal immutable router;

    constructor(TBIWithdrawRouter router_) payable {
        router = router_;
    }

    function approveShares(address vault) external {
        ERC20(vault).approve(address(router), type(uint256).max);
    }

    function run(WithdrawSwapParams calldata p) external returns (uint256) {
        return router.withdrawERC4626AndSwap(p);
    }

    function onTokenReceived() external {
        (bool ok,) = address(router).call{value: 1}("");
        require(ok, "donation failed");
    }
}

/// @notice Shared deployment and helpers for the unit and invariant suites.
abstract contract TBIWithdrawRouterFixture is Test {
    TBIWithdrawRouter router;
    MockERC20 asset;
    MockERC20 tokenOut;
    MockRedeemVault vault;
    MockAggregator aggregator;

    address constant OWNER = address(0xA11CE);

    /// @dev A router proxy initialized in its own deployment, as the deploy script does it.
    function _deployRouter(address owner) internal returns (TBIWithdrawRouter) {
        address impl = address(new TBIWithdrawRouter());
        return TBIWithdrawRouter(
            payable(address(new ERC1967Proxy(impl, abi.encodeCall(TBIWithdrawRouter.initialize, (owner)))))
        );
    }

    function _deploy() internal {
        asset = new MockERC20();
        tokenOut = new MockERC20();
        vault = new MockRedeemVault(address(asset));
        aggregator = new MockAggregator();
        vm.deal(address(aggregator), 1_000_000 ether);

        router = _deployRouter(OWNER);
        vm.prank(OWNER);
        router.setSwapRouterAllowed(address(aggregator), true);
    }

    /// @dev Mints `shares` to `user`, backs them in the vault and approves the router for them.
    function _fund(address user, uint256 shares) internal {
        vault.mintShares(user, shares);
        asset.mint(address(vault), vault.previewRedeem(shares));
        vm.prank(user);
        vault.approve(address(router), shares);
    }

    function _plan(uint256 pull, uint256 refundIn, address out, uint256 outAmount, uint256 nativeDust)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodeCall(
            MockAggregator.swap, (MockAggregator.Plan(address(asset), pull, refundIn, out, outAmount, nativeDust))
        );
    }

    function _params(uint256 shares, uint256 swapAmountIn, address out, uint256 minOut, bytes memory data)
        internal
        view
        returns (WithdrawSwapParams memory)
    {
        return WithdrawSwapParams({
            vault: address(vault),
            shares: shares,
            swapRouter: address(aggregator),
            swapAmountIn: swapAmountIn,
            swapCalldata: data,
            tokenOut: out,
            minAmountOut: minOut,
            deadline: block.timestamp + 1 hours
        });
    }
}

contract TBIWithdrawRouterTest is TBIWithdrawRouterFixture {
    address constant USER = address(0xCAFE);
    address constant VICTIM = address(0xB0B);
    address constant ATTACKER = address(0xBAD);

    uint256 constant SHARES = 100e6;
    uint256 constant OUT = 0.07 ether;
    uint256 constant MIN_OUT = 0.069 ether;

    event WithdrawSwap(
        address indexed user,
        address indexed vault,
        address indexed tokenOut,
        uint256 shares,
        uint256 assets,
        uint256 amountOut,
        address swapRouter
    );
    event SwapRouterAllowedSet(address indexed router, bool allowed);

    function setUp() public {
        _deploy();
        _fund(USER, SHARES);
    }

    function _happyParams() internal view returns (WithdrawSwapParams memory) {
        return _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, 0, address(tokenOut), OUT, 0));
    }

    function _assertRouterEmpty() internal view {
        assertEq(asset.balanceOf(address(router)), 0, "router asset");
        assertEq(tokenOut.balanceOf(address(router)), 0, "router tokenOut");
        assertEq(vault.balanceOf(address(router)), 0, "router shares");
        assertEq(address(router).balance, 0, "router native");
        assertEq(asset.allowance(address(router), address(aggregator)), 0, "router allowance");
    }

    // ---------------------------------------------------------------- happy paths

    function test_WithdrawAndSwap_ERC20Out() public {
        WithdrawSwapParams memory p = _happyParams();

        vm.expectEmit(true, true, true, true, address(router));
        emit WithdrawSwap(USER, address(vault), address(tokenOut), SHARES, SHARES, OUT, address(aggregator));
        vm.prank(USER);
        uint256 amountOut = router.withdrawERC4626AndSwap(p);

        assertEq(amountOut, OUT);
        assertEq(tokenOut.balanceOf(USER), OUT);
        assertEq(asset.balanceOf(USER), 0);
        assertEq(vault.balanceOf(USER), 0);
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.allowance(USER, address(router)), 0);
        assertEq(asset.balanceOf(address(vault)), 0);
        assertEq(asset.balanceOf(address(aggregator)), SHARES);
        _assertRouterEmpty();
    }

    function test_WithdrawAndSwap_NativeOut() public {
        WithdrawSwapParams memory p = _params(SHARES, SHARES, address(0), MIN_OUT, _plan(SHARES, 0, address(0), OUT, 0));

        vm.expectEmit(true, true, true, true, address(router));
        emit WithdrawSwap(USER, address(vault), address(0), SHARES, SHARES, OUT, address(aggregator));
        vm.prank(USER);
        uint256 amountOut = router.withdrawERC4626AndSwap(p);

        assertEq(amountOut, OUT);
        assertEq(USER.balance, OUT);
        assertEq(vault.balanceOf(USER), 0);
        assertEq(asset.balanceOf(USER), 0);
        _assertRouterEmpty();
    }

    function test_WithdrawAndSwap_ExactMinOutAndExactDeadline() public {
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), OUT, _plan(SHARES, 0, address(tokenOut), OUT, 0));
        p.deadline = block.timestamp;

        vm.prank(USER);
        assertEq(router.withdrawERC4626AndSwap(p), OUT);
        assertEq(tokenOut.balanceOf(USER), OUT);
    }

    function test_WithdrawAndSwap_PartialShares() public {
        uint256 shares = 40e6;
        WithdrawSwapParams memory p =
            _params(shares, shares, address(tokenOut), MIN_OUT, _plan(shares, 0, address(tokenOut), OUT, 0));

        vm.prank(USER);
        router.withdrawERC4626AndSwap(p);

        assertEq(vault.balanceOf(USER), SHARES - shares);
        assertEq(vault.allowance(USER, address(router)), SHARES - shares);
        assertEq(tokenOut.balanceOf(USER), OUT);
        _assertRouterEmpty();
    }

    /// The redeem pays more than the quote's input (share price moved up after quoting): the
    /// surplus comes back as the asset.
    function test_WithdrawAndSwap_RefundsAssetSurplus() public {
        vault.setRate(1.05e18);
        asset.mint(address(vault), 5e6); // back the extra 5%
        uint256 assets = 105e6;
        WithdrawSwapParams memory p = _happyParams(); // swapAmountIn = 100e6

        vm.expectEmit(true, true, true, true, address(router));
        emit WithdrawSwap(USER, address(vault), address(tokenOut), SHARES, assets, OUT, address(aggregator));
        vm.prank(USER);
        router.withdrawERC4626AndSwap(p);

        assertEq(asset.balanceOf(USER), 5e6);
        assertEq(tokenOut.balanceOf(USER), OUT);
        assertEq(asset.balanceOf(address(aggregator)), SHARES);
        _assertRouterEmpty();
    }

    /// The router pulls less than it was approved for: the leftover is refunded and no allowance
    /// is left behind.
    function test_WithdrawAndSwap_RefundsUnpulledInput() public {
        uint256 pulled = 60e6;
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(pulled, 0, address(tokenOut), OUT, 0));

        vm.prank(USER);
        router.withdrawERC4626AndSwap(p);

        assertEq(asset.balanceOf(USER), SHARES - pulled);
        assertEq(asset.balanceOf(address(aggregator)), pulled);
        assertEq(tokenOut.balanceOf(USER), OUT);
        _assertRouterEmpty();
    }

    /// The router pulls everything and hands part of the input back.
    function test_WithdrawAndSwap_RefundsInputReturnedByRouter() public {
        uint256 returned = 7e6;
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, returned, address(tokenOut), OUT, 0));

        vm.prank(USER);
        router.withdrawERC4626AndSwap(p);

        assertEq(asset.balanceOf(USER), returned);
        assertEq(asset.balanceOf(address(aggregator)), SHARES - returned);
        assertEq(tokenOut.balanceOf(USER), OUT);
        _assertRouterEmpty();
    }

    /// A router that returns native dust next to an ERC-20 output must not strand it here.
    function test_WithdrawAndSwap_RefundsNativeDustOnERC20Out() public {
        uint256 dust = 1234 wei;
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, 0, address(tokenOut), OUT, dust));

        vm.prank(USER);
        assertEq(router.withdrawERC4626AndSwap(p), OUT);

        assertEq(USER.balance, dust);
        assertEq(tokenOut.balanceOf(USER), OUT);
        _assertRouterEmpty();
    }

    /// Balances the router held before the call (asset, output token, native) belong to nobody:
    /// they are neither paid to the caller nor counted toward `minAmountOut`.
    function test_WithdrawAndSwap_PreExistingDustIsNotPaidOut() public {
        asset.mint(address(router), 11e6);
        tokenOut.mint(address(router), 3 ether);
        vm.deal(address(router), 2 ether);

        vm.prank(USER);
        assertEq(router.withdrawERC4626AndSwap(_happyParams()), OUT);

        assertEq(tokenOut.balanceOf(USER), OUT);
        assertEq(asset.balanceOf(USER), 0);
        assertEq(USER.balance, 0);
        assertEq(asset.balanceOf(address(router)), 11e6);
        assertEq(tokenOut.balanceOf(address(router)), 3 ether);
        assertEq(address(router).balance, 2 ether);
        assertEq(asset.allowance(address(router), address(aggregator)), 0);
    }

    function test_WithdrawAndSwap_NativeOut_PreExistingNativeIsNotPaidOut() public {
        vm.deal(address(router), 5 ether);
        asset.mint(address(router), 1e6);
        WithdrawSwapParams memory p = _params(SHARES, SHARES, address(0), MIN_OUT, _plan(SHARES, 0, address(0), OUT, 0));

        vm.prank(USER);
        assertEq(router.withdrawERC4626AndSwap(p), OUT);

        assertEq(USER.balance, OUT);
        assertEq(address(router).balance, 5 ether);
        assertEq(asset.balanceOf(address(router)), 1e6);
    }

    /// Pre-existing output-token dust cannot stand in for a swap that under-delivers.
    function test_WithdrawAndSwap_PreExistingDustDoesNotSatisfyMinOut() public {
        tokenOut.mint(address(router), 10 ether);
        vm.deal(address(router), 10 ether);

        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, 0, address(tokenOut), MIN_OUT - 1, 0));
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientOutput.selector, MIN_OUT - 1, MIN_OUT));
        router.withdrawERC4626AndSwap(p);

        p = _params(SHARES, SHARES, address(0), MIN_OUT, _plan(SHARES, 0, address(0), 0, 0));
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientOutput.selector, 0, MIN_OUT));
        router.withdrawERC4626AndSwap(p);
    }

    function testFuzz_WithdrawAndSwap_ExactAccounting(
        uint256 shares,
        uint256 rateWad,
        uint256 swapAmountIn,
        uint256 pull,
        uint256 refundIn,
        uint256 out,
        uint256 dust,
        bool nativeOut
    ) public {
        address user = address(0xF00D);
        shares = bound(shares, 1, 1e30);
        rateWad = bound(rateWad, 1e18, 3e18);
        vault.setRate(rateWad);
        uint256 assets = vault.previewRedeem(shares);
        swapAmountIn = bound(swapAmountIn, 1, assets);
        pull = bound(pull, 0, swapAmountIn);
        refundIn = bound(refundIn, 0, pull);
        out = bound(out, 1, 1000 ether);
        dust = bound(dust, 0, 1e30);

        _fund(user, shares);
        asset.mint(address(router), dust);
        tokenOut.mint(address(router), dust);
        vm.deal(address(router), dust);

        address outToken = nativeOut ? address(0) : address(tokenOut);
        WithdrawSwapParams memory p =
            _params(shares, swapAmountIn, outToken, out, _plan(pull, refundIn, outToken, out, 0));
        vm.prank(user);
        assertEq(router.withdrawERC4626AndSwap(p), out);

        assertEq(vault.balanceOf(user), 0);
        assertEq(asset.balanceOf(user), assets - pull + refundIn);
        assertEq(nativeOut ? user.balance : tokenOut.balanceOf(user), out);
        assertEq(nativeOut ? tokenOut.balanceOf(user) : user.balance, 0);
        assertEq(asset.balanceOf(address(router)), dust);
        assertEq(tokenOut.balanceOf(address(router)), dust);
        assertEq(address(router).balance, dust);
        assertEq(asset.allowance(address(router), address(aggregator)), 0);
    }

    // ---------------------------------------------------------------- permit

    uint256 constant SIGNER_KEY = 0xA11CE5;

    function _signPermit(uint256 key, address spender, uint256 value, uint256 deadline)
        internal
        view
        returns (SharePermit memory)
    {
        address owner = vm.addr(key);
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                owner,
                spender,
                value,
                vault.nonces(owner),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash)));
        return SharePermit(deadline, v, r, s);
    }

    function _fundSigner() internal returns (address signer) {
        signer = vm.addr(SIGNER_KEY);
        vault.mintShares(signer, SHARES);
        asset.mint(address(vault), SHARES);
    }

    function test_WithPermit_NoPriorApproval() public {
        address signer = _fundSigner();
        SharePermit memory permit = _signPermit(SIGNER_KEY, address(router), SHARES, block.timestamp + 1 hours);
        assertEq(vault.allowance(signer, address(router)), 0);

        vm.prank(signer);
        assertEq(router.withdrawERC4626AndSwapWithPermit(_happyParams(), permit), OUT);

        assertEq(tokenOut.balanceOf(signer), OUT);
        assertEq(vault.balanceOf(signer), 0);
        assertEq(vault.allowance(signer, address(router)), 0);
        assertEq(vault.nonces(signer), 1);
        _assertRouterEmpty();
    }

    /// Someone lifts the permit from the mempool and submits it first. The nonce is spent, so the
    /// router's own `permit` call fails, but the allowance is in place and the withdraw succeeds.
    function test_WithPermit_FrontRunPermitStillSucceeds() public {
        address signer = _fundSigner();
        SharePermit memory permit = _signPermit(SIGNER_KEY, address(router), SHARES, block.timestamp + 1 hours);

        vm.prank(ATTACKER);
        vault.permit(signer, address(router), SHARES, permit.deadline, permit.v, permit.r, permit.s);
        assertEq(vault.nonces(signer), 1);

        vm.prank(signer);
        assertEq(router.withdrawERC4626AndSwapWithPermit(_happyParams(), permit), OUT);

        assertEq(tokenOut.balanceOf(signer), OUT);
        assertEq(vault.balanceOf(signer), 0);
        _assertRouterEmpty();
    }

    /// A swallowed permit failure never substitutes for an allowance: the redeem still enforces it.
    function test_WithPermit_InvalidPermitAndNoAllowanceReverts() public {
        address signer = _fundSigner();
        SharePermit memory permit = _signPermit(SIGNER_KEY, address(router), SHARES, block.timestamp + 1 hours);
        permit.s = bytes32(uint256(permit.s) ^ 1);

        vm.prank(signer);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwapWithPermit(_happyParams(), permit);
        assertEq(vault.balanceOf(signer), SHARES);
    }

    /// A permit signed by one wallet cannot be used by another caller: the router always passes
    /// msg.sender as the permit owner and as the redeem owner.
    function test_WithPermit_AnotherWalletsPermitIsUseless() public {
        address signer = _fundSigner();
        SharePermit memory permit = _signPermit(SIGNER_KEY, address(router), SHARES, block.timestamp + 1 hours);

        // The signature does not recover to the attacker, so it grants the attacker nothing.
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwapWithPermit(_happyParams(), permit);

        // Nor does approving the router help: the shares redeemed are the attacker's own (none).
        vm.prank(ATTACKER);
        vault.approve(address(router), type(uint256).max);
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientBalance.selector);
        router.withdrawERC4626AndSwapWithPermit(_happyParams(), permit);

        assertEq(vault.balanceOf(signer), SHARES);
        assertEq(vault.nonces(signer), 0);
        assertEq(tokenOut.balanceOf(ATTACKER), 0);
    }

    /// The permit variant runs the same parameter checks.
    function test_WithPermit_RunsSameChecks() public {
        _fundSigner();
        SharePermit memory permit = _signPermit(SIGNER_KEY, address(router), SHARES, block.timestamp + 1 hours);
        WithdrawSwapParams memory p = _happyParams();
        p.deadline = block.timestamp - 1;

        vm.prank(vm.addr(SIGNER_KEY));
        vm.expectRevert(TBIWithdrawRouter.DeadlineExpired.selector);
        router.withdrawERC4626AndSwapWithPermit(p, permit);
    }

    // ---------------------------------------------------------------- parameter reverts

    function test_Revert_DeadlineExpired() public {
        WithdrawSwapParams memory p = _happyParams();
        vm.warp(p.deadline + 1);

        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.DeadlineExpired.selector);
        router.withdrawERC4626AndSwap(p);
    }

    function test_Revert_RouterNotAllowlisted() public {
        MockAggregator other = new MockAggregator();
        WithdrawSwapParams memory p = _happyParams();
        p.swapRouter = address(other);

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.SwapRouterNotWhitelisted.selector, address(other)));
        router.withdrawERC4626AndSwap(p);
    }

    function test_Revert_RouterDisallowedAgain() public {
        vm.prank(OWNER);
        router.setSwapRouterAllowed(address(aggregator), false);

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.SwapRouterNotWhitelisted.selector, address(aggregator))
        );
        router.withdrawERC4626AndSwap(_happyParams());
    }

    function test_Revert_EmptySwap() public {
        WithdrawSwapParams memory p = _happyParams();
        p.shares = 0;
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.EmptySwap.selector);
        router.withdrawERC4626AndSwap(p);

        p = _happyParams();
        p.swapAmountIn = 0;
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.EmptySwap.selector);
        router.withdrawERC4626AndSwap(p);

        p = _happyParams();
        p.swapCalldata = "";
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.EmptySwap.selector);
        router.withdrawERC4626AndSwap(p);
    }

    function test_Revert_InvalidWithdrawSwap_ZeroMinOut() public {
        WithdrawSwapParams memory p = _happyParams();
        p.minAmountOut = 0;
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.InvalidWithdrawSwap.selector);
        router.withdrawERC4626AndSwap(p);
    }

    function test_Revert_InvalidWithdrawSwap_TokenOutIsAsset() public {
        WithdrawSwapParams memory p = _happyParams();
        p.tokenOut = address(asset);
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.InvalidWithdrawSwap.selector);
        router.withdrawERC4626AndSwap(p);
    }

    function test_Revert_InvalidWithdrawSwap_TokenOutIsVault() public {
        WithdrawSwapParams memory p = _happyParams();
        p.tokenOut = address(vault);
        vm.prank(USER);
        vm.expectRevert(TBIWithdrawRouter.InvalidWithdrawSwap.selector);
        router.withdrawERC4626AndSwap(p);
    }

    /// Even if the owner allowlisted a token, the vault or the router itself by mistake, none of
    /// them can be the swap target.
    function test_Revert_InvalidWithdrawSwap_RouterIsVaultAssetTokenOutOrSelf() public {
        address[4] memory targets = [address(vault), address(asset), address(tokenOut), address(router)];
        for (uint256 i; i < targets.length; ++i) {
            vm.prank(OWNER);
            router.setSwapRouterAllowed(targets[i], true);

            WithdrawSwapParams memory p = _happyParams();
            p.swapRouter = targets[i];
            vm.prank(USER);
            vm.expectRevert(TBIWithdrawRouter.InvalidWithdrawSwap.selector);
            router.withdrawERC4626AndSwap(p);
        }
        assertEq(vault.balanceOf(USER), SHARES);
    }

    /// Redeem pays less than the quote's input (share price moved down after quoting).
    function test_Revert_InsufficientAssets() public {
        vault.setRate(0.99e18);

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, 99e6, SHARES));
        router.withdrawERC4626AndSwap(_happyParams());
        assertEq(vault.balanceOf(USER), SHARES);
    }

    function test_Revert_NoShareAllowance() public {
        vm.prank(USER);
        vault.approve(address(router), SHARES - 1);

        vm.prank(USER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(_happyParams());
    }

    function test_Revert_VaultIsNotAContract() public {
        WithdrawSwapParams memory p = _happyParams();
        p.vault = address(0x1234);
        vm.prank(USER);
        vm.expectRevert();
        router.withdrawERC4626AndSwap(p);
    }

    // ---------------------------------------------------------------- hostile routers

    function test_Revert_RouterTakesInputReturnsNothing() public {
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, 0, address(tokenOut), 0, 0));

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientOutput.selector, 0, MIN_OUT));
        router.withdrawERC4626AndSwap(p);

        // The whole transaction unwound: the user still has every share.
        assertEq(vault.balanceOf(USER), SHARES);
        assertEq(asset.balanceOf(address(aggregator)), 0);
    }

    function test_Revert_RouterReturnsLessThanMin() public {
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, 0, address(tokenOut), MIN_OUT - 1, 0));
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientOutput.selector, MIN_OUT - 1, MIN_OUT));
        router.withdrawERC4626AndSwap(p);

        p = _params(SHARES, SHARES, address(0), MIN_OUT, _plan(SHARES, 0, address(0), MIN_OUT - 1, 0));
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientOutput.selector, MIN_OUT - 1, MIN_OUT));
        router.withdrawERC4626AndSwap(p);
    }

    /// Output delivered in the wrong token does not count.
    function test_Revert_RouterPaysWrongToken() public {
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES, 0, address(0), OUT, 0));
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientOutput.selector, 0, MIN_OUT));
        router.withdrawERC4626AndSwap(p);
    }

    /// The approval is exactly `swapAmountIn`: a router cannot reach the redeem surplus (or any
    /// dust) sitting in the contract next to it.
    function test_Revert_RouterPullsMoreThanApproved() public {
        vault.setRate(1.05e18);
        asset.mint(address(vault), 5e6);
        asset.mint(address(router), 50e6); // dust the router might be tempted by
        WithdrawSwapParams memory p =
            _params(SHARES, SHARES, address(tokenOut), MIN_OUT, _plan(SHARES + 1, 0, address(tokenOut), OUT, 0));

        vm.prank(USER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(p);

        assertEq(asset.balanceOf(address(router)), 50e6);
        assertEq(vault.balanceOf(USER), SHARES);
    }

    function test_Revert_RouterRevertBubbles() public {
        WithdrawSwapParams memory p = _happyParams();
        p.swapCalldata = abi.encodeCall(MockAggregator.fail, ());

        vm.prank(USER);
        vm.expectRevert("aggregator: no route");
        router.withdrawERC4626AndSwap(p);
        assertEq(asset.allowance(address(router), address(aggregator)), 0);
    }

    function test_Revert_RouterReenters() public {
        MockReentrantAggregator evil = new MockReentrantAggregator(router);
        vm.prank(OWNER);
        router.setSwapRouterAllowed(address(evil), true);

        WithdrawSwapParams memory inner = _happyParams();
        WithdrawSwapParams memory p = _happyParams();
        p.swapRouter = address(evil);
        p.swapCalldata = abi.encodeCall(MockReentrantAggregator.swap, (inner));

        vm.prank(USER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndSwap(p);

        evil.setUsePermit(true);
        vm.prank(USER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndSwap(p);

        assertEq(vault.balanceOf(USER), SHARES);
    }

    // ---------------------------------------------------------------- hostile vaults and tokens

    function test_Revert_VaultReentersDuringRedeem() public {
        WithdrawSwapParams memory inner = _happyParams();
        vault.setHook(address(router), abi.encodeCall(TBIWithdrawRouter.withdrawERC4626AndSwap, (inner)));

        vm.prank(USER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndSwap(_happyParams());

        SharePermit memory permit;
        vault.setHook(
            address(router), abi.encodeCall(TBIWithdrawRouter.withdrawERC4626AndSwapWithPermit, (inner, permit))
        );
        vm.prank(USER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndSwap(_happyParams());

        assertEq(vault.balanceOf(USER), SHARES);
    }

    /// A vault calling back into the allowlist setter mid-redeem is just another non-owner.
    function test_Revert_VaultCannotChangeAllowlistDuringRedeem() public {
        vault.setHook(address(router), abi.encodeCall(TBIWithdrawRouter.setSwapRouterAllowed, (address(vault), true)));

        vm.prank(USER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.withdrawERC4626AndSwap(_happyParams());
        assertFalse(router.isSwapRouterAllowed(address(vault)));
    }

    /// The vault reports the full amount but transfers less: the balance delta is what counts.
    function test_Revert_VaultPaysLessThanItReports() public {
        vault.setPayoutBps(9_000);

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, 90e6, SHARES));
        router.withdrawERC4626AndSwap(_happyParams());
    }

    /// Same vault, with pre-existing asset dust in the router: the dust must not cover the gap.
    function test_Revert_VaultShortfallIsNotCoveredByDust() public {
        vault.setPayoutBps(9_000);
        asset.mint(address(router), 500e6);

        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, 90e6, SHARES));
        router.withdrawERC4626AndSwap(_happyParams());
        assertEq(asset.balanceOf(address(router)), 500e6);
    }

    function test_FeeOnTransferAsset() public {
        MockFeeOnTransferToken fee = new MockFeeOnTransferToken();
        MockRedeemVault feeVault = new MockRedeemVault(address(fee));
        feeVault.mintShares(USER, SHARES);
        fee.mint(address(feeVault), SHARES);
        vm.prank(USER);
        feeVault.approve(address(router), SHARES);

        uint256 received = 99e6; // the vault sends 100e6, 1% burns in transit
        MockAggregator.Plan memory plan = MockAggregator.Plan(address(fee), SHARES, 0, address(tokenOut), OUT, 0);
        WithdrawSwapParams memory p = _happyParams();
        p.vault = address(feeVault);
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));

        // Quoted for the pre-fee amount: the measured delta is too small.
        vm.prank(USER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, received, SHARES));
        router.withdrawERC4626AndSwap(p);

        // Quoted for what actually arrives, leaving 4e6 to come back (minus its own 1% fee).
        uint256 swapIn = 95e6;
        plan.pull = swapIn;
        p.swapAmountIn = swapIn;
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));
        vm.expectEmit(true, true, true, true, address(router));
        emit WithdrawSwap(USER, address(feeVault), address(tokenOut), SHARES, received, OUT, address(aggregator));
        vm.prank(USER);
        assertEq(router.withdrawERC4626AndSwap(p), OUT);

        assertEq(tokenOut.balanceOf(USER), OUT);
        assertEq(fee.balanceOf(USER), 4e6 - 4e6 / 100);
        assertEq(fee.balanceOf(address(router)), 0);
        assertEq(fee.allowance(address(router), address(aggregator)), 0);
        assertEq(feeVault.balanceOf(USER), 0);
    }

    /// An asset that debits the router beyond the approved amount must not eat into a balance
    /// that was sitting in the router before the call.
    function test_Revert_SwapSpendsPreExistingAssetBalance() public {
        MockSenderFeeToken sfee = new MockSenderFeeToken();
        MockRedeemVault sfeeVault = new MockRedeemVault(address(sfee));
        sfeeVault.mintShares(USER, SHARES);
        sfee.mint(address(sfeeVault), SHARES + SHARES / 100); // covers the vault's own 1% debit
        vm.prank(USER);
        sfeeVault.approve(address(router), SHARES);

        uint256 stray = 10e6;
        sfee.mint(address(router), stray);

        MockAggregator.Plan memory plan = MockAggregator.Plan(address(sfee), SHARES, 0, address(tokenOut), OUT, 0);
        WithdrawSwapParams memory p = _happyParams();
        p.vault = address(sfeeVault);
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));

        // The redeem delivers SHARES in full; the router's pull then burns 1% more from this
        // contract, which could only come out of the stray balance.
        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.AssetBalanceDecreased.selector, stray - SHARES / 100, stray)
        );
        router.withdrawERC4626AndSwap(p);

        assertEq(sfee.balanceOf(address(router)), stray);
        assertEq(sfeeVault.balanceOf(USER), SHARES);
        assertEq(tokenOut.balanceOf(USER), 0);
    }

    /// The same asset on the refund leg: the swap pulls nothing, so the balance check after it
    /// passes, and it is the refund transfer that would burn its extra 1% out of the stray balance.
    function test_Revert_RefundSpendsPreExistingAssetBalance() public {
        MockSenderFeeToken sfee = new MockSenderFeeToken();
        MockRedeemVault sfeeVault = new MockRedeemVault(address(sfee));
        sfeeVault.mintShares(USER, SHARES);
        sfee.mint(address(sfeeVault), SHARES + SHARES / 100);
        vm.prank(USER);
        sfeeVault.approve(address(router), SHARES);

        uint256 stray = 10e6;
        sfee.mint(address(router), stray);

        MockAggregator.Plan memory plan = MockAggregator.Plan(address(sfee), 0, 0, address(tokenOut), OUT, 0);
        WithdrawSwapParams memory p = _happyParams();
        p.vault = address(sfeeVault);
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(TBIWithdrawRouter.AssetBalanceDecreased.selector, stray - SHARES / 100, stray)
        );
        router.withdrawERC4626AndSwap(p);

        assertEq(sfee.balanceOf(address(router)), stray);
        assertEq(sfeeVault.balanceOf(USER), SHARES);
        assertEq(tokenOut.balanceOf(USER), 0);
    }

    /// The same rule for the output token: one that debits its sender on top of the payout would
    /// be paid for out of the output balance the router held before the call.
    function test_Revert_PayoutSpendsPreExistingOutputBalance() public {
        MockSenderFeeToken sfee = new MockSenderFeeToken();
        uint256 stray = OUT;
        sfee.mint(address(router), stray);

        MockAggregator.Plan memory plan = MockAggregator.Plan(address(asset), SHARES, 0, address(sfee), OUT, 0);
        WithdrawSwapParams memory p = _happyParams();
        p.tokenOut = address(sfee);
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));

        vm.prank(USER);
        vm.expectRevert(
            abi.encodeWithSelector(
                TBIWithdrawRouter.SettlementImbalance.selector, address(sfee), stray - OUT / 100, stray
            )
        );
        router.withdrawERC4626AndSwap(p);

        assertEq(sfee.balanceOf(address(router)), stray);
        assertEq(vault.balanceOf(USER), SHARES);
    }

    /// Native currency that reaches the router while it pays out is in no payout, so the call
    /// reverts rather than end with it locked here.
    function test_Revert_NativeArrivesDuringPayout() public {
        MockHookToken hook = new MockHookToken();
        NativeDonatingCaller caller = new NativeDonatingCaller{value: 1}(router);
        _fund(address(caller), SHARES);
        caller.approveShares(address(vault));

        MockAggregator.Plan memory plan = MockAggregator.Plan(address(asset), SHARES, 0, address(hook), OUT, 0);
        WithdrawSwapParams memory p = _happyParams();
        p.tokenOut = address(hook);
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));

        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.SettlementImbalance.selector, address(0), 1, 0));
        caller.run(p);

        assertEq(address(router).balance, 0);
        assertEq(vault.balanceOf(address(caller)), SHARES);
    }

    /// ERC-777-style output token whose hook lets the recipient re-enter during the payout.
    function test_Revert_CallerReentersFromTokenHook() public {
        MockHookToken hook = new MockHookToken();
        ReentrantCaller caller = new ReentrantCaller(router);
        _fund(address(caller), SHARES);
        caller.approveShares(address(vault));

        MockAggregator.Plan memory plan = MockAggregator.Plan(address(asset), SHARES, 0, address(hook), OUT, 0);
        WithdrawSwapParams memory p = _happyParams();
        p.tokenOut = address(hook);
        p.swapCalldata = abi.encodeCall(MockAggregator.swap, (plan));

        // The guard rejects the re-entry; SafeTransferLib reports the failed transfer.
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        caller.run(p, true);

        // The nested call failed on the guard itself, not for some other reason: with the hook
        // swallowing it, the recorded revert is exactly `Reentrancy()` and the outer call, paid
        // once, completes.
        assertEq(caller.runCatchingInner(p), OUT);
        assertEq(caller.innerRevert(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector));
        assertEq(hook.balanceOf(address(caller)), OUT);
        assertEq(hook.balanceOf(address(router)), 0);
    }

    function test_Revert_CallerReentersFromNativeReceive() public {
        ReentrantCaller caller = new ReentrantCaller(router);
        _fund(address(caller), SHARES);
        caller.approveShares(address(vault));
        WithdrawSwapParams memory p = _params(SHARES, SHARES, address(0), MIN_OUT, _plan(SHARES, 0, address(0), OUT, 0));

        vm.expectRevert(SafeTransferLib.ETHTransferFailed.selector);
        caller.run(p, true);

        assertEq(caller.runCatchingInner(p), OUT);
        assertEq(caller.innerRevert(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector));
        assertEq(address(caller).balance, OUT);
        assertEq(address(router).balance, 0);
    }

    // ---------------------------------------------------------------- other wallets' shares

    /// VICTIM holds shares and has approved the router for all of them. ATTACKER names the same
    /// vault and amount: the redeem owner is the attacker, who has no shares.
    function test_CannotRedeemAnotherWalletsShares() public {
        _fund(VICTIM, SHARES);
        vm.prank(VICTIM);
        vault.approve(address(router), type(uint256).max);

        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(_happyParams());

        // Granting the router an allowance of the attacker's own changes nothing: the vault burns
        // from the attacker, who holds no shares.
        vm.prank(ATTACKER);
        vault.approve(address(router), type(uint256).max);
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientBalance.selector);
        router.withdrawERC4626AndSwap(_happyParams());

        assertEq(vault.balanceOf(VICTIM), SHARES);
        assertEq(vault.allowance(VICTIM, address(router)), type(uint256).max);
        assertEq(tokenOut.balanceOf(ATTACKER), 0);
    }

    /// The attacker has shares of their own and redeems them: only their shares move, and the
    /// victim's standing allowance is untouched.
    function test_AttackerRedeemOnlySpendsOwnShares() public {
        _fund(VICTIM, SHARES);
        vm.prank(VICTIM);
        vault.approve(address(router), type(uint256).max);
        _fund(ATTACKER, 1e6);

        // Asking for more than the attacker owns fails outright.
        WithdrawSwapParams memory p =
            _params(1e6 + 1, 1e6, address(tokenOut), 1, _plan(1e6, 0, address(tokenOut), OUT, 0));
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(p);

        p = _params(1e6, 1e6, address(tokenOut), 1, _plan(1e6, 0, address(tokenOut), OUT, 0));
        vm.prank(ATTACKER);
        router.withdrawERC4626AndSwap(p);

        assertEq(vault.balanceOf(ATTACKER), 0);
        assertEq(vault.balanceOf(VICTIM), SHARES);
        assertEq(vault.allowance(VICTIM, address(router)), type(uint256).max);
        assertEq(vault.balanceOf(USER), SHARES);
    }

    /// A hostile vault whose "asset" is the real share token and whose redeem tries to redeem the
    /// victim's shares itself: the victim's allowance names the router, not the fake vault.
    function test_HostileVaultCannotSpendVictimsAllowance() public {
        _fund(VICTIM, SHARES);
        vm.prank(VICTIM);
        vault.approve(address(router), type(uint256).max);

        MockRedeemVault fake = new MockRedeemVault(address(vault));
        fake.mintShares(ATTACKER, SHARES);
        fake.setHook(address(vault), abi.encodeCall(MockRedeemVault.redeem, (SHARES, ATTACKER, VICTIM)));
        vm.prank(ATTACKER);
        fake.approve(address(router), SHARES);

        WithdrawSwapParams memory p = _happyParams();
        p.vault = address(fake);
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(p);

        assertEq(vault.balanceOf(VICTIM), SHARES);
    }

    /// Even with a generic arbitrary-call contract on the allowlist (which must never happen), the
    /// swap calldata cannot move the victim's shares: `transferFrom` and `redeem` run with the
    /// relay contract as msg.sender, and the victim's allowance names the router.
    function test_ArbitraryCallRouterCannotSpendVictimsAllowance() public {
        _fund(VICTIM, SHARES);
        vm.prank(VICTIM);
        vault.approve(address(router), type(uint256).max);
        _fund(ATTACKER, 1e6);

        MockArbitraryCallRouter relay = new MockArbitraryCallRouter();
        vm.prank(OWNER);
        router.setSwapRouterAllowed(address(relay), true);

        WithdrawSwapParams memory p = _params(1e6, 1e6, address(tokenOut), 1, "");
        p.swapRouter = address(relay);

        p.swapCalldata = abi.encodeCall(
            MockArbitraryCallRouter.exec,
            (address(vault), abi.encodeCall(ERC20.transferFrom, (VICTIM, ATTACKER, SHARES)))
        );
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(p);

        p.swapCalldata = abi.encodeCall(
            MockArbitraryCallRouter.exec,
            (address(vault), abi.encodeCall(MockRedeemVault.redeem, (SHARES, ATTACKER, VICTIM)))
        );
        vm.prank(ATTACKER);
        vm.expectRevert(ERC20.InsufficientAllowance.selector);
        router.withdrawERC4626AndSwap(p);

        // Aiming the relay back at the router is a re-entry.
        p.swapCalldata = abi.encodeCall(
            MockArbitraryCallRouter.exec,
            (address(router), abi.encodeCall(TBIWithdrawRouter.withdrawERC4626AndSwap, (_happyParams())))
        );
        vm.prank(ATTACKER);
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        router.withdrawERC4626AndSwap(p);

        assertEq(vault.balanceOf(VICTIM), SHARES);
        assertEq(vault.balanceOf(ATTACKER), 1e6);
    }

    /// A hostile vault that names a token the router holds dust of as its "asset" cannot extract
    /// that dust: it has to deliver `swapAmountIn` itself, and only the delta above the snapshot
    /// is ever approved or refunded.
    function test_HostileVaultCannotExtractAssetDust() public {
        asset.mint(address(router), 500e6);

        MockRedeemVault fake = new MockRedeemVault(address(asset));
        fake.mintShares(ATTACKER, SHARES);
        fake.setPayoutBps(0); // delivers nothing
        vm.prank(ATTACKER);
        fake.approve(address(router), SHARES);

        WithdrawSwapParams memory p = _params(SHARES, 1, address(tokenOut), 1, _plan(1, 0, address(tokenOut), OUT, 0));
        p.vault = address(fake);
        vm.prank(ATTACKER);
        vm.expectRevert(abi.encodeWithSelector(TBIWithdrawRouter.InsufficientAssets.selector, 0, 1));
        router.withdrawERC4626AndSwap(p);

        assertEq(asset.balanceOf(address(router)), 500e6);
        assertEq(asset.balanceOf(ATTACKER), 0);
    }

    // ---------------------------------------------------------------- ownership and allowlist

    function test_Initialize_SetsOwner() public view {
        assertEq(router.owner(), OWNER);
    }

    function test_Initialize_RevertsOnZeroOwner() public {
        address impl = address(new TBIWithdrawRouter());
        vm.expectRevert("Zero address owner");
        new ERC1967Proxy(impl, abi.encodeCall(TBIWithdrawRouter.initialize, (address(0))));
    }

    /// The proxy is initialized in its deployment, so nobody can take ownership afterwards.
    function test_Initialize_CannotRunTwice() public {
        vm.prank(ATTACKER);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        router.initialize(ATTACKER);
        assertEq(router.owner(), OWNER);
    }

    /// The implementation itself can never be initialized, so it has no owner who could upgrade
    /// or allowlist on it directly.
    function test_Implementation_CannotBeInitialized() public {
        TBIWithdrawRouter impl = new TBIWithdrawRouter();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(ATTACKER);
        assertEq(impl.owner(), address(0));
    }

    // ---------------------------------------------------------------- upgrades

    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function _implementation() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(router), IMPLEMENTATION_SLOT))));
    }

    function test_Upgrade_OnlyOwner() public {
        address before = _implementation();
        address next = address(new TBIWithdrawRouterV2Mock());

        vm.prank(ATTACKER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.upgradeToAndCall(next, "");
        assertEq(_implementation(), before);

        vm.prank(OWNER);
        router.upgradeToAndCall(next, "");
        assertEq(_implementation(), next);
    }

    /// An upgrade keeps the proxy's address, owner and allowlist, and withdrawals keep working on
    /// the allowance the user granted to that address.
    function test_Upgrade_PreservesStateAndWithdrawals() public {
        address next = address(new TBIWithdrawRouterV2Mock());
        vm.prank(OWNER);
        router.upgradeToAndCall(next, "");

        assertEq(TBIWithdrawRouterV2Mock(payable(address(router))).version(), 2);
        assertEq(router.owner(), OWNER);
        assertTrue(router.isSwapRouterAllowed(address(aggregator)));

        WithdrawSwapParams memory p = _happyParams();
        vm.prank(USER);
        assertEq(router.withdrawERC4626AndSwap(p), OUT);
        assertEq(tokenOut.balanceOf(USER), OUT);
        _assertRouterEmpty();
    }

    /// The upgrade power follows ownership: once handed over (to the timelock in production), the
    /// previous owner can neither upgrade nor touch the allowlist.
    function test_Upgrade_FollowsOwnershipTransfer() public {
        address timelock = address(0x71AE10C);
        vm.prank(OWNER);
        router.transferOwnership(timelock);
        address next = address(new TBIWithdrawRouterV2Mock());

        vm.prank(OWNER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.upgradeToAndCall(next, "");

        vm.prank(timelock);
        router.upgradeToAndCall(next, "");
        assertEq(_implementation(), next);
    }

    /// A target that is not a UUPS implementation is refused, so an upgrade cannot brick the proxy
    /// by pointing it at an arbitrary contract.
    function test_Upgrade_RevertsOnNonUUPSTarget() public {
        address before = _implementation();
        vm.prank(OWNER);
        vm.expectRevert(UUPSUpgradeable.UpgradeFailed.selector);
        router.upgradeToAndCall(address(asset), "");
        assertEq(_implementation(), before);
    }

    /// Upgrades go through the proxy only: calling the implementation directly is refused.
    function test_Upgrade_ImplementationRejectsDirectCall() public {
        TBIWithdrawRouter impl = TBIWithdrawRouter(payable(_implementation()));
        address next = address(new TBIWithdrawRouterV2Mock());
        vm.expectRevert(CallContextChecker.UnauthorizedCallContext.selector);
        impl.upgradeToAndCall(next, "");
    }

    /// The allowlist mapping is the first sequential slot; later versions may only append.
    function test_StorageLayout_AllowlistAtSlotZero() public view {
        bytes32 slot = keccak256(abi.encode(address(aggregator), uint256(0)));
        assertEq(uint256(vm.load(address(router), slot)), 1);
    }

    function test_SetSwapRouterAllowed_OnlyOwner() public {
        address target = address(0x7777);

        vm.prank(ATTACKER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.setSwapRouterAllowed(target, true);
        assertFalse(router.isSwapRouterAllowed(target));

        vm.prank(ATTACKER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.setSwapRouterAllowed(address(aggregator), false);
        assertTrue(router.isSwapRouterAllowed(address(aggregator)));
    }

    function test_SetSwapRouterAllowed_EmitsAndToggles() public {
        address target = address(0x7777);

        vm.expectEmit(true, false, false, true, address(router));
        emit SwapRouterAllowedSet(target, true);
        vm.prank(OWNER);
        router.setSwapRouterAllowed(target, true);
        assertTrue(router.isSwapRouterAllowed(target));

        vm.expectEmit(true, false, false, true, address(router));
        emit SwapRouterAllowedSet(target, false);
        vm.prank(OWNER);
        router.setSwapRouterAllowed(target, false);
        assertFalse(router.isSwapRouterAllowed(target));
    }

    function test_TwoStepOwnershipHandover() public {
        address next = address(0x9999);
        vm.prank(next);
        router.requestOwnershipHandover();
        vm.prank(OWNER);
        router.completeOwnershipHandover(next);
        assertEq(router.owner(), next);

        vm.prank(OWNER);
        vm.expectRevert(Ownable.Unauthorized.selector);
        router.setSwapRouterAllowed(address(0x7777), true);
    }

    /// Native currency sent directly is accepted (aggregators deliver native output this way) and
    /// stays put: the owner has no function that moves it.
    function test_ReceiveAcceptsNative() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(router).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(router).balance, 1 ether);
    }

    /// Behind the proxy a plain native transfer costs more than the 2300 gas that `transfer` and
    /// `send` forward, so an aggregator has to pay native output with a call.
    function test_Receive_NeedsMoreThanTransferStipend() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(router).call{value: 1, gas: 2300}("");
        assertFalse(ok);
        assertEq(address(router).balance, 0);
    }

    /// The external surface is the withdraw entry points, the two allowlist pairs, the UUPS upgrade
    /// and Solady's Ownable. Any other selector (a sweep, a rescue) hits no function and reverts.
    function test_NoSweepOrRescueSurface() public {
        asset.mint(address(router), 1e6);
        bytes[5] memory probes = [
            abi.encodeWithSignature("sweep(address,address,uint256)", address(asset), OWNER, 1e6),
            abi.encodeWithSignature("rescue(address,address,uint256)", address(asset), OWNER, 1e6),
            abi.encodeWithSignature("rescueTokens(address,uint256)", address(asset), 1e6),
            abi.encodeWithSignature("withdraw(address,uint256)", address(asset), 1e6),
            abi.encodeWithSignature("execute(address,uint256,bytes)", address(asset), 0, "")
        ];
        for (uint256 i; i < probes.length; ++i) {
            vm.prank(OWNER);
            (bool ok,) = address(router).call(probes[i]);
            assertFalse(ok);
        }
        assertEq(asset.balanceOf(address(router)), 1e6);
    }
}

/// @notice Drives the router with random callers, amounts, router behaviours and donations, and
/// checks every call against an exact model of who may gain or lose what.
/// @notice A later implementation: same storage, one added view.
contract TBIWithdrawRouterV2Mock is TBIWithdrawRouter {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract TBIWithdrawRouterHandler is TBIWithdrawRouterFixture {
    address[] public actors;

    /// @dev What the router is expected to hold: only ever changed by donations.
    uint256 public expectedAsset;
    uint256 public expectedOut;
    uint256 public expectedNative;

    uint256 public successes;
    uint256 public reverts;
    /// @dev Set when a call breaks the model; the invariant suite asserts it stays empty.
    string public violation;

    struct Snapshot {
        uint256 shares;
        uint256 asset;
        uint256 out;
        uint256 native;
    }

    constructor() {
        _deploy();
        // A second allowlisted aggregator, so allowances are checked against more than one spender.
        for (uint256 i; i < 4; ++i) {
            address actor = address(uint160(0x1000 + i));
            actors.push(actor);
            vault.mintShares(actor, 1e24);
            asset.mint(address(vault), 2e24); // backs rates up to 2e18
            asset.mint(actor, 1e18);
            tokenOut.mint(actor, 1e18);
            vm.deal(actor, 1 ether);
            // Standing max allowance: the bait for any path that could spend another wallet's shares.
            vm.prank(actor);
            vault.approve(address(router), type(uint256).max);
        }
    }

    function routerAddress() external view returns (address) {
        return address(router);
    }

    function aggregatorAddress() external view returns (address) {
        return address(aggregator);
    }

    function assetToken() external view returns (ERC20) {
        return asset;
    }

    function _snap(address who) internal view returns (Snapshot memory) {
        return Snapshot(vault.balanceOf(who), asset.balanceOf(who), tokenOut.balanceOf(who), who.balance);
    }

    function _flag(string memory what) internal {
        if (bytes(violation).length == 0) violation = what;
    }

    /// @dev Anyone can send the router tokens or native currency between calls.
    function donate(uint256 assetAmount, uint256 outAmount, uint256 nativeAmount) external {
        assetAmount = bound(assetAmount, 0, 1e12);
        outAmount = bound(outAmount, 0, 1e20);
        nativeAmount = bound(nativeAmount, 0, 1e20);
        asset.mint(address(router), assetAmount);
        tokenOut.mint(address(router), outAmount);
        vm.deal(address(router), address(router).balance + nativeAmount);
        expectedAsset += assetAmount;
        expectedOut += outAmount;
        expectedNative += nativeAmount;
    }

    function setRate(uint256 rateWad) external {
        vault.setRate(bound(rateWad, 0.5e18, 2e18));
    }

    struct Call {
        address caller;
        uint256 shares;
        uint256 assets;
        uint256 swapAmountIn;
        uint256 pull;
        uint256 refundIn;
        uint256 out;
        uint256 minOut;
        uint256 dust;
        address outToken;
    }

    /// @param behaviour 0 honest, 1 under-pull, 2 returns part of the input, 3 no output,
    /// 4 below-minimum output, 5 over-pull, 6 native dust next to the output, 7 vault short-pays
    function withdraw(
        uint256 actorSeed,
        uint256 shares,
        uint256 inSeed,
        uint256 outSeed,
        uint8 behaviour,
        bool nativeOut,
        bool expired
    ) external {
        Call memory c;
        c.caller = actors[actorSeed % actors.length];
        c.shares = bound(shares, 1, 1e22);
        c.assets = vault.previewRedeem(c.shares);
        if (c.assets == 0) return;
        c.swapAmountIn = bound(inSeed, 1, c.assets);
        c.minOut = bound(outSeed, 1, 1e20);
        c.out = c.minOut + (outSeed % 1e6);
        c.pull = c.swapAmountIn;
        c.outToken = nativeOut ? address(0) : address(tokenOut);
        behaviour = behaviour % 8;

        bool expectRevert = expired;
        if (behaviour == 1) c.pull = c.swapAmountIn / 2;
        if (behaviour == 2) c.refundIn = c.swapAmountIn / 3;
        if (behaviour == 3) (c.out, expectRevert) = (0, true);
        if (behaviour == 4) (c.out, expectRevert) = (c.minOut - 1, true);
        if (behaviour == 5) (c.pull, expectRevert) = (c.swapAmountIn + 1, true);
        if (behaviour == 6) c.dust = 1 + (inSeed % 1e9);
        if (behaviour == 7) {
            // Pays 90% of what it reports; whether that still covers swapAmountIn decides the outcome.
            vault.setPayoutBps(9_000);
            c.assets = c.assets * 9_000 / 10_000;
            if (c.assets < c.swapAmountIn) expectRevert = true;
        }

        WithdrawSwapParams memory p = _params(
            c.shares, c.swapAmountIn, c.outToken, c.minOut, _plan(c.pull, c.refundIn, c.outToken, c.out, c.dust)
        );
        if (expired) p.deadline = block.timestamp - 1;

        Snapshot[] memory before = new Snapshot[](actors.length);
        for (uint256 i; i < actors.length; ++i) {
            before[i] = _snap(actors[i]);
        }

        vm.prank(c.caller);
        bool ok;
        try router.withdrawERC4626AndSwap(p) returns (uint256 amountOut) {
            ok = true;
            ++successes;
            // With native output the router's native dust is part of the output delta.
            if (amountOut != c.out + (nativeOut ? c.dust : 0)) _flag("amountOut != router output");
        } catch {
            ++reverts;
        }
        vault.setPayoutBps(10_000);

        if (ok == expectRevert) _flag(ok ? "call succeeded but should revert" : "call reverted unexpectedly");
        _check(c, before, ok);
    }

    function _check(Call memory c, Snapshot[] memory before, bool ok) internal {
        for (uint256 i; i < actors.length; ++i) {
            Snapshot memory a = _snap(actors[i]);
            Snapshot memory b = before[i];
            if (actors[i] != c.caller || !ok) {
                if (a.shares != b.shares || a.asset != b.asset || a.out != b.out || a.native != b.native) {
                    _flag("a bystander's (or a reverted caller's) balance changed");
                }
                continue;
            }
            bool nativeOut = c.outToken == address(0);
            if (a.shares != b.shares - c.shares) _flag("caller shares");
            if (a.asset != b.asset + c.assets - c.pull + c.refundIn) _flag("caller asset");
            if (a.out != b.out + (nativeOut ? 0 : c.out)) _flag("caller tokenOut");
            if (a.native != b.native + (nativeOut ? c.out : 0) + c.dust) _flag("caller native");
        }
        if (asset.balanceOf(address(router)) != expectedAsset) _flag("router asset balance moved");
        if (tokenOut.balanceOf(address(router)) != expectedOut) _flag("router tokenOut balance moved");
        if (address(router).balance != expectedNative) _flag("router native balance moved");
        if (vault.balanceOf(address(router)) != 0) _flag("router holds shares");
        if (asset.allowance(address(router), address(aggregator)) != 0) _flag("router left an allowance");
    }
}

contract TBIWithdrawRouterInvariantTest is Test {
    TBIWithdrawRouterHandler handler;

    function setUp() public {
        handler = new TBIWithdrawRouterHandler();
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = TBIWithdrawRouterHandler.withdraw.selector;
        selectors[1] = TBIWithdrawRouterHandler.donate.selector;
        selectors[2] = TBIWithdrawRouterHandler.setRate.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// The router's asset, output-token and native balances only ever change through donations:
    /// no call pays out a pre-existing balance or leaves anything behind.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 100
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_RouterBalancesNeverMove() public view {
        address router = handler.routerAddress();
        assertEq(handler.assetToken().balanceOf(router), handler.expectedAsset(), "asset");
        assertEq(address(router).balance, handler.expectedNative(), "native");
    }

    /// No allowance from the router survives a call.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 100
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_NoStandingRouterAllowance() public view {
        assertEq(handler.assetToken().allowance(handler.routerAddress(), handler.aggregatorAddress()), 0);
    }

    /// Per-call model checks made inside the handler: only the caller's balances change, by
    /// exactly the modelled amounts; reverted calls change nothing; outcomes match expectations.
    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 100
    /// forge-config: default.invariant.fail-on-revert = true
    function invariant_NoModelViolation() public view {
        assertEq(handler.violation(), "");
    }

    /// Guards against a vacuous run: the handler's success path and revert path both execute.
    function test_HandlerExercisesBothPaths() public {
        handler.donate(5e6, 1e18, 1e18);
        handler.withdraw(0, 100e6, 100e6, 1e18, 0, false, false);
        handler.withdraw(1, 100e6, 100e6, 1e18, 6, true, false);
        handler.withdraw(2, 100e6, 100e6, 1e18, 3, false, false);
        handler.withdraw(3, 100e6, 100e6, 1e18, 7, false, false);
        assertEq(handler.successes(), 2);
        assertEq(handler.reverts(), 2);
        assertEq(handler.violation(), "");
    }
}
