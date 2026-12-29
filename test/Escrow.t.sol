// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Escrow} from "../src/Escrow.sol";

/// @notice Buyer contract that tries to re-enter `refund` while being paid.
contract ReentrantBuyer {
    Escrow public escrow;
    uint256 public escrowId;
    bool public attacked;

    constructor(Escrow _escrow) {
        escrow = _escrow;
    }

    function create(address seller, address arbiter, uint256 duration) external payable {
        escrowId = escrow.createEscrow{value: msg.value}(seller, arbiter, duration);
    }

    function claimRefund() external {
        escrow.refund(escrowId);
    }

    receive() external payable {
        if (!attacked) {
            attacked = true;
            try escrow.refund(escrowId) {} catch {}
        }
    }
}

contract EscrowTest is Test {
    Escrow internal escrow;

    address internal buyer = makeAddr("buyer");
    address internal seller = makeAddr("seller");
    address internal arbiter = makeAddr("arbiter");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant AMOUNT = 2 ether;
    uint256 internal constant DURATION = 7 days;

    function setUp() public {
        escrow = new Escrow();
        vm.deal(buyer, 100 ether);
        vm.deal(stranger, 100 ether);
    }

    function _create() internal returns (uint256 id) {
        vm.prank(buyer);
        id = escrow.createEscrow{value: AMOUNT}(seller, arbiter, DURATION);
    }

    function test_CreateEscrow() public {
        uint256 start = block.timestamp;
        vm.expectEmit(true, true, true, true);
        emit Escrow.EscrowCreated(1, buyer, seller, arbiter, AMOUNT, start + DURATION);
        uint256 id = _create();

        assertEq(id, 1);
        assertEq(escrow.escrowCount(), 1);
        assertEq(address(escrow).balance, AMOUNT);

        Escrow.EscrowData memory data = escrow.getEscrow(id);
        assertEq(data.buyer, buyer);
        assertEq(data.seller, seller);
        assertEq(data.arbiter, arbiter);
        assertEq(data.amount, AMOUNT);
        assertEq(data.deadline, start + DURATION);
        assertEq(uint256(data.state), uint256(Escrow.State.Funded));
    }

    function test_CreateRevertsZeroAmount() public {
        vm.prank(buyer);
        vm.expectRevert(Escrow.ZeroAmount.selector);
        escrow.createEscrow{value: 0}(seller, arbiter, DURATION);
    }

    function test_CreateRevertsInvalidParties() public {
        vm.startPrank(buyer);
        vm.expectRevert(Escrow.ZeroAddress.selector);
        escrow.createEscrow{value: AMOUNT}(address(0), arbiter, DURATION);

        vm.expectRevert(Escrow.ZeroAddress.selector);
        escrow.createEscrow{value: AMOUNT}(seller, address(0), DURATION);

        vm.expectRevert(Escrow.ZeroDuration.selector);
        escrow.createEscrow{value: AMOUNT}(seller, arbiter, 0);

        // Seller cannot be the buyer.
        vm.expectRevert(Escrow.InvalidParty.selector);
        escrow.createEscrow{value: AMOUNT}(buyer, arbiter, DURATION);

        // Arbiter must be neutral: neither buyer nor seller.
        vm.expectRevert(Escrow.InvalidParty.selector);
        escrow.createEscrow{value: AMOUNT}(seller, buyer, DURATION);

        vm.expectRevert(Escrow.InvalidParty.selector);
        escrow.createEscrow{value: AMOUNT}(seller, seller, DURATION);
        vm.stopPrank();

        assertEq(escrow.escrowCount(), 0);
    }

    function test_MarkDelivered() public {
        uint256 id = _create();

        vm.expectEmit(true, false, false, false);
        emit Escrow.Delivered(id);
        vm.prank(seller);
        escrow.markDelivered(id);

        assertEq(uint256(escrow.getEscrow(id).state), uint256(Escrow.State.Delivered));
    }

    function test_MarkDeliveredOnlySellerAndOnce() public {
        uint256 id = _create();

        vm.prank(buyer);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.markDelivered(id);

        vm.prank(arbiter);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.markDelivered(id);

        vm.prank(seller);
        escrow.markDelivered(id);

        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Delivered)
        );
        escrow.markDelivered(id);
    }

    function test_ConfirmReleasePaysSeller() public {
        uint256 id = _create();
        vm.prank(seller);
        escrow.markDelivered(id);

        uint256 sellerBefore = seller.balance;
        vm.expectEmit(true, true, false, true);
        emit Escrow.Released(id, seller, AMOUNT);
        vm.prank(buyer);
        escrow.confirmRelease(id);

        assertEq(seller.balance, sellerBefore + AMOUNT);
        assertEq(address(escrow).balance, 0);
        assertEq(uint256(escrow.getEscrow(id).state), uint256(Escrow.State.Released));
    }

    function test_ConfirmReleaseOnlyBuyer() public {
        uint256 id = _create();

        vm.prank(seller);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.confirmRelease(id);

        vm.prank(arbiter);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.confirmRelease(id);

        vm.prank(stranger);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.confirmRelease(id);
    }

    function test_RefundAfterDeadline() public {
        uint256 id = _create();
        vm.warp(block.timestamp + DURATION + 1);

        uint256 buyerBefore = buyer.balance;
        vm.expectEmit(true, true, false, true);
        emit Escrow.Refunded(id, buyer, AMOUNT);
        vm.prank(buyer);
        escrow.refund(id);

        assertEq(buyer.balance, buyerBefore + AMOUNT);
        assertEq(address(escrow).balance, 0);
        assertEq(uint256(escrow.getEscrow(id).state), uint256(Escrow.State.Refunded));
    }

    function test_RefundBeforeDeadlineReverts() public {
        uint256 id = _create();
        uint256 deadline = escrow.getEscrow(id).deadline;

        vm.warp(deadline - 1);
        vm.prank(buyer);
        vm.expectRevert(abi.encodeWithSelector(Escrow.DeadlineNotReached.selector, id, deadline));
        escrow.refund(id);

        // Seller cannot refund on the buyer's behalf either.
        vm.warp(deadline + 1);
        vm.prank(seller);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.refund(id);
    }

    function test_RefundAfterDeliveredReverts() public {
        uint256 id = _create();
        vm.prank(seller);
        escrow.markDelivered(id);

        // Even after the deadline, a delivered escrow cannot be refunded;
        // the buyer must release or dispute instead.
        vm.warp(block.timestamp + DURATION + 1);
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Delivered)
        );
        escrow.refund(id);
    }

    function test_RaiseDisputeByEitherParty() public {
        uint256 id1 = _create();
        vm.expectEmit(true, true, false, false);
        emit Escrow.DisputeRaised(id1, buyer);
        vm.prank(buyer);
        escrow.raiseDispute(id1);
        assertEq(uint256(escrow.getEscrow(id1).state), uint256(Escrow.State.Disputed));

        uint256 id2 = _create();
        vm.prank(seller);
        escrow.markDelivered(id2);
        vm.prank(seller);
        escrow.raiseDispute(id2);
        assertEq(uint256(escrow.getEscrow(id2).state), uint256(Escrow.State.Disputed));

        // A disputed escrow can no longer be released or refunded directly.
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id1, Escrow.State.Disputed)
        );
        escrow.confirmRelease(id1);
    }

    function test_RaiseDisputeUnauthorized() public {
        uint256 id = _create();

        vm.prank(arbiter);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.raiseDispute(id);

        vm.prank(stranger);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.raiseDispute(id);
    }

    function test_ResolveDisputeSplit() public {
        uint256 id = _create();
        vm.prank(buyer);
        escrow.raiseDispute(id);

        // 70% to seller, 30% back to buyer.
        uint256 sellerAmount = (AMOUNT * 7_000) / 10_000;
        uint256 buyerAmount = AMOUNT - sellerAmount;
        uint256 sellerBefore = seller.balance;
        uint256 buyerBefore = buyer.balance;

        vm.expectEmit(true, false, false, true);
        emit Escrow.DisputeResolved(id, sellerAmount, buyerAmount);
        vm.prank(arbiter);
        escrow.resolveDispute(id, 7_000);

        assertEq(seller.balance, sellerBefore + sellerAmount);
        assertEq(buyer.balance, buyerBefore + buyerAmount);
        assertEq(address(escrow).balance, 0);
        assertEq(uint256(escrow.getEscrow(id).state), uint256(Escrow.State.Resolved));
    }

    function test_ResolveDisputeFullToSellerAndFullToBuyer() public {
        uint256 id1 = _create();
        vm.prank(seller);
        escrow.raiseDispute(id1);
        uint256 sellerBefore = seller.balance;
        vm.prank(arbiter);
        escrow.resolveDispute(id1, 10_000);
        assertEq(seller.balance, sellerBefore + AMOUNT);

        uint256 id2 = _create();
        vm.prank(buyer);
        escrow.raiseDispute(id2);
        uint256 buyerBefore = buyer.balance;
        vm.prank(arbiter);
        escrow.resolveDispute(id2, 0);
        assertEq(buyer.balance, buyerBefore + AMOUNT);

        assertEq(address(escrow).balance, 0);
    }

    function test_ResolveDisputeAccessAndValidation() public {
        uint256 id = _create();

        // Cannot resolve before a dispute exists.
        vm.prank(arbiter);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Funded)
        );
        escrow.resolveDispute(id, 5_000);

        vm.prank(buyer);
        escrow.raiseDispute(id);

        // Only the arbiter resolves.
        vm.prank(buyer);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.resolveDispute(id, 5_000);

        vm.prank(seller);
        vm.expectRevert(Escrow.Unauthorized.selector);
        escrow.resolveDispute(id, 5_000);

        // Split cannot exceed 100%.
        vm.prank(arbiter);
        vm.expectRevert(abi.encodeWithSelector(Escrow.InvalidBps.selector, 10_001));
        escrow.resolveDispute(id, 10_001);
    }

    function test_FinalStatesRejectFurtherTransitions() public {
        uint256 id = _create();
        vm.prank(buyer);
        escrow.confirmRelease(id); // release straight from Funded

        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Released)
        );
        escrow.confirmRelease(id);

        vm.prank(seller);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Released)
        );
        escrow.markDelivered(id);

        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Released)
        );
        escrow.raiseDispute(id);

        vm.warp(block.timestamp + DURATION + 1);
        vm.prank(buyer);
        vm.expectRevert(
            abi.encodeWithSelector(Escrow.InvalidState.selector, id, Escrow.State.Released)
        );
        escrow.refund(id);

        // Unknown ids revert everywhere.
        vm.expectRevert(abi.encodeWithSelector(Escrow.InvalidEscrow.selector, 999));
        escrow.getEscrow(999);
        vm.expectRevert(abi.encodeWithSelector(Escrow.InvalidEscrow.selector, 0));
        escrow.getEscrow(0);
    }

    function test_MultipleEscrowsIndependent() public {
        address seller2 = makeAddr("seller2");
        vm.prank(buyer);
        uint256 id1 = escrow.createEscrow{value: 1 ether}(seller, arbiter, DURATION);
        vm.prank(stranger);
        uint256 id2 = escrow.createEscrow{value: 3 ether}(seller2, arbiter, 1 days);

        assertEq(escrow.escrowCount(), 2);
        assertEq(address(escrow).balance, 4 ether);

        // Releasing the first leaves the second untouched.
        vm.prank(buyer);
        escrow.confirmRelease(id1);
        assertEq(seller.balance, 1 ether);
        assertEq(uint256(escrow.getEscrow(id2).state), uint256(Escrow.State.Funded));
        assertEq(address(escrow).balance, 3 ether);

        // The second can still time out and refund its own buyer.
        vm.warp(block.timestamp + 1 days + 1);
        uint256 strangerBefore = stranger.balance;
        vm.prank(stranger);
        escrow.refund(id2);
        assertEq(stranger.balance, strangerBefore + 3 ether);
        assertEq(address(escrow).balance, 0);
    }

    function test_ReentrancyBlockedOnRefund() public {
        ReentrantBuyer attacker = new ReentrantBuyer(escrow);
        vm.deal(address(this), AMOUNT);
        attacker.create{value: AMOUNT}(seller, arbiter, DURATION);

        vm.warp(block.timestamp + DURATION + 1);
        attacker.claimRefund();

        assertTrue(attacker.attacked());
        // Paid exactly once despite the re-entry attempt.
        assertEq(address(attacker).balance, AMOUNT);
        assertEq(address(escrow).balance, 0);
        assertEq(
            uint256(escrow.getEscrow(attacker.escrowId()).state),
            uint256(Escrow.State.Refunded)
        );
    }
}
