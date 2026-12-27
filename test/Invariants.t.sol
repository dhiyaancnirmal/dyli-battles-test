// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DyliBattles} from "../src/DyliBattles.sol";
import {IDYLIGacha} from "../src/IDyli.sol";
import {Harness, vm} from "./Harness.sol";

/// A wallet that can't receive items, and can claim them elsewhere.
contract NoItems {
    DyliBattles internal immutable BATTLES;

    constructor(DyliBattles battles) {
        BATTLES = battles;
    }

    function call(address to, bytes calldata data) external {
        (bool ok, bytes memory why) = to.call(data);
        if (!ok) {
            assembly {
                revert(add(why, 32), mload(why))
            }
        }
    }
}

/// Random battles, side by side, with random players and timing, blocked refunds, a wallet that
/// rejects items, donated USDC, and everything DYLI can do around a buy: refund a pack, settle in any
/// cash, cancel, change its signer, sell this address an unrelated pack, or send it stock. The clock
/// is kept here and set before each step.
contract Handler is Harness {
    uint256 internal constant MAX_BATTLES = 12;

    bytes32[] public ids;
    address[6] public actors;
    uint256 internal time;
    uint256 internal height;
    /// USDC here that no battle is owed and none is waiting for: donations, and refunds' odd units.
    uint256 public loose;
    /// USDC DYLI returned for the battle in flight, before its refund.
    uint256 public returned;
    /// Items here that belong to no battle.
    uint256[20] public strays;
    /// Each battle's seats when the last one was paid, and DYLI's signed outcomes, as hashes.
    mapping(bytes32 id => bytes32) internal seated;
    mapping(bytes32 id => bytes32) internal signedPulls;
    /// Reached ends, so a run that never gets anywhere shows.
    uint256[12] public ends;

    constructor() {
        setUp();
        for (uint160 i; i < 5; ++i) {
            actors[i] = address(0xA000 + i);
        }
        actors[5] = address(new NoItems(battles));
        time = vm.getBlockTimestamp();
        height = vm.getBlockNumber();
    }

    modifier clock() {
        vm.warp(time);
        vm.roll(height);
        _;
        time = vm.getBlockTimestamp();
        height = vm.getBlockNumber();
    }

    function as_(address who, address to, bytes memory data) internal {
        if (who == actors[5]) {
            NoItems(who).call(to, data);
        } else {
            vm.prank(who);
            (bool ok, bytes memory why) = to.call(data);
            require(ok, string(why));
        }
    }

    function pick(uint256 seed, DyliBattles.Status want) internal view returns (bytes32) {
        for (uint256 i; i < ids.length; ++i) {
            bytes32 id = ids[(seed % ids.length + i) % ids.length];
            if (status(id) == want) return id;
        }
        return 0;
    }

    function create(uint8 seats) external clock {
        if (ids.length == MAX_BATTLES) return;
        ids.push(open(2 + seats % 3));
    }

    function joinOne(uint256 seed, uint256 who) external clock {
        bytes32 id = pick(seed, DyliBattles.Status.Open);
        if (id == 0) return;
        DyliBattles.Battle memory b = battles.getBattle(id);
        if (vm.getBlockTimestamp() > b.terms.buyBy) return;
        address player = actors[who % 6];
        for (uint256 i; i < b.players.length; ++i) {
            if (b.players[i] == player) return;
        }
        if (usdc.blocked(player)) return;
        uint256 stake = b.terms.packPrice;
        usdc.mint(player, stake);
        as_(player, address(usdc), abi.encodeCall(usdc.approve, (address(battles), stake)));
        as_(player, address(battles), abi.encodeCall(battles.join, (id)));
        b = battles.getBattle(id);
        if (b.status == DyliBattles.Status.Funded) seated[id] = keccak256(abi.encode(b.players));
    }

    function refund(uint256 seed, bool operator) external clock {
        bytes32 id = pick(seed, seed % 2 == 0 ? DyliBattles.Status.Open : DyliBattles.Status.Funded);
        if (id == 0) return;
        if (vm.getBlockTimestamp() <= battles.getBattle(id).terms.buyBy && !operator) return;
        uint256[6] memory before = worth();
        if (operator) vm.prank(OPERATOR);
        battles.refund(id);
        checkRefund(id, before, PRICE);
        ++ends[0];
    }

    function buy(uint256 seed) external clock {
        bytes32 id = pick(seed, DyliBattles.Status.Funded);
        (uint256 pending,,,) = gacha.pendingBuys(address(battles));
        if (id == 0 || battles.purchasing() != 0 || pending != 0) return;
        if (vm.getBlockTimestamp() > battles.getBattle(id).terms.buyBy) return;
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        vm.prank(OPERATOR);
        battles.purchase(id, p);
    }

    /// Whether the pending buy is the battle's own, and its draw block is still in reach.
    function drawable(bool own) internal view returns (bytes32 id, bool yes) {
        id = battles.purchasing();
        (uint256 pending,, uint256 target,) = gacha.pendingBuys(address(battles));
        bool ours = id != 0 && target == battles.getBattle(id).targetBlock;
        yes = pending != 0 && ours == own && vm.getBlockNumber() <= target + 200;
    }

    /// DYLI's draw: usually all items, sometimes a refunded pack. DYLI may first try to deliver it.
    function finalize(uint256 seed, bool byDyli) external clock {
        (bytes32 id, bool yes) = drawable(true);
        if (!yes) return;
        uint256 n = battles.getBattle(id).terms.seats;
        IDYLIGacha.Outcome[] memory o = new IDYLIGacha.Outcome[](n);
        uint256 cash;
        for (uint256 i; i < n; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, i)));
            if (seed % 3 == 0 && x % 3 == 0) {
                o[i] = refunded(PRICE);
                cash += PRICE;
            } else {
                o[i] = claim(ITEM + x % 6);
            }
        }
        Finalize memory f = draw(id, o, byDyli);
        if (byDyli && cash < n * PRICE) {
            vm.expectRevert(DyliBattles.UnexpectedItem.selector);
            dyliFinalizes(f);
            ++ends[10];
        }
        uint256[] memory drawn = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            drawn[i] = o[i].tokenId;
        }
        signedPulls[id] = keccak256(abi.encode(drawn));
        submit(id, f);
        ++ends[cash == 0 ? 1 : 2];
    }

    /// DYLI finalizes the battle's buy itself with sales, refunds and empty outcomes of any size.
    function dyliSettlesCash(uint256 seed) external clock {
        (bytes32 id, bool yes) = drawable(true);
        if (!yes) return;
        uint256 n = battles.getBattle(id).terms.seats;
        IDYLIGacha.Outcome[] memory o = new IDYLIGacha.Outcome[](n);
        for (uint256 i; i < n; ++i) {
            uint256 x = uint256(keccak256(abi.encode(seed, i)));
            if (x % 3 == 0) {
                o[i] = diamond();
            } else if (x % 3 == 1) {
                o[i] = refunded((x >> 8) % (PRICE + 1));
                returned += (x >> 8) % (PRICE + 1);
            } else {
                o[i] = buyBack(ITEM + x % 6, (x >> 8) % (20 * PRICE));
                usdc.mint(address(gacha), (x >> 8) % (20 * PRICE));
                returned += (x >> 8) % (20 * PRICE);
            }
        }
        dyliFinalizes(draw(id, o, true));
        ++ends[8];
    }

    function changeSigner() external clock {
        rotateSigner();
    }

    function unrelated() external clock {
        (uint256 pending,,,) = gacha.pendingBuys(address(battles));
        if (pending == 0) unrelatedBuy();
    }

    /// The unrelated pack clears whenever no battle is purchasing, and never touches one that is.
    function unrelatedClears(uint256 seed) external clock {
        (bytes32 id, bool yes) = drawable(false);
        if (!yes) return;
        if (seed % 4 == 0) {
            usdc.mint(address(gacha), 7);
            loose += 7;
            dyliFinalizes(unrelatedDraw(buyBack(ITEM, 7)));
            return;
        }
        Finalize memory f = unrelatedDraw(claim(ITEM + seed % 6));
        if (id != 0) {
            vm.expectRevert(DyliBattles.UnexpectedItem.selector);
            dyliFinalizes(f);
            return;
        }
        dyliFinalizes(f);
        ++strays[seed % 6];
        ++ends[9];
    }

    /// DYLI's owner moves stock to this address.
    function ownerStock(uint256 seed) external clock {
        if (battles.purchasing() != 0) vm.expectRevert(DyliBattles.UnexpectedItem.selector);
        gacha.removeQuantityFromVendingMachine(machine, 10 + seed % 3, 1, address(battles));
        if (battles.purchasing() == 0) {
            ++strays[10 + seed % 3];
            ++ends[11];
        }
    }

    function dyliCancel() external clock {
        (uint256 pending,,, uint256 cost) = gacha.pendingBuys(address(battles));
        if (pending == 0) return;
        returned += cost;
        dyliCancels();
        vm.warp(vm.getBlockTimestamp() + 60);
    }

    function refundCancelled() public clock {
        (uint256 pending,, uint256 target,) = gacha.pendingBuys(address(battles));
        bytes32 id = battles.purchasing();
        if (id == 0 || (pending != 0 && target == battles.getBattle(id).targetBlock)) return;
        uint256 n = battles.getBattle(id).players.length;
        uint256[6] memory before = worth();
        battles.refundCancelled(id);
        checkRefund(id, before, (loose + returned) / n);
        (loose, returned) = ((loose + returned) % n, 0);
        ++ends[3];
    }

    function settleOne(uint256 seed) external clock {
        bytes32 id = pick(seed, DyliBattles.Status.Revealed);
        if (id == 0) return;
        DyliBattles.Battle memory b = battles.getBattle(id);
        if (vm.getBlockTimestamp() > b.settleBy) return;
        uint256[] memory values = new uint256[](b.pulls.length);
        for (uint256 i; i < values.length; ++i) {
            values[i] = uint256(keccak256(abi.encode(seed, i))) % 5;
        }
        settle(id, values);
        ++ends[status(id) == DyliBattles.Status.Won ? 4 : 5];
    }

    function keepOwn(uint256 seed) external clock {
        bytes32 id = pick(seed, DyliBattles.Status.Revealed);
        if (id == 0 || vm.getBlockTimestamp() <= battles.getBattle(id).settleBy) return;
        battles.keepOwn(id);
        ++ends[6];
    }

    function claimAll(uint256 who) public clock {
        address player = actors[who % 6];
        if (battles.credit(player) != 0) {
            as_(player, address(battles), abi.encodeCall(battles.claimUsdc, (address(0xC01D))));
        }
        for (uint256 i; i < ids.length; ++i) {
            DyliBattles.Battle memory b = battles.getBattle(ids[i]);
            if (b.status < DyliBattles.Status.Won) continue;
            for (uint256 p; p < b.pulls.length; ++p) {
                if (!b.pulls[p].held || b.pulls[p].owner != player) continue;
                as_(player, address(battles), abi.encodeCall(battles.claimItem, (ids[i], p, address(0xC01D))));
                ++ends[7];
            }
        }
    }

    function setBlocked(uint256 who, bool on) external {
        usdc.setBlocked(actors[who % 6], on);
    }

    function donate(uint8 amount) external {
        usdc.mint(address(battles), amount);
        loose += amount;
    }

    function pass(uint16 secs) external clock {
        vm.warp(vm.getBlockTimestamp() + (secs % 4 == 0 ? 2 hours : secs % 10 minutes));
        vm.roll(vm.getBlockNumber() + secs % 200);
    }

    /// Ends every battle with no operator and no player acting, then lets owners claim.
    function drain() external clock {
        (uint256 pending,,, uint256 cost) = gacha.pendingBuys(address(battles));
        if (pending != 0) {
            returned += cost;
            dyliCancels();
        }
        height = vm.getBlockNumber();
        refundCancelled();
        vm.warp(vm.getBlockTimestamp() + 2 days);
        for (uint256 i; i < ids.length; ++i) {
            DyliBattles.Status s = status(ids[i]);
            if (s == DyliBattles.Status.Open || s == DyliBattles.Status.Funded) battles.refund(ids[i]);
            if (s == DyliBattles.Status.Revealed) battles.keepOwn(ids[i]);
        }
        time = vm.getBlockTimestamp();
        for (uint256 i; i < 6; ++i) {
            claimAll(i);
        }
        eq(battles.owedUsdc(), 0, "USDC stranded");
        eq(usdc.balanceOf(address(battles)), loose, "USDC left beyond strays");
        for (uint256 i; i < 20; ++i) {
            eq(items.balanceOf(address(battles), ITEM + i), strays[i], "item stranded");
        }
    }

    function worth() internal view returns (uint256[6] memory w) {
        for (uint256 i; i < 6; ++i) {
            w[i] = usdc.balanceOf(actors[i]) + battles.credit(actors[i]);
        }
    }

    /// A refund gives each of the battle's players exactly `amount`, and nobody else anything.
    function checkRefund(bytes32 id, uint256[6] memory before, uint256 amount) internal view {
        DyliBattles.Battle memory b = battles.getBattle(id);
        uint256[6] memory now_ = worth();
        for (uint256 i; i < 6; ++i) {
            uint256 due;
            for (uint256 s; s < b.players.length; ++s) {
                if (b.players[s] == actors[i]) due = amount;
            }
            eq(now_[i] - before[i], due, "exact refund");
        }
    }

    // ------------------------------------------------------------- what is checked

    function checkUsdc() external view {
        uint256 owed;
        for (uint256 i; i < 6; ++i) {
            owed += battles.credit(actors[i]);
        }
        for (uint256 i; i < ids.length; ++i) {
            DyliBattles.Battle memory b = battles.getBattle(ids[i]);
            if (b.status == DyliBattles.Status.Open || b.status == DyliBattles.Status.Funded) {
                owed += b.terms.packPrice * b.players.length;
            }
        }
        eq(battles.owedUsdc(), owed, "owedUsdc is not stakes plus credit");
        eq(usdc.balanceOf(address(battles)), owed + loose + returned, "USDC unaccounted for");
        eq(usdc.balanceOf(OPERATOR) + usdc.balanceOf(ANYONE), 0, "an outsider got USDC");
    }

    function checkItems() external view {
        uint256[20] memory owed;
        for (uint256 i; i < ids.length; ++i) {
            DyliBattles.Battle memory b = battles.getBattle(ids[i]);
            if (seated[ids[i]] != 0) {
                require(seated[ids[i]] == keccak256(abi.encode(b.players)), "a seat changed after the last was paid");
            }
            if (b.pulls.length != 0) {
                uint256[] memory drawn = new uint256[](b.pulls.length);
                for (uint256 p; p < drawn.length; ++p) {
                    drawn[p] = b.pulls[p].tokenId;
                }
                require(signedPulls[ids[i]] == keccak256(abi.encode(drawn)), "a pull isn't its seat's outcome");
            }
            address winner;
            for (uint256 p; p < b.pulls.length; ++p) {
                if (b.pulls[p].held) ++owed[b.pulls[p].tokenId - ITEM];
                if (b.status == DyliBattles.Status.Won) {
                    if (p == 0) winner = b.pulls[0].owner;
                    require(b.pulls[p].owner == winner, "a won battle has two owners");
                } else {
                    require(b.pulls[p].owner == b.players[p], "a pull left its seat");
                }
            }
        }
        for (uint256 i; i < 20; ++i) {
            eq(battles.owedItems(ITEM + i), owed[i], "owedItems is not the held pulls");
            eq(items.balanceOf(address(battles), ITEM + i), owed[i] + strays[i], "item balance");
            eq(items.balanceOf(OPERATOR, ITEM + i), 0, "the operator got an item");
        }
    }
}

