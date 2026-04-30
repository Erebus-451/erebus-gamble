// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {VRFConsumerBaseV2Plus} from "@chainlink/contracts/src/v0.8/vrf/dev/VRFConsumerBaseV2Plus.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721} from "@openzeppelin/contracts/interfaces/IERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/interfaces/IERC721Receiver.sol";

/// @dev Minimal interface for funding the VRF subscription with native ETH.
interface IVRFCoordinatorFundable {
    function fundSubscriptionWithNative(uint256 subId) external payable;
}

/**
 * @title  ErebusGamble
 * @notice Provably-fair 1v1 NFT dueling backed by Chainlink VRF v2.5.
 *
 *         Flow:
 *           challenge() — challenger stakes NFT + pays VRF fee; challenger's roll is requested.
 *           accept()    — opponent stakes NFT + pays VRF fee; opponent's roll is requested.
 *           fulfillRandomWords() — called twice (once per player); resolves when both rolls land.
 *           claim()     — winner receives both NFTs from escrow.
 *           cancel()    — expired open duel; challenger's NFT returned.
 *
 *         Roll: 1–100.  Higher roll wins.  Challenger wins on tie.
 *
 *         NOTE: do NOT mark this contract as ERC-721-transfer-exempt on the
 *         Erebus token. Exemption blocks inbound NFT transfers.
 *
 *         Staking is disabled by default. Owner calls enableStake(true) to open.
 */
