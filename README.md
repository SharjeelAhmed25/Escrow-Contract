# Escrow Contract

**Technologies Used:** Solidity, Foundry (Forge), forge-std

## Project Description

A multi-escrow smart contract for trustless ETH payments between a buyer and a seller. The buyer creates an escrow by depositing ETH and naming a seller, a neutral arbiter, and a delivery deadline. The seller marks the escrow as delivered, and the buyer confirms to release the funds. If the deadline passes without delivery, the buyer can reclaim the deposit. If either party is unhappy before the funds move, they can raise a dispute, and the arbiter settles it by awarding a percentage (in basis points) of the amount to the seller and the remainder to the buyer. Many escrows can run independently in the same contract, each tracked by its own id and state.

## Key Features

- Multiple independent escrows in one contract, identified by incrementing ids starting at 1
- Six-state lifecycle: `Funded`, `Delivered`, `Released`, `Refunded`, `Disputed`, `Resolved`
- `createEscrow(seller, arbiter, duration)` payable — buyer deposits ETH, deadline is set from the duration
- Seller-only `markDelivered`, buyer-only `confirmRelease` paying the full amount to the seller
- Buyer timeout refund: `refund` after the deadline if the seller never marked delivery
- Either party can `raiseDispute` before release/refund, freezing the funds
- Arbiter-only `resolveDispute(escrowId, sellerBps)` splitting funds between seller and buyer (10,000 bps = all to seller, 0 = all back to buyer)
- Validation: zero address, zero amount, zero duration, seller ≠ buyer, and the arbiter cannot be the buyer or the seller
- Custom errors, an event for every state transition, a reentrancy guard, and checks-effects-interactions on all payouts
- Getters: `getEscrow(escrowId)` and `escrowCount`

## Project Structure

```
escrow-contract-assignment/
├── src/
│   └── Escrow.sol          # Escrow contract (multi-escrow, disputes, timeouts)
├── test/
│   └── Escrow.t.sol        # Foundry tests (18 tests)
├── script/
│   └── Deploy.s.sol        # Deployment script
├── foundry.toml
└── README.md
```

## Testing

Tested with Foundry. All 18 tests passed, covering escrow creation and party validation, delivery marking, release and refund flows (including deadline timeouts with `vm.warp`), dispute raising and arbiter split resolution (70/30, 100/0, 0/100), role-based access control, invalid state transitions, multiple independent escrows, and a reentrancy attack attempt on refund.

## How to Run

```bash
forge build
forge test -vv
```

Deploy (example, against a local Anvil node):

```bash
anvil
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
```
