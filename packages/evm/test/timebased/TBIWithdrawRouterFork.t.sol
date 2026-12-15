// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.24;

import {Test} from "lib/forge-std/src/Test.sol";

import {TBIWithdrawRouter, WithdrawSwapParams, SharePermit} from "contracts/timebased/TBIWithdrawRouter.sol";

interface IForkERC20 {
    function balanceOf(address) external view returns (uint256);
    function allowance(address, address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
}

interface IForkVault is IForkERC20 {
    function asset() external view returns (address);
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function previewRedeem(uint256 shares) external view returns (uint256 assets);
    function nonces(address) external view returns (uint256);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}

/// @notice Stand-in aggregator for the fork tests that do not need live Relay calldata: pulls
/// `amountIn` of `tokenIn` from its caller and pays `amountOut` of `tokenOut` from its own balance.
contract ForkFixedRateSwapper {
    function swap(address tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut) external {
        IForkERC20(tokenIn).transferFrom(msg.sender, address(this), amountIn);
        IForkERC20(tokenOut).transfer(msg.sender, amountOut);
    }
}

/// @notice Base fork tests for TBIWithdrawRouter against a real MetaMorpho (ERC-4626) USDC vault.
/// Every test is skipped unless its inputs are provided through the environment, so the suite
/// passes without an RPC (CI provisions only VITE_SEPOLIA_RPC_URL).
///
/// Environment:
///   VITE_BASE_RPC_URL     - Base RPC. Required by every test here.
///   MORPHO_USDC_VAULT     - A MetaMorpho vault on Base whose asset is USDC, with enough idle or
///                           withdrawable liquidity to redeem ~101 USDC. Required by every test.
///                           Take one from https://app.morpho.org/base/earn and confirm
///                           `asset()` returns Base USDC; the test asserts it. (An address commonly
///                           cited for "Moonwell Flagship USDC" is
///                           0xc1256Ae5FF1cf2719D4937adb3bbCCab2E00A2Ca - unverified here, check it
///                           before use.)
///   WITHDRAW_ROUTER_FORK_BLOCK - optional block to fork at; defaults to the chain head.
///
/// The Relay test additionally needs live calldata, which cannot be generated offline:
///   RELAY_SWAP_CALLDATA   - hex calldata of the quote's swap step (`steps[1].data.data`)
///   RELAY_SWAP_MIN_OUT    - `details.currencyOut.minimumAmount` of the same quote (WETH wei)
///   RELAY_SWAP_AMOUNT_IN  - optional; the quote's input amount in USDC base units (default 100e6)
///
/// How to obtain the Relay calldata. The router is placed at the fixed address `ROUTER`
/// (0x00000000000000000000000000000000007B1057) inside the fork, so the quote can be requested
/// for it up front:
///
///   curl -s https://api.relay.link/quote/v3 -H 'content-type: application/json' \
///     -H "x-api-key: $RELAY_API_KEY" -d '{
///     "user":      "0x00000000000000000000000000000000007B1057",
///     "recipient": "0x00000000000000000000000000000000007B1057",
///     "refundTo":  "0x00000000000000000000000000000000007B1057",
///     "originChainId": 8453, "destinationChainId": 8453,
///     "originCurrency":      "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913",
///     "destinationCurrency": "0x4200000000000000000000000000000000000006",
///     "amount": "100000000", "tradeType": "EXACT_INPUT",
///     "swapContractsVersion": "v3.2"
///   }'
///
/// `/quote/v3` needs an API key (keep it in RELAY_API_KEY, never in this file); it is the endpoint
/// the api-server uses, and the keyless `/quote` it replaces is being retired.
///
/// Before exporting anything, check the quote against the pinned ApprovalProxy: the request
/// asks for swap contracts v3.2 as the api-server does (Relay answers 400 if that version is
/// unavailable), and the router only ever approves and calls one allowlisted address. Each entry of `steps` holds its transaction as an object under `data`
/// (`steps[i].data.to`, `.data.data`, `.data.value`). There must be exactly two, both of kind
/// "transaction" with `data.value` = "0": an ERC-20 `approve` sent to USDC whose spender is
/// 0x5567954cd026cebfe486062cb75848e0f1c12e58, and the swap call whose `data.to` is that same
/// address.
/// If either address differs, Relay has moved to another proxy version: stop, do not export the
/// calldata, and update the pinned address (here, in the deploy script and in the api-server)
/// only after reviewing the new contract. Otherwise export the swap step's hex calldata, the
/// string at `steps[1].data.data` (not the `data` object around it), as RELAY_SWAP_CALLDATA and
/// `details.currencyOut.minimumAmount` as RELAY_SWAP_MIN_OUT, then run the test right away at
/// the chain head (leave WITHDRAW_ROUTER_FORK_BLOCK unset): Relay calldata embeds a short-lived
/// deadline and a solver-signed route, so it cannot be replayed later or at an older block.
contract TBIWithdrawRouterForkTest is Test {
    /// @dev Relay ApprovalProxy v3.2 (approval spender and call target of the `swap` step).
    address internal constant RELAY_APPROVAL_PROXY = 0x5567954cD026CEbFE486062cb75848e0f1c12E58;

    /// @dev Native USDC and canonical WETH on Base.
    address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address internal constant WETH = 0x4200000000000000000000000000000000000006;

    /// @dev Fixed in-fork address of the router, so Relay calldata can be requested for it.
    address payable internal constant ROUTER = payable(address(uint160(0x7B1057)));

    address internal constant OWNER = address(0xA11CE);
    uint256 internal constant USER_KEY = 0xB0B5EC;

    TBIWithdrawRouter internal router;
    IForkVault internal vault;
    address internal user;

    /// @dev Marks the test skipped when the fork inputs are missing; otherwise forks Base and
    /// places a fresh router at `ROUTER`.
    function _setUpFork() internal {
        string memory rpcUrl = vm.envOr("VITE_BASE_RPC_URL", string(""));
        address vaultAddr = vm.envOr("MORPHO_USDC_VAULT", address(0));
        vm.skip(bytes(rpcUrl).length == 0 || vaultAddr == address(0));

        uint256 forkBlock = vm.envOr("WITHDRAW_ROUTER_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpcUrl);
        else vm.createSelectFork(rpcUrl, forkBlock);

        vault = IForkVault(vaultAddr);
        assertEq(vault.asset(), USDC, "MORPHO_USDC_VAULT asset is not Base USDC");

        // Same shape as production: an ERC-1967 proxy at `ROUTER`, initialized in its deployment.
        address impl = address(new TBIWithdrawRouter());
        deployCodeTo(
            "ERC1967Proxy.sol:ERC1967Proxy",
            abi.encode(impl, abi.encodeCall(TBIWithdrawRouter.initialize, (OWNER))),
            ROUTER
        );
        router = TBIWithdrawRouter(ROUTER);
        assertEq(router.owner(), OWNER);

        user = vm.addr(USER_KEY);
    }

    /// @dev Deposits enough USDC for `user` that redeeming all shares pays at least `assetsNeeded`.
    function _depositFor(uint256 assetsNeeded) internal returns (uint256 shares) {
        uint256 depositAmount = assetsNeeded + assetsNeeded / 100 + 1; // 1% headroom for rounding/fees
        deal(USDC, user, depositAmount);
        vm.startPrank(user);
        IForkERC20(USDC).approve(address(vault), depositAmount);
        shares = vault.deposit(depositAmount, user);
        vm.stopPrank();
        assertEq(IForkERC20(USDC).balanceOf(user), 0);
        assertGe(vault.previewRedeem(shares), assetsNeeded, "vault redeem would not cover the swap input");
    }

    function _assertRouterClean(address spender) internal view {
        assertEq(IForkERC20(USDC).balanceOf(ROUTER), 0, "router USDC");
        assertEq(IForkERC20(WETH).balanceOf(ROUTER), 0, "router WETH");
        assertEq(vault.balanceOf(ROUTER), 0, "router shares");
        assertEq(ROUTER.balance, 0, "router native");
        assertEq(IForkERC20(USDC).allowance(ROUTER, spender), 0, "router allowance");
    }

    /// Real vault redeem + real Relay swap (USDC -> WETH) through the ApprovalProxy.
    function test_Fork_MorphoRedeem_RelaySwap_USDCToWETH() public {
        bytes memory swapCalldata = vm.envOr("RELAY_SWAP_CALLDATA", bytes(""));
        uint256 minOut = vm.envOr("RELAY_SWAP_MIN_OUT", uint256(0));
        vm.skip(swapCalldata.length == 0 || minOut == 0);
        _setUpFork();
        uint256 amountIn = vm.envOr("RELAY_SWAP_AMOUNT_IN", uint256(100e6));

        vm.prank(OWNER);
        router.setSwapRouterAllowed(RELAY_APPROVAL_PROXY, true);

        uint256 shares = _depositFor(amountIn);
        uint256 expectedAssets = vault.previewRedeem(shares);
        vm.prank(user);
        vault.approve(ROUTER, shares);

        WithdrawSwapParams memory p = WithdrawSwapParams({
            vault: address(vault),
            shares: shares,
            swapRouter: RELAY_APPROVAL_PROXY,
            swapAmountIn: amountIn,
            swapCalldata: swapCalldata,
            tokenOut: WETH,
            minAmountOut: minOut,
            deadline: block.timestamp + 5 minutes
        });
        vm.prank(user);
        uint256 amountOut = router.withdrawERC4626AndSwap(p);

        assertGe(amountOut, minOut);
        assertEq(IForkERC20(WETH).balanceOf(user), amountOut);
        assertEq(vault.balanceOf(user), 0);
        // Everything the redeem paid beyond the quote's input came back as USDC.
        assertEq(IForkERC20(USDC).balanceOf(user), expectedAssets - amountIn);
        _assertRouterClean(RELAY_APPROVAL_PROXY);
    }

    /// Real vault redeem with a standing approval; the swap leg is a local fixed-rate stand-in, so
    /// this needs no Relay calldata. Proves the router's `redeem(shares, this, msg.sender)` works
    /// against MetaMorpho's allowance accounting.
    function test_Fork_MorphoRedeem_WithApproval() public {
        _setUpFork();
        (ForkFixedRateSwapper swapper, WithdrawSwapParams memory p, uint256 expectedAssets) = _localSwapParams();

        vm.prank(user);
        vault.approve(ROUTER, p.shares);
        vm.prank(user);
        uint256 amountOut = router.withdrawERC4626AndSwap(p);

        _assertLocalSwap(swapper, p, expectedAssets, amountOut);
    }

    /// Same flow using the vault share token's real EIP-2612 permit instead of an approval.
    function test_Fork_MorphoRedeem_WithPermit() public {
        _setUpFork();
        (ForkFixedRateSwapper swapper, WithdrawSwapParams memory p, uint256 expectedAssets) = _localSwapParams();

        uint256 permitDeadline = block.timestamp + 10 minutes;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                user,
                ROUTER,
                p.shares,
                vault.nonces(user),
                permitDeadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(USER_KEY, keccak256(abi.encodePacked("\x19\x01", vault.DOMAIN_SEPARATOR(), structHash)));

        assertEq(vault.allowance(user, ROUTER), 0);
        vm.prank(user);
        uint256 amountOut = router.withdrawERC4626AndSwapWithPermit(p, SharePermit(permitDeadline, v, r, s));

        assertEq(vault.allowance(user, ROUTER), 0);
        _assertLocalSwap(swapper, p, expectedAssets, amountOut);
    }

    uint256 internal constant LOCAL_AMOUNT_IN = 100e6;
    uint256 internal constant LOCAL_AMOUNT_OUT = 0.03 ether;

    function _localSwapParams()
        internal
        returns (ForkFixedRateSwapper swapper, WithdrawSwapParams memory p, uint256 expectedAssets)
    {
        swapper = new ForkFixedRateSwapper();
        deal(WETH, address(swapper), LOCAL_AMOUNT_OUT);
        vm.prank(OWNER);
        router.setSwapRouterAllowed(address(swapper), true);

        uint256 shares = _depositFor(LOCAL_AMOUNT_IN);
        expectedAssets = vault.previewRedeem(shares);
        p = WithdrawSwapParams({
            vault: address(vault),
            shares: shares,
            swapRouter: address(swapper),
            swapAmountIn: LOCAL_AMOUNT_IN,
            swapCalldata: abi.encodeCall(ForkFixedRateSwapper.swap, (USDC, LOCAL_AMOUNT_IN, WETH, LOCAL_AMOUNT_OUT)),
            tokenOut: WETH,
            minAmountOut: LOCAL_AMOUNT_OUT,
            deadline: block.timestamp + 5 minutes
        });
    }

    function _assertLocalSwap(
        ForkFixedRateSwapper swapper,
        WithdrawSwapParams memory p,
        uint256 expectedAssets,
        uint256 amountOut
    ) internal view {
        assertEq(amountOut, LOCAL_AMOUNT_OUT);
        assertEq(IForkERC20(WETH).balanceOf(user), LOCAL_AMOUNT_OUT);
        assertEq(vault.balanceOf(user), 0);
        assertEq(IForkERC20(USDC).balanceOf(user), expectedAssets - p.swapAmountIn);
        assertEq(IForkERC20(USDC).balanceOf(address(swapper)), p.swapAmountIn);
        _assertRouterClean(address(swapper));
    }
}
