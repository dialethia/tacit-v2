// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TaxisWeGate} from "./TaxisWeGate.sol";
import {TaxisLocks} from "./TaxisLocks.sol";
import {TaxisSeatDraw} from "./TaxisSeatDraw.sol";
import {FeeTerms, IFeeToken} from "./FeeTerms.sol";
import {Secp256k1} from "./Secp256k1.sol";

/// @title TaxisSeatGate
/// @notice A `TaxisWeGate` whose locks each have their own makers, drawn from staked seats, and are listed only once
/// every maker has vouched for every other maker's file.
///
/// A lock here is `TaxisWeGate`'s: each maker witness-encrypts a share of the key to the lock's statement and forgets
/// it, and the key is the sum of the shares. It is stolen only if every one of its makers kept its share. What
/// differs from `TaxisWeGate` follows.
///
/// Who the makers are. Not a set named at deploy: `TaxisSeatDraw` picks them for each lock, the house's maker always and
/// up to `DRAWN` seats at random from the staked TAC seats of the seats contract (see there). The two makers this gate
/// is deployed with stand for them and can do nothing here: the draw itself, so that the class's profile names it, and
/// the account 1.
///
/// What a share must show. `TaxisWeGate` cannot tell whether a share's file opens: a file that does not leaves the lock
/// stuck, and its maker holding the one share it cannot be opened without. Here a share comes with its checked form
/// (`shareChecked`): the hash of its file and the maker's claim about it (taxis/src/checked.rs), with the hash of a
/// proof of the claim's statement. This gate checks the share's point and its proof of possession, and nothing of the
/// file or of that proof. Each of the lock's other makers checks the file and the proof, off chain, and vouches for
/// the share (`TaxisSeatDraw.vouch`). A lock is listed when every maker's share is in and every maker has vouched for
/// every other's. So a file that does not pass is listed only if every other maker of the lock vouched for it: the
/// house's among them, unless the file is its own.
///
/// A lock's seed. The draw's: nobody picks it (`TaxisSeatDraw.draw`). `TaxisWeGate`'s note on a seed whose statement
/// does not fit the encoder's words holds here with no other seed to take: no maker can put a share into such a lock,
/// and it is dropped with nobody benched.
///
/// Who a lock is for. The account its draw was asked for, and nobody else: `reserve` takes no other recipient, since
/// another's reservation would take the lock the asker's deposit paid for. It comes from that account itself, or from
/// `ZAP`, which reserves for its own caller (`NotAsker` otherwise), so nobody else names its size or its reference:
/// the first reservation stands for good. No reservation is taken for a tainted lock: one of whose makers' holders
/// is out for a kept share, in this lock or another (`Tainted`).
///
/// Pay. When the lock is reserved, the asker's deposit and half of the fee paid to reserve it go to the holders of the
/// seats its makers act for, in equal parts (`TaxisSeatDraw.claim`); the other half of the fee is burned, as in
/// `TaxisWeGate`. A listed lock that is not reserved pays them the deposit `LIST_BLOCKS` after it was listed, or
/// gives it back to the asker if the lock is tainted first (`TaxisSeatDraw.settle`).
///
/// The steward. One role, held in the draw (`TaxisSeatDraw.steward`, passed on or given up there), lowers the least fee
/// of a reservation here (`lowerFee`) and the deposit of an asking there (`lowerDeposit`). It raises neither, sets
/// neither to zero, and has no other power: no lock, coin, deposit left or fee paid is under it. A lock asked for
/// keeps the deposit it was asked with; a reservation pays the fee of its moment, never above its own `maxFee`.
/// Lowering either lowers what the makers are paid for later locks and reservations.
///
/// What this does not do. The gate verifies no file and no proof: the draw records who vouched. A maker can withhold
/// its vouches and so stop a lock from being listed: the asker has the deposit back, the makers' work is lost, and the
/// draw benches for it (see there). The files must stay retrievable for as long as the lock holds a coin: a redeemer
/// opens every one of them. Every maker that vouched has read the file, and the house's maker is one of them for every
/// lock; nothing on chain shows that a copy is still kept.
contract TaxisSeatGate is TaxisWeGate {
    TaxisSeatDraw public immutable DRAW;
    /// The one account besides a lock's asker that reserves it: `TaxisReserveZap`, which reserves for its own caller
    /// only. Zero for none.
    address public immutable ZAP;
    /// the contract that draws this gate's receipts and units (`TaxisArt`), or zero for none: see `art`
    address public immutable ART;
    /// the bytes of a checked share: its point (33) and proof of possession (64), its file's hash (32), its claim (912)
    uint256 public constant CHECKED_BYTES = 1041;
    /// the x of every share a lock of this gate was given: none is taken twice here, in the same lock or in another, so
    /// no lock of this gate rests on a share that another of its locks has (a share used on another gate, or outside
    /// one, is not seen)
    mapping(bytes32 x => bool) public shareTaken;

    /// `share` and `takeFees` are refused here: a share comes checked (`shareChecked`), and the makers are paid by the draw
    error UseChecked();
    error BadDraw();
    /// `lowerFee` is the draw's steward's alone, and only downward
    error NotSteward();
    event FeeLowered(uint256 minFee);
    /// a lock is reserved for the account its draw was asked for, by that account itself (or through `ZAP`)
    error NotAsker();
    /// one of the lock's makers' holders is out for a kept share: the lock takes no reservation
    error Tainted();

    /// Takes `TaxisWeGate`'s arguments, the draw, the zap and the art contract (either may be zero for none: neither
    /// is checked here, the deploy script checks their code). It reverts on a `version` that is not kind 2 (`BadVersion`), on
    /// makers other than the draw and the account 1, in that order (`BadMakers`: neither can send a share, and the
    /// draw's address is then part of `PROFILE`), and on a draw that is not this gate's or does not pay in the fee
    /// token (`BadDraw`).
    constructor(
        bytes32 genesis,
        TaxisLocks locks_,
        TaxisSeatDraw draw_,
        uint64[] memory sizes_,
        address[] memory makers_,
        uint256 gateVkey_,
        uint64[9] memory words,
        uint256 perDay_,
        uint256 mintWait_,
        uint256 mintConfirmations_,
        FeeTerms memory fees,
        Version memory version,
        address zap_,
        address art_
    )
        TaxisWeGate(
            genesis, locks_, sizes_, makers_, gateVkey_, words, perDay_, mintWait_, mintConfirmations_, fees, version
        )
    {
        if (version.kind != KIND_BURN_VERSIONED) revert BadVersion();
        if (makers_.length != 2 || makers_[0] != address(draw_) || makers_[1] != address(1)) revert BadMakers();
        if (draw_.GATE() != address(this) || address(draw_.TOKEN()) != fees.token) revert BadDraw();
        DRAW = draw_;
        ZAP = zap_;
        ART = art_;
    }

    /// Lower the least fee of a reservation. The steward only (`TaxisSeatDraw.steward`); not to zero, and never up.
    function lowerFee(uint256 to) external {
        if (msg.sender != DRAW.steward()) revert NotSteward();
        if (to == 0 || to >= minFee) revert BadFee();
        minFee = to;
        emit FeeLowered(to);
    }

    /// whether the draw holds the lock to be tainted: the vault then refuses its receipt (`TaxisVault.deposit`); one
    /// it already holds stays
    function taintedSeed(bytes32 seed) public view override returns (bool) {
        return DRAW.tainted(seed);
    }

    /// the art contract `TaxisLock.tokenURI` and `TaxisVault.uri` read their pictures from: `ART`
    function art() public view override returns (address) {
        return ART;
    }

    /// the class's extra commitment: that its locks are made by drawn seats and listed on their vouches
    function _profileExtra() internal pure override returns (bytes32) {
        return keccak256("tacit-txbtc/seat/profile/v1");
    }

    /// Put your checked share into the lock with this seed, once, as one of its makers. `checked` is
    /// `taxis::checked::Checked` (`CHECKED_BYTES`): the share's compressed point, its BIP-340 proof of possession over
    /// sha256("tacit-taxis/share/v2" ‖ header(seed) ‖ sender (20 bytes) ‖ point), as in `TaxisWeGate.share`, then the
    /// sha256 of the file and the claim. `proofHash` is the sha256 of the proof of the claim's statement, the 512 bytes
    /// of a Groth16 proof as the maker keeps them: the proof is not sent and nothing here verifies it. `uri` says where
    /// the file, the checked share and the proof are kept. The gate checks the point and the proof of possession, and
    /// that no other share of any of this gate's locks has the same x; it holds `proofHash` to nothing. The draw
    /// records the keccak256 of `checked` followed by `proofHash` (`noteOf`), which the other makers' vouches name:
    /// each of them makes the note from the checked share and the proof it checked, and the draw refuses a vouch
    /// whose note is another (`TaxisSeatDraw.vouch`, `BadVouch`).
    function shareChecked(bytes32 seed, bytes calldata checked, bytes32 proofHash, string calldata uri) external {
        if (exposed[msg.sender]) revert Exposed();
        if (checked.length != CHECKED_BYTES || (checked[0] != 0x02 && checked[0] != 0x03)) revert BadShare();
        uint256 x = uint256(bytes32(checked[1:33]));
        // on the curve, and its maker knows its scalar
        Secp256k1.lift(x, checked[0] == 0x03);
        bytes32 challenge = sha256(abi.encodePacked("tacit-taxis/share/v2", header(seed), msg.sender, checked[:33]));
        if (!Secp256k1.verify(x, challenge, checked[33:97])) revert BadShare();
        // reverts unless the sender is one of the seed's makers, its shares are still taken and this is its first
        (uint256 slot,) = DRAW.put(seed, msg.sender, keccak256(abi.encodePacked(checked, proofHash)));
        if (shareTaken[bytes32(x)]) revert DuplicateShare();
        shareTaken[bytes32(x)] = true;
        shares[seed][slot] = Share(bytes32(x), uint8(checked[0]));
        ++shareCount[seed];
        emit Shared(seed, msg.sender, bytes32(x), uint8(checked[0]), uri);
    }

    /// List a drawn lock that is complete and not tainted, under the taproot key its shares add up to. Anyone may, at
    /// any time before it is dropped.
    function list(bytes32 seed, bytes32 outputKey) external override {
        if (outputKeyOf[seed] != 0) revert SeedListed();
        // reverts unless the lock is drawn, every share and every vouch is in, and it is not tainted
        uint256 n = DRAW.finish(seed);
        Share storage first = shares[seed][0];
        uint256 x = uint256(first.x);
        uint256 y = Secp256k1.lift(x, first.prefix == 3);
        bool inf;
        for (uint256 i = 1; i < n; ++i) {
            Share storage s = shares[seed][i];
            uint256 sx = uint256(s.x);
            (x, y, inf) = Secp256k1.addAny(x, y, inf, sx, Secp256k1.lift(sx, s.prefix == 3));
        }
        // a sum at infinity is no key
        if (inf) revert Secp256k1.BadPoint();
        if (!Secp256k1.isTweak(x, uint256(outputKey))) revert NotTheKey();
        _record(seed, outputKey);
    }

    /// Half of a reservation's price to the lock's makers through the draw, in equal parts, and the rest (with what
    /// does not divide) burned. The reservation `reserve` has just recorded must be for the account the lock's draw
    /// was asked for, and must come from that account itself, or from `ZAP` (which reserves for its own caller):
    /// `NotAsker` otherwise. A reservation is made once and for good, so nobody else chooses its size or its reference,
    /// or spends it. And the lock must not be tainted (`Tainted`). The draw credits the makers' parts, and with them
    /// the asker's deposit if it still holds it (`TaxisSeatDraw.credit`).
    function _splitFee(bytes32 outputKey, IFeeToken t, uint256 price) internal override {
        bytes32 seed = seedOf[outputKey];
        Reservation storage r = reservationOf[outputKey];
        if (r.to != DRAW.askerOf(seed) || (msg.sender != r.to && msg.sender != ZAP)) revert NotAsker();
        if (DRAW.tainted(seed)) revert Tainted();
        uint256 n = DRAW.countOf(seed);
        uint256 each = price / 2 / n;
        uint256 all = each * n;
        if (each != 0) {
            if (!t.transferFrom(msg.sender, address(DRAW), all)) revert TokenFailed();
        }
        DRAW.credit(seed, each);
        if (!t.transferFrom(msg.sender, BURN, price - all)) revert TokenFailed();
    }

    /// `TaxisWeGate.expose` for a lock's own makers: the maker of the share in `slot` is shown to still hold it. It
    /// shares into no further lock, and its seat's holder is out of every draw from the next epoch, with whatever
    /// maker; every lock that holder is a member of is tainted at once (`TaxisSeatDraw.tainted`); the seed is never
    /// listed, and a lock already listed and not reserved is reserved for `BURN`.
    function expose(bytes32 seed, uint256 slot, bytes calldata proof) external override {
        if (redeemKeyOf[seed] != 0) revert AlreadyRedeemed();
        Share storage s = shares[seed][slot];
        if (s.prefix == 0) revert Incomplete();
        bytes32 m =
            sha256(abi.encodePacked("tacit-taxis/exposed/v1", block.chainid, address(this), seed, uint8(slot), msg.sender));
        if (!Secp256k1.verify(uint256(s.x), m, proof)) revert BadShare();
        address maker = DRAW.exposed(seed, slot);
        exposed[maker] = true;
        seedExposed[seed] = true;
        bytes32 key = outputKeyOf[seed];
        if (key != 0 && reservationOf[key].to == address(0)) reservationOf[key].to = BURN;
        emit ShareExposed(seed, maker, msg.sender);
    }

    /// a share comes checked here: see `shareChecked`
    function share(bytes32, bytes calldata, bytes calldata, string calldata, bytes32) external pure override {
        revert UseChecked();
    }

    /// the makers named at deploy stand for the drawn ones: a lock's makers are paid by the draw
    function takeFees(address) external pure override {
        revert UseChecked();
    }
}
