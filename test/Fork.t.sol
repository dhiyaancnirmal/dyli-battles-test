// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DyliBattles} from "../src/DyliBattles.sol";
import {IDYLIGacha, IERC1155, IERC20} from "../src/IDyli.sol";
import {IGachaFull, vm} from "./Harness.sol";

struct Call {
    address to;
    uint256 value;
    bytes data;
}

struct BatchedCall {
    Call[] calls;
    bool revertOnFailure;
}

struct SignedBatchedCall {
    BatchedCall batchedCall;
    uint256 nonce;
    bytes32 keyHash;
    address executor;
    uint256 deadline;
}

interface ICalibur {
    function execute(SignedBatchedCall calldata signed, bytes calldata wrappedSignature) external;
    function hashTypedData(bytes32 hash) external view returns (bytes32);
    function getSeq(uint256 key) external view returns (uint256);
}

interface ILiveUsdc is IERC20 {
    function blacklister() external view returns (address);
    function blacklist(address account) external;
    function unBlacklist(address account) external;
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function nonces(address owner) external view returns (uint256);
    function permit(address owner, address spender, uint256 value, uint256 deadline, bytes calldata signature) external;
}

/// Whole battles on a fork of Base mainnet: DYLI's deployed gacha, items and stock, Circle's USDC,
/// and players whose wallets are EOAs delegated to Calibur through EIP-7702, as Privy members' are.
/// Only DYLI's signer key is replaced, on the fork. Nothing is sent to Base.
contract ForkTest {
    IGachaFull internal constant GACHA = IGachaFull(0x2f28a653fFfFe4698838BC695c1354023C7b46D2);
    IERC1155 internal constant ITEMS = IERC1155(0xc9376Fc32bFdbDb039Cc86542F0974d61D127a2A);
    ILiveUsdc internal constant USDC = ILiveUsdc(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
    address internal constant CALIBUR = 0x000000005c84F8Fd50b21CAC312528A64437030e;
    address internal constant USDC_HOLDER = 0x4e65fE4DbA92790696d040ac24Aa414708F5c0AB;
    address internal constant RELAYER = address(0x7E1A);
    uint256 internal constant OPERATOR_KEY = 0x0917;
    address internal immutable OPERATOR = vm.addr(OPERATOR_KEY);
    uint256 internal constant BLOCK = 75_700_000;
    uint256 internal constant MACHINE = 25; // stock at BLOCK: 96 of 27067, 1 of 23999, 2 of 23733
    uint256 internal constant DYLI_KEY = 0xD1171;
    uint256 internal constant PRICE = 25e6;

    DyliBattles internal battles;
    uint256[4] internal keys = [uint256(0x51), 0x52, 0x53, 0x54];
    address[4] internal players;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC_URL", "https://gateway.tenderly.co/public/base"), BLOCK);
        battles = new DyliBattles(GACHA, ITEMS, OPERATOR);
        require(address(battles.USDC()) == address(USDC), "DYLI takes Circle's USDC");
        for (uint256 i; i < 4; ++i) {
            players[i] = vm.addr(keys[i]);
            vm.etch(players[i], abi.encodePacked(hex"ef0100", CALIBUR));
            vm.prank(USDC_HOLDER);
            USDC.transfer(players[i], 100e6);
        }
        vm.prank(GACHA.owner());
        GACHA.setSigner(vm.addr(DYLI_KEY));
    }

    function test_fork_interfaceMatchesLiveCalls() public pure {
        // The selectors of DYLI's live buys and finalizes on Base.
        require(IDYLIGacha.buy.selector == 0xcacef50d, "buy");
        require(IDYLIGacha.finalize.selector == 0x15bd0420, "finalize");
    }

    function test_fork_oneVsOne_winnerTakesBoth() public {
        bytes32 id = bought(2);
        uint256 dyliBefore = USDC.balanceOf(GACHA.owner());
        finalize(id, claims(2), false);
        settle(id, 1, 2);
        eq(ITEMS.balanceOf(players[1], 27067), 1, "loser's pull");
        eq(ITEMS.balanceOf(players[1], 23999), 1, "own pull");
        eq(USDC.balanceOf(GACHA.owner()) - dyliBefore, 2 * PRICE, "DYLI paid");
        eq(USDC.balanceOf(address(battles)), 0, "no USDC left");
    }

    /// DYLI's relayer can't deliver the items itself. The same signed outcomes work through the contract.
    function test_fork_fourPlayers_directDeliveryRefused() public {
        bytes32 id = bought(4);
        finalize(id, claims(4), true);
        DyliBattles.Battle memory b = battles.getBattle(id);
        for (uint256 i; i < 4; ++i) {
            eq(b.pulls[i].tokenId, claims(4)[i].tokenId, "seat i got outcome i");
            require(b.pulls[i].owner == players[i], "for player i");
        }
        uint256[] memory values = new uint256[](4);
        (values[0], values[1], values[2], values[3]) = (1, 2, 9, 3);
        vm.prank(OPERATOR);
        battles.settle(id, values);
        eq(ITEMS.balanceOf(players[2], 27067), 2, "both copies");
        eq(ITEMS.balanceOf(players[2], 23999), 1, "item");
        eq(ITEMS.balanceOf(players[2], 23733), 1, "item");
    }

    function test_fork_draw_eachKeepsOwn() public {
        bytes32 id = bought(2);
        finalize(id, claims(2), false);
        settle(id, 5, 5);
        eq(ITEMS.balanceOf(players[0], 27067), 1, "seat 0");
        eq(ITEMS.balanceOf(players[1], 23999), 1, "seat 1");
    }

    function test_fork_expiredBuy_exactRefund() public {
        bytes32 id = bought(2);
        (,, uint256 target,) = GACHA.pendingBuys(address(battles));
        vm.roll(target + 256);
        address dyli = GACHA.owner();
        vm.prank(dyli);
        vm.expectRevert(bytes4(keccak256("NotEnoughBlocksPassed()")));
        GACHA.cancelExpiredBuy(address(battles));
        vm.roll(target + 257);
        vm.expectRevert(bytes4(keccak256("NotOwner()"))); // why DYLI has to act here
        GACHA.cancelExpiredBuy(address(battles));
        vm.prank(dyli);
        GACHA.cancelExpiredBuy(address(battles));
        battles.refundCancelled(id);
        eq(USDC.balanceOf(players[0]), 100e6, "exact stake");
        eq(USDC.balanceOf(players[1]), 100e6, "exact stake");
    }

    /// If Circle blocked this contract, DYLI's cancel would revert until it was unblocked.
    function test_fork_circleBlocksTheContract_cancelWaits() public {
        bytes32 id = bought(2);
        address blacklister = USDC.blacklister();
        vm.prank(blacklister);
        USDC.blacklist(address(battles));
        (,, uint256 target,) = GACHA.pendingBuys(address(battles));
        vm.roll(target + 257);
        address dyli = GACHA.owner();
        vm.prank(dyli);
        vm.expectRevert(bytes4(keccak256("TransferFailed()")));
        GACHA.cancelExpiredBuy(address(battles));
        vm.prank(blacklister);
        USDC.unBlacklist(address(battles));
        vm.prank(dyli);
        GACHA.cancelExpiredBuy(address(battles));
        battles.refundCancelled(id);
        eq(USDC.balanceOf(players[0]), 100e6, "exact stake");
    }

    /// DYLI's gacha holds one pending buy per customer, which is why one battle buys at a time.
    function test_fork_gachaAllowsOnePendingBuy() public {
        bytes32 id = bought(2);
        IDYLIGacha.BuyParams memory p = buyFor(id);
        p.signature = sign(DYLI_KEY, GACHA.getBuyHash(p));
        vm.prank(address(battles));
        vm.expectRevert(bytes4(keccak256("BuyPending()")));
        GACHA.buy(p);
    }

    function test_fork_circleBlockedPlayer_isCredited() public {
        bytes32 id = funded(2);
        address blacklister = USDC.blacklister();
        vm.prank(blacklister);
        USDC.blacklist(players[0]);
        vm.warp(battles.getBattle(id).terms.buyBy + 1);
        battles.refund(id);
        eq(USDC.balanceOf(players[1]), 100e6, "the other player is whole");
        eq(battles.credit(players[0]), PRICE, "credited");
        // Circle's USDC allows a transfer to oneself, so the contract has to refuse it.
        vm.prank(players[0]);
        vm.expectRevert(DyliBattles.BadRecipient.selector);
        battles.claimUsdc(address(battles));
        eq(battles.owedUsdc(), PRICE, "still owed");
        vm.prank(players[0]);
        battles.claimUsdc(address(0xC01D));
        eq(USDC.balanceOf(address(0xC01D)), PRICE, "claimed");
    }

    /// USDC takes EIP-1271 signatures. An operator that authorizes a permit's digest, or its typed
    /// data, as the registration message still can't move a cent.
    function test_fork_registrationCannotSignAPermit() public {
        bytes32 id = funded(2);
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"),
                address(battles),
                OPERATOR,
                2 * PRICE,
                USDC.nonces(address(battles)),
                type(uint256).max
            )
        );
        bytes memory typed = abi.encodePacked(hex"1901", USDC.DOMAIN_SEPARATOR(), structHash);
        bytes[2] memory messages = [typed, abi.encodePacked(keccak256(typed))];
        for (uint256 i; i < 2; ++i) {
            vm.prank(OPERATOR);
            battles.authorizeRegistration(messages[i]);
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(OPERATOR_KEY, keccak256(typed));
            vm.expectRevert();
            USDC.permit(address(battles), OPERATOR, 2 * PRICE, type(uint256).max, abi.encodePacked(r, s, v));
        }
        eq(USDC.allowance(address(battles), OPERATOR), 0, "allowance");
        isFunded(id);
    }

    // ------------------------------------------------------------------- steps

    /// Each player signs one Calibur batch, an exact USDC approval and the join, and a relayer pays gas.
    function funded(uint8 seats) internal returns (bytes32 id) {
        id = battles.createBattle(
            DyliBattles.Terms(MACHINE, PRICE, seats, uint40(vm.getBlockTimestamp() + 30 minutes), 0)
        );
        for (uint256 i; i < seats; ++i) {
            Call[] memory calls = new Call[](2);
            calls[0] = Call(address(USDC), 0, abi.encodeCall(USDC.approve, (address(battles), PRICE)));
            calls[1] = Call(address(battles), 0, abi.encodeCall(battles.join, (id)));
            SignedBatchedCall memory s = SignedBatchedCall(
                BatchedCall(calls, true),
                ICalibur(players[i]).getSeq(0),
                bytes32(0),
                RELAYER,
                vm.getBlockTimestamp() + 60
            );
            bytes32 digest = ICalibur(players[i]).hashTypedData(hashSigned(s));
            (uint8 v, bytes32 r, bytes32 ss) = vm.sign(keys[i], digest);
            vm.prank(RELAYER);
            ICalibur(players[i]).execute(s, abi.encode(abi.encodePacked(r, ss, v), bytes("")));
            eq(USDC.balanceOf(players[i]), 100e6 - PRICE, "paid one stake");
        }
        isFunded(id);
    }

    function isFunded(bytes32 id) internal view {
        require(battles.getBattle(id).status == DyliBattles.Status.Funded, "funded");
    }

    function buyFor(bytes32 id) internal view returns (IDYLIGacha.BuyParams memory p) {
        uint256 n = battles.getBattle(id).terms.seats;
        p.user = address(battles);
        p.vendingMachineId = MACHINE;
        p.nonce = GACHA.nonces(address(battles));
        p.grossAmount = p.onchainCost = PRICE * n;
        p.pullCount = n;
        p.paymentReference = keccak256(abi.encode(id));
        p.expiresAt = vm.getBlockTimestamp() + 10 minutes;
    }

    function bought(uint8 seats) internal returns (bytes32 id) {
        id = funded(seats);
        IDYLIGacha.BuyParams memory p = buyFor(id);
        p.signature = sign(DYLI_KEY, GACHA.getBuyHash(p));
        vm.prank(OPERATOR);
        battles.purchase(id, p);
        eq(USDC.balanceOf(address(battles)), 0, "the pot went to DYLI");
    }

    /// Items in the machine's stock at BLOCK, the first one twice in a four-seat battle.
    function claims(uint256 n) internal pure returns (IDYLIGacha.Outcome[] memory o) {
        uint256[4] memory ids = [uint256(27067), 23999, 23733, 27067];
        o = new IDYLIGacha.Outcome[](n);
        for (uint256 i; i < n; ++i) {
            o[i] = IDYLIGacha.Outcome(IDYLIGacha.OutcomeType.Claim, address(ITEMS), ids[i], 0, 0);
        }
    }

    function finalize(bytes32 id, IDYLIGacha.Outcome[] memory o, bool byDyli) internal {
        (,, uint256 target,) = GACHA.pendingBuys(address(battles));
        vm.roll(target + 1);
        bytes32 blockHash = keccak256("draw");
        vm.setBlockhash(target, blockHash);
        uint256 nonce = GACHA.nonces(address(battles));
        bytes memory signature =
            sign(DYLI_KEY, GACHA.getFinalizeHash(address(battles), nonce, blockHash, MACHINE, byDyli, o));
        if (byDyli) {
            // DYLI's items replace this contract's own error with theirs.
            vm.expectRevert("ERC1155: transfer to non-ERC1155Receiver implementer");
            GACHA.finalize(address(battles), nonce, blockHash, signature, true, o);
        }
        // DYLI's live gacha refuses the same outcomes in any other order.
        (o[0], o[1]) = (o[1], o[0]);
        vm.expectRevert(bytes4(keccak256("InvalidSignature()")));
        battles.finalizePurchase(id, nonce, blockHash, signature, byDyli, o);
        (o[0], o[1]) = (o[1], o[0]);
        battles.finalizePurchase(id, nonce, blockHash, signature, byDyli, o);
    }

    function settle(bytes32 id, uint256 a, uint256 b) internal {
        uint256[] memory values = new uint256[](2);
        (values[0], values[1]) = (a, b);
        vm.prank(OPERATOR);
        battles.settle(id, values);
    }

    function sign(uint256 key, bytes32 hash) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash)));
        return abi.encodePacked(r, s, v);
    }

    function hashSigned(SignedBatchedCall memory signed) internal pure returns (bytes32) {
        Call[] memory calls = signed.batchedCall.calls;
        bytes32[] memory hashes = new bytes32[](calls.length);
        for (uint256 i; i < calls.length; ++i) {
            hashes[i] = keccak256(
                abi.encode(
                    keccak256("Call(address to,uint256 value,bytes data)"),
                    calls[i].to,
                    calls[i].value,
                    keccak256(calls[i].data)
                )
            );
        }
        bytes32 batch = keccak256(
            abi.encode(
                keccak256("BatchedCall(Call[] calls,bool revertOnFailure)Call(address to,uint256 value,bytes data)"),
                keccak256(abi.encodePacked(hashes)),
                signed.batchedCall.revertOnFailure
            )
        );
        return keccak256(
            abi.encode(
                keccak256(
                    "SignedBatchedCall(BatchedCall batchedCall,uint256 nonce,bytes32 keyHash,address executor,uint256 deadline)BatchedCall(Call[] calls,bool revertOnFailure)Call(address to,uint256 value,bytes data)"
                ),
                batch,
                signed.nonce,
                signed.keyHash,
                signed.executor,
                signed.deadline
            )
        );
    }

    function eq(uint256 a, uint256 b, string memory what) internal pure {
        require(a == b, what);
    }
}
