// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DyliBattles} from "../src/DyliBattles.sol";
import {IDYLIGacha} from "../src/IDyli.sol";
import {Harness, vm} from "./Harness.sol";

/// What each kind of battle does, start to finish, on DYLI's own gacha source.
contract BattlesTest is Harness {
    function test_twoPlayers_winnerGetsBothItems() public {
        bytes32 id = funded(2);
        eq(battles.owedUsdc(), 2 * PRICE, "pot");
        purchase(id);
        eq(usdc.balanceOf(address(gacha)), 2 * PRICE, "DYLI holds the pot");
        reveal(id, list(ITEM, ITEM + 1));
        settle(id, list(10, 20));
        isStatus(id, DyliBattles.Status.Won);
        eq(items.balanceOf(players[1], ITEM), 1, "loser's pull");
        eq(items.balanceOf(players[1], ITEM + 1), 1, "own pull");
        eq(usdc.balanceOf(dyli), 2 * PRICE, "DYLI paid");
        empty();
    }

    function test_threePlayers_winnerGetsAll() public {
        bytes32 id = bought(3);
        reveal(id, list(ITEM, ITEM + 1, ITEM + 2));
        settle(id, list(30, 20, 29));
        for (uint256 i; i < 3; ++i) {
            eq(items.balanceOf(players[0], ITEM + i), 1, "winner's items");
        }
        empty();
    }

    function test_fourPlayers_winnerGetsAll() public {
        bytes32 id = bought(4);
        reveal(id, list(ITEM, ITEM + 1, ITEM + 2, ITEM + 3));
        settle(id, list(1, 2, 3, 4));
        for (uint256 i; i < 4; ++i) {
            eq(items.balanceOf(players[3], ITEM + i), 1, "winner's items");
        }
        empty();
    }

    /// The same card twice arrives as one deduplicated batch entry of two.
    function test_duplicateCards_keepTheirSeats() public {
        bytes32 id = bought(3);
        reveal(id, list(ITEM, ITEM + 1, ITEM));
        settle(id, list(5, 1, 5));
        isStatus(id, DyliBattles.Status.Drawn);
        eq(items.balanceOf(players[0], ITEM), 1, "seat 0");
        eq(items.balanceOf(players[1], ITEM + 1), 1, "seat 1");
        eq(items.balanceOf(players[2], ITEM), 1, "seat 2");
        empty();
    }

    function test_draw_twoWay_eachKeepsOwn() public {
        bytes32 id = bought(2);
        reveal(id, list(ITEM, ITEM + 1));
        settle(id, list(20, 20));
        isStatus(id, DyliBattles.Status.Drawn);
        eq(items.balanceOf(players[0], ITEM), 1, "seat 0");
        eq(items.balanceOf(players[1], ITEM + 1), 1, "seat 1");
        empty();
    }

    /// Two of four tied on top: everyone keeps their own, including the two below.
    function test_draw_partialTieForHighest_eachKeepsOwn() public {
        bytes32 id = bought(4);
        reveal(id, list(ITEM, ITEM + 1, ITEM + 2, ITEM + 3));
        settle(id, list(7, 90, 3, 90));
        isStatus(id, DyliBattles.Status.Drawn);
        for (uint256 i; i < 4; ++i) {
            eq(items.balanceOf(players[i], ITEM + i), 1, "own pull");
        }
        empty();
    }

    /// Nothing worth anything is still a tie, not a win for the first seat.
    function test_draw_allZeroValues() public {
        bytes32 id = bought(2);
        reveal(id, list(ITEM, ITEM + 1));
        settle(id, list(0, 0));
        isStatus(id, DyliBattles.Status.Drawn);
        eq(items.balanceOf(players[1], ITEM + 1), 1, "own pull");
        empty();
    }

    /// A tie below the top doesn't matter.
    function test_lowerTie_stillHasAWinner() public {
        bytes32 id = bought(3);
        reveal(id, list(ITEM, ITEM + 1, ITEM + 2));
        settle(id, list(5, 5, 6));
        isStatus(id, DyliBattles.Status.Won);
        eq(items.balanceOf(players[2], ITEM), 1, "winner's items");
    }

    function testFuzz_settle_matchesTheRule(uint8 seats, uint256 seed) public {
        seats = 2 + seats % 3;
        uint256[] memory ids = new uint256[](seats);
        uint256[] memory values = new uint256[](seats);
        for (uint256 i; i < seats; ++i) {
            ids[i] = ITEM + uint256(keccak256(abi.encode(seed, i))) % 3;
            values[i] = uint256(keccak256(abi.encode(seed, "v", i))) % 5;
        }
        // The rule, stated independently: a seat wins when no other seat's value is as high.
        uint256 winner = type(uint256).max;
        for (uint256 i; i < seats; ++i) {
            bool beatsAll = true;
            for (uint256 j; j < seats; ++j) {
                if (j != i && values[j] >= values[i]) beatsAll = false;
            }
            if (beatsAll) winner = i;
        }
        bool won = winner != type(uint256).max;
        bytes32 id = bought(seats);
        reveal(id, ids);
        settle(id, values);
        isStatus(id, won ? DyliBattles.Status.Won : DyliBattles.Status.Drawn);
        for (uint256 i; i < seats; ++i) {
            address want = players[won ? winner : i];
            uint256 expected;
            for (uint256 j; j < seats; ++j) {
                if (ids[j] == ids[i] && (won || j == i)) ++expected;
            }
            eq(items.balanceOf(want, ids[i]), expected, "owner's copies");
        }
        empty();
    }

    // ------------------------------------------- DYLI finalizes the buy itself

    /// Items DYLI sends itself would have no seats, so its finalize reverts and the buy stays open.
    function test_dyliFinalizes_items_revertsAndTheBattleGoesOn() public {
        bytes32 id = bought(3);
        Finalize memory f = draw(id, claims(list(ITEM, ITEM + 1, ITEM)), true);
        vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        dyliFinalizes(f);
        submit(id, f); // the same signed outcomes, through the contract
        settle(id, list(5, 1, 5));
        eq(items.balanceOf(players[0], ITEM), 1, "seat 0");
        eq(items.balanceOf(players[1], ITEM + 1), 1, "seat 1");
        eq(items.balanceOf(players[2], ITEM), 1, "seat 2");
        empty();
    }

    /// Cash DYLI pays without a finalize through the contract is split equally, at once.
    function test_dyliFinalizes_cash_isSplitEqually() public {
        bytes32 id = bought(2);
        usdc.mint(address(gacha), 405e6);
        dyliFinalizes(draw(id, pair(buyBack(ITEM, 400e6), buyBack(ITEM + 1, 5e6)), true));
        battles.refundCancelled(id);
        isStatus(id, DyliBattles.Status.Refunded);
        eq(usdc.balanceOf(players[0]), 202_500_000, "seat 0");
        eq(usdc.balanceOf(players[1]), 202_500_000, "seat 1");
        empty();
    }

    /// DYLI closing the buy for nothing ends the battle with nothing, and frees the next one.
    function test_dyliFinalizes_nothing_freesTheNextBattle() public {
        bytes32 id = bought(2);
        dyliFinalizes(draw(id, pair(diamond(), diamond()), true));
        battles.refundCancelled(id);
        isStatus(id, DyliBattles.Status.Refunded);
        eq(usdc.balanceOf(players[0]) + usdc.balanceOf(players[1]), 0, "DYLI kept the pot");
        empty();
        reveal(bought(2), list(ITEM, ITEM + 1));
    }

    // ----------------------------------------------------------- failed battles

    function test_lobbyExpires_anyoneRefunds() public {
        bytes32 id = open(4);
        join(id, players[0]);
        join(id, players[1]);
        vm.expectRevert(DyliBattles.TooEarly.selector);
        battles.refund(id);
        vm.warp(battles.getBattle(id).terms.buyBy + 1);
        battles.refund(id);
        eq(usdc.balanceOf(players[0]), PRICE, "seat 0");
        eq(usdc.balanceOf(players[1]), PRICE, "seat 1");
        empty();
    }

    /// The operator disappears after every seat paid.
    function test_operatorGone_fundedBattle_anyoneRefunds() public {
        bytes32 id = funded(3);
        vm.warp(battles.getBattle(id).terms.buyBy + 1);
        vm.prank(players[2]);
        battles.refund(id);
        for (uint256 i; i < 3; ++i) {
            eq(usdc.balanceOf(players[i]), PRICE, "exact stake");
        }
        isStatus(id, DyliBattles.Status.Refunded);
        empty();
    }

    function test_operatorCancelsEarly() public {
        bytes32 id = funded(2);
        vm.prank(OPERATOR);
        battles.refund(id);
        eq(usdc.balanceOf(players[0]), PRICE, "seat 0");
        empty();
    }

    /// The operator disappears after the reveal.
    function test_operatorGone_afterReveal_eachKeepsOwn() public {
        bytes32 id = bought(2);
        reveal(id, list(ITEM, ITEM + 1));
        vm.expectRevert(DyliBattles.TooEarly.selector);
        battles.keepOwn(id);
        vm.warp(battles.getBattle(id).settleBy + 1);
        vm.expectRevert(DyliBattles.TooLate.selector);
        settleRaw(id, list(1, 2));
        battles.keepOwn(id);
        isStatus(id, DyliBattles.Status.Drawn);
        eq(items.balanceOf(players[0], ITEM), 1, "seat 0");
        eq(items.balanceOf(players[1], ITEM + 1), 1, "seat 1");
        empty();
    }

    /// DYLI rejects the buy: the transaction reverts and the stakes never leave.
    function test_buyReverts_stakesStay() public {
        bytes32 id = funded(2);
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        p.signature[10] ^= 0x01;
        vm.prank(OPERATOR);
        vm.expectRevert();
        battles.purchase(id, p);
        isStatus(id, DyliBattles.Status.Funded);
        eq(usdc.balanceOf(address(battles)), 2 * PRICE, "stakes");
    }

    /// The draw expires, DYLI cancels, and anyone passes the exact stakes back.
    function test_expiredBuy_exactRefund() public {
        bytes32 id = bought(3);
        vm.expectRevert(DyliBattles.TooEarly.selector);
        battles.refundCancelled(id);
        dyliCancels();
        battles.refundCancelled(id);
        for (uint256 i; i < 3; ++i) {
            eq(usdc.balanceOf(players[i]), PRICE, "exact stake");
        }
        empty();
        reveal(bought(2), list(ITEM, ITEM + 1)); // the slot is free again
    }

    /// One pack of four can't be filled: that seat gets its USDC, the others their own pulls.
    function test_onePackRefunded_eachGetsOwn() public {
        bytes32 id = bought(4);
        IDYLIGacha.Outcome[] memory o = claims(list(ITEM, ITEM + 1, ITEM + 2, ITEM + 3));
        o[2] = refunded(PRICE);
        submit(id, draw(id, o, false));
        isStatus(id, DyliBattles.Status.Refunded);
        eq(items.balanceOf(players[0], ITEM), 1, "seat 0");
        eq(items.balanceOf(players[1], ITEM + 1), 1, "seat 1");
        eq(usdc.balanceOf(players[2]), PRICE, "seat 2");
        eq(items.balanceOf(players[3], ITEM + 3), 1, "seat 3");
        empty();
    }

    function test_allPacksRefunded() public {
        bytes32 id = bought(2);
        IDYLIGacha.Outcome[] memory o = new IDYLIGacha.Outcome[](2);
        (o[0], o[1]) = (refunded(PRICE), refunded(PRICE));
        submit(id, draw(id, o, false));
        eq(usdc.balanceOf(players[0]), PRICE, "seat 0");
        eq(usdc.balanceOf(players[1]), PRICE, "seat 1");
        empty();
    }

    // ------------------------------------------------------------- registration

    /// Only the operator's own `personal_sign` of the authorized message is valid.
    function test_registration_signsOnlyThatMessage() public {
        bytes memory message = "DYLI wallet registration\nnonce: 7f3a";
        bytes32 digest = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n36", message));
        bytes memory good = operatorSign(OPERATOR_KEY, digest);
        invalid(digest, good, "before it is authorized");
        vm.prank(OPERATOR);
        battles.authorizeRegistration(message);
        require(battles.isValidSignature(digest, good) == 0x1626ba7e, "registration");

        invalid(digest, operatorSign(0xBAD, digest), "another key");
        invalid(digest, new bytes(65), "empty bytes");
        invalid(digest, "", "no bytes");
        invalid(digest, abi.encodePacked(good, uint8(0)), "66 bytes");
        bytes memory bent = operatorSign(OPERATOR_KEY, digest);
        bent[40] ^= 0x01;
        invalid(digest, bent, "altered bytes");
        bytes32 raw = keccak256(message);
        invalid(raw, operatorSign(OPERATOR_KEY, raw), "another digest the operator signed");

        // The operator can replace the message until the first purchase.
        vm.prank(OPERATOR);
        battles.authorizeRegistration("second try");
        invalid(digest, good, "the replaced message");
        vm.prank(OPERATOR);
        battles.authorizeRegistration(message);
        bought(2);
        invalid(digest, good, "after the first purchase");
        vm.prank(OPERATOR);
        vm.expectRevert(DyliBattles.TooLate.selector);
        battles.authorizeRegistration(message);
    }

    /// Anyone can forge a zero digest's signature for a known public key: r = s = the key's x. With
    /// key 1 that is the curve's generator.
    function test_registration_zeroDigestCannotBeForged() public {
        DyliBattles fresh = new DyliBattles(gacha, battles.ITEMS(), vm.addr(1));
        uint256 x = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798;
        require(ecrecover(0, 27, bytes32(x), bytes32(x)) == vm.addr(1), "the forgery is real");
        require(fresh.isValidSignature(0, abi.encodePacked(x, x, uint8(27))) == 0xffffffff, "forged");
    }

    function operatorSign(uint256 key, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encodePacked(r, s, v);
    }

    function invalid(bytes32 digest, bytes memory signature, string memory what) internal view {
        require(battles.isValidSignature(digest, signature) == 0xffffffff, what);
    }

    function settleRaw(bytes32 id, uint256[] memory values) internal {
        vm.prank(OPERATOR);
        battles.settle(id, values);
    }
}
