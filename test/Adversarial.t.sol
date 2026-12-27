// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DYLIGacha} from "./vendor/DYLIGacha.sol";
import {DyliBattles} from "../src/DyliBattles.sol";
import {IDYLIGacha, IERC1155} from "../src/IDyli.sol";
import {Harness, MockItems, MockUsdc, vm} from "./Harness.sol";

/// A player whose wallet misbehaves when it is sent an item.
contract HostilePlayer {
    enum Mode {
        Accept,
        Reject,
        BurnGas,
        ReturnBomb,
        Reenter,
        Heavy
    }

    Mode public mode;
    DyliBattles internal battles;
    bytes32 internal id;
    uint256 public reentriesTried;
    uint256 public reentriesLanded;

    constructor(DyliBattles battles_) {
        battles = battles_;
    }

    function set(Mode mode_, bytes32 id_) external {
        (mode, id) = (mode_, id_);
    }

    function joinWith(MockUsdc usdc, bytes32 id_, uint256 stake) external {
        usdc.approve(address(battles), stake);
        battles.join(id_);
    }

    function claimItem(bytes32 id_, uint256 pull, address to) external {
        battles.claimItem(id_, pull, to);
    }

    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external returns (bytes4) {
        if (mode == Mode.Reject) revert("no thanks");
        if (mode == Mode.BurnGas) {
            while (true) {}
        }
        if (mode == Mode.ReturnBomb) {
            assembly {
                revert(0, 200000)
            }
        }
        if (mode == Mode.Heavy) {
            uint256 start = gasleft();
            while (start - gasleft() < 200_000) {}
        }
        if (mode == Mode.Reenter) {
            _try(abi.encodeCall(battles.join, (id)));
            _try(abi.encodeCall(battles.refund, (id)));
            _try(abi.encodeCall(battles.keepOwn, (id)));
            _try(abi.encodeCall(battles.refundCancelled, (id)));
            _try(abi.encodeCall(battles.claimUsdc, (address(this))));
            for (uint256 i; i < 2; ++i) {
                _try(abi.encodeCall(battles.claimItem, (id, i, address(this))));
            }
        }
        return 0xf23a6e61;
    }

    function _try(bytes memory data) internal {
        ++reentriesTried;
        (bool ok,) = address(battles).call(data);
        if (ok) ++reentriesLanded;
    }
}

