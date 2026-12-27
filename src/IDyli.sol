// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// The parts of DYLI's Base contracts a battle uses, copied from the verified source of
/// DYLIGacha (0x2f28a653fFfFe4698838BC695c1354023C7b46D2). Field and enum order matter.
interface IDYLIGacha {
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

    function usdc() external view returns (address);
    function pendingBuys(address user)
        external
        view
        returns (uint256 vendingMachineId, uint256 pullCount, uint256 targetBlock, uint256 onchainCost);
    function buy(BuyParams calldata params) external;
    function finalize(
        address user,
        uint256 nonce,
        bytes32 targetBlockHash,
        bytes calldata signature,
        bool permissioned,
        Outcome[] calldata requestedOutcomes
    ) external;
}

interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface IERC1155 {
    function balanceOf(address account, uint256 id) external view returns (uint256);
    function safeTransferFrom(address from, address to, uint256 id, uint256 amount, bytes calldata data) external;
}
