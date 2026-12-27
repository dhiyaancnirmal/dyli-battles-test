// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {DyliBattles} from "../src/DyliBattles.sol";
import {IDYLIGacha, IERC1155} from "../src/IDyli.sol";
import {DYLIGacha} from "./vendor/DYLIGacha.sol";

interface Vm {
    function addr(uint256 privateKey) external pure returns (address);
    function sign(uint256 privateKey, bytes32 digest) external pure returns (uint8 v, bytes32 r, bytes32 s);
    function prank(address sender) external;
    function warp(uint256 timestamp) external;
    function roll(uint256 number) external;
    function getBlockNumber() external view returns (uint256);
    function getBlockTimestamp() external view returns (uint256);
    function setBlockhash(uint256 number, bytes32 hash) external;
    function expectRevert(bytes4 selector) external;
    function expectRevert(bytes calldata reason) external;
    function expectRevert() external;
    function mockCall(address to, bytes calldata data, bytes calldata result) external;
    function assume(bool condition) external pure;
    function snapshotState() external returns (uint256);
    function revertToState(uint256 snapshotId) external returns (bool);
    function etch(address target, bytes calldata code) external;
    function createSelectFork(string calldata url, uint256 blockNumber) external returns (uint256);
    function envOr(string calldata name, string calldata fallbackValue) external view returns (string memory);
}

Vm constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