contract ErebusGamble is VRFConsumerBaseV2Plus, ReentrancyGuard, IERC721Receiver {

    // =========================================================================
    // Types
    // =========================================================================

    enum DuelState { Open, Active, Resolved, Claimed, Cancelled }

    struct Duel {
        address   challenger;
        address   opponent;
        uint256   challengerTokenId;
        uint256   opponentTokenId;
        uint256   challengerVrfRequestId;
        uint256   opponentVrfRequestId;
        uint256   challengerRoll;         // 0 = pending, 1-100 = rolled
        uint256   opponentRoll;           // 0 = pending, 1-100 = rolled
        uint256   createdAt;
        address   winner;
        DuelState state;
        bool      claimed;
    }

    // =========================================================================
    // Errors
    // =========================================================================

    error Unauthorized();
    error InvalidToken();
    error DuelNotOpen();
    error DuelNotResolved();
    error DuelNotActive();
    error AlreadyClaimed();
    error AlreadyLocked();
    error NotExpired();
    error Expired();
    error NotWinner();
    error SelfDuel();
    error StakingDisabled();
    error InsufficientVrfFee();

    // =========================================================================
    // Events
    // =========================================================================

    event DuelCreated(uint256 indexed duelId, address indexed challenger, uint256 challengerTokenId, uint256 challengerVrfRequestId);
    event DuelAccepted(uint256 indexed duelId, address indexed opponent, uint256 opponentTokenId, uint256 opponentVrfRequestId);
    event DuelResolved(uint256 indexed duelId, address indexed winner, uint256 challengerRoll, uint256 opponentRoll);
    event DuelClaimed(uint256 indexed duelId, address indexed winner);
    event DuelCancelled(uint256 indexed duelId, address indexed initiator);
    event StakeStatusChanged(bool enabled);
    event VrfFeeUpdated(uint256 newFee);

    // =========================================================================
    // Constants
    // =========================================================================

    uint256 public constant DUEL_EXPIRY           = 24 hours;
    uint16  public constant REQUEST_CONFIRMATIONS  = 3;
    uint32  public constant CALLBACK_GAS_LIMIT     = 200_000;
    uint32  public constant NUM_WORDS              = 1;

    // =========================================================================
    // Storage
    // =========================================================================

    IERC721 public immutable erebusNFT;
    bytes32 public immutable i_keyHash;
    uint256 public immutable i_subscriptionId;

    bool    public stakingEnabled;            // false by default — owner must call enableStake(true)
    uint256 public vrfFee = 0.001 ether;      // ETH each player must send; owner-adjustable

    uint256 private _nextDuelId;

    mapping(uint256 => Duel)    public duels;
    mapping(uint256 => uint256) public requestIdToDuelId;
    mapping(uint256 => bool)    public tokenLocked;

    uint256[] private _activeDuelIds;
    mapping(uint256 => uint256) private _activeDuelIndex;

    // =========================================================================
    // Constructor
    // =========================================================================

    constructor(
        address vrfCoordinator_,
        bytes32 keyHash_,
        uint256 subscriptionId_,
        address erebusTokenAddress_
    ) VRFConsumerBaseV2Plus(vrfCoordinator_) {
        i_keyHash        = keyHash_;
        i_subscriptionId = subscriptionId_;
        erebusNFT        = IERC721(erebusTokenAddress_);
    }

    // =========================================================================
    // Admin
    // =========================================================================

    function enableStake(bool enabled_) external {
        if (msg.sender != owner()) revert Unauthorized();
        stakingEnabled = enabled_;
        emit StakeStatusChanged(enabled_);
    }

    function setVrfFee(uint256 fee_) external {
        if (msg.sender != owner()) revert Unauthorized();
        vrfFee = fee_;
        emit VrfFeeUpdated(fee_);
    }

    // =========================================================================
    // ERC-721 receiver
    // =========================================================================

    function onERC721Received(
        address,
        address,
        uint256,
        bytes calldata
    ) external pure override returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    // =========================================================================
    // Core — challenge
    // =========================================================================

    /**
     * @notice Open a duel.  Challenger's NFT enters escrow and their VRF roll
     *         is requested immediately.  Caller must send msg.value >= vrfFee.
     */
    function challenge(uint256 tokenId_) external payable nonReentrant returns (uint256 duelId) {
        if (!stakingEnabled)                               revert StakingDisabled();
        if (msg.value < vrfFee)                            revert InsufficientVrfFee();
        if (erebusNFT.ownerOf(tokenId_) != msg.sender)     revert InvalidToken();
        if (tokenLocked[tokenId_])                         revert AlreadyLocked();

        // Forward ETH to fund the VRF subscription
        IVRFCoordinatorFundable(address(s_vrfCoordinator))
            .fundSubscriptionWithNative{value: msg.value}(i_subscriptionId);

        // Request challenger's random roll
        uint256 requestId = s_vrfCoordinator.requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash:              i_keyHash,
                subId:                i_subscriptionId,
                requestConfirmations: REQUEST_CONFIRMATIONS,
                callbackGasLimit:     CALLBACK_GAS_LIMIT,
                numWords:             NUM_WORDS,
                extraArgs:            VRFV2PlusClient._argsToBytes(
                    VRFV2PlusClient.ExtraArgsV1({ nativePayment: true })
                )
            })
        );

        duelId = _nextDuelId++;
        tokenLocked[tokenId_]        = true;
        requestIdToDuelId[requestId] = duelId;

        duels[duelId] = Duel({
            challenger:             msg.sender,
            opponent:               address(0),
            challengerTokenId:      tokenId_,
            opponentTokenId:        0,
            challengerVrfRequestId: requestId,
            opponentVrfRequestId:   0,
            challengerRoll:         0,
            opponentRoll:           0,
            createdAt:              block.timestamp,
            winner:                 address(0),
            state:                  DuelState.Open,
            claimed:                false
        });

        _trackActive(duelId);

        erebusNFT.transferFrom(msg.sender, address(this), tokenId_);

        emit DuelCreated(duelId, msg.sender, tokenId_, requestId);
    }

    // =========================================================================
    // Core — accept
    // =========================================================================

    /**
     * @notice Accept an open duel.  Opponent's NFT enters escrow and their VRF
     *         roll is requested.  Caller must send msg.value >= vrfFee.
     */
    function accept(uint256 duelId_, uint256 tokenId_) external payable nonReentrant {
        if (!stakingEnabled)                               revert StakingDisabled();
        if (msg.value < vrfFee)                            revert InsufficientVrfFee();
        Duel storage d = duels[duelId_];

        if (d.state != DuelState.Open)                     revert DuelNotOpen();
        if (block.timestamp >= d.createdAt + DUEL_EXPIRY)  revert Expired();
        if (msg.sender == d.challenger)                    revert SelfDuel();
        if (erebusNFT.ownerOf(tokenId_) != msg.sender)     revert InvalidToken();
        if (tokenLocked[tokenId_])                         revert AlreadyLocked();

        // Forward ETH to fund the VRF subscription
        IVRFCoordinatorFundable(address(s_vrfCoordinator))
            .fundSubscriptionWithNative{value: msg.value}(i_subscriptionId);

        // Request opponent's random roll
        uint256 requestId = s_vrfCoordinator.requestRandomWords(
            VRFV2PlusClient.RandomWordsRequest({
                keyHash:              i_keyHash,
                subId:                i_subscriptionId,
                requestConfirmations: REQUEST_CONFIRMATIONS,
                callbackGasLimit:     CALLBACK_GAS_LIMIT,
                numWords:             NUM_WORDS,
                extraArgs:            VRFV2PlusClient._argsToBytes(
                    VRFV2PlusClient.ExtraArgsV1({ nativePayment: true })
                )
            })
        );

        d.opponent             = msg.sender;
        d.opponentTokenId      = tokenId_;
        d.opponentVrfRequestId = requestId;
        d.state                = DuelState.Active;
        tokenLocked[tokenId_]  = true;
        requestIdToDuelId[requestId] = duelId_;

        erebusNFT.transferFrom(msg.sender, address(this), tokenId_);

        emit DuelAccepted(duelId_, msg.sender, tokenId_, requestId);
    }

    // =========================================================================
    // VRF callback — called once per player; resolves when both rolls land
    // =========================================================================

    function fulfillRandomWords(
        uint256 requestId,
        uint256[] calldata randomWords
    ) internal override {
        uint256 duelId = requestIdToDuelId[requestId];
        Duel storage d = duels[duelId];

        uint256 roll = (randomWords[0] % 100) + 1; // 1–100

        if (requestId == d.challengerVrfRequestId) {
            d.challengerRoll = roll;
        } else if (requestId == d.opponentVrfRequestId) {
            d.opponentRoll = roll;
        } else {
            return;
        }

        // Resolve once both rolls are in and duel is still active
        if (d.state == DuelState.Active && d.challengerRoll > 0 && d.opponentRoll > 0) {
            // Challenger wins on tie (benefit of initiating)
            d.winner = d.challengerRoll >= d.opponentRoll ? d.challenger : d.opponent;
            d.state  = DuelState.Resolved;
            _untrackActive(duelId);
            emit DuelResolved(duelId, d.winner, d.challengerRoll, d.opponentRoll);
        }
    }

    // =========================================================================
    // Core — claim
    // =========================================================================

    function claim(uint256 duelId_) external nonReentrant {
        Duel storage d = duels[duelId_];

        if (d.state == DuelState.Claimed)  revert AlreadyClaimed();
        if (d.state != DuelState.Resolved) revert DuelNotResolved();
        if (msg.sender != d.winner)        revert NotWinner();

        d.claimed = true;
        d.state   = DuelState.Claimed;

        tokenLocked[d.challengerTokenId] = false;
        tokenLocked[d.opponentTokenId]   = false;

        erebusNFT.transferFrom(address(this), d.winner, d.challengerTokenId);
        erebusNFT.transferFrom(address(this), d.winner, d.opponentTokenId);

        emit DuelClaimed(duelId_, d.winner);
    }

    // =========================================================================
    // Core — cancel (expired open duel)
    // =========================================================================

    function cancel(uint256 duelId_) external nonReentrant {
        Duel storage d = duels[duelId_];

        if (d.state != DuelState.Open)                    revert DuelNotOpen();
        if (block.timestamp < d.createdAt + DUEL_EXPIRY)  revert NotExpired();

        d.state = DuelState.Cancelled;
        tokenLocked[d.challengerTokenId] = false;

        _untrackActive(duelId_);

        erebusNFT.transferFrom(address(this), d.challenger, d.challengerTokenId);

        emit DuelCancelled(duelId_, msg.sender);
    }

    // =========================================================================
    // Core — emergencyCancel (owner, Active duels only)
    // =========================================================================

    function emergencyCancel(uint256 duelId_) external nonReentrant {
        if (msg.sender != owner()) revert Unauthorized();

        Duel storage d = duels[duelId_];
        if (d.state != DuelState.Active) revert DuelNotActive();

        d.state = DuelState.Cancelled;
        tokenLocked[d.challengerTokenId] = false;
        tokenLocked[d.opponentTokenId]   = false;

        _untrackActive(duelId_);

        erebusNFT.transferFrom(address(this), d.challenger, d.challengerTokenId);
        erebusNFT.transferFrom(address(this), d.opponent,   d.opponentTokenId);

        emit DuelCancelled(duelId_, msg.sender);
    }

    // =========================================================================
    // View helpers
    // =========================================================================

    function getDuel(uint256 duelId_) external view returns (Duel memory) {
        return duels[duelId_];
    }

    function activeDuelCount() external view returns (uint256) {
        return _activeDuelIds.length;
    }

    function activeDuelIds() external view returns (uint256[] memory) {
        return _activeDuelIds;
    }

    // =========================================================================
    // Internal — active-duel tracking (O(1) insert/remove)
    // =========================================================================

    function _trackActive(uint256 duelId) internal {
        _activeDuelIndex[duelId] = _activeDuelIds.length;
        _activeDuelIds.push(duelId);
    }

    function _untrackActive(uint256 duelId) internal {
        uint256 len = _activeDuelIds.length;
        if (len == 0) return;
        uint256 idx     = _activeDuelIndex[duelId];
        uint256 lastIdx = len - 1;
        if (idx != lastIdx) {
            uint256 last           = _activeDuelIds[lastIdx];
            _activeDuelIds[idx]    = last;
            _activeDuelIndex[last] = idx;
        }
        _activeDuelIds.pop();
        delete _activeDuelIndex[duelId];
    }
}
