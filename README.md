# ErebusGamble

Provably-fair 1v1 NFT dueling contract for [Erebus](https://github.com/ClaimyToken/erebus-labs). Two players stake their NFTs against each other. Chainlink VRF v2.5 assigns each player an independent on-chain random roll (1–100). Higher roll wins; challenger wins on tie. Winner claims both NFTs from escrow.

---

## Overview

ErebusGamble is a trustless escrow + randomness contract. Neither player nor the contract owner can influence the outcome. Both rolls are generated independently by Chainlink's Verifiable Random Function before the result is deterministic — there is no window where either party knows the outcome before the other.

**Dependencies**

- [Chainlink VRF v2.5](https://docs.chain.link/vrf/v2-5/overview) — on-chain verifiable randomness
- [OpenZeppelin ReentrancyGuard](https://docs.openzeppelin.com/contracts/5.x/api/utils#ReentrancyGuard) — re-entrancy protection on all state-mutating functions
- [OpenZeppelin IERC721Receiver](https://docs.openzeppelin.com/contracts/5.x/api/token/erc721#IERC721Receiver) — physical NFT custody
- Erebus ERC-451 token contract — the NFT collection being dueled

---

## Duel lifecycle

```
challenge()        accept()        fulfillRandomWords() x2       claim()
    │                  │                     │                       │
  Open  ──────────► Active ──────────────► Resolved ──────────► Claimed
    │
    └── cancel() after 24h expiry ──► Cancelled
```

| State | Description |
|---|---|
| `Open` | Challenger has staked their NFT and requested their VRF roll. Waiting for an opponent. |
| `Active` | Opponent has accepted and staked. Both VRF requests are in flight. |
| `Resolved` | Both rolls have landed. Winner is set. Awaiting claim. |
| `Claimed` | Winner has collected both NFTs from escrow. Terminal state. |
| `Cancelled` | Duel expired without an opponent (auto-cancel after 24h), or emergency-cancelled by owner. NFTs returned. |

---

## Two-VRF architecture

Each player funds and triggers their own independent VRF request:

- **`challenge()`** — challenger sends `vrfFee` ETH → forwarded to the VRF subscription → `requestRandomWords` called → `challengerVrfRequestId` stored
- **`accept()`** — opponent sends `vrfFee` ETH → same flow → `opponentVrfRequestId` stored

The VRF coordinator calls `fulfillRandomWords` **twice** — once per request. Each callback stores the roll for that player:

```
roll = (randomWords[0] % 100) + 1   // range: 1–100
```

Resolution fires inside `fulfillRandomWords` only when **both conditions are met**:
1. `d.state == DuelState.Active`
2. `d.challengerRoll > 0 && d.opponentRoll > 0`

This handles the natural race condition where Chainlink may fulfil the challenger's request before the opponent has accepted. In that case, `challengerRoll` is stored but the duel remains `Open`. When the opponent accepts and their VRF request later resolves, condition (1) is now `Active` and condition (2) is satisfied — the duel resolves in that second callback.

---

## VRF fee mechanics

```solidity
uint256 public vrfFee = 0.001 ether;
```

Each player must send at least `vrfFee` ETH with their transaction. This ETH is forwarded directly to the Chainlink VRF subscription via `fundSubscriptionWithNative`:

```solidity
IVRFCoordinatorFundable(address(s_vrfCoordinator))
    .fundSubscriptionWithNative{value: msg.value}(i_subscriptionId);
```

- No ETH is held by ErebusGamble — it passes through immediately.
- `nativePayment: true` is set in the VRF request so the subscription is charged in ETH, not LINK.
- The owner can adjust `vrfFee` via `setVrfFee()` to track Chainlink's native gas cost changes.
- Any excess ETH sent above `vrfFee` is also forwarded to the subscription (topped-up, not refunded).

---

## Physical custody escrow

ErebusGamble implements `IERC721Receiver` and takes physical custody of both NFTs via `transferFrom` into the contract address.

```solidity
erebusNFT.transferFrom(msg.sender, address(this), tokenId_);
```

**Important:** do NOT mark ErebusGamble as ERC-721-transfer-exempt on the Erebus token. The exemption flag blocks inbound NFT transfers — if set, `transferFrom` into the contract will revert with `RecipientIsERC721TransferExempt`. The contract must be a standard non-exempt NFT recipient.

A `tokenLocked` mapping tracks which token IDs are currently held in escrow, preventing the same NFT from being committed to two duels simultaneously.

---

## Tie-breaking

Challenger wins on a tie:

```solidity
d.winner = d.challengerRoll >= d.opponentRoll ? d.challenger : d.opponent;
```

This is the only advantage the challenger has for initiating — they also bear the gas cost of opening the duel.

---

## Roll window

Rolls are `uint256` values bounded to 1–100:

```solidity
uint256 roll = (randomWords[0] % 100) + 1;
```

The full 256-bit entropy of the VRF output is used as input to the modulo. Modulo bias is negligible — `2^256 / 100` leaves a maximum bias of ~3.2×10⁻⁷⁶, which is cryptographically insignificant.

---

## State machine constraints

| Function | Requires state | Transitions to |
|---|---|---|
| `challenge()` | — | Open |
| `accept()` | Open, not expired | Active |
| `fulfillRandomWords()` | Active (for resolution) | Resolved |
| `claim()` | Resolved | Claimed |
| `cancel()` | Open + expired (24h) | Cancelled |
| `emergencyCancel()` | Active (owner only) | Cancelled |

---

## Events

```solidity
event DuelCreated(uint256 indexed duelId, address indexed challenger, uint256 challengerTokenId, uint256 challengerVrfRequestId);
event DuelAccepted(uint256 indexed duelId, address indexed opponent,  uint256 opponentTokenId,  uint256 opponentVrfRequestId);
event DuelResolved(uint256 indexed duelId, address indexed winner,    uint256 challengerRoll,   uint256 opponentRoll);
event DuelClaimed(uint256  indexed duelId, address indexed winner);
event DuelCancelled(uint256 indexed duelId, address indexed initiator);
event StakeStatusChanged(bool enabled);
event VrfFeeUpdated(uint256 newFee);
```

---

## Storage layout

```solidity
mapping(uint256 => Duel)    public duels;              // duelId → Duel struct
mapping(uint256 => uint256) public requestIdToDuelId;  // VRF requestId → duelId
mapping(uint256 => bool)    public tokenLocked;        // tokenId → in escrow?

uint256[] private _activeDuelIds;                      // open + active duels
mapping(uint256 => uint256) private _activeDuelIndex;  // duelId → index in above array
```

Active duel tracking uses a swap-and-pop pattern for O(1) insert and removal.

---

## Duel struct

```solidity
struct Duel {
    address   challenger;
    address   opponent;
    uint256   challengerTokenId;
    uint256   opponentTokenId;
    uint256   challengerVrfRequestId;
    uint256   opponentVrfRequestId;
    uint256   challengerRoll;         // 0 = pending, 1-100 = landed
    uint256   opponentRoll;           // 0 = pending, 1-100 = landed
    uint256   createdAt;
    address   winner;
    DuelState state;
    bool      claimed;
}
```

---

## Constants

| Constant | Value | Purpose |
|---|---|---|
| `DUEL_EXPIRY` | 24 hours | Open duel auto-expires if not accepted |
| `REQUEST_CONFIRMATIONS` | 3 | Blocks before VRF fulfillment (Chainlink minimum) |
| `CALLBACK_GAS_LIMIT` | 200,000 | Gas budget for `fulfillRandomWords` callback |
| `NUM_WORDS` | 1 | One random word per VRF request (per player) |

---

## Admin functions

| Function | Access | Description |
|---|---|---|
| `enableStake(bool)` | Owner | Opens or closes dueling. Defaults to `false` — must be called after deploy. |
| `setVrfFee(uint256)` | Owner | Updates the ETH fee charged per player per duel. |
| `emergencyCancel(uint256)` | Owner | Cancels an Active duel and returns both NFTs. For VRF failures only. |

---

## Deployment

```solidity
constructor(
    address vrfCoordinator_,
    bytes32 keyHash_,
    uint256 subscriptionId_,
    address erebusTokenAddress_
)
```

**Mainnet (Ethereum)**

| Parameter | Value |
|---|---|
| VRF Coordinator | `0xd7f86b4b8cae7d942340ff628f82735b7a20893a` |
| Key Hash (500 gwei) | `0x8077df514608a09f83e4e8d300645594e5d7234665448ba83f51a50f842bd3d9` |

**Sepolia testnet**

| Parameter | Value |
|---|---|
| VRF Coordinator | `0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B` |
| Key Hash (750 gwei) | `0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae` |

**Post-deploy checklist**

1. Create a Chainlink VRF v2.5 subscription at [vrf.chain.link](https://vrf.chain.link)
2. Add ErebusGamble as a consumer on the subscription
3. Call `enableStake(true)` to open dueling

Do **not** call `setERC721TransferExempt` on the Erebus token for this contract — doing so will break inbound NFT transfers.

---

## Security considerations

- **No ETH held** — all ETH sent by players is immediately forwarded to the VRF subscription. The contract has no ETH balance to drain.
- **Reentrancy** — all state mutations complete before external calls (`transferFrom`). `ReentrancyGuard` is applied to all core functions.
- **VRF result tampering** — impossible. The Chainlink coordinator contract verifies the on-chain proof before calling `fulfillRandomWords`. The roll is derived from the verified random word.
- **Front-running** — the random word is committed before the duel is accepted. Neither player can observe the opponent's roll before deciding to accept (the challenger's roll may have already landed in the VRF callback, but it is not accessible to the opponent off-chain prior to resolution).
- **Token locking** — `tokenLocked` prevents the same NFT from entering two duels simultaneously, even if the owner transferred it to a different wallet between `challenge()` and `accept()`.

---

## License

MIT