/// USDC as far as a battle can tell: exact transfers, and an address Circle blocks reverts.
contract MockUsdc {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public blocked;
    address public gasBurner;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setBlocked(address who, bool on) external {
        blocked[who] = on;
    }

    function setGasBurner(address who) external {
        gasBurner = who;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        return _move(msg.sender, to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        allowance[from][msg.sender] -= amount;
        return _move(from, to, amount);
    }

    function _move(address from, address to, uint256 amount) internal returns (bool) {
        require(!blocked[from] && !blocked[to], "blocked");
        while (to == gasBurner) {}
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

interface IReceiver {
    function onERC1155Received(address, address, uint256, uint256, bytes calldata) external returns (bytes4);
    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        returns (bytes4);
}

/// DYLI's items as far as a battle can tell: ERC-1155 with receiver checks.
contract MockItems {
    mapping(address => mapping(uint256 => uint256)) public balanceOf;
    mapping(address => mapping(address => bool)) public isApprovedForAll;

    function mint(address to, uint256 id, uint256 amount) external {
        balanceOf[to][id] += amount;
    }

    function setApprovalForAll(address operator, bool on) external {
        isApprovedForAll[msg.sender][operator] = on;
    }

    function safeTransferFrom(address from, address to, uint256 id, uint256 amount, bytes calldata data) external {
        _move(from, to, id, amount);
        if (to.code.length != 0) {
            require(
                IReceiver(to).onERC1155Received(msg.sender, from, id, amount, data)
                    == IReceiver.onERC1155Received.selector
            );
        }
    }

    function safeBatchTransferFrom(
        address from,
        address to,
        uint256[] calldata ids,
        uint256[] calldata amounts,
        bytes calldata data
    ) external {
        for (uint256 i; i < ids.length; ++i) {
            _move(from, to, ids[i], amounts[i]);
        }
        if (to.code.length != 0) {
            require(
                IReceiver(to).onERC1155BatchReceived(msg.sender, from, ids, amounts, data)
                    == IReceiver.onERC1155BatchReceived.selector
            );
        }
    }

    function _move(address from, address to, uint256 id, uint256 amount) internal {
        require(to != address(0));
        require(msg.sender == from || isApprovedForAll[from][msg.sender], "not approved");
        balanceOf[from][id] -= amount;
        balanceOf[to][id] += amount;
    }
}

/// The rest of DYLI's gacha that the tests read or act as.
interface IGachaFull is IDYLIGacha {
    function owner() external view returns (address);
    function signerAddress() external view returns (address);
    function nonces(address user) external view returns (uint256);
    function getBuyHash(BuyParams calldata params) external view returns (bytes32);
    function getFinalizeHash(
        address user,
        uint256 nonce,
        bytes32 targetBlockHash,
        uint256 machineId,
        bool permissioned,
        Outcome[] calldata outcomes
    ) external view returns (bytes32);
    function setSigner(address signer) external;
    function cancelExpiredBuy(address user) external;
    function removeQuantityFromVendingMachine(uint256 machine, uint256 index, uint256 quantity, address recipient)
        external;
}

/// One world: DYLI's own gacha source with a machine of items, USDC, players and the contract.
/// `dyliKey` stands in for DYLI's signer, and `dyli` for the owner that cancels expired buys.
abstract contract Harness {
    uint256 internal constant OPERATOR_KEY = 0x0917;
    uint256 internal constant PRICE = 25e6;
    uint256 internal constant ITEM = 1000; // ids ITEM..ITEM+19, 100 copies each

    address internal immutable OPERATOR = vm.addr(OPERATOR_KEY);
    address internal constant ANYONE = address(0xA11);
    address internal immutable dyli = address(this);

    MockUsdc internal usdc;
    MockItems internal items;
    IGachaFull internal gacha;
    uint256 internal dyliKey = 0xD1171;
    DyliBattles internal battles;
    uint256 internal machine;
    address[] internal players;
    uint256 internal salt;

    function setUp() public virtual {
        // The chain is moved with cheatcodes, so start well past block 256.
        vm.roll(1_000_000);
        vm.warp(1_800_000_000);
        usdc = new MockUsdc();
        items = new MockItems();
        DYLIGacha real = new DYLIGacha(address(usdc), address(0xFEE), vm.addr(dyliKey));
        gacha = IGachaFull(address(real));
        DYLIGacha.VendingMachineItem[] memory stock = new DYLIGacha.VendingMachineItem[](20);
        for (uint256 i; i < 20; ++i) {
            items.mint(address(this), ITEM + i, 100);
            stock[i] = DYLIGacha.VendingMachineItem(address(items), ITEM + i, 100, 1);
        }
        items.setApprovalForAll(address(gacha), true);
        machine = real.createVendingMachine(address(this), stock);
        battles = new DyliBattles(gacha, IERC1155(address(items)), OPERATOR);
        for (uint160 i = 1; i <= 4; ++i) {
            players.push(address(0x9000 + i));
        }
    }

    // ------------------------------------------------------------------- steps

    function terms(uint8 seats) internal returns (DyliBattles.Terms memory) {
        return DyliBattles.Terms(machine, PRICE, seats, uint40(vm.getBlockTimestamp() + 30 minutes), bytes32(++salt));
    }

    function open(uint8 seats) internal returns (bytes32) {
        return battles.createBattle(terms(seats));
    }

    function join(bytes32 id, address player) internal {
        uint256 stake = battles.getBattle(id).terms.packPrice;
        usdc.mint(player, stake);
        vm.prank(player);
        usdc.approve(address(battles), stake);
        vm.prank(player);
        battles.join(id);
    }

    function funded(uint8 seats) internal returns (bytes32 id) {
        id = open(seats);
        for (uint256 i; i < seats; ++i) {
            join(id, players[i]);
        }
    }

    function buyFor(bytes32 id) internal view returns (IDYLIGacha.BuyParams memory p) {
        DyliBattles.Terms memory t = battles.getBattle(id).terms;
        p.user = address(battles);
        p.vendingMachineId = t.machineId;
        p.nonce = gacha.nonces(address(battles));
        p.grossAmount = p.onchainCost = t.packPrice * t.seats;
        p.pullCount = t.seats;
        p.paymentReference = keccak256(abi.encode(id, p.nonce));
        p.expiresAt = vm.getBlockTimestamp() + 10 minutes;
    }

    function signed(IDYLIGacha.BuyParams memory p) internal view returns (IDYLIGacha.BuyParams memory) {
        p.signature = "";
        p.signature = dyliSign(gacha.getBuyHash(p));
        return p;
    }

    function purchase(bytes32 id) internal {
        IDYLIGacha.BuyParams memory p = signed(buyFor(id));
        vm.prank(OPERATOR);
        battles.purchase(id, p);
    }

    function bought(uint8 seats) internal returns (bytes32 id) {
        id = funded(seats);
        purchase(id);
    }

    /// DYLI's signed outcomes for a battle, with its draw block mined.
    struct Finalize {
        uint256 nonce;
        bytes32 blockHash;
        bytes signature;
        bool permissioned;
        IDYLIGacha.Outcome[] outcomes;
    }

    function draw(bytes32 id, IDYLIGacha.Outcome[] memory outcomes, bool permissioned)
        internal
        returns (Finalize memory f)
    {
        DyliBattles.Battle memory b = battles.getBattle(id);
        if (vm.getBlockNumber() <= b.targetBlock) vm.roll(b.targetBlock + 1);
        f.nonce = gacha.nonces(address(battles));
        f.blockHash = keccak256(abi.encode("draw", b.targetBlock));
        vm.setBlockhash(b.targetBlock, f.blockHash);
        f.permissioned = permissioned;
        f.outcomes = outcomes;
        f.signature = dyliSign(
            gacha.getFinalizeHash(address(battles), f.nonce, f.blockHash, b.terms.machineId, permissioned, outcomes)
        );
    }

    /// The same signed outcomes with two swapped.
    function swapped(Finalize memory f, uint256 a, uint256 b) internal pure returns (Finalize memory g) {
        g = Finalize(f.nonce, f.blockHash, f.signature, f.permissioned, new IDYLIGacha.Outcome[](f.outcomes.length));
        for (uint256 i; i < f.outcomes.length; ++i) {
            g.outcomes[i] = f.outcomes[i == a ? b : i == b ? a : i];
        }
    }

    function submit(bytes32 id, Finalize memory f) internal {
        vm.prank(ANYONE);
        battles.finalizePurchase(id, f.nonce, f.blockHash, f.signature, f.permissioned, f.outcomes);
    }

    /// DYLI's relayer finalizes the buy itself, without this contract being called.
    function dyliFinalizes(Finalize memory f) internal {
        gacha.finalize(address(battles), f.nonce, f.blockHash, f.signature, f.permissioned, f.outcomes);
    }

    function reveal(bytes32 id, uint256[] memory ids) internal {
        submit(id, draw(id, claims(ids), false));
    }

    function settle(bytes32 id, uint256[] memory values) internal {
        vm.prank(OPERATOR);
        battles.settle(id, values);
    }

    function dyliCancels() internal {
        (,, uint256 target,) = gacha.pendingBuys(address(battles));
        vm.roll(target + 257);
        gacha.cancelExpiredBuy(address(battles));
    }

    // ----------------------------------------------------------------- helpers

    function dyliSign(bytes32 hash) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(dyliKey, keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", hash)));
        return abi.encodePacked(r, s, v);
    }

    function claim(uint256 id) internal view returns (IDYLIGacha.Outcome memory) {
        return IDYLIGacha.Outcome(IDYLIGacha.OutcomeType.Claim, address(items), id, 0, 0);
    }

    function refunded(uint256 amount) internal pure returns (IDYLIGacha.Outcome memory) {
        return IDYLIGacha.Outcome(IDYLIGacha.OutcomeType.Refund, address(0), 0, 0, amount);
    }

    function claims(uint256[] memory ids) internal view returns (IDYLIGacha.Outcome[] memory outcomes) {
        outcomes = new IDYLIGacha.Outcome[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            outcomes[i] = claim(ids[i]);
        }
    }

    function list(uint256 a, uint256 b) internal pure returns (uint256[] memory l) {
        l = new uint256[](2);
        (l[0], l[1]) = (a, b);
    }

    function list(uint256 a, uint256 b, uint256 c) internal pure returns (uint256[] memory l) {
        l = new uint256[](3);
        (l[0], l[1], l[2]) = (a, b, c);
    }

    function list(uint256 a, uint256 b, uint256 c, uint256 d) internal pure returns (uint256[] memory l) {
        l = new uint256[](4);
        (l[0], l[1], l[2], l[3]) = (a, b, c, d);
    }

    function buyBack(uint256 id, uint256 price) internal view returns (IDYLIGacha.Outcome memory) {
        return IDYLIGacha.Outcome(IDYLIGacha.OutcomeType.BuyBack, address(items), id, price, 0);
    }

    function diamond() internal pure returns (IDYLIGacha.Outcome memory) {
        return IDYLIGacha.Outcome(IDYLIGacha.OutcomeType.DiamondOverride, address(0), 0, 0, 0);
    }

    function pair(IDYLIGacha.Outcome memory a, IDYLIGacha.Outcome memory b)
        internal
        pure
        returns (IDYLIGacha.Outcome[] memory o)
    {
        o = new IDYLIGacha.Outcome[](2);
        (o[0], o[1]) = (a, b);
    }

    /// DYLI signs a free pack for this contract's address, which anyone can start, and which has
    /// nothing to do with any battle.
    function unrelatedBuy() internal {
        IDYLIGacha.BuyParams memory p;
        p.user = address(battles);
        p.vendingMachineId = machine;
        p.nonce = gacha.nonces(address(battles));
        (p.permissioned, p.pullCount) = (true, 1);
        p.expiresAt = vm.getBlockTimestamp() + 10 minutes;
        p = signed(p);
        vm.prank(ANYONE);
        gacha.buy(p);
    }

    /// DYLI's signed outcome for that pack.
    function unrelatedDraw(IDYLIGacha.Outcome memory outcome) internal returns (Finalize memory f) {
        (,, uint256 target,) = gacha.pendingBuys(address(battles));
        if (vm.getBlockNumber() <= target) vm.roll(target + 1);
        f.nonce = gacha.nonces(address(battles));
        f.blockHash = keccak256(abi.encode("draw", target));
        vm.setBlockhash(target, f.blockHash);
        f.permissioned = true;
        f.outcomes = new IDYLIGacha.Outcome[](1);
        f.outcomes[0] = outcome;
        f.signature = dyliSign(gacha.getFinalizeHash(address(battles), f.nonce, f.blockHash, machine, true, f.outcomes));
    }

    /// DYLI's owner moves its signer to a new key.
    function rotateSigner() internal {
        dyliKey = uint256(keccak256(abi.encode(dyliKey)));
        gacha.setSigner(vm.addr(dyliKey));
    }

    function status(bytes32 id) internal view returns (DyliBattles.Status) {
        return battles.getBattle(id).status;
    }

    function eq(uint256 a, uint256 b, string memory what) internal pure {
        require(a == b, what);
    }

    function isStatus(bytes32 id, DyliBattles.Status want) internal view {
        require(status(id) == want, "status");
    }

    /// Nothing left behind: no debts, and no money or items beyond them.
    function empty() internal view {
        eq(battles.owedUsdc(), 0, "owes USDC");
        eq(usdc.balanceOf(address(battles)), 0, "holds USDC");
        require(battles.purchasing() == 0, "purchase slot held");
        for (uint256 i; i < 20; ++i) {
            eq(battles.owedItems(ITEM + i), 0, "owes items");
            eq(items.balanceOf(address(battles), ITEM + i), 0, "holds items");
        }
    }

    function onERC1155BatchReceived(address, address, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        return 0xbc197c81;
    }
}