contract InvariantsTest {
    Handler internal handler;

    function setUp() public {
        handler = new Handler();
    }

    function targetContracts() public view returns (address[] memory targets) {
        targets = new address[](1);
        targets[0] = address(handler);
    }

    struct FuzzSelector {
        address addr;
        bytes4[] selectors;
    }

    function targetSelectors() public view returns (FuzzSelector[] memory targets) {
        bytes4[24] memory s = [
            Handler.create.selector,
            Handler.joinOne.selector,
            Handler.joinOne.selector,
            Handler.joinOne.selector,
            Handler.joinOne.selector,
            Handler.refund.selector,
            Handler.buy.selector,
            Handler.buy.selector,
            Handler.finalize.selector,
            Handler.finalize.selector,
            Handler.dyliSettlesCash.selector,
            Handler.changeSigner.selector,
            Handler.unrelated.selector,
            Handler.unrelatedClears.selector,
            Handler.unrelatedClears.selector,
            Handler.ownerStock.selector,
            Handler.dyliCancel.selector,
            Handler.refundCancelled.selector,
            Handler.settleOne.selector,
            Handler.keepOwn.selector,
            Handler.claimAll.selector,
            Handler.setBlocked.selector,
            Handler.donate.selector,
            Handler.pass.selector
        ];
        bytes4[] memory all = new bytes4[](s.length);
        for (uint256 i; i < s.length; ++i) {
            all[i] = s[i];
        }
        targets = new FuzzSelector[](1);
        targets[0] = FuzzSelector(address(handler), all);
    }

    function invariant_booksMatchBalances() public view {
        handler.checkUsdc();
        handler.checkItems();
    }

    /// After any history, with the operator gone, everything still reaches its owner.
    function afterInvariant() public {
        handler.drain();
    }

    /// The handler reaches every ending, so the invariant isn't passing on idle runs.
    function test_handlerReachesEveryEnding() public {
        for (uint256 i; i < 4000; ++i) {
            uint256 r = uint256(keccak256(abi.encode(i)));
            uint256 a = r % 22;
            uint256 x = r >> 16;
            if (a == 0) handler.create(uint8(x));
            else if (a < 6) handler.joinOne(x, x >> 32);
            else if (a == 6 && x % 4 == 0) handler.refund(x >> 8, x % 8 == 0);
            else if (a == 7) handler.buy(x);
            else if (a == 8 || a > 19) handler.finalize(x, x % 7 < 3);
            else if (a == 9 && x % 4 == 0) handler.dyliCancel();
            else if (a == 10) handler.refundCancelled();
            else if (a == 11) handler.settleOne(x);
            else if (a == 12) handler.keepOwn(x);
            else if (a == 13) handler.claimAll(x);
            else if (a == 14) handler.setBlocked(x, x % 16 < 8);
            else if (a == 15 && x % 2 == 0) handler.dyliSettlesCash(x);
            else if (a == 16 && x % 4 == 0) handler.unrelated();
            else if (a == 17) handler.unrelatedClears(x);
            else if (a == 18 && x % 4 == 0) handler.ownerStock(x);
            else if (a == 18) handler.changeSigner();
            else if (a == 19) handler.pass(uint16(x));
            if (i % 250 == 249) {
                handler.checkUsdc();
                handler.checkItems();
                handler.drain();
                Handler next = new Handler();
                for (uint256 e; e < 12; ++e) {
                    reached[e] += handler.ends(e);
                }
                handler = next;
            }
        }
        for (uint256 e; e < 12; ++e) {
            emit Reached(e, reached[e]);
        }
        for (uint256 e; e < 12; ++e) {
            require(reached[e] != 0, "an ending was never reached");
        }
    }

    event Reached(uint256 ending, uint256 times);

    uint256[12] internal reached;
}