contract AdversarialTest is Harness {
    HostilePlayer internal hostile;

    function setUp() public override {
        super.setUp();
        hostile = new HostilePlayer(battles);
    }

    /// A battle whose first seat is the hostile wallet.
    function withHostile(uint8 seats) internal returns (bytes32 id) {
        id = open(seats);
        usdc.mint(address(hostile), PRICE);
        hostile.joinWith(usdc, id, PRICE);
        for (uint256 i = 1; i < seats; ++i) {
            join(id, players[i]);
        }
    }

    // ------------------------------------------------------- hostile recipients

    function test_reentrantWinner_getsNothingExtra() public {
        bytes32 id = withHostile(2);
        purchase(id);
        reveal(id, list(ITEM, ITEM + 1));
        hostile.set(HostilePlayer.Mode.Reenter, id);
        settle(id, list(2, 1));
        require(hostile.reentriesTried() == 14 && hostile.reentriesLanded() == 0, "a reentry landed");
        eq(items.balanceOf(address(hostile), ITEM) + items.balanceOf(address(hostile), ITEM + 1), 2, "its two items");
        empty();
    }

    /// From the second seat, its own pull is already claimable while the first is being pushed.
    function test_reentrantWinner_cannotClaimMidDelivery() public {
        bytes32 id = open(2);
        join(id, players[0]);
        usdc.mint(address(hostile), PRICE);
        hostile.joinWith(usdc, id, PRICE);
        purchase(id);
        reveal(id, list(ITEM, ITEM + 1));
        hostile.set(HostilePlayer.Mode.Reenter, id);
        settle(id, list(1, 2));
        require(hostile.reentriesTried() == 14 && hostile.reentriesLanded() == 0, "a reentry landed");
        empty();
    }

    /// A wallet that burns all the gas it is given costs the others nothing at a normal gas limit.
    function test_gasBurner_fitsANormalGasLimit() public {
        bytes32 id = withHostile(4);
        purchase(id);
        reveal(id, list(ITEM, ITEM + 1, ITEM + 2, ITEM + 3));
        hostile.set(HostilePlayer.Mode.BurnGas, id);
        vm.prank(OPERATOR);
        battles.settle{gas: 2_000_000}(id, list(9, 9, 1, 1));
        for (uint256 i = 1; i < 4; ++i) {
            eq(items.balanceOf(players[i], ITEM + i), 1, "delivered");
        }
    }

    function test_rejectingWinner_claimsElsewhere() public {
        _heldThenClaimed(HostilePlayer.Mode.Reject);
    }

    function test_gasBurningWinner_claimsElsewhere() public {
        _heldThenClaimed(HostilePlayer.Mode.BurnGas);
    }

    function test_returnBombWinner_claimsElsewhere() public {
        _heldThenClaimed(HostilePlayer.Mode.ReturnBomb);
    }

    function _heldThenClaimed(HostilePlayer.Mode mode) internal {
        bytes32 id = withHostile(2);
        purchase(id);
        reveal(id, list(ITEM, ITEM + 1));
        hostile.set(mode, id);
        settle(id, list(2, 1));
        isStatus(id, DyliBattles.Status.Won);
        eq(items.balanceOf(address(battles), ITEM), 1, "held for the winner");
        vm.prank(players[1]);
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        battles.claimItem(id, 1, players[1]);
        hostile.claimItem(id, 0, address(0xC01D));
        hostile.claimItem(id, 1, address(0xC01D));
        eq(items.balanceOf(address(0xC01D), ITEM), 1, "claimed");
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        hostile.claimItem(id, 0, address(0xC01D));
        empty();
    }

    /// One wallet that can't receive never holds up the others in a draw.
    function test_draw_oneRejects_othersStillReceive() public {
        bytes32 id = withHostile(4);
        purchase(id);
        reveal(id, list(ITEM, ITEM + 1, ITEM + 2, ITEM + 3));
        hostile.set(HostilePlayer.Mode.BurnGas, id);
        settle(id, list(9, 9, 1, 1));
        for (uint256 i = 1; i < 4; ++i) {
            eq(items.balanceOf(players[i], ITEM + i), 1, "delivered");
        }
        eq(battles.owedItems(ITEM), 1, "held");
    }

    function test_blockedRefund_isCreditedAndOthersPaid() public {
        bytes32 id = funded(3);
        usdc.setBlocked(players[1], true);
        vm.warp(battles.getBattle(id).terms.buyBy + 1);
        battles.refund(id);
        eq(usdc.balanceOf(players[0]), PRICE, "seat 0");
        eq(usdc.balanceOf(players[2]), PRICE, "seat 2");
        eq(battles.credit(players[1]), PRICE, "credited");
        eq(battles.owedUsdc(), PRICE, "still owed");
        vm.prank(players[0]);
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        battles.claimUsdc(players[0]);
        vm.prank(players[1]);
        battles.claimUsdc(address(0xC01D));
        eq(usdc.balanceOf(address(0xC01D)), PRICE, "claimed");
        vm.prank(players[1]);
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        battles.claimUsdc(address(0xC01D));
        empty();
    }

    /// Too little gas reverts the call; it can't turn a delivery into a claim.
    function testFuzz_lowGas_neverHoldsAnItem(uint256 gas) public {
        bytes32 id = bought(2);
        reveal(id, list(ITEM, ITEM + 1));
        vm.warp(battles.getBattle(id).settleBy + 1);
        try battles.keepOwn{gas: 30_000 + gas % 1_500_000}(id) {
            eq(items.balanceOf(players[0], ITEM), 1, "seat 0");
            eq(items.balanceOf(players[1], ITEM + 1), 1, "seat 1");
        } catch {
            isStatus(id, DyliBattles.Status.Revealed);
        }
    }

    /// The same for a wallet whose hook needs most of the push gas, at every limit near the edge.
    function test_lowGas_neverHoldsAHeavyWalletsItem() public {
        bytes32 id = bought(2);
        bytes32 heavy = open(2);
        join(heavy, players[0]);
        usdc.mint(address(hostile), PRICE);
        hostile.joinWith(usdc, heavy, PRICE);
        reveal(id, list(ITEM, ITEM + 1));
        purchase(heavy);
        reveal(heavy, list(ITEM, ITEM + 1));
        hostile.set(HostilePlayer.Mode.Heavy, heavy);
        vm.warp(battles.getBattle(heavy).settleBy + 1);
        uint256 landed;
        for (uint256 gas = 200_000; gas < 1_000_000; gas += 1_000) {
            uint256 snapshot = vm.snapshotState();
            try battles.keepOwn{gas: gas}(heavy) {
                ++landed;
                eq(items.balanceOf(address(hostile), ITEM + 1), 1, "held for want of gas");
            } catch {}
            vm.revertToState(snapshot);
        }
        require(landed != 0, "never landed");
    }

    // ----------------------------------------------------------------- callers

    function testFuzz_onlyOperator(address caller) public {
        vm.assume(caller != OPERATOR);
        bytes32 id = funded(2);
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        vm.prank(caller);
        vm.expectRevert(DyliBattles.Unauthorized.selector);
        battles.purchase(id, p);
        vm.prank(caller);
        vm.expectRevert(DyliBattles.Unauthorized.selector);
        battles.settle(id, list(1, 2));
        vm.prank(caller);
        vm.expectRevert(DyliBattles.Unauthorized.selector);
        battles.authorizeRegistration("hi");
        vm.prank(caller);
        vm.expectRevert(DyliBattles.TooEarly.selector);
        battles.refund(id);
    }

    function test_badTerms() public {
        for (uint256 i; i < 5; ++i) {
            DyliBattles.Terms memory t = terms(2);
            if (i == 0) t.seats = 1;
            if (i == 1) t.seats = 5;
            if (i == 2) t.packPrice = 0;
            if (i == 3) t.buyBy = uint40(vm.getBlockTimestamp());
            if (i == 4) t.buyBy = uint40(vm.getBlockTimestamp() + 1 days + 1);
            vm.expectRevert(DyliBattles.BadTerms.selector);
            battles.createBattle(t);
        }
        DyliBattles.Terms memory same = terms(2);
        battles.createBattle(same);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.createBattle(same);
        IDYLIGacha g = gacha;
        IERC1155 i1155 = IERC1155(address(items));
        vm.expectRevert(DyliBattles.BadTerms.selector);
        new DyliBattles(g, i1155, address(0)); // forge ends a test at a deployment that reverts
    }

    function test_badItems() public {
        IDYLIGacha g = gacha;
        vm.expectRevert(DyliBattles.BadTerms.selector);
        new DyliBattles(g, IERC1155(address(0)), OPERATOR);
    }

    /// Backstops for things DYLI's and Circle's contracts don't do today.
    function test_unpaidJoin_isRefused() public {
        bytes32 id = open(2);
        vm.mockCall(address(usdc), abi.encodeWithSelector(usdc.transferFrom.selector), abi.encode(false));
        vm.expectRevert(DyliBattles.TransferFailed.selector);
        battles.join(id);
        vm.mockCall(address(usdc), abi.encodeWithSelector(usdc.transferFrom.selector), abi.encode(true));
        vm.expectRevert(DyliBattles.Insolvent.selector);
        battles.join(id);
    }

    function test_unpaidClaim_keepsTheCredit() public {
        bytes32 id = funded(2);
        usdc.setBlocked(players[0], true);
        vm.prank(OPERATOR);
        battles.refund(id);
        vm.mockCall(address(usdc), abi.encodeWithSelector(usdc.transfer.selector), abi.encode(false));
        vm.prank(players[0]);
        vm.expectRevert(DyliBattles.TransferFailed.selector);
        battles.claimUsdc(players[2]);
        eq(battles.credit(players[0]), PRICE, "credit");
    }

    /// The debt must not clear while the USDC stays here.
    function test_claimUsdc_toThisContract_isRefused() public {
        bytes32 id = funded(2);
        usdc.setBlocked(players[0], true);
        vm.prank(OPERATOR);
        battles.refund(id);
        vm.prank(players[0]);
        vm.expectRevert(DyliBattles.BadRecipient.selector);
        battles.claimUsdc(address(battles));
        eq(battles.credit(players[0]), PRICE, "credit kept");
        eq(battles.owedUsdc(), PRICE, "debt kept");
        vm.prank(players[0]);
        battles.claimUsdc(address(0xC01D));
        eq(usdc.balanceOf(address(0xC01D)), PRICE, "claimed elsewhere");
        empty();
    }

    function test_claimItem_toThisContract_isRefused() public {
        bytes32 id = withHostile(2);
        purchase(id);
        reveal(id, list(ITEM, ITEM + 1));
        hostile.set(HostilePlayer.Mode.Reject, id);
        settle(id, list(2, 1));
        vm.prank(address(hostile));
        vm.expectRevert(DyliBattles.BadRecipient.selector);
        battles.claimItem(id, 0, address(battles));
        require(battles.getBattle(id).pulls[0].held, "still held");
        eq(battles.owedItems(ITEM), 1, "still owed");
        hostile.claimItem(id, 0, address(0xC01D));
        hostile.claimItem(id, 1, address(0xC01D));
        empty();
    }

    function test_buyThatLeavesAllowance_isRefused() public {
        bytes32 id = funded(2);
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        vm.mockCall(address(gacha), abi.encodeWithSelector(IDYLIGacha.buy.selector), "");
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.BadPurchase.selector);
        battles.purchase(id, p);
    }

    function test_finalizeWithoutTheItems_isRefused() public {
        bytes32 id = bought(2);
        Finalize memory f = draw(id, pair(claim(ITEM), claim(ITEM)), false);
        vm.mockCall(address(gacha), abi.encodeWithSelector(IDYLIGacha.finalize.selector), "");
        vm.expectRevert(DyliBattles.Insolvent.selector);
        submit(id, f);
    }

    /// Refunds the gacha never paid can't come out of another battle's stakes.
    function test_finalizeWithoutTheRefunds_isRefused() public {
        bytes32 id = bought(2);
        Finalize memory f = draw(id, pair(refunded(PRICE), refunded(PRICE)), false);
        vm.mockCall(address(gacha), abi.encodeWithSelector(IDYLIGacha.finalize.selector), "");
        vm.expectRevert(DyliBattles.Insolvent.selector);
        submit(id, f);
        funded(2);
        vm.expectRevert(DyliBattles.Insolvent.selector);
        submit(id, f);
        eq(usdc.balanceOf(address(battles)), 2 * PRICE, "the other stakes");
    }

    function test_refundThatBurnsGas_isCredited() public {
        bytes32 id = funded(2);
        usdc.setGasBurner(players[0]);
        vm.prank(OPERATOR);
        battles.refund{gas: 1_200_000}(id);
        eq(battles.credit(players[0]), PRICE, "credit");
        eq(usdc.balanceOf(players[1]), PRICE, "the other refund");
    }

    function test_purchase_afterTheDeadline_isRefused() public {
        bytes32 id = funded(2);
        vm.warp(battles.getBattle(id).terms.buyBy + 1);
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.TooLate.selector);
        battles.purchase(id, p);
    }

    /// Otherwise a player who expects to lose could take their card out first.
    function test_noItemLeavesBeforeTheResult() public {
        bytes32 id = bought(2);
        submit(id, draw(id, pair(claim(ITEM), claim(ITEM + 1)), false));
        vm.prank(players[0]);
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        battles.claimItem(id, 0, players[0]);
    }

    /// Inside one transaction, a flag left on would let the next battle's items in.
    function test_finalizing_endsWithTheCall() public {
        this.finalizeThenDeliverTheNext();
    }

    function finalizeThenDeliverTheNext() external {
        bytes32 id = bought(2);
        submit(id, draw(id, pair(claim(ITEM), claim(ITEM + 1)), false));
        id = bought(2);
        Finalize memory f = draw(id, pair(claim(ITEM), claim(ITEM + 1)), true);
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        dyliFinalizes(f);
    }

    function test_refundThatReturnsFalse_isCredited() public {
        bytes32 id = funded(2);
        vm.mockCall(address(usdc), abi.encodeWithSelector(usdc.transfer.selector), abi.encode(false));
        vm.prank(OPERATOR);
        battles.refund(id);
        eq(battles.credit(players[0]), PRICE, "credit");
        eq(battles.credit(players[1]), PRICE, "credit");
    }

    function test_otherTokens_areRefused() public {
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        battles.onERC1155Received(address(gacha), address(gacha), ITEM, 1, "");

        bytes32 id = bought(2);
        IDYLIGacha.Outcome[] memory o = pair(claim(ITEM), claim(ITEM + 1));
        o[1].tokenContract = address(usdc);
        Finalize memory f = draw(id, o, false);
        vm.mockCall(address(gacha), abi.encodeWithSelector(IDYLIGacha.finalize.selector), "");
        o[0] = refunded(PRICE);
        f.outcomes = o;
        vm.expectRevert(DyliBattles.BadOutcome.selector);
        submit(id, f);
    }

    function test_join_edges() public {
        bytes32 id = open(2);
        join(id, players[0]);
        vm.prank(players[0]);
        vm.expectRevert(DyliBattles.AlreadyJoined.selector);
        battles.join(id);
        vm.prank(players[1]);
        vm.expectRevert();
        battles.join(id); // no approval
        vm.prank(players[1]);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.join(bytes32(uint256(1))); // no such battle
        join(id, players[1]);
        vm.prank(players[2]);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.join(id); // full
        bytes32 late = open(2);
        vm.warp(battles.getBattle(late).terms.buyBy + 1);
        vm.prank(players[2]);
        vm.expectRevert(DyliBattles.TooLate.selector);
        battles.join(late);
    }

    // -------------------------------------------------- seat `i` gets outcome `i`

    /// Players join in any order and DYLI draws any cards, repeats and refunded packs included. Seats
    /// are fixed before the purchase, every other order of the signed outcomes is refused whoever
    /// sends it, and each seat ends up with exactly its own outcome.
    function testFuzz_seatGetsItsOwnOutcome(uint8 seats, uint256 seed) public {
        uint256 n = 2 + seats % 3;
        address[] memory order = new address[](n);
        for (uint256 i; i < n; ++i) {
            order[i] = players[i];
        }
        for (uint256 i = n - 1; i > 0; --i) {
            uint256 j = uint256(keccak256(abi.encode(seed, "seat", i))) % (i + 1);
            (order[i], order[j]) = (order[j], order[i]);
        }
        bytes32 id = open(uint8(n));
        for (uint256 i; i < n; ++i) {
            join(id, order[i]);
        }
        seatsAre(id, order);
        vm.prank(address(0x1A7E));
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.join(id);

        purchase(id);
        require(battles.getBattle(id).targetBlock > vm.getBlockNumber(), "the draw block is still to come");
        seatsAre(id, order);

        IDYLIGacha.Outcome[] memory o = new IDYLIGacha.Outcome[](n);
        for (uint256 i; i < n; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, "card", i)));
            o[i] = x % 5 == 0 ? refunded(PRICE) : claim(ITEM + x % 4);
        }
        Finalize memory f = draw(id, o, seed % 2 == 0);
        address[3] memory callers = [OPERATOR, order[seed % n], ANYONE];
        for (uint256 a; a < n; ++a) {
            for (uint256 b = a + 1; b < n; ++b) {
                if (keccak256(abi.encode(o[a])) == keccak256(abi.encode(o[b]))) continue;
                Finalize memory g = swapped(f, a, b);
                for (uint256 c; c < 3; ++c) {
                    vm.prank(callers[c]);
                    vm.expectRevert(DYLIGacha.InvalidSignature.selector);
                    battles.finalizePurchase(id, g.nonce, g.blockHash, g.signature, g.permissioned, g.outcomes);
                }
            }
        }

        submit(id, f);
        seatsAre(id, order);
        DyliBattles.Pull[] memory pulls = battles.getBattle(id).pulls;
        eq(pulls.length, n, "one pull per seat");
        for (uint256 i; i < n; ++i) {
            eq(pulls[i].tokenId, o[i].tokenId, "seat i got outcome i");
            require(pulls[i].owner == order[i], "for player i");
        }

        if (status(id) == DyliBattles.Status.Revealed) {
            vm.warp(battles.getBattle(id).settleBy + 1);
            battles.keepOwn(id);
        }
        for (uint256 i; i < n; ++i) {
            bool item = o[i].outcomeType == IDYLIGacha.OutcomeType.Claim;
            eq(item ? items.balanceOf(order[i], o[i].tokenId) : usdc.balanceOf(order[i]), item ? 1 : PRICE, "delivered");
        }
        empty();
    }

    function seatsAre(bytes32 id, address[] memory order) internal view {
        require(
            keccak256(abi.encode(battles.getBattle(id).players)) == keccak256(abi.encode(order)), "the seats changed"
        );
    }

    /// The gacha refuses this too; the contract doesn't lean on that.
    function test_everySeatNeedsAnOutcome() public {
        bytes32 id = bought(3);
        vm.mockCall(address(gacha), abi.encodeWithSelector(IDYLIGacha.finalize.selector), "");
        Finalize memory f = draw(id, pair(refunded(PRICE), refunded(PRICE)), false);
        vm.expectRevert(DyliBattles.BadOutcome.selector);
        submit(id, f);
    }

    // ---------------------------------------------------- what the operator sends

    /// Every field of DYLI's buy that matters, changed one at a time and signed by DYLI again.
    function test_purchase_refusesAnyOtherBuy() public {
        bytes32 id = funded(2);
        for (uint256 i; i < 9; ++i) {
            IDYLIGacha.BuyParams memory p = buyFor(id);
            if (i == 0) p.user = players[0];
            if (i == 1) p.vendingMachineId = machine + 1;
            if (i == 2) p.pullCount = 1;
            if (i == 3) p.pullCount = 3;
            if (i == 4) p.onchainCost = 2 * PRICE - 1;
            if (i == 5) p.onchainCost = 2 * PRICE + 1;
            if (i == 6) p.onchainFee = 1;
            if (i == 7) p.permissioned = true;
            if (i == 8) p.paymentMode = IDYLIGacha.PaymentMode.CardOrPrepaid;
            p = signed(p);
            vm.prank(OPERATOR);
            vm.expectRevert(DyliBattles.BadPurchase.selector);
            battles.purchase(id, p);
        }
        eq(usdc.balanceOf(address(battles)), 2 * PRICE, "stakes");
    }

    /// The only contracts called are DYLI's gacha, DYLI's items and USDC, all fixed at deployment.
    function testFuzz_unknownSelectorsRevert(bytes4 selector, bytes32 word) public {
        bytes4[21] memory known = [
            DyliBattles.createBattle.selector,
            DyliBattles.battleId.selector,
            DyliBattles.join.selector,
            DyliBattles.refund.selector,
            DyliBattles.purchase.selector,
            DyliBattles.finalizePurchase.selector,
            DyliBattles.refundCancelled.selector,
            DyliBattles.settle.selector,
            DyliBattles.keepOwn.selector,
            DyliBattles.claimItem.selector,
            DyliBattles.claimUsdc.selector,
            DyliBattles.getBattle.selector,
            DyliBattles.authorizeRegistration.selector,
            DyliBattles.isValidSignature.selector,
            DyliBattles.onERC1155Received.selector,
            DyliBattles.onERC1155BatchReceived.selector,
            DyliBattles.supportsInterface.selector,
            bytes4(keccak256("credit(address)")),
            bytes4(keccak256("owedItems(uint256)")),
            bytes4(keccak256("owedUsdc()")),
            bytes4(keccak256("purchasing()"))
        ];
        for (uint256 i; i < known.length; ++i) {
            vm.assume(selector != known[i]);
        }
        (bool ok, bytes memory result) = address(battles).call(abi.encodeWithSelector(selector, word));
        require(!ok || result.length == 32, "an unlisted call did something"); // constant getters
        eq(usdc.balanceOf(address(battles)), 0, "USDC");
    }

    function test_oneBuyAtATime() public {
        bytes32 a = bought(2);
        bytes32 b = funded(2);
        IDYLIGacha.BuyParams memory p = signed(buyFor(b));
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.PurchaseInFlight.selector);
        battles.purchase(b, p);
        isStatus(a, DyliBattles.Status.Purchasing);
        eq(battles.owedUsdc(), 2 * PRICE, "the second battle's stakes");
    }

    // ------------------------------------------------------- crossing battles

    function test_outcomesCannotCrossBattles() public {
        bytes32 a = bought(2);
        bytes32 b = funded(2);
        Finalize memory f = draw(a, claims(list(ITEM, ITEM + 1)), false);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.finalizePurchase(b, f.nonce, f.blockHash, f.signature, f.permissioned, f.outcomes);
        submit(a, f);
        purchase(b);
        // a's signed outcomes are for a's nonce and draw block
        vm.expectRevert();
        battles.finalizePurchase(b, f.nonce, f.blockHash, f.signature, f.permissioned, f.outcomes);
        reveal(b, list(ITEM, ITEM + 1));
        settle(a, list(1, 2));
        eq(battles.owedItems(ITEM), 1, "b keeps its copy");
        eq(battles.owedItems(ITEM + 1), 1, "b keeps its copy");
        settle(b, list(2, 1));
        empty();
    }

    function test_claimCannotCrossBattles() public {
        bytes32 a = withHostile(2);
        purchase(a);
        reveal(a, list(ITEM, ITEM + 1));
        hostile.set(HostilePlayer.Mode.Reject, a);
        settle(a, list(2, 1));
        bytes32 b = bought(2);
        reveal(b, list(ITEM, ITEM + 1));
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        hostile.claimItem(b, 0, address(hostile));
        vm.expectRevert(DyliBattles.NothingToClaim.selector);
        hostile.claimItem(a, 2, address(hostile));
        hostile.claimItem(a, 0, address(0xC01D));
        eq(items.balanceOf(address(battles), ITEM), 1, "b's copy stays");
    }

    // ----------------------------------------------------------------- replays

    function test_nothingHappensTwice() public {
        bytes32 id = bought(2);
        Finalize memory f = draw(id, claims(list(ITEM, ITEM + 1)), false);
        submit(id, f);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.finalizePurchase(id, f.nonce, f.blockHash, f.signature, f.permissioned, f.outcomes);
        settle(id, list(1, 2));
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.settle(id, list(2, 1));
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.keepOwn(id);
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.refund(id);

        bytes32 cancelled = bought(2);
        dyliCancels();
        battles.refundCancelled(cancelled);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.refundCancelled(cancelled);

        bytes32 expired = funded(2);
        vm.prank(OPERATOR);
        battles.refund(expired);
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.WrongStatus.selector);
        battles.refund(expired);
        empty();
    }

    function test_settle_needsOneValuePerPull() public {
        bytes32 id = bought(2);
        reveal(id, list(ITEM, ITEM + 1));
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.BadValues.selector);
        battles.settle(id, list(1, 2, 3));
    }

    // ----------------------------------------------------------- DYLI's outcomes

    /// Selling back, a bonus with no item, or a short refund would leave a seat with less than its
    /// stake bought. Each is refused, and the expired buy refunds in full.
    function test_refusedOutcomes_endInAFullRefund() public {
        for (uint256 kind; kind < 3; ++kind) {
            bytes32 id = bought(2);
            IDYLIGacha.Outcome[] memory o = claims(list(ITEM, ITEM + 1));
            if (kind == 0) o[0] = buyBack(ITEM, 20e6);
            if (kind == 1) o[0] = diamond();
            if (kind == 2) o[0] = refunded(PRICE - 1);
            Finalize memory f = draw(id, o, false);
            vm.expectRevert(DyliBattles.BadOutcome.selector);
            battles.finalizePurchase(id, f.nonce, f.blockHash, f.signature, f.permissioned, f.outcomes);
            uint256 before = usdc.balanceOf(players[0]);
            dyliCancels();
            battles.refundCancelled(id);
            eq(usdc.balanceOf(players[0]) - before, PRICE, "exact stake");
            empty();
        }
    }

    // ------------------------------------- DYLI closing or reusing the buy slot

    /// M1: DYLI settles in USDC alone, then its owner moves stock to this address.
    function test_M1_cashSettle_thenOwnerStock_stillEnds() public {
        bytes32 id = bought(2);
        dyliFinalizes(draw(id, pair(refunded(PRICE), refunded(PRICE)), true));
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        gacha.removeQuantityFromVendingMachine(machine, 0, 1, address(battles));
        battles.refundCancelled(id);
        eq(usdc.balanceOf(players[0]), PRICE, "seat 0");
        eq(usdc.balanceOf(players[1]), PRICE, "seat 1");
        empty();
    }

    /// M1: DYLI changes its signer twice while a buy is in flight.
    function test_M1_signerChangesTwice_battleStillEnds() public {
        bytes32 id = bought(2);
        Finalize memory a = draw(id, claims(list(ITEM, ITEM + 1)), false);
        rotateSigner();
        Finalize memory b = draw(id, claims(list(ITEM, ITEM + 1)), true);
        rotateSigner();
        for (uint256 i; i < 2; ++i) {
            Finalize memory old = i == 0 ? a : b;
            vm.expectRevert(bytes4(keccak256("InvalidSignature()")));
            battles.finalizePurchase(id, old.nonce, old.blockHash, old.signature, old.permissioned, old.outcomes);
        }
        submit(id, draw(id, claims(list(ITEM, ITEM + 1)), false)); // DYLI signs again with its new key
        settle(id, list(1, 2));
        empty();

        bytes32 unsigned = bought(2); // or never does, and cancels
        rotateSigner();
        rotateSigner();
        dyliCancels();
        battles.refundCancelled(unsigned);
        eq(usdc.balanceOf(players[0]), PRICE, "exact stake");
        empty();
    }

    /// M2: after a cancel, a pack bought for this address by someone else moves DYLI's nonce. The old
    /// outcomes still can't be used, and the refund is full and needs no wait.
    function test_M2_oldOutcomesAfterACancel_cannotReplaceTheRefund() public {
        for (uint256 kind; kind < 3; ++kind) {
            bytes32 id = bought(2);
            IDYLIGacha.Outcome[] memory o = pair(diamond(), diamond());
            if (kind == 1) o = pair(buyBack(ITEM, 49e6), buyBack(ITEM + 1, 1e6));
            if (kind == 2) o = pair(refunded(PRICE), refunded(PRICE));
            Finalize memory old = draw(id, o, true);
            dyliCancels();
            unrelatedBuy();
            vm.expectRevert(DyliBattles.WrongStatus.selector);
            battles.finalizePurchase(id, old.nonce, old.blockHash, old.signature, true, old.outcomes);
            uint256[2] memory before = [usdc.balanceOf(players[0]), usdc.balanceOf(players[1])];
            battles.refundCancelled(id);
            eq(usdc.balanceOf(players[0]) - before[0], PRICE, "seat 0's exact stake");
            eq(usdc.balanceOf(players[1]) - before[1], PRICE, "seat 1's exact stake");
            dyliFinalizes(unrelatedDraw(diamond()));
            empty();
        }
    }

    /// A refund comes only from what DYLI returned, never from another battle's stakes.
    function test_cashSettle_cannotSpendOtherStakes() public {
        bytes32 id = bought(2);
        bytes32 other = funded(2);
        dyliFinalizes(draw(id, pair(diamond(), refunded(7e6 + 1)), true));
        battles.refundCancelled(id);
        eq(usdc.balanceOf(players[0]), 3_500_000, "half of what DYLI returned");
        eq(usdc.balanceOf(address(battles)), 2 * PRICE + 1, "the other pot, and the odd unit");
        vm.prank(OPERATOR);
        battles.refund(other);
        eq(usdc.balanceOf(players[1]), 3_500_000 + PRICE, "the other battle is whole");
    }

    /// M3: a pack DYLI sold to this address outside any battle is delivered, so its pending buy
    /// clears and battles go on.
    function test_M3_unrelatedPack_cannotBlockLaterBattles() public {
        unrelatedBuy();
        bytes32 id = funded(2);
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        vm.prank(OPERATOR);
        vm.expectRevert(bytes4(keccak256("BuyPending()")));
        battles.purchase(id, p);
        dyliFinalizes(unrelatedDraw(claim(ITEM)));
        eq(items.balanceOf(address(battles), ITEM), 1, "the unrelated item stays");
        eq(battles.owedItems(ITEM), 0, "and is owed to nobody");

        purchase(id);
        reveal(id, list(ITEM, ITEM + 1));
        settle(id, list(1, 2));
        eq(items.balanceOf(players[1], ITEM), 1, "the battle's own copy");
        eq(items.balanceOf(address(battles), ITEM), 1, "still only the unrelated one");
    }

    /// The same pack started between a cancel and its refund waits for the refund, which anyone can send.
    function test_M3_unrelatedPack_beforeTheRefund() public {
        bytes32 id = bought(2);
        dyliCancels();
        unrelatedBuy();
        Finalize memory f = unrelatedDraw(claim(ITEM));
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        dyliFinalizes(f);
        battles.refundCancelled(id);
        dyliFinalizes(f);
        eq(usdc.balanceOf(players[0]), PRICE, "exact stake");
        reveal(bought(2), list(ITEM + 1, ITEM + 2));
    }

    /// USDC sent here by mistake can't be returned. It goes to the next battle DYLI cancels.
    function test_strayUsdc_goesToTheNextCancelledBattle() public {
        usdc.mint(address(battles), 10);
        bytes32 won = bought(2);
        reveal(won, list(ITEM, ITEM + 1));
        settle(won, list(1, 2));
        eq(usdc.balanceOf(address(battles)), 10, "untouched by a finished battle");
        bytes32 id = bought(2);
        dyliCancels();
        battles.refundCancelled(id);
        eq(usdc.balanceOf(players[0]), PRICE + 5, "stake and half the stray");
        empty();
    }

    // ------------------------------------------------------------ stray items

    function test_strayItems_areRefused() public {
        items.mint(ANYONE, ITEM, 1);
        vm.prank(ANYONE);
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        items.safeTransferFrom(ANYONE, address(battles), ITEM, 1, "");

        // DYLI's gacha sending stock while a battle's buy is in flight.
        bytes32 id = bought(2);
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        gacha.removeQuantityFromVendingMachine(machine, 0, 1, address(battles));

        // Another collection.
        MockItems other = new MockItems();
        other.mint(ANYONE, 1, 1);
        vm.prank(ANYONE);
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        other.safeTransferFrom(ANYONE, address(battles), 1, 1, "");
        // Someone claiming to be the gacha.
        vm.prank(ANYONE);
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        battles.onERC1155Received(ANYONE, address(gacha), ITEM, 1, "");
        isStatus(id, DyliBattles.Status.Purchasing);
    }
}
