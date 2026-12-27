// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20Gacha {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IERC1155Gacha {
    function safeTransferFrom(
        address from,
        address to,
        uint256 id,
        uint256 amount,
        bytes calldata data
    ) external;

    function safeBatchTransferFrom(
        address from,
        address to,
        uint256[] calldata ids,
        uint256[] calldata amounts,
        bytes calldata data
    ) external;
}

contract DYLIGacha {
    uint256 public constant MAX_BATCH_SIZE = 100;
    uint256 private constant BLOCK_HASH_WINDOW = 256;
    uint256 private constant SECP256K1N_DIV_2 =
        0x7fffffffffffffffffffffffffffffff5d576e7357a4501ddfe92f46681b20a0;

    bytes32 public constant BUY_TYPEHASH = keccak256("DYLIGachaBuy");
    bytes32 public constant FINALIZE_TYPEHASH = keccak256(
        "DYLIGachaFinalize(address user,uint256 nonce,bytes32 blockHash,uint256 vendingMachineId,bool permissioned,bytes32 outcomesHash)"
    );

    enum OutcomeType {
        Claim,
        BuyBack,
        DiamondOverride,
        Refund
    }

    enum PaymentMode {
        USDC,
        CardOrPrepaid
    }

    struct VendingMachine {
        address owner;
        bool isActive;
        uint256 totalItems;
    }

    struct VendingMachineItem {
        address contractAddress;
        uint256 itemId;
        uint256 quantity;
        uint256 itemsPerWin;
    }

    struct PendingBuy {
        uint256 vendingMachineId;
        uint256 pullCount;
        uint256 targetBlock;
        uint256 onchainCost;
    }

    struct Outcome {
        OutcomeType outcomeType;
        address tokenContract;
        uint256 tokenId;
        uint256 buyBackPrice;
        uint256 refundAmount;
    }

    struct BuyParams {
        address user;
        uint256 vendingMachineId;
        uint256 nonce;
        uint256 boost;
        PaymentMode paymentMode;
        uint256 grossAmount;
        uint256 onchainCost;
        uint256 onchainFee;
        uint256 pullCount;
        bytes32 paymentReference;
        uint256 expiresAt;
        bool permissioned;
        bytes signature;
    }

    struct Removal {
        uint256 itemIndex;
        uint256 quantity;
    }

    IERC20Gacha public usdc;
    address public owner;
    address public feeRecipient;
    address public signerAddress;

    uint256 public fee;
    uint256 public vendingMachineId = 1;
    uint256 public totalPendingCost;
    mapping(uint256 => uint256) public reservedPullCapacity;

    mapping(uint256 => VendingMachine) public vendingMachines;
    mapping(uint256 => VendingMachineItem[]) public vendingMachineItems;
    mapping(uint256 => mapping(bytes32 => uint256)) public itemKeyToIndex;

    mapping(address => PendingBuy) public pendingBuys;
    mapping(address => uint256) public nonces;
    mapping(address => mapping(uint256 => bool)) public nonceUsed;
    mapping(bytes32 => bool) public paymentReferenceUsed;

    uint256 private _locked = 1;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event SignerSet(address indexed signer);
    event FeeRecipientSet(address indexed feeRecipient);
    event UsdcSet(address indexed usdc);
    event VendingMachineCreated(uint256 indexed machineId, address indexed machineOwner);
    event VendingMachineActiveSet(uint256 indexed machineId, bool active);
    event InventoryAdded(
        uint256 indexed machineId,
        uint256 indexed itemIndex,
        address indexed tokenContract,
        uint256 tokenId,
        uint256 quantity
    );
    event InventoryRemoved(
        uint256 indexed machineId,
        uint256 indexed itemIndex,
        address indexed recipient,
        uint256 tokenId,
        uint256 quantity
    );
    event Bought(
        address indexed user,
        uint256 indexed machineId,
        bytes32 indexed paymentReference,
        PaymentMode paymentMode,
        uint256 pullCount,
        uint256 targetBlock,
        uint256 grossAmount,
        uint256 onchainCost
    );
    event Finalized(
        address indexed user,
        uint256 indexed machineId,
        uint256 pullCount,
        uint256 totalBuyBack,
        uint256 totalRefund
    );
    event ExpiredBuyCancelled(address indexed user, uint256 indexed machineId, uint256 refund);

    error BuyPending();
    error BatchTooLarge();
    error BatchTooSmall();
    error BlockHashExpired();
    error DuplicateRemoval();
    error InactiveMachine();
    error InsufficientInventory();
    error InvalidAddress();
    error InvalidBlockHash();
    error InvalidIndex();
    error InvalidNonce();
    error InvalidOutcome();
    error InvalidQuantity();
    error InvalidSignature();
    error MachineDoesNotExist();
    error NotAuthorized();
    error NotEnoughBlocksPassed();
    error NotOwner();
    error NotPending();
    error PendingBuysExist();
    error PaymentReferenceAlreadyUsed();
    error PaymentReferenceRequired();
    error SignatureExpired();
    error Reentrant();
    error TokenContractMismatch();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrant();
        _locked = 2;
        _;
        _locked = 1;
    }

    constructor(address _usdc, address _feeRecipient, address _signerAddress) {
        if (_usdc == address(0) || _feeRecipient == address(0) || _signerAddress == address(0)) {
            revert InvalidAddress();
        }

        owner = msg.sender;
        usdc = IERC20Gacha(_usdc);
        feeRecipient = _feeRecipient;
        signerAddress = _signerAddress;

        emit OwnershipTransferred(address(0), msg.sender);
        emit UsdcSet(_usdc);
        emit FeeRecipientSet(_feeRecipient);
        emit SignerSet(_signerAddress);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }

    function setSigner(address newSigner) external onlyOwner {
        if (newSigner == address(0)) revert InvalidAddress();
        signerAddress = newSigner;
        emit SignerSet(newSigner);
    }

    function setFeeRecipient(address newFeeRecipient) external onlyOwner {
        if (newFeeRecipient == address(0)) revert InvalidAddress();
        feeRecipient = newFeeRecipient;
        emit FeeRecipientSet(newFeeRecipient);
    }

    function setUSDC(address newUsdc) external onlyOwner {
        if (newUsdc == address(0)) revert InvalidAddress();
        if (totalPendingCost != 0) revert PendingBuysExist();
        usdc = IERC20Gacha(newUsdc);
        emit UsdcSet(newUsdc);
    }

    function setFee(uint256 newFee) external onlyOwner {
        fee = newFee;
    }

    function createVendingMachine(address machineOwner, VendingMachineItem[] calldata items)
        external
        onlyOwner
        nonReentrant
        returns (uint256 machineId)
    {
        if (machineOwner == address(0)) revert InvalidAddress();

        machineId = vendingMachineId++;
        vendingMachines[machineId] = VendingMachine({
            owner: machineOwner,
            isActive: true,
            totalItems: 0
        });

        emit VendingMachineCreated(machineId, machineOwner);
        _addItemsToVendingMachine(machineId, items);
    }

    function addToVendingMachine(uint256 machineId, VendingMachineItem[] calldata items)
        external
        onlyOwner
        nonReentrant
    {
        _requireMachine(machineId);
        _addItemsToVendingMachine(machineId, items);
    }

    function _addItemsToVendingMachine(uint256 machineId, VendingMachineItem[] calldata items) internal {
        uint256 length = items.length;
        if (length == 0) revert BatchTooSmall();
        if (length > MAX_BATCH_SIZE) revert BatchTooLarge();

        VendingMachine storage machine = vendingMachines[machineId];

        for (uint256 i; i < length; ++i) {
            VendingMachineItem calldata incoming = items[i];
            if (incoming.contractAddress == address(0)) revert InvalidAddress();
            if (incoming.quantity == 0 || incoming.itemsPerWin != 1) revert InvalidQuantity();

            bytes32 itemKey = _itemKey(incoming.contractAddress, incoming.itemId);
            uint256 index = itemKeyToIndex[machineId][itemKey];
            VendingMachineItem[] storage storedItems = vendingMachineItems[machineId];

            if (
                storedItems.length > index &&
                storedItems[index].itemId == incoming.itemId &&
                storedItems[index].contractAddress == incoming.contractAddress
            ) {
                storedItems[index].quantity += incoming.quantity;
            } else {
                index = storedItems.length;
                storedItems.push(incoming);
                itemKeyToIndex[machineId][itemKey] = index;
            }

            machine.totalItems += incoming.quantity;
            emit InventoryAdded(
                machineId,
                index,
                incoming.contractAddress,
                incoming.itemId,
                incoming.quantity
            );
        }

        _batchTransferIncoming(items);
    }

    function removeFromVendingMachine(uint256 machineId, uint256 fromIndex, uint256 toIndex)
        external
        onlyOwner
        nonReentrant
    {
        _requireMachine(machineId);
        if (toIndex <= fromIndex) revert InvalidQuantity();

        uint256 count = toIndex - fromIndex;
        if (count > MAX_BATCH_SIZE) revert BatchTooLarge();
        if (toIndex > vendingMachineItems[machineId].length) revert InvalidIndex();

        Removal[] memory removals = new Removal[](count);
        for (uint256 i; i < count; ++i) {
            uint256 index = fromIndex + i;
            removals[i] = Removal({
                itemIndex: index,
                quantity: vendingMachineItems[machineId][index].quantity
            });
        }

        _removeInventory(machineId, removals, vendingMachines[machineId].owner);
    }

    function removeQuantityFromVendingMachine(
        uint256 machineId,
        uint256 itemIndex,
        uint256 quantity,
        address recipient
    ) external onlyOwner nonReentrant {
        Removal[] memory removals = new Removal[](1);
        removals[0] = Removal({ itemIndex: itemIndex, quantity: quantity });
        _removeInventory(machineId, removals, recipient);
    }

    function removeFromVendingMachineBatch(
        uint256 machineId,
        Removal[] calldata requestedRemovals,
        address recipient
    ) external onlyOwner nonReentrant {
        uint256 length = requestedRemovals.length;
        if (length == 0) revert BatchTooSmall();
        if (length > MAX_BATCH_SIZE) revert BatchTooLarge();

        Removal[] memory removals = new Removal[](length);
        for (uint256 i; i < length; ++i) {
            removals[i] = requestedRemovals[i];
        }
        _removeInventory(machineId, removals, recipient);
    }

    function _removeInventory(uint256 machineId, Removal[] memory removals, address recipient) internal {
        _requireMachine(machineId);
        if (recipient == address(0)) revert InvalidAddress();

        uint256 length = removals.length;
        if (length == 0) revert BatchTooSmall();
        if (length > MAX_BATCH_SIZE) revert BatchTooLarge();

        VendingMachine storage machine = vendingMachines[machineId];
        VendingMachineItem[] storage items = vendingMachineItems[machineId];
        uint256 totalRemoval;

        for (uint256 i; i < length; ++i) {
            Removal memory removal = removals[i];
            if (removal.itemIndex >= items.length) revert InvalidIndex();
            if (removal.quantity == 0) revert InvalidQuantity();

            for (uint256 j; j < i; ++j) {
                if (removals[j].itemIndex == removal.itemIndex) revert DuplicateRemoval();
            }

            VendingMachineItem storage item = items[removal.itemIndex];
            if (item.quantity < removal.quantity) revert InsufficientInventory();
            totalRemoval += removal.quantity;
        }

        if (machine.totalItems < reservedPullCapacity[machineId] + totalRemoval) {
            revert InsufficientInventory();
        }

        for (uint256 i; i < length; ++i) {
            Removal memory removal = removals[i];
            VendingMachineItem storage item = items[removal.itemIndex];
            item.quantity -= removal.quantity;
            machine.totalItems -= removal.quantity;

            emit InventoryRemoved(
                machineId,
                removal.itemIndex,
                recipient,
                item.itemId,
                removal.quantity
            );
        }

        _batchTransferRemovals(items, removals, recipient);
    }

    function getItemsLeftInVendingMachine(uint256 machineId, uint256 fromIndex, uint256 toIndex)
        external
        view
        returns (uint256 itemsAvailable)
    {
        if (toIndex > vendingMachineItems[machineId].length || toIndex < fromIndex) {
            revert InvalidIndex();
        }

        for (uint256 i = fromIndex; i < toIndex; ++i) {
            itemsAvailable += vendingMachineItems[machineId][i].quantity;
        }
    }

    function getItemIndex(uint256 machineId, address tokenContract, uint256 tokenId)
        external
        view
        returns (uint256)
    {
        return _getItemIndex(machineId, tokenContract, tokenId);
    }

    function setVendingMachineActive(uint256 machineId, bool active) external onlyOwner {
        _requireMachine(machineId);
        vendingMachines[machineId].isActive = active;
        emit VendingMachineActiveSet(machineId, active);
    }

    function buy(BuyParams calldata params) external nonReentrant {
        if (params.user == address(0)) revert InvalidAddress();
        if (!params.permissioned && msg.sender != params.user) revert NotAuthorized();
        if (params.expiresAt < block.timestamp) revert SignatureExpired();
        if (params.pullCount == 0) revert BatchTooSmall();
        if (params.pullCount > MAX_BATCH_SIZE) revert BatchTooLarge();
        if (pendingBuys[params.user].vendingMachineId != 0) revert BuyPending();

        VendingMachine storage machine = vendingMachines[params.vendingMachineId];
        if (machine.owner == address(0)) revert MachineDoesNotExist();
        if (!machine.isActive) revert InactiveMachine();
        if (machine.totalItems < reservedPullCapacity[params.vendingMachineId] + params.pullCount) {
            revert InsufficientInventory();
        }

        if (params.paymentMode == PaymentMode.CardOrPrepaid) {
            if (params.paymentReference == bytes32(0)) revert PaymentReferenceRequired();
            if (params.onchainCost != 0 || params.onchainFee != 0) revert InvalidOutcome();
        }
        if (
            params.paymentReference != bytes32(0) &&
            paymentReferenceUsed[params.paymentReference]
        ) revert PaymentReferenceAlreadyUsed();

        bytes32 messageHash = _buyHash(params);
        _checkSignature(messageHash, params.signature);
        _consumeNonce(params.user, params.nonce);

        if (params.paymentReference != bytes32(0)) {
            paymentReferenceUsed[params.paymentReference] = true;
        }
        if (params.onchainCost != 0) {
            totalPendingCost += params.onchainCost;
            _safeTransferFrom(usdc, params.user, address(this), params.onchainCost);
        }
        if (params.onchainFee != 0) {
            _safeTransferFrom(usdc, params.user, feeRecipient, params.onchainFee);
        }

        uint256 targetBlock = block.number + 2;
        pendingBuys[params.user] = PendingBuy({
            vendingMachineId: params.vendingMachineId,
            pullCount: params.pullCount,
            targetBlock: targetBlock,
            onchainCost: params.onchainCost
        });
        reservedPullCapacity[params.vendingMachineId] += params.pullCount;

        emit Bought(
            params.user,
            params.vendingMachineId,
            params.paymentReference,
            params.paymentMode,
            params.pullCount,
            targetBlock,
            params.grossAmount,
            params.onchainCost
        );
    }

    function finalize(
        address user,
        uint256 nonce,
        bytes32 targetBlockHash,
        bytes calldata signature,
        bool permissioned,
        Outcome[] calldata requestedOutcomes
    ) external nonReentrant {
        PendingBuy memory pending = _loadFinalizableBuy(user, permissioned, targetBlockHash);
        if (requestedOutcomes.length != pending.pullCount) revert InvalidOutcome();

        bytes32 messageHash = _finalizeHash(
            user,
            nonce,
            targetBlockHash,
            pending.vendingMachineId,
            permissioned,
            requestedOutcomes
        );
        _checkSignature(messageHash, signature);
        _consumeNonce(user, nonce);

        Outcome[] memory outcomes = new Outcome[](requestedOutcomes.length);
        for (uint256 i; i < requestedOutcomes.length; ++i) {
            outcomes[i] = requestedOutcomes[i];
        }

        _clearPendingBuy(user, pending);
        (uint256 totalBuyBack, uint256 totalRefund) = _settle(
            user,
            pending.vendingMachineId,
            pending.onchainCost,
            outcomes
        );

        emit Finalized(
            user,
            pending.vendingMachineId,
            outcomes.length,
            totalBuyBack,
            totalRefund
        );
    }

    function _settle(
        address user,
        uint256 machineId,
        uint256 onchainCost,
        Outcome[] memory outcomes
    ) internal returns (uint256 totalBuyBack, uint256 totalRefund) {
        uint256 length = outcomes.length;

        for (uint256 i; i < length; ++i) {
            Outcome memory outcome = outcomes[i];

            if (outcome.outcomeType == OutcomeType.Claim) {
                if (outcome.buyBackPrice != 0 || outcome.refundAmount != 0) revert InvalidOutcome();
                _getItemIndex(machineId, outcome.tokenContract, outcome.tokenId);
            } else if (outcome.outcomeType == OutcomeType.BuyBack) {
                if (outcome.refundAmount != 0) revert InvalidOutcome();
                uint256 itemIndex = _getItemIndex(
                    machineId,
                    outcome.tokenContract,
                    outcome.tokenId
                );
                if (vendingMachineItems[machineId][itemIndex].quantity == 0) {
                    revert InsufficientInventory();
                }
                totalBuyBack += outcome.buyBackPrice;
            } else if (outcome.outcomeType == OutcomeType.DiamondOverride) {
                if (
                    outcome.tokenContract != address(0) ||
                    outcome.tokenId != 0 ||
                    outcome.buyBackPrice != 0 ||
                    outcome.refundAmount != 0
                ) revert InvalidOutcome();
            } else if (outcome.outcomeType == OutcomeType.Refund) {
                if (
                    outcome.tokenContract != address(0) ||
                    outcome.tokenId != 0 ||
                    outcome.buyBackPrice != 0
                ) revert InvalidOutcome();
                totalRefund += outcome.refundAmount;
            } else {
                revert InvalidOutcome();
            }
        }

        if (totalRefund > onchainCost) revert InvalidOutcome();

        _deliverClaims(machineId, user, outcomes);

        uint256 userPayout = totalBuyBack + totalRefund;
        if (userPayout != 0) _safeTransfer(usdc, user, userPayout);

        uint256 ownerProceeds = onchainCost - totalRefund;
        if (ownerProceeds != 0) _safeTransfer(usdc, owner, ownerProceeds);
    }

    function _deliverClaims(uint256 machineId, address user, Outcome[] memory outcomes) internal {
        uint256 length = outcomes.length;
        uint256[] memory uniqueIndexes = new uint256[](length);
        uint256[] memory claimAmounts = new uint256[](length);
        uint256 uniqueCount;

        for (uint256 i; i < length; ++i) {
            if (outcomes[i].outcomeType != OutcomeType.Claim) continue;

            uint256 itemIndex = _getItemIndex(
                machineId,
                outcomes[i].tokenContract,
                outcomes[i].tokenId
            );
            VendingMachineItem[] storage items = vendingMachineItems[machineId];

            uint256 position = uniqueCount;
            for (uint256 j; j < uniqueCount; ++j) {
                if (uniqueIndexes[j] == itemIndex) {
                    position = j;
                    break;
                }
            }

            if (position == uniqueCount) {
                uniqueIndexes[uniqueCount] = itemIndex;
                ++uniqueCount;
            }
            claimAmounts[position] += items[itemIndex].itemsPerWin;
        }

        VendingMachine storage machine = vendingMachines[machineId];
        VendingMachineItem[] storage storedItems = vendingMachineItems[machineId];
        uint256 totalClaimAmount;

        for (uint256 i; i < uniqueCount; ++i) {
            VendingMachineItem storage item = storedItems[uniqueIndexes[i]];
            uint256 amount = claimAmounts[i];
            if (item.quantity < amount) revert InsufficientInventory();
            totalClaimAmount += amount;
        }

        if (machine.totalItems < reservedPullCapacity[machineId] + totalClaimAmount) {
            revert InsufficientInventory();
        }

        for (uint256 i; i < uniqueCount; ++i) {
            VendingMachineItem storage item = storedItems[uniqueIndexes[i]];
            uint256 amount = claimAmounts[i];
            item.quantity -= amount;
            machine.totalItems -= amount;
        }

        _batchTransferClaims(storedItems, uniqueIndexes, claimAmounts, uniqueCount, user);
    }

    function cancelExpiredBuy(address user) external onlyOwner nonReentrant {
        PendingBuy memory pending = pendingBuys[user];
        if (pending.vendingMachineId == 0) revert NotPending();
        if (block.number <= pending.targetBlock + BLOCK_HASH_WINDOW) revert NotEnoughBlocksPassed();

        _clearPendingBuy(user, pending);
        if (pending.onchainCost != 0) _safeTransfer(usdc, user, pending.onchainCost);

        emit ExpiredBuyCancelled(user, pending.vendingMachineId, pending.onchainCost);
    }

    function getBuyHash(BuyParams calldata params) external view returns (bytes32) {
        return _buyHash(params);
    }

    function getFinalizeHash(
        address user,
        uint256 nonce,
        bytes32 targetBlockHash,
        uint256 machineId,
        bool permissioned,
        Outcome[] calldata outcomes
    ) external view returns (bytes32) {
        return _finalizeHash(
            user,
            nonce,
            targetBlockHash,
            machineId,
            permissioned,
            outcomes
        );
    }

    function _buyHash(BuyParams calldata params) internal view returns (bytes32) {
        bytes32 paymentHash = keccak256(
            abi.encode(
                uint8(params.paymentMode),
                params.grossAmount,
                params.onchainCost,
                params.onchainFee,
                params.paymentReference,
                params.expiresAt
            )
        );
        bytes32 authorizationHash = keccak256(
            abi.encode(
                params.user,
                params.vendingMachineId,
                params.nonce,
                params.boost,
                params.pullCount,
                params.permissioned,
                paymentHash
            )
        );
        return keccak256(
            abi.encode(
                address(this),
                block.chainid,
                BUY_TYPEHASH,
                authorizationHash
            )
        );
    }

    function _finalizeHash(
        address user,
        uint256 nonce,
        bytes32 targetBlockHash,
        uint256 machineId,
        bool permissioned,
        Outcome[] calldata outcomes
    ) internal view returns (bytes32) {
        return keccak256(
            abi.encode(
                address(this),
                block.chainid,
                FINALIZE_TYPEHASH,
                user,
                nonce,
                targetBlockHash,
                machineId,
                permissioned,
                keccak256(abi.encode(outcomes))
            )
        );
    }

    function _batchTransferIncoming(VendingMachineItem[] calldata items) internal {
        uint256 length = items.length;
        address[] memory seenContracts = new address[](length);
        uint256 seenCount;

        for (uint256 i; i < length; ++i) {
            address tokenContract = items[i].contractAddress;
            if (_containsAddress(seenContracts, seenCount, tokenContract)) continue;
            seenContracts[seenCount++] = tokenContract;

            uint256 contractItemCount;
            for (uint256 j; j < length; ++j) {
                if (items[j].contractAddress == tokenContract) ++contractItemCount;
            }

            uint256[] memory ids = new uint256[](contractItemCount);
            uint256[] memory amounts = new uint256[](contractItemCount);
            uint256 cursor;
            for (uint256 j; j < length; ++j) {
                if (items[j].contractAddress != tokenContract) continue;
                ids[cursor] = items[j].itemId;
                amounts[cursor] = items[j].quantity;
                ++cursor;
            }

            IERC1155Gacha(tokenContract).safeBatchTransferFrom(
                msg.sender,
                address(this),
                ids,
                amounts,
                ""
            );
        }
    }

    function _batchTransferRemovals(
        VendingMachineItem[] storage items,
        Removal[] memory removals,
        address recipient
    ) internal {
        uint256 length = removals.length;
        address[] memory seenContracts = new address[](length);
        uint256 seenCount;

        for (uint256 i; i < length; ++i) {
            address tokenContract = items[removals[i].itemIndex].contractAddress;
            if (_containsAddress(seenContracts, seenCount, tokenContract)) continue;
            seenContracts[seenCount++] = tokenContract;

            uint256 contractItemCount;
            for (uint256 j; j < length; ++j) {
                if (items[removals[j].itemIndex].contractAddress == tokenContract) {
                    ++contractItemCount;
                }
            }

            uint256[] memory ids = new uint256[](contractItemCount);
            uint256[] memory amounts = new uint256[](contractItemCount);
            uint256 cursor;
            for (uint256 j; j < length; ++j) {
                VendingMachineItem storage item = items[removals[j].itemIndex];
                if (item.contractAddress != tokenContract) continue;
                ids[cursor] = item.itemId;
                amounts[cursor] = removals[j].quantity;
                ++cursor;
            }

            IERC1155Gacha(tokenContract).safeBatchTransferFrom(
                address(this),
                recipient,
                ids,
                amounts,
                ""
            );
        }
    }

    function _batchTransferClaims(
        VendingMachineItem[] storage items,
        uint256[] memory uniqueIndexes,
        uint256[] memory claimAmounts,
        uint256 uniqueCount,
        address recipient
    ) internal {
        address[] memory seenContracts = new address[](uniqueCount);
        uint256 seenCount;

        for (uint256 i; i < uniqueCount; ++i) {
            address tokenContract = items[uniqueIndexes[i]].contractAddress;
            if (_containsAddress(seenContracts, seenCount, tokenContract)) continue;
            seenContracts[seenCount++] = tokenContract;

            uint256 contractItemCount;
            for (uint256 j; j < uniqueCount; ++j) {
                if (items[uniqueIndexes[j]].contractAddress == tokenContract) {
                    ++contractItemCount;
                }
            }

            uint256[] memory ids = new uint256[](contractItemCount);
            uint256[] memory amounts = new uint256[](contractItemCount);
            uint256 cursor;
            for (uint256 j; j < uniqueCount; ++j) {
                VendingMachineItem storage item = items[uniqueIndexes[j]];
                if (item.contractAddress != tokenContract) continue;
                ids[cursor] = item.itemId;
                amounts[cursor] = claimAmounts[j];
                ++cursor;
            }

            IERC1155Gacha(tokenContract).safeBatchTransferFrom(
                address(this),
                recipient,
                ids,
                amounts,
                ""
            );
        }
    }

    function _containsAddress(address[] memory values, uint256 length, address value)
        internal
        pure
        returns (bool)
    {
        for (uint256 i; i < length; ++i) {
            if (values[i] == value) return true;
        }
        return false;
    }

    function _loadFinalizableBuy(
        address user,
        bool permissioned,
        bytes32 targetBlockHash
    ) internal view returns (PendingBuy memory pending) {
        if (!permissioned && msg.sender != user) revert NotAuthorized();

        pending = pendingBuys[user];
        if (pending.vendingMachineId == 0) revert NotPending();
        if (block.number <= pending.targetBlock) revert NotEnoughBlocksPassed();
        if (block.number > pending.targetBlock + BLOCK_HASH_WINDOW) revert BlockHashExpired();
        if (blockhash(pending.targetBlock) != targetBlockHash) revert InvalidBlockHash();
    }

    function _clearPendingBuy(address user, PendingBuy memory pending) internal {
        delete pendingBuys[user];
        reservedPullCapacity[pending.vendingMachineId] -= pending.pullCount;
        totalPendingCost -= pending.onchainCost;
    }

    function _consumeNonce(address user, uint256 nonce) internal {
        if (nonce != nonces[user] || nonceUsed[user][nonce]) revert InvalidNonce();
        nonceUsed[user][nonce] = true;
        nonces[user] = nonce + 1;
    }

    function _checkSignature(bytes32 messageHash, bytes calldata signature) internal view {
        bytes32 ethSignedHash = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", messageHash)
        );
        if (_recover(ethSignedHash, signature) != signerAddress) revert InvalidSignature();
    }

    function _recover(bytes32 digest, bytes calldata signature) internal pure returns (address recovered) {
        if (signature.length != 65) revert InvalidSignature();

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }

        if (uint256(s) > SECP256K1N_DIV_2) revert InvalidSignature();
        if (v != 27 && v != 28) revert InvalidSignature();

        recovered = ecrecover(digest, v, r, s);
        if (recovered == address(0)) revert InvalidSignature();
    }

    function _safeTransfer(IERC20Gacha token, address to, uint256 amount) internal {
        (bool success, bytes memory returnData) = address(token).call(
            abi.encodeCall(token.transfer, (to, amount))
        );
        if (!success || (returnData.length != 0 && !abi.decode(returnData, (bool)))) {
            revert TransferFailed();
        }
    }

    function _safeTransferFrom(IERC20Gacha token, address from, address to, uint256 amount) internal {
        (bool success, bytes memory returnData) = address(token).call(
            abi.encodeCall(token.transferFrom, (from, to, amount))
        );
        if (!success || (returnData.length != 0 && !abi.decode(returnData, (bool)))) {
            revert TransferFailed();
        }
    }

    function _itemKey(address tokenContract, uint256 tokenId) internal pure returns (bytes32) {
        return keccak256(abi.encode(tokenContract, tokenId));
    }

    function _getItemIndex(uint256 machineId, address tokenContract, uint256 tokenId)
        internal
        view
        returns (uint256 index)
    {
        if (tokenContract == address(0)) revert InvalidAddress();
        index = itemKeyToIndex[machineId][_itemKey(tokenContract, tokenId)];
        VendingMachineItem[] storage items = vendingMachineItems[machineId];
        if (
            index >= items.length ||
            items[index].contractAddress != tokenContract ||
            items[index].itemId != tokenId
        ) revert InvalidIndex();
    }

    function _requireMachine(uint256 machineId) internal view {
        if (vendingMachines[machineId].owner == address(0)) revert MachineDoesNotExist();
    }

    function withdrawableUSDC() public view returns (uint256) {
        uint256 balance = usdc.balanceOf(address(this));
        if (balance < totalPendingCost) revert TransferFailed();
        return balance - totalPendingCost;
    }

    function withdraw(uint256 amount) external onlyOwner nonReentrant {
        if (amount == 0 || amount > withdrawableUSDC()) revert InvalidQuantity();
        _safeTransfer(usdc, owner, amount);
    }

    function withdrawAll() external onlyOwner nonReentrant {
        uint256 available = withdrawableUSDC();
        if (available != 0) _safeTransfer(usdc, owner, available);
    }

    function onERC1155Received(
        address,
        address,
        uint256,
        uint256,
        bytes calldata
    ) external pure returns (bytes4) {
        return 0xf23a6e61;
    }

    function onERC1155BatchReceived(
        address,
        address,
        uint256[] calldata,
        uint256[] calldata,
        bytes calldata
    ) external pure returns (bytes4) {
        return 0xbc197c81;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == 0x01ffc9a7 || interfaceId == 0x4e2312e0;
    }
}