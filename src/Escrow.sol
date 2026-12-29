// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Escrow
/// @notice A multi-escrow contract. A buyer deposits ETH for a seller; the
///         funds are released when the buyer confirms delivery, refunded to
///         the buyer if the deadline passes without delivery, or split by a
///         neutral arbiter if either party raises a dispute.
contract Escrow {
    enum State {
        Funded,
        Delivered,
        Released,
        Refunded,
        Disputed,
        Resolved
    }

    struct EscrowData {
        address buyer;
        address seller;
        address arbiter;
        uint256 amount;
        uint256 deadline;
        State state;
    }

    uint256 public constant MAX_BPS = 10_000;

    /// @notice Total number of escrows ever created. Ids start at 1.
    uint256 public escrowCount;

    mapping(uint256 => EscrowData) private _escrows;

    uint256 private _reentrancyStatus = 1;

    event EscrowCreated(
        uint256 indexed escrowId,
        address indexed buyer,
        address indexed seller,
        address arbiter,
        uint256 amount,
        uint256 deadline
    );
    event Delivered(uint256 indexed escrowId);
    event Released(uint256 indexed escrowId, address indexed seller, uint256 amount);
    event Refunded(uint256 indexed escrowId, address indexed buyer, uint256 amount);
    event DisputeRaised(uint256 indexed escrowId, address indexed raisedBy);
    event DisputeResolved(uint256 indexed escrowId, uint256 sellerAmount, uint256 buyerAmount);

    error ZeroAddress();
    error ZeroAmount();
    error ZeroDuration();
    error InvalidParty();
    error InvalidEscrow(uint256 escrowId);
    error Unauthorized();
    error InvalidState(uint256 escrowId, State state);
    error DeadlineNotReached(uint256 escrowId, uint256 deadline);
    error InvalidBps(uint256 sellerBps);
    error TransferFailed(address to, uint256 amount);
    error ReentrantCall();

    modifier nonReentrant() {
        if (_reentrancyStatus != 1) revert ReentrantCall();
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    /// @notice Create and fund a new escrow. The caller is the buyer and
    ///         `msg.value` is locked in the contract until release, refund,
    ///         or dispute resolution.
    /// @param seller Party that receives the funds on release.
    /// @param arbiter Neutral party that resolves disputes. Must differ
    ///        from both buyer and seller.
    /// @param duration Seconds from now until the delivery deadline. If the
    ///        seller has not marked delivery by then, the buyer may refund.
    /// @return escrowId Id of the newly created escrow (starting at 1).
    function createEscrow(address seller, address arbiter, uint256 duration)
        external
        payable
        returns (uint256 escrowId)
    {
        if (msg.value == 0) revert ZeroAmount();
        if (seller == address(0) || arbiter == address(0)) revert ZeroAddress();
        if (duration == 0) revert ZeroDuration();
        if (seller == msg.sender) revert InvalidParty();
        if (arbiter == msg.sender || arbiter == seller) revert InvalidParty();

        escrowId = ++escrowCount;
        uint256 deadline = block.timestamp + duration;

        _escrows[escrowId] = EscrowData({
            buyer: msg.sender,
            seller: seller,
            arbiter: arbiter,
            amount: msg.value,
            deadline: deadline,
            state: State.Funded
        });

        emit EscrowCreated(escrowId, msg.sender, seller, arbiter, msg.value, deadline);
    }

    /// @notice Seller marks the escrow as delivered.
    function markDelivered(uint256 escrowId) external {
        EscrowData storage escrow = _getEscrow(escrowId);
        if (msg.sender != escrow.seller) revert Unauthorized();
        if (escrow.state != State.Funded) revert InvalidState(escrowId, escrow.state);

        escrow.state = State.Delivered;
        emit Delivered(escrowId);
    }

    /// @notice Buyer confirms delivery and releases the full amount to the
    ///         seller. Allowed from Funded or Delivered (buyer may release
    ///         early), but never after a dispute or a final state.
    function confirmRelease(uint256 escrowId) external nonReentrant {
        EscrowData storage escrow = _getEscrow(escrowId);
        if (msg.sender != escrow.buyer) revert Unauthorized();
        if (escrow.state != State.Funded && escrow.state != State.Delivered) {
            revert InvalidState(escrowId, escrow.state);
        }

        // Checks-effects-interactions: settle state before paying out.
        escrow.state = State.Released;
        uint256 amount = escrow.amount;
        address seller = escrow.seller;

        emit Released(escrowId, seller, amount);
        _pay(seller, amount);
    }

    /// @notice Buyer reclaims the deposit once the deadline has passed and
    ///         the seller still has not marked delivery.
    function refund(uint256 escrowId) external nonReentrant {
        EscrowData storage escrow = _getEscrow(escrowId);
        if (msg.sender != escrow.buyer) revert Unauthorized();
        if (escrow.state != State.Funded) revert InvalidState(escrowId, escrow.state);
        if (block.timestamp < escrow.deadline) {
            revert DeadlineNotReached(escrowId, escrow.deadline);
        }

        escrow.state = State.Refunded;
        uint256 amount = escrow.amount;
        address buyer = escrow.buyer;

        emit Refunded(escrowId, buyer, amount);
        _pay(buyer, amount);
    }

    /// @notice Either the buyer or the seller may freeze the escrow by
    ///         raising a dispute before the funds are released/refunded.
    function raiseDispute(uint256 escrowId) external {
        EscrowData storage escrow = _getEscrow(escrowId);
        if (msg.sender != escrow.buyer && msg.sender != escrow.seller) {
            revert Unauthorized();
        }
        if (escrow.state != State.Funded && escrow.state != State.Delivered) {
            revert InvalidState(escrowId, escrow.state);
        }

        escrow.state = State.Disputed;
        emit DisputeRaised(escrowId, msg.sender);
    }

    /// @notice Arbiter settles a disputed escrow, awarding `sellerBps`
    ///         basis points of the amount to the seller and the remainder
    ///         to the buyer (10_000 = everything to the seller,
    ///         0 = everything back to the buyer).
    function resolveDispute(uint256 escrowId, uint256 sellerBps) external nonReentrant {
        EscrowData storage escrow = _getEscrow(escrowId);
        if (msg.sender != escrow.arbiter) revert Unauthorized();
        if (escrow.state != State.Disputed) revert InvalidState(escrowId, escrow.state);
        if (sellerBps > MAX_BPS) revert InvalidBps(sellerBps);

        uint256 amount = escrow.amount;
        uint256 sellerAmount = (amount * sellerBps) / MAX_BPS;
        uint256 buyerAmount = amount - sellerAmount;
        address seller = escrow.seller;
        address buyer = escrow.buyer;

        escrow.state = State.Resolved;

        emit DisputeResolved(escrowId, sellerAmount, buyerAmount);
        if (sellerAmount > 0) _pay(seller, sellerAmount);
        if (buyerAmount > 0) _pay(buyer, buyerAmount);
    }

    /// @notice Full details of an escrow. Reverts for unknown ids.
    function getEscrow(uint256 escrowId) external view returns (EscrowData memory) {
        if (escrowId == 0 || escrowId > escrowCount) revert InvalidEscrow(escrowId);
        return _escrows[escrowId];
    }

    function _getEscrow(uint256 escrowId) internal view returns (EscrowData storage) {
        if (escrowId == 0 || escrowId > escrowCount) revert InvalidEscrow(escrowId);
        return _escrows[escrowId];
    }

    function _pay(address to, uint256 amount) internal {
        (bool success,) = to.call{value: amount}("");
        if (!success) revert TransferFailed(to, amount);
    }
}
