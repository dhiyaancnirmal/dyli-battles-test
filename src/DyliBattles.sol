// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IDYLIGacha, IERC1155, IERC20} from "./IDyli.sol";

/// @title DyliBattles
/// @notice Two to four players each pay for the same DYLI pack. This contract is the DYLI
/// customer: it buys one pack per seat in one gacha buy, receives the items, and sends them all to
/// the player with the highest pull. A tie for highest gives every player their own pull.
///
/// Seat `i` always gets outcome `i` of the list DYLI signed. Seats fill in the order players join and
/// can't change once the last one is paid, which is before the purchase and so before the draw. DYLI's
/// signature covers the whole list in order, so nobody can move an outcome to another seat.
///
/// The operator starts purchases DYLI has signed and reports pull values. It can't choose a
/// recipient who isn't a player, move funds elsewhere, or stop a refund. It is trusted to pass on
/// DYLI's outcomes and to report values truthfully. There is no owner, fee, upgrade, pause or sweep.
///
/// DYLI's gacha allows one pending buy per customer, so one battle purchases at a time.
contract DyliBattles {
    enum Status {
        None,
        Open, // taking players
        Funded, // every seat paid
        Purchasing, // the pot is with DYLI's gacha
        Revealed, // every pull is held here, bound to its seat
        Won, // the winner owns every pull
        Drawn, // each player owns their own pull
        Refunded // each player got USDC back, or their own pull
    }

    struct Terms {
        uint256 machineId; // DYLI vending machine
        uint256 packPrice; // USDC base units per pack
        uint8 seats;
        uint40 buyBy; // last second to join or purchase; after it anyone can refund
        bytes32 salt;
    }

    struct Pull {
        uint256 tokenId;
        address owner;
        bool held; // still in this contract
    }

    struct Battle {
        Status status;
        uint40 settleBy; // last second for the operator to report values
        uint256 targetBlock; // the draw block of this battle's buy, which tells it from any other
        Terms terms;
        address[] players; // by seat, in joining order; only `join` writes it, and only while Open
        Pull[] pulls; // by seat: `pulls[i]` is DYLI's signed outcome `i`, drawn for `players[i]`
    }

    uint256 public constant MAX_OPEN = 1 days;
    uint256 public constant SETTLE_WINDOW = 1 hours;
    /// Gas a pushed transfer may use, so a recipient can't burn the whole transaction.
    uint256 public constant PUSH_GAS = 300_000;

    IDYLIGacha public immutable GACHA;
    IERC1155 public immutable ITEMS;
    IERC20 public immutable USDC;
    address public immutable OPERATOR;

    /// The battle whose buy is in flight, or zero.
    bytes32 public purchasing;
    /// USDC this contract owes: stakes not yet spent, plus unclaimed credit.
    uint256 public owedUsdc;
    /// Refunds that couldn't be pushed, by player.
    mapping(address player => uint256) public credit;
    /// Copies of each item this contract owes to players.
    mapping(uint256 tokenId => uint256) public owedItems;
    /// The wallet-registration message this contract signs for DYLI, as an EIP-191 digest. The
    /// operator can replace it until the first purchase.
    bytes32 public registration;
    bool public registrationClosed;

    mapping(bytes32 id => Battle) internal battles;
    bool internal transient entered;
    /// Set only while this contract itself finalizes the buy in flight.
    bool internal transient finalizing;

    event Created(bytes32 indexed id, Terms terms);
    event Joined(bytes32 indexed id, address indexed player, uint256 seat);
    event Purchased(bytes32 indexed id, bytes32 indexed paymentReference, uint256 cost);
    event Revealed(bytes32 indexed id, uint256[] tokenIds);
    event Settled(bytes32 indexed id, Status status, address winner, uint256[] values);
    event ItemSent(bytes32 indexed id, uint256 pull, address indexed to, uint256 tokenId);
    event ItemHeld(bytes32 indexed id, uint256 pull, address indexed owner, uint256 tokenId);
    event UsdcSent(address indexed to, uint256 amount);
    event UsdcHeld(address indexed player, uint256 amount);

    error AlreadyJoined();
    error BadOutcome();
    error BadPurchase();
    error BadRecipient();
    error BadTerms();
    error BadValues();
    error Insolvent();
    error NotEnoughGas();
    error NothingToClaim();
    error PurchaseInFlight();
    error Reentered();
    error TooEarly();
    error TooLate();
    error TransferFailed();
    error Unauthorized();
    error UnexpectedItem();
    error WrongStatus();

    modifier nonReentrant() {
        if (entered) revert Reentered();
        entered = true;
        _;
        entered = false;
    }

    modifier onlyOperator() {
        if (msg.sender != OPERATOR) revert Unauthorized();
        _;
    }

    constructor(IDYLIGacha gacha, IERC1155 items, address operator) {
        if (address(items).code.length == 0 || operator == address(0)) revert BadTerms();
        GACHA = gacha;
        ITEMS = items;
        USDC = IERC20(gacha.usdc());
        OPERATOR = operator;
    }

    // ------------------------------------------------------------------ funding

    /// @notice A battle's id is the hash of its terms, so joining by id agrees to all of them.
    function battleId(Terms calldata terms) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), terms));
    }

    function createBattle(Terms calldata terms) external returns (bytes32 id) {
        if (
            terms.seats < 2 || terms.seats > 4 || terms.packPrice == 0 || terms.buyBy <= block.timestamp
                || terms.buyBy > block.timestamp + MAX_OPEN
        ) revert BadTerms();
        id = battleId(terms);
        Battle storage b = battles[id];
        if (b.status != Status.None) revert WrongStatus();
        b.status = Status.Open;
        b.terms = terms;
        emit Created(id, terms);
    }

    /// @notice Takes the caller's stake for one seat. Approve exactly `packPrice` first.
    function join(bytes32 id) external nonReentrant {
        Battle storage b = _battle(id, Status.Open);
        if (block.timestamp > b.terms.buyBy) revert TooLate();
        uint256 seat = b.players.length;
        for (uint256 i; i < seat; ++i) {
            if (b.players[i] == msg.sender) revert AlreadyJoined();
        }
        b.players.push(msg.sender);
        if (seat + 1 == b.terms.seats) b.status = Status.Funded;
        uint256 stake = b.terms.packPrice;
        owedUsdc += stake;
        emit Joined(id, msg.sender, seat);
        if (!USDC.transferFrom(msg.sender, address(this), stake)) revert TransferFailed();
        _checkSolvent();
    }

    /// @notice Returns every stake before a purchase: anyone after `buyBy`, the operator at any time.
    function refund(bytes32 id) external nonReentrant {
        Battle storage b = battles[id];
        if (b.status != Status.Open && b.status != Status.Funded) revert WrongStatus();
        if (block.timestamp <= b.terms.buyBy && msg.sender != OPERATOR) revert TooEarly();
        owedUsdc -= b.terms.packPrice * b.players.length;
        _refundAll(id, b, b.terms.packPrice);
    }

    // ----------------------------------------------------------------- purchase

    /// @notice Sends DYLI's signed buy for a funded battle. The buy must cost exactly the pot.
    function purchase(bytes32 id, IDYLIGacha.BuyParams calldata params) external onlyOperator nonReentrant {
        Battle storage b = _battle(id, Status.Funded);
        if (block.timestamp > b.terms.buyBy) revert TooLate();
        if (purchasing != 0) revert PurchaseInFlight();
        uint256 pot = b.terms.packPrice * b.terms.seats;
        // DYLI refunds `onchainCost` when a buy expires but never `onchainFee`, so a fee is refused.
        if (
            params.user != address(this) || params.permissioned || params.paymentMode != IDYLIGacha.PaymentMode.USDC
                || params.vendingMachineId != b.terms.machineId || params.pullCount != b.terms.seats
                || params.onchainCost != pot || params.onchainFee != 0
        ) revert BadPurchase();

        b.status = Status.Purchasing;
        purchasing = id;
        registrationClosed = true;
        owedUsdc -= pot;

        if (!USDC.approve(address(GACHA), pot)) revert TransferFailed();
        GACHA.buy(params);
        (,, b.targetBlock,) = GACHA.pendingBuys(address(this));
        if (USDC.allowance(address(this), address(GACHA)) != 0) revert BadPurchase();
        _checkSolvent();
        emit Purchased(id, params.paymentReference, pot);
    }

    /// @notice Finalizes the buy with the outcomes DYLI signed, and binds outcome `i` to seat `i`.
    /// Anyone holding them can call it. This is the only way items for a battle can arrive, so their
    /// seats are always known: a finalize DYLI sends itself reverts if it carries an item.
    function finalizePurchase(
        bytes32 id,
        uint256 nonce,
        bytes32 targetBlockHash,
        bytes calldata signature,
        bool permissioned,
        IDYLIGacha.Outcome[] calldata outcomes
    ) external nonReentrant {
        Battle storage b = _battle(id, Status.Purchasing);
        if (!_buyPending(b)) revert WrongStatus();
        if (outcomes.length != b.players.length) revert BadOutcome();
        // Every pull must be an item or a full refund. Anything else reverts, so the buy expires and
        // DYLI returns the pot.
        for (uint256 i; i < outcomes.length; ++i) {
            IDYLIGacha.OutcomeType kind = outcomes[i].outcomeType;
            if (
                kind != IDYLIGacha.OutcomeType.Claim
                    && !(kind == IDYLIGacha.OutcomeType.Refund && outcomes[i].refundAmount == b.terms.packPrice)
            ) revert BadOutcome();
        }
        finalizing = true;
        GACHA.finalize(address(this), nonce, targetBlockHash, signature, permissioned, outcomes);
        finalizing = false;
        purchasing = 0;
        _bind(id, b, outcomes);
        _checkSolvent();
    }

    /// @notice Ends a battle whose buy closed without delivering, and splits the USDC DYLI returned
    /// equally. After `cancelExpiredBuy` that is every full stake. DYLI could instead finalize the buy
    /// itself with cash outcomes, and then it is whatever DYLI paid. Any stray USDC here is included.
    function refundCancelled(bytes32 id) external nonReentrant {
        Battle storage b = _battle(id, Status.Purchasing);
        if (_buyPending(b)) revert TooEarly();
        purchasing = 0;
        _refundAll(id, b, (USDC.balanceOf(address(this)) - owedUsdc) / b.players.length);
    }

    // --------------------------------------------------------------- settlement

    /// @notice Reports each pull's value in USD, by seat. The highest pull takes every item; two
    /// players tied for highest is a draw.
    function settle(bytes32 id, uint256[] calldata values) external onlyOperator nonReentrant {
        Battle storage b = _battle(id, Status.Revealed);
        if (block.timestamp > b.settleBy) revert TooLate();
        if (values.length != b.pulls.length) revert BadValues();
        uint256 best;
        uint256 winner;
        bool tied;
        for (uint256 i; i < values.length; ++i) {
            if (values[i] > best) {
                (best, winner, tied) = (values[i], i, false);
            } else if (values[i] == best) {
                tied = true;
            }
        }
        b.status = tied ? Status.Drawn : Status.Won;
        address to = tied ? address(0) : b.players[winner];
        emit Settled(id, b.status, to, values);
        _deliver(id, b, to);
    }

    /// @notice Gives every player their own pull when the operator never reported values.
    function keepOwn(bytes32 id) external nonReentrant {
        Battle storage b = _battle(id, Status.Revealed);
        if (block.timestamp <= b.settleBy) revert TooEarly();
        b.status = Status.Drawn;
        emit Settled(id, Status.Drawn, address(0), new uint256[](0));
        _deliver(id, b, address(0));
    }

    /// @notice Sends an item whose delivery failed to an address its owner picks, except this contract.
    function claimItem(bytes32 id, uint256 pull, address to) external nonReentrant {
        if (to == address(this)) revert BadRecipient();
        Battle storage b = battles[id];
        if (b.status < Status.Won || pull >= b.pulls.length) revert NothingToClaim();
        Pull storage p = b.pulls[pull];
        if (!p.held || p.owner != msg.sender) revert NothingToClaim();
        p.held = false;
        --owedItems[p.tokenId];
        emit ItemSent(id, pull, to, p.tokenId);
        ITEMS.safeTransferFrom(address(this), to, p.tokenId, 1, "");
    }

    /// @notice Sends the caller's failed refunds to an address they pick, except this contract: that
    /// would clear the debt and leave the USDC here, owed to nobody.
    function claimUsdc(address to) external nonReentrant {
        if (to == address(this)) revert BadRecipient();
        uint256 amount = credit[msg.sender];
        if (amount == 0) revert NothingToClaim();
        credit[msg.sender] = 0;
        owedUsdc -= amount;
        emit UsdcSent(to, amount);
        if (!USDC.transfer(to, amount)) revert TransferFailed();
    }

    function getBattle(bytes32 id) external view returns (Battle memory) {
        return battles[id];
    }

    // -------------------------------------------------------- DYLI registration

    /// @notice Sets the text message this contract signs through EIP-1271, so DYLI can verify it as a
    /// customer wallet. The operator can replace it until the first purchase, which ends signing for
    /// good. USDC also accepts EIP-1271 signatures, so the message is hashed here: its EIP-191 prefix
    /// can never be a USDC permit or authorization, whatever the operator passes.
    function authorizeRegistration(bytes calldata message) external onlyOperator {
        if (registrationClosed) revert TooLate();
        registration = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n", _decimal(message.length), message));
    }

    /// @notice Valid only for the registration message above, and only with the operator's own
    /// `personal_sign` signature of it, so the operator has to be a key and not a contract.
    function isValidSignature(bytes32 digest, bytes calldata signature) external view returns (bytes4) {
        // Anyone can sign a zero digest for any key, and `registration` starts at zero.
        if (digest == 0 || digest != registration || registrationClosed || signature.length != 65) return 0xffffffff;
        // A signature's other `s` form names the same key and message, so it needs no refusal.
        address signer = ecrecover(digest, uint8(signature[64]), bytes32(signature[:32]), bytes32(signature[32:64]));
        return signer == OPERATOR ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }

    // ------------------------------------------------------------ item receipts

    function onERC1155Received(address, address from, uint256, uint256, bytes calldata) external view returns (bytes4) {
        _receive(from);
        return 0xf23a6e61;
    }

    function onERC1155BatchReceived(address, address from, uint256[] calldata, uint256[] calldata, bytes calldata)
        external
        view
        returns (bytes4)
    {
        _receive(from);
        return 0xbc197c81;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == 0x01ffc9a7 || interfaceId == 0x4e2312e0 || interfaceId == 0x1626ba7e;
    }

    // ----------------------------------------------------------------- internal

    /// Accepts DYLI's items from its gacha: a battle's own while this contract finalizes its buy, and
    /// any others only while no battle is purchasing. Those belong to no battle and stay here for
    /// good, but refusing them would leave DYLI's pack pending and block every later purchase.
    function _receive(address from) internal view {
        if (msg.sender != address(ITEMS) || from != address(GACHA) || (purchasing != 0 && !finalizing)) {
            revert UnexpectedItem();
        }
    }

    /// Gives seat `i` outcome `i`. The gacha has just checked DYLI's signature over these outcomes in
    /// this order, so the caller had no say in it. Records what each pull became. All items: the battle can be decided. Otherwise it can't be
    /// played fairly, so each player gets their own pull or their stake back.
    function _bind(bytes32 id, Battle storage b, IDYLIGacha.Outcome[] calldata outcomes) internal {
        uint256 claims;
        uint256[] memory tokenIds = new uint256[](outcomes.length);
        for (uint256 i; i < outcomes.length; ++i) {
            IDYLIGacha.Outcome calldata o = outcomes[i];
            address player = b.players[i];
            bool item = o.outcomeType == IDYLIGacha.OutcomeType.Claim;
            b.pulls.push(Pull({tokenId: o.tokenId, owner: player, held: item}));
            if (item) {
                if (o.tokenContract != address(ITEMS)) revert BadOutcome();
                ++claims;
                tokenIds[i] = o.tokenId;
                if (ITEMS.balanceOf(address(this), o.tokenId) < ++owedItems[o.tokenId]) revert Insolvent();
            }
        }
        emit Revealed(id, tokenIds);

        if (claims == outcomes.length) {
            b.status = Status.Revealed;
            b.settleBy = uint40(block.timestamp + SETTLE_WINDOW);
            return;
        }
        b.status = Status.Refunded;
        emit Settled(id, Status.Refunded, address(0), new uint256[](0));
        for (uint256 i; i < outcomes.length; ++i) {
            _pay(b.pulls[i].owner, outcomes[i].refundAmount);
        }
        _deliver(id, b, address(0));
    }

    /// Ends a battle with `amount` of USDC to every player.
    function _refundAll(bytes32 id, Battle storage b, uint256 amount) internal {
        b.status = Status.Refunded;
        emit Settled(id, Status.Refunded, address(0), new uint256[](0));
        for (uint256 i; i < b.players.length; ++i) {
            _pay(b.players[i], amount);
        }
        _checkSolvent();
    }

    /// Pushes every held pull to `winner`, or to its own player when `winner` is zero. A failed push
    /// leaves that item here for its owner to claim and never blocks the others.
    function _deliver(bytes32 id, Battle storage b, address winner) internal {
        for (uint256 i; i < b.pulls.length; ++i) {
            Pull storage p = b.pulls[i];
            if (winner != address(0)) p.owner = winner;
            if (!p.held) continue;
            _requirePushGas();
            (uint256 tokenId, address to) = (p.tokenId, p.owner);
            p.held = false;
            --owedItems[tokenId];
            try ITEMS.safeTransferFrom{gas: PUSH_GAS}(address(this), to, tokenId, 1, "") {
                emit ItemSent(id, i, to, tokenId);
            } catch {
                p.held = true;
                ++owedItems[tokenId];
                emit ItemHeld(id, i, to, tokenId);
            }
        }
    }

    /// Pushes USDC, or credits it when the push fails, as it does for an address Circle blocks.
    function _pay(address to, uint256 amount) internal {
        if (amount == 0) return;
        _requirePushGas();
        try USDC.transfer{gas: PUSH_GAS}(to, amount) returns (bool sent) {
            if (sent) {
                emit UsdcSent(to, amount);
                return;
            }
        } catch {}
        credit[to] += amount;
        owedUsdc += amount;
        emit UsdcHeld(to, amount);
    }

    /// Stops a caller from making pushes fail by sending too little gas.
    function _requirePushGas() internal view {
        if (gasleft() < PUSH_GAS + PUSH_GAS / 32 + 50_000) revert NotEnoughGas();
    }

    /// Runs after every join, purchase, finalize and refund, so no battle can spend another's money.
    /// `claimUsdc` doesn't need it: it lowers the balance and the debt by the same amount.
    function _checkSolvent() internal view {
        if (USDC.balanceOf(address(this)) < owedUsdc) revert Insolvent();
    }

    function _buyPending(Battle storage b) internal view returns (bool) {
        (uint256 machineId,, uint256 targetBlock,) = GACHA.pendingBuys(address(this));
        return machineId != 0 && targetBlock == b.targetBlock;
    }

    function _battle(bytes32 id, Status status) internal view returns (Battle storage b) {
        b = battles[id];
        if (b.status != status) revert WrongStatus();
    }

    function _decimal(uint256 value) internal pure returns (bytes memory digits) {
        do {
            digits = abi.encodePacked(uint8(48 + value % 10), digits);
            value /= 10;
        } while (value != 0);
    }
}
