// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TaxisLocks, IBitcoinHeaderRelay} from "./TaxisLocks.sol";
import {Secp256k1} from "./Secp256k1.sol";
import {FeeTerms, IFeeToken} from "./FeeTerms.sol";
import {TaxisGate} from "taxis-vault/TaxisGate.sol";
import {TaxisLock} from "taxis-vault/TaxisLock.sol";

/// @title TaxisWeGate
/// @notice Taxis locks as a class of the NFT vault. A fixed set of makers, named at deploy, each put a share into a
/// lock; once every one has, anyone lists it, and the gate reserves it on its locks contract, so that only the gate can
/// show a payment to it. A listed lock is reserved for one recipient (`reserve`) before any Bitcoin is sent to it, and
/// then paid. The payment is shown by anyone (`deposit`), and after a wait and further confirmations anyone has it
/// issued (`finalize`): one lock NFT (`TaxisLock`, one per Bitcoin outpoint, of the satoshis paid) of this gate's class, once
/// for the lock, to the recipient it was reserved for. A kind 1 NFT is opened through `redeem`, which `TaxisGate`
/// carries, and a kind 2 NFT through `redeemCommit`: its owner names the Bitcoin key the lock is to be opened for (for
/// kind 1 the owner also signs with that key, BIP-340), and the NFT is burned. The vault takes the NFTs of the class and
/// issues ERC-1155 units against them, one to a satoshi, which wrap into the class's ERC-20. See
/// taxis/DESIGN-open-listing.md and taxis/DESIGN-gate.md.
///
/// What the gate checks before it lists a lock:
/// - every share is for this gate's own statement: the header is built here from the encoder words fixed at deploy, the
///   lock's seed and SP1's five public inputs for `gateVkey` over `gateDigest(seed)` (taxis/STATEMENT-v2.md: BLS12-381),
///   which names this chain, this gate and the seed, with the proof nonce that file derives from the header;
/// - every share carries a BIP-340 proof of possession over that header, the maker that sends it and its point, so no
///   maker can cancel another, nor send another's share as its own; no two shares of a seed have the same x;
/// - every maker put in a share, and the shares' points add up to the lock's taproot key (no script tree);
/// - the seed was never listed, and the key was never reserved.
///
/// The encoder's words are fixed at deploy, the same for every lock, and the first of them, the unknown count of the
/// statement's encoding, is not a constant of the statement: the encoder sizes some of its equations from the values of
/// the public inputs, which carry the seed's gate digest and proof nonce. A seed whose statement encodes to another size
/// than the words (or chunks its remainder differently, `words[5]`) has a header this gate does not build, so its shares
/// are refused (`BadShare`) and it is never listed. The words are exactly the size of the statements the makers produce,
/// with no margin. A maker tool must therefore check a seed against this gate's `header(seed)` before it encrypts
/// (`taxis share --pool-header`, `v2statement` with the header), and take another seed when it does not fit.
///
/// How a payment becomes a lock NFT:
/// 1. `reserve` names the lock's recipient: an account and a 32-byte reference (zero for a payment without one). The
///    caller, who in this contract need not be the recipient (a gate built on it may narrow that: `TaxisSeatGate` takes
///    a reservation only for the account the lock was asked for, from that account or its `ZAP`), pays `fee()` in
///    `feeToken`, up to the `maxFee` it names, and it is not returned: half is split equally between the makers (who
///    take theirs with `takeFees`), the rest goes to `BURN`. The fee rises with each reservation and halves over
///    `feeDoubling` without any. A reservation is made once, never lapses and cannot be changed. The fee token and the
///    terms of the fee are set at deploy: this gate has no owner and no admin, and nothing in it changes them (a gate
///    built on it may let one role lower the least fee, never raise it: `TaxisSeatGate.lowerFee`). The
///    recipient is never zero, this gate, its locks contract, its NFT contract or its vault, which could not take the
///    NFT.
/// 2. `deposit` shows a payment whose OP_RETURN names that account and that reference, once it is deep enough and waited
///    for by the rules of `TaxisLocks` (`CONFIRMATIONS`, `DELAY`), while the lock has issued nothing. This issues
///    nothing and is not rate limited.
/// 3. `finalize`, no sooner than `MINT_WAIT` after that, checks that the payment's block has been on the relay's chain
///    without interruption since it was shown and has `MINT_CONFIRMATIONS` blocks on it, and issues the NFT, within the
///    day's cap. If the block's time on the relay's chain was interrupted, the payment cannot issue from this showing:
///    anyone releases it (`expire`), and it can then be shown again. A recipient that is a contract takes the NFT
///    through `onERC721Received`: one that refuses it leaves the payment shown and unissued until it accepts.
/// 4. `redeem` (kind 1) or `redeemCommit` (kind 2), at any time after the lock has issued, by the NFT's owner: not while
///    the NFT is in the vault, which owns it then. A lock issues once, so nothing that is shown or left unshown changes
///    what its redeem takes.
///
/// Rules for depositors:
/// - Reserve first, and pay only once the reservation is in a finalized Ethereum block and `reservationOf(outputKey)` is
///   your account, size and reference. A coin sent to a lock that is not reserved for its payment's recipient can end up
///   with whoever redeems the lock.
/// - Pay the lock exactly the reserved size in satoshis (one of `sizes`, named when the lock was reserved: `size`, the
///   largest, unless another was named), in one output, and in the same transaction add one OP_RETURN output:
///   `6a`, a push of 42 bytes, `TXMINT`, the 16 bytes of `locks.mintDomain()` (this chain and this gate), and the 20
///   bytes of the reserved account (a push of 74 bytes carries 32 more, the reserved reference).
/// - One payment to a lock. To raise the fee or retry, replace the transaction (spend the same coin), so that at most
///   one can confirm. Once the lock has issued, any further coin on it goes to whoever redeems it. To pay again,
///   reserve another lock.
/// - The lock's key is named for a redeemer only after its NFT was issued to the reserved recipient. If another payment
///   naming the same account and reference issues first, that NFT is the recipient's, in place of the one their own
///   payment would have issued.
/// - Showing carries the header of the payment's block and of the `locks.CONFIRMATIONS()` blocks on it, however old
///   the payment is. `finalize` carries none.
/// - Anyone may show or finalize anyone's payment: it issues to the account its transaction names, whoever sends it.
/// - At most `perDay` payments issue in any 24 hours, each one of `sizes` and none above `size`, the largest, so at
///   most `perDay * size` satoshis issue in a day, whatever a branch of the relay shows. It does not apply to showing.
/// - A reservation names its size, and a payment of any other amount issues nothing, whoever sends it: its coin stays
///   in the lock for whoever redeems it. The first payment finalized that names a lock's reservation issues it: a
///   payment by somebody else of the reserved size issues the lock to you, and a later payment of yours to that lock
///   issues nothing (the lock's key spends every output paid to it, so whoever redeems the lock takes it). Never put
///   in the vault the NFT of a lock that holds more than the NFT's `sats`: whoever takes it out redeems all of it.
///
/// There are no dates: listing, reserving, showing, issuing and redeeming stay open for as long as the contract exists,
/// through every fork of Ethereum. Nothing here reads which fork the chain is on. The gate program follows the chain
/// across a later fork that keeps what it reads (`taxis/DESIGN-gate.md` section 5 lists it): the sync committee's
/// signature, the beacon block header, the Gloas light-client header and its proof paths, the first four fields of the
/// execution header, and the account and storage tries. A fork that changes one of those is announced months ahead, and
/// before it a holder redeems and moves to the next generation's gate: a lock redeemed after such a fork cannot be
/// opened, and this contract cannot tell, so the wallet stops redeeming and issuing ahead of it.
///
/// `redeem` records a key, at the mapping in slot 7 (`redeemKeyOf`) that the gate program reads, and does no more: it
/// moves no Bitcoin, and opening the lock for that key is the gate program's work, off chain. Before redeeming a lock,
/// check on Bitcoin that its payments are there and nothing was spent from it.
///
/// Two kinds of lock (taxis/STATEMENT-v2.md), one to a gate, named at deploy by `Version`:
/// - kind 1: the redeemer's key is a BIP-340 key and the NFT is redeemed with `redeem`, which checks the owner's
///   signature, so a mistyped key reverts. The statement carries the chain, this gate and the seed.
/// - kind 2: the lock names a version of what it rests on (`LOCK_VERSION`) and the time from which it is at risk
///   (`HORIZON`, unix seconds), both in the statement it is encrypted under, so a lock describes itself and a maker's tool
///   can refuse a seed whose version or horizon it does not accept. The gate enforces neither: a late redeemer must still
///   be able to open, and refusing would strand coins and protect no one. The redeemer's key is a hash
///   (`sha256("tacit-taxis/redeem/v2" ‖ S ‖ r)`), recorded as 32 bytes the gate does not look into, with `redeemCommit`. A
///   hash has no signature to check, so a mistyped key is not caught here: the wallet derives it from its own secret, and
///   shows it before it sends. Each kind refuses the other's redeem (`WrongKind`), since a key recorded by the wrong one
///   could never open its lock. The kind, version and horizon are in the class: another one is another class.
///
/// What holders trust:
/// - The makers. A lock's key is the sum of its shares' scalars, so it is safe if any one maker forgot its share. Every
///   maker's ciphertext must also open, and nothing here can check that: a share's proof shows its maker knows the
///   scalar, never that the file at `uri` encrypts it (or exists, or is made of valid group elements). A maker whose
///   file does not open leaves the lock's coins stuck, and holds the one scalar the lock cannot be opened without: a
///   redeemer who redeemed that lock can be asked a price for it, up to the lock's whole coin, and cannot undo the
///   redeem. It is no theft (that maker alone cannot spend the lock either), but it is a hold-up. Redeem a lock whose
///   every file somebody you trust has read, and posted somewhere that outlasts its maker; the risk is bounded by what
///   the lock holds for each lock redeemed (its payment, `size` at most, and any other coin sent to it).
/// - The gate program named by `gateVkey`: it must open a lock only for the key its redeem named, and only to a proof
///   signed by that key (for kind 2, to a proof of the secret that hashes to it).
/// - The header relay: a payment issues only if its block was on the relay's chain when shown, with
///   `locks.CONFIRMATIONS()` blocks on it, the last of them there for `locks.DELAY()` Ethereum blocks, and then stayed
///   there without interruption for at least `MINT_WAIT`, with `MINT_CONFIRMATIONS` blocks on it by then. The relay
///   records the interruptions itself (`canonicalSince`); they happen when anybody gives it Bitcoin's heavier chain. A
///   deposit cap, `perDay`, bounds what a made-up branch that passes both issues: `perDay * size` satoshis in 24 hours,
///   since no payment is of more than `size`.
/// - The encryption and the Groth16 key behind its statement: the verifying key sealed by the BLS12-381
///   ceremony `tacit-bls-phase2-wrap` (`tools/bridge/ceremony/groth16_vk.bin`, sha256 bee87987...d850, see
///   taxis/STATEMENT-v2.md), which `taxis share --vk-bin` encrypts to. The header this gate builds pins the statement and
///   not the key, so nothing here can tell which key a maker's file was encrypted to: a file made for a test key
///   (`taxis share --dev-key`) opens for whoever made that key, and nothing here can show that one was not used. That
///   adds to the trust in the makers above.
contract TaxisWeGate is TaxisGate {
    /// the most makers a gate takes; listing adds one point per maker
    uint256 public constant MAX_MAKERS = 16;
    /// SP1's vk root for its circuit version v6.1.0 (as in contracts/src/TacProvenOracle.sol), the fourth public input
    uint256 public constant VK_ROOT = 0x002f850ee998974d6cc00e50cd0814b098c05bfade466d28573240d057f25352;
    /// BLS12-381's scalar field, in which every public input of the statement is an element
    uint256 private constant FR = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001;
    bytes32 private constant DIGEST_MASK = bytes32((uint256(1) << 253) - 1);
    /// SP1's field, which each proof-nonce word is reduced into
    uint256 private constant KOALABEAR = 2 ** 31 - 2 ** 24 + 1;
    /// the statement kind "an Ethereum pool's burn" (taxis/DESIGN-gate.md): the kind of every lock a kind 1 gate lists
    uint32 public constant KIND_BURN_PLAIN = 1;
    /// the statement kind "an Ethereum pool's burn, for a versioned lock redeemed by a hash key": a kind 2 gate's. Its
    /// statement carries the lock version and the horizon. A lock's statement names its kind and the gate program
    /// reads it: it cannot change once a lock is made
    uint32 public constant KIND_BURN_VERSIONED = 2;
    /// the longest `MINT_WAIT` and the most `MINT_CONFIRMATIONS` a gate takes
    uint256 public constant MAX_MINT_WAIT = 7 days;
    uint256 public constant MAX_MINT_CONFIRMATIONS = 432;
    /// the least `MINT_WAIT` and `MINT_CONFIRMATIONS` that a deploy on Ethereum takes
    uint256 public constant MAINNET_MIN_MINT_WAIT = 1 hours;
    uint256 public constant MAINNET_MIN_MINT_CONFIRMATIONS = 12;
    /// where the burned part of a fee goes. TAC has no burn a holder can call; nobody holds this address's key
    address public constant BURN = 0x000000000000000000000000000000000000dEaD;
    /// the most doublings the fee carries
    uint256 public constant MAX_DOUBLINGS = 100;

    /// which kind of lock this gate lists: for kind 1 both of the others are zero, for kind 2 neither is
    struct Version {
        uint32 kind;
        uint16 lockVersion;
        uint64 horizon;
    }

    /// the statement kind of every lock of this gate, and for kind 2 the version and the horizon its statement names
    uint32 public immutable KIND;
    uint16 public immutable LOCK_VERSION;
    uint64 public immutable HORIZON;
    TaxisLocks public immutable locks;
    /// the most a payment to a lock carries: the largest of `sizes`
    uint64 public immutable size;
    /// The satoshis a payment to a lock may carry, largest first: a payment of exactly one of them issues an NFT for
    /// that many. Written by the constructor and by nothing else.
    uint64[] public sizes;
    /// the most sizes a gate has
    uint256 public constant MAX_SIZES = 8;
    /// the SP1 program that opens a lock for a redeem; the first public input of every lock's statement
    uint256 public immutable gateVkey;
    /// the most deposits that issue in any 24 hours
    uint256 public immutable perDay;
    /// seconds between a payment being shown and the earliest it can be finalized
    uint256 public immutable MINT_WAIT;
    /// blocks that must sit on a payment's block, on the relay's chain, when it is finalized
    uint256 public immutable MINT_CONFIRMATIONS;
    /// the token reservations are paid in, and the terms of the fee (see `fee`): set at deploy. Nothing here changes
    /// them; a gate built on this one may lower `minFee` (`TaxisSeatGate.lowerFee`), and nothing raises it
    IFeeToken public immutable feeToken;
    uint256 public minFee;
    uint256 public immutable feeDoubling;
    uint256 public immutable feeStep;
    /// the commitment `classOf` takes: the statement kind with its lock version and horizon, the gate program and its vk
    /// root, the encoder's words, the sizes, the makers, the locks contract with its relay and waits, this gate's waits
    /// and cap, every fee term as deployed, and what a gate built on this one adds (`_profileExtra`)
    bytes32 public immutable PROFILE;
    /// the vault's class of every NFT this gate issues: `classOf(PROFILE)`
    uint256 public immutable CLASS;

    /// "TXLOCK01" and the encoder's nine words, little-endian, as `file::write_header` writes them
    bytes public headerPrefix;
    address[] public makers;
    /// a maker's place in `makers`, plus one
    mapping(address => uint256) public makerSlot;

    struct Share {
        bytes32 x;
        uint8 prefix; // 2 or 3, as in a compressed point; zero before the maker shares
    }

    /// each maker's share of a seed, by the maker's index in `makers`
    mapping(bytes32 seed => mapping(uint256 slot => Share)) public shares;
    /// how many makers have put in a share of a seed
    mapping(bytes32 seed => uint256) public shareCount;
    /// the lock listed for a seed, and back
    mapping(bytes32 seed => bytes32) public outputKeyOf;
    mapping(bytes32 outputKey => bytes32) public seedOf;
    /// the NFT issued for each lock: zero, or its id once its payment issued. The key a lock's redeem named is
    /// `redeemKeyOf`, by seed, the one slot the gate program reads (taxis/DESIGN-gate.md §2): it is `TaxisGate`'s, at
    /// slot 7, and a test pins that.
    mapping(bytes32 outputKey => uint256) public nftOf;
    /// when each of the last `perDay` deposits was made, by deposit number modulo `perDay`; the deposit that comes
    /// `perDay` places after one may issue only a day after it
    mapping(uint256 place => uint256) public depositTime;
    /// deposits issued
    uint256 public depositCount;

    /// what a payment shown here issued, by `TaxisLocks.show`'s payment id: who to, how many satoshis, and the
    /// reference its OP_RETURN carried (zero if none)
    struct Payment {
        address to;
        uint64 sats;
        bytes32 ref;
    }

    /// written when the payment issues, and not before
    mapping(bytes32 paymentId => Payment) public paymentOf;

    /// a payment that was shown and has neither issued nor expired
    struct Pending {
        address to;
        uint48 shownAt; // timestamp
        uint64 height; // of the payment's block
        uint64 since; // the relay's `canonicalSince` of the payment's block, as it was when the payment was shown
        uint32 vout; // of the output that pays the lock
        uint64 sats; // what that output pays: one of `sizes`
        bytes32 outputKey;
        bytes32 blockHash; // the payment's block, internal byte order
        bytes32 ref;
        bytes32 txid; // the payment's, internal byte order: the NFT is named for this and `vout`
    }

    mapping(bytes32 paymentId => Pending) public pendingOf;

    /// who a lock is reserved for: the account and the reference its payment must name, and the size it must be of
    /// (zero only for a lock closed by `expose`, which no payment matches)
    struct Reservation {
        address to;
        uint64 sats;
        bytes32 ref;
    }

    mapping(bytes32 outputKey => Reservation) public reservationOf;
    /// the fee's heat in seconds as of `heatAt`; it falls by one each second, to zero
    uint192 public heat;
    uint64 public heatAt;
    /// by token (only `feeToken` ever has any): the fees credited to each maker since deploy (every maker shares in
    /// every lock), and what each has taken
    mapping(address token => uint256) public feePerMaker;
    mapping(address token => mapping(address maker => uint256)) public feesTaken;
    /// locks listed
    uint256 public listedCount;
    /// makers shown by `expose` to still hold a share: they share into no further lock
    mapping(address maker => bool) public exposed;
    /// seeds with a share shown by `expose`: an exposed seed is never listed
    mapping(bytes32 seed => bool) public seedExposed;

    /// whether a share of the lock was shown to be kept: the vault then refuses its receipt (`TaxisVault.deposit`);
    /// one it already holds stays
    function taintedSeed(bytes32 seed) public view virtual override returns (bool) {
        return seedExposed[seed];
    }

    /// `by` reserved the lock `outputKey` for `to` and `ref` and a payment of `sats`, and paid `fee` in `feeToken`
    event Reserved(bytes32 indexed outputKey, address indexed to, bytes32 ref, address indexed by, uint256 fee, uint64 sats);
    /// `maker` took `amount` of the fees paid in `token`
    event FeesTaken(address indexed token, address indexed maker, uint256 amount);
    /// a share of `seed` made by `maker` was shown to be still held, by `by`: that maker shares into no further lock
    event ShareExposed(bytes32 indexed seed, address indexed maker, address indexed by);

    /// `maker` put in its share of `seed`: the point's x and prefix, and where the ciphertext is
    event Shared(bytes32 indexed seed, address indexed maker, bytes32 x, uint8 prefix, string uri);
    /// the lock of `seed` was listed under `outputKey`
    event Listed(bytes32 indexed outputKey, bytes32 indexed seed);
    /// a payment of `sats` to the lock `outputKey` was shown, in the block `blockHash` at `height`, and awaits `finalize`
    event Shown(bytes32 indexed outputKey, address indexed to, bytes32 paymentId, bytes32 blockHash, uint256 height, uint64 sats);
    /// a shown payment was released, to be shown again
    event Expired(bytes32 indexed outputKey, bytes32 indexed paymentId);
    /// a payment issued its NFT, whose id is `nft`
    event Deposited(bytes32 indexed outputKey, address indexed to, bytes32 paymentId, uint64 sats, bytes32 ref, uint256 nft);

    /// the caller is not one of the makers
    error NotMaker();
    /// this maker already put in its share of the seed
    error AlreadyShared();
    /// another share of the seed has the same x
    error DuplicateShare();
    /// the share's point is not 33 bytes under a 02 or 03 prefix, or its proof of possession does not verify (an x with no
    /// curve point reverts `Secp256k1.NotOnCurve`); in `expose`, the signature by the share's key does not verify
    error BadShare();
    /// not every maker has put in a share of the seed; in `expose`, the slot holds no share of the seed
    error Incomplete();
    /// the seed is already listed
    error SeedListed();
    /// the output key is not the key the seed's shares add up to (an output key with no curve point at its x reverts
    /// `Secp256k1.NotOnCurve`)
    error NotTheKey();
    /// the lock is not listed here
    error NotListed();
    /// the size named for a reservation is not one of `sizes`, or the payment's output is not exactly the reserved size
    /// in satoshis
    error WrongAmount();
    /// the recipient is zero, or an account that could not take the NFT
    error BadRecipient();
    /// a wait or a count of confirmations above its maximum, or below the least a deploy on Ethereum takes
    error BadWait();
    /// no payment with this id is shown and awaiting `finalize`
    error NotPending();
    /// the payment's block is not on the relay's chain, or left it after the payment was shown
    error Interrupted();
    /// fewer than `MINT_CONFIRMATIONS` blocks sit on the payment's block
    error Shallow();
    /// the payment's block has not left the relay's chain since it was shown
    error StillValid();
    /// no size, a zero size, gate key, daily cap or count of confirmations at deploy, a zero seed, or no fees to take
    error Zero();
    /// a size above 21 million bitcoin in sats (2_100_000_000_000_000): the NFT contract (`TaxisLock.issue`) refuses a lock of
    /// more, so a payment of that size could be shown and never issued. Also more than `MAX_SIZES` sizes, or sizes that do not fall
    /// from each one to the next
    error BadSize();
    /// the gate key is not an element of BLS12-381's scalar field
    error BadGate();
    /// one of the encoder's words is zero
    error BadWords();
    /// fewer than two makers, more than `MAX_MAKERS`, a zero maker or a repeated one
    error BadMakers();
    /// the locks contract is not reserved to this gate, or reads another kind of output than the gate lists
    error BadLocks();
    /// `perDay` payments have issued within the last 24 hours
    error Capped();
    /// the lock was redeemed: its seed has a key recorded
    error AlreadyRedeemed();
    /// the maker, or the seed, was shown by `expose` to have a share still held
    error Exposed();
    /// `MINT_WAIT` has not passed since the payment was shown, or the relay dates its tip to a block still to come (a
    /// quarantine has not ended)
    error TooSoon();
    /// the lock is already reserved
    error AlreadyReserved();
    /// the lock is not reserved
    error NotReserved();
    /// the payment names another account or reference than the lock's reservation
    error NotTheReservation();
    /// a fee term is zero, or the fee token has no code
    error BadFee();
    /// the fee is above the `maxFee` the caller names
    error FeeAboveMax();
    /// the fee token refused a transfer
    error TokenFailed();
    /// the token the caller names is not `feeToken`
    error WrongFeeToken();
    /// the lock has issued its NFT already
    error AlreadyMinted();
    /// the payment's transaction and output are not the outpoint the locks contract took it under
    error BadOutpoint();
    /// the NFT issued has an id other than the payment's outpoint's
    error BadNft();
    /// the call is for the other kind of lock: `redeem` on kind 2, `redeemCommit` on kind 1
    error WrongKind();
    /// the kind is not 1 or 2, or its lock version and horizon do not suit it
    error BadVersion();

    /// Deploys the gate and, through `TaxisGate`, its NFT contract and vault. Everything given here is fixed for good:
    /// it is stored as an immutable or committed in `PROFILE`, and the gate has no setter. The constructor reverts on a
    /// zero `genesis` (`NoGenesis`); no size, or a zero size, `gateVkey_`, `perDay_` or `mintConfirmations_` (`Zero`); a size above 21 million bitcoin, more than `MAX_SIZES` of them, or sizes not strictly falling (`BadSize`); a `version`
    /// that is not kind 1 with no lock version and no horizon, or kind 2 with both (`BadVersion`); a fee token without
    /// code or a zero fee term (`BadFee`); a wait or a count of confirmations above its maximum, or below the least on
    /// Ethereum mainnet (`BadWait`); a `gateVkey_` that is not below BLS12-381's scalar field (`BadGate`); a zero encoder
    /// word (`BadWords`); a locks contract that is not reserved to this gate or reads another kind of output
    /// (`BadLocks`); and fewer than two makers, more than `MAX_MAKERS`, a zero maker or a repeated one (`BadMakers`).
    /// Nothing else about `locks_` is checked here: its relay, confirmations and delay are the ones it was deployed
    /// with (it enforces its own least values on Ethereum mainnet), and `PROFILE` commits to them.
    constructor(
        bytes32 genesis,
        TaxisLocks locks_,
        uint64[] memory sizes_,
        address[] memory makers_,
        uint256 gateVkey_,
        uint64[9] memory words,
        uint256 perDay_,
        uint256 mintWait_,
        uint256 mintConfirmations_,
        FeeTerms memory fees,
        Version memory version
    ) TaxisGate(genesis) {
        uint256 kinds = sizes_.length;
        if (kinds == 0 || gateVkey_ == 0 || perDay_ == 0 || mintConfirmations_ == 0) revert Zero();
        // largest first and strictly falling, so no size is there twice and only the last can be zero
        if (kinds > MAX_SIZES || sizes_[0] > 2_100_000_000_000_000) revert BadSize();
        for (uint256 i = 1; i < kinds; ++i) {
            if (sizes_[i] >= sizes_[i - 1]) revert BadSize();
        }
        if (sizes_[kinds - 1] == 0) revert Zero();
        // kind 1 has no version and no horizon; kind 2 names both, and a horizon of zero is no date
        if (version.kind == KIND_BURN_PLAIN) {
            if (version.lockVersion != 0 || version.horizon != 0) revert BadVersion();
        } else if (version.kind == KIND_BURN_VERSIONED) {
            if (version.lockVersion == 0 || version.horizon == 0) revert BadVersion();
        } else {
            revert BadVersion();
        }
        KIND = version.kind;
        LOCK_VERSION = version.lockVersion;
        HORIZON = version.horizon;
        if (fees.token.code.length == 0 || fees.minFee == 0 || fees.doubling == 0 || fees.step == 0) revert BadFee();
        feeToken = IFeeToken(fees.token);
        minFee = fees.minFee;
        feeDoubling = fees.doubling;
        feeStep = fees.step;
        if (
            mintWait_ > MAX_MINT_WAIT || mintConfirmations_ > MAX_MINT_CONFIRMATIONS
                || (
                    block.chainid == 1
                        && (mintWait_ < MAINNET_MIN_MINT_WAIT || mintConfirmations_ < MAINNET_MIN_MINT_CONFIRMATIONS)
                )
        ) revert BadWait();
        // the gate's key is a public input of every statement: an element of the field, never a reduced alias of one
        if (gateVkey_ >= FR) revert BadGate();
        // each of the encoder's words is positive: a zero one is no encoding of any system
        for (uint256 i; i < 9; ++i) {
            if (words[i] == 0) revert BadWords();
        }
        // only this gate reserves on its locks contract, so nobody takes a key there before the gate lists it; and the
        // locks contract reads the kind of output this gate lists (a taproot key)
        if (locks_.RESERVER() != address(this) || locks_.PROGRAM() != bytes2(0x5120)) revert BadLocks();
        // two at least: with one maker the lock's key is that maker's alone
        if (makers_.length < 2 || makers_.length > MAX_MAKERS) revert BadMakers();
        for (uint256 i; i < makers_.length; ++i) {
            if (makers_[i] == address(0) || makerSlot[makers_[i]] != 0) revert BadMakers();
            makerSlot[makers_[i]] = i + 1;
        }
        makers = makers_;
        locks = locks_;
        size = sizes_[0];
        sizes = sizes_;
        gateVkey = gateVkey_;
        perDay = perDay_;
        MINT_WAIT = mintWait_;
        MINT_CONFIRMATIONS = mintConfirmations_;
        bytes memory prefix = "TXLOCK01";
        for (uint256 i; i < 9; ++i) {
            prefix = abi.encodePacked(prefix, _le64(words[i]));
        }
        headerPrefix = prefix;
        // the class: what an NFT of this gate is, bound to every rule that decides what it is worth (`TaxisGate.classOf`
        // takes the same commitment, with this gate's address and the network)
        bytes32 profile = keccak256(
            abi.encode(
                keccak256(
                    abi.encode(
                        "Taxis/WE/profile/v1",
                        version.kind,
                        version.lockVersion,
                        version.horizon,
                        gateVkey_,
                        VK_ROOT,
                        keccak256(prefix),
                        keccak256(abi.encodePacked(sizes_)),
                        keccak256(abi.encodePacked(makers_))
                    )
                ),
                keccak256(
                    abi.encode(
                        address(locks_),
                        address(locks_.relay()),
                        locks_.CONFIRMATIONS(),
                        locks_.DELAY(),
                        mintWait_,
                        mintConfirmations_,
                        perDay_
                    )
                ),
                keccak256(abi.encode(fees))
            )
        );
        // a gate with rules of its own binds them too (`_profileExtra`); none here
        bytes32 extra = _profileExtra();
        if (extra != 0) profile = keccak256(abi.encode(profile, extra));
        PROFILE = profile;
        CLASS = uint256(keccak256(abi.encode("Taxis/NFT/class/v1", block.chainid, address(this), genesis, profile)));
    }

    /// what a gate built on this one adds to the class's profile; zero adds nothing to the profile
    function _profileExtra() internal pure virtual returns (bytes32) {
        return 0;
    }

    /// how many makers there are
    function makerCount() external view returns (uint256) {
        return makers.length;
    }

    /// how many sizes a payment may be of
    function sizeCount() external view returns (uint256) {
        return sizes.length;
    }

    function _isSize(uint64 sats) private view returns (bool) {
        uint256 n = sizes.length;
        for (uint256 i; i < n; ++i) {
            if (sizes[i] == sats) return true;
        }
        return false;
    }

    /// The statement bytes S of taxis/STATEMENT-v2.md, the gate program's only public value:
    /// "tacit-taxis-statement-v2" ‖ u32 kind ‖ u32 len ‖ params, integers little-endian. Kind 1's params are
    /// u64 chainid ‖ this gate (20 bytes) ‖ seed (32 bytes); kind 2's add u16 lockVersion ‖ u64 horizon.
    function gateValues(bytes32 seed) public view returns (bytes memory) {
        if (KIND == KIND_BURN_VERSIONED) {
            return abi.encodePacked(
                "tacit-taxis-statement-v2",
                _le32(KIND_BURN_VERSIONED),
                _le32(70),
                _le64(uint64(block.chainid)),
                address(this),
                seed,
                _le16(LOCK_VERSION),
                _le64(HORIZON)
            );
        }
        return abi.encodePacked(
            "tacit-taxis-statement-v2", _le32(KIND_BURN_PLAIN), _le32(60), _le64(uint64(block.chainid)), address(this), seed
        );
    }

    /// SP1's digest of `gateValues`: sha256 with the top 3 bits cleared
    function gateDigest(bytes32 seed) public view returns (bytes32) {
        return sha256(gateValues(seed)) & DIGEST_MASK;
    }

    /// The ciphertext id: the header without its public inputs (magic, the nine words, the seed), fixed before any
    /// share is made. Every share of a lock has the same header, so one proof opens them all.
    function ciphertextId(bytes32 seed) public view returns (bytes32) {
        return sha256(abi.encodePacked(headerPrefix, seed));
    }

    /// The proof nonce (taxis/STATEMENT-v2.md): the first 16 bytes of sha256("tacit-taxis-nonce-v2" ‖ id) as four u32 words,
    /// each read big-endian, as SP1 packs them into one input: each word reduced into SP1's field (KoalaBear, as
    /// `from_canonical_u32` does in a release build), then Σ word · 2^(31·(3−i)). A decryptor passes the reduced words.
    function proofNonce(bytes32 seed) public view returns (uint256 n) {
        bytes32 h = sha256(abi.encodePacked("tacit-taxis-nonce-v2", ciphertextId(seed)));
        for (uint256 i; i < 4; ++i) {
            uint256 w = uint32(bytes4(h << (32 * i))) % KOALABEAR;
            n = (n << 31) | w;
        }
    }

    /// the header every share of this seed is encrypted under: prefix, seed, and the five public inputs
    /// [gateVkey, gateDigest, exit code 0, VK_ROOT, proofNonce], each little-endian as arkworks writes an Fr
    function header(bytes32 seed) public view returns (bytes memory) {
        return abi.encodePacked(
            headerPrefix,
            seed,
            _le256(gateVkey),
            _le256(uint256(gateDigest(seed))),
            bytes32(0),
            _le256(VK_ROOT),
            _le256(proofNonce(seed))
        );
    }

    /// Put your share into the lock with this seed, once. `point` is the share's compressed point and `proof` its
    /// BIP-340 signature over sha256("tacit-taxis/share/v2" ‖ header(seed) ‖ sender (20 bytes) ‖ point), as
    /// `lock::Share` makes them: the sender is in it, so a proof made for one maker's share is no proof for another's.
    /// A point whose x is already one of this seed's shares is refused (`DuplicateShare`).
    /// `uri` says where the ciphertext is. If this is the last maker's share and `outputKey` is not zero, the lock is
    /// listed in the same call, so nobody sees its key before it is the gate's.
    function share(bytes32 seed, bytes calldata point, bytes calldata proof, string calldata uri, bytes32 outputKey)
        external
        virtual
    {
        bytes32 challenge = sha256(abi.encodePacked("tacit-taxis/share/v2", header(seed), msg.sender, point));
        uint256 count = _take(seed, point, proof, uri, challenge);
        if (count == makers.length && outputKey != 0) _list(seed, outputKey);
    }

    /// a maker's share, checked against `challenge` (what its proof of possession signs) and recorded; returns how many
    /// of the seed's shares are in
    function _take(bytes32 seed, bytes calldata point, bytes calldata proof, string calldata uri, bytes32 challenge)
        internal
        returns (uint256 count)
    {
        if (seed == 0) revert Zero(); // the NFT contract refuses a zero seed, so a lock under one could never be finalized
        uint256 slot = makerSlot[msg.sender];
        if (slot == 0) revert NotMaker();
        if (exposed[msg.sender]) revert Exposed();
        if (outputKeyOf[seed] != 0) revert SeedListed();
        Share storage s = shares[seed][slot - 1];
        if (s.prefix != 0) revert AlreadyShared();
        if (point.length != 33 || (point[0] != 0x02 && point[0] != 0x03)) revert BadShare();
        uint256 x = uint256(bytes32(point[1:]));
        // on the curve, and its maker knows its scalar
        Secp256k1.lift(x, point[0] == 0x03);
        if (!Secp256k1.verify(x, challenge, proof)) revert BadShare();
        for (uint256 i; i < makers.length; ++i) {
            Share storage other = shares[seed][i];
            if (other.prefix != 0 && uint256(other.x) == x) revert DuplicateShare();
        }
        s.x = bytes32(x);
        s.prefix = uint8(point[0]);
        count = ++shareCount[seed];
        emit Shared(seed, msg.sender, bytes32(x), uint8(point[0]), uri);
    }

    /// List a lock every maker has shared into, under the taproot key its shares add up to. Anyone may.
    function list(bytes32 seed, bytes32 outputKey) external virtual {
        _list(seed, outputKey);
    }

    function _list(bytes32 seed, bytes32 outputKey) private {
        (uint256 x,) = _sum(seed);
        if (!Secp256k1.isTweak(x, uint256(outputKey))) revert NotTheKey();
        _record(seed, outputKey);
    }

    /// the sum of a seed's shares' points, once every maker's is in and before the seed is listed
    function _sum(bytes32 seed) internal view returns (uint256 x, uint256 y) {
        if (outputKeyOf[seed] != 0) revert SeedListed();
        if (seedExposed[seed]) revert Exposed();
        uint256 n = makers.length;
        if (shareCount[seed] != n) revert Incomplete();
        Share storage first = shares[seed][0];
        x = uint256(first.x);
        y = Secp256k1.lift(x, first.prefix == 3);
        bool inf;
        for (uint256 i = 1; i < n; ++i) {
            Share storage s = shares[seed][i];
            uint256 sx = uint256(s.x);
            (x, y, inf) = Secp256k1.addAny(x, y, inf, sx, Secp256k1.lift(sx, s.prefix == 3));
        }
        // a sum at infinity is no key
        if (inf) revert Secp256k1.BadPoint();
    }

    /// list the seed's lock under `outputKey`, its name on Bitcoin and on the locks contract
    function _record(bytes32 seed, bytes32 outputKey) internal {
        if (seed == 0) revert Zero();
        ++listedCount;
        outputKeyOf[seed] = outputKey;
        seedOf[outputKey] = seed;
        // reverts if the key was reserved before; only this gate can reserve on its locks contract
        locks.reserve(outputKey);
        emit Listed(outputKey, seed);
    }

    /// What a reservation costs now, in `feeToken`: `minFee` times 2 to the power `heat / feeDoubling`, with the fractional
    /// part of the power taken linearly. Each reservation adds `feeStep` to the heat and each second takes one off, so
    /// nothing here reads a price or has anyone to set it.
    function fee() public view returns (uint256) {
        return _feeAt(_heatNow());
    }

    /// the fee's heat now: `heat` less the seconds since `heatAt`, to zero
    function _heatNow() private view returns (uint256) {
        uint256 h = heat;
        uint256 idle = block.timestamp - heatAt;
        return idle < h ? h - idle : 0;
    }

    /// the fee at heat `h`, as `fee` describes it
    function _feeAt(uint256 h) private view returns (uint256) {
        uint256 d = feeDoubling;
        return ((minFee << (h / d)) * (d + h % d)) / d;
    }

    /// Reserve a listed lock for one recipient, before anything is paid to it: the account `to` and the reference `ref`
    /// (zero for none) that the payment's OP_RETURN will name. The caller pays `fee()` in `feeToken`, which it must have
    /// approved, and the call reverts if that is over `maxFee`, or if `feeToken` is not the token the caller names in
    /// `payIn`. The caller and `to` may differ in this contract; a gate built on it may narrow that (`_splitFee`):
    /// `TaxisSeatGate` reverts `NotAsker` unless `to` is the account the lock was asked for and the caller is `to` or
    /// the gate's `ZAP`. Once per lock, and for good: a payment may confirm late, so a reservation
    /// does not lapse. `to` must be able to take an ERC-721 (an account, or a contract with `onERC721Received`): the call
    /// cannot test that, and a reservation for one that cannot leaves the payment shown and unissued for good, with no
    /// second reservation. The payment must be of `size`, the largest of `sizes`.
    function reserve(bytes32 outputKey, address to, bytes32 ref, address payIn, uint256 maxFee) external {
        _reserve(outputKey, to, ref, size, payIn, maxFee);
    }

    /// The same, for a payment of `sats`: any one of `sizes` (`WrongAmount` otherwise). The fee is the same for every
    /// size. The payment must then be of exactly `sats`, whoever sends it.
    function reserve(bytes32 outputKey, address to, bytes32 ref, uint64 sats, address payIn, uint256 maxFee) external {
        if (!_isSize(sats)) revert WrongAmount();
        _reserve(outputKey, to, ref, sats, payIn, maxFee);
    }

    function _reserve(bytes32 outputKey, address to, bytes32 ref, uint64 sats, address payIn, uint256 maxFee)
        private
    {
        IFeeToken t = feeToken;
        if (payIn != address(t)) revert WrongFeeToken();
        if (!_listed(outputKey)) revert NotListed();
        if (reservationOf[outputKey].to != address(0)) revert AlreadyReserved();
        // the NFT cannot be issued to the zero address, nor to this gate, its locks contract, its NFT contract or its vault
        // (the NFT contract refuses the gate, itself and the vault, and the locks contract cannot take a safe mint), so a
        // payment naming one would never issue
        if (
            to == address(0) || to == address(this) || to == address(locks) || to == address(lock) || to == address(vault)
        ) revert BadRecipient();
        uint256 h = _heatNow();
        uint256 price = _feeAt(h);
        if (price > maxFee) revert FeeAboveMax();
        uint256 next = h + feeStep;
        uint256 most = feeDoubling * MAX_DOUBLINGS;
        heat = uint192(next < most ? next : most);
        heatAt = uint64(block.timestamp);
        reservationOf[outputKey] = Reservation(to, sats, ref);
        _splitFee(outputKey, t, price);
        emit Reserved(outputKey, to, ref, msg.sender, price, sats);
    }

    /// Where a reservation's price goes: the makers' half in equal parts, which they take with `takeFees`, and the rest
    /// (and what does not divide) burned. A gate whose locks have their own members overrides it.
    function _splitFee(bytes32, IFeeToken t, uint256 price) internal virtual {
        uint256 n = makers.length;
        uint256 each = price / 2 / n;
        feePerMaker[address(t)] += each;
        if (each != 0 && !t.transferFrom(msg.sender, address(this), each * n)) revert TokenFailed();
        if (!t.transferFrom(msg.sender, BURN, price - each * n)) revert TokenFailed();
    }

    /// Take your part of the reservation fees paid so far in `payIn`, which is `feeToken`: no other token is ever paid
    /// here. Makers only.
    function takeFees(address payIn) external virtual {
        if (makerSlot[msg.sender] == 0) revert NotMaker();
        uint256 owed = feePerMaker[payIn] - feesTaken[payIn][msg.sender];
        if (owed == 0) revert Zero();
        feesTaken[payIn][msg.sender] += owed;
        if (!IFeeToken(payIn).transfer(msg.sender, owed)) revert TokenFailed();
        emit FeesTaken(payIn, msg.sender, owed);
    }

    /// Show that the share in `slot` of `seed` is still held: `proof` is a BIP-340 signature by that share's key over
    /// sha256("tacit-taxis/exposed/v1" ‖ chain id (32 bytes) ‖ this gate (20 bytes) ‖ seed ‖ slot (1 byte) ‖ sender
    /// (20 bytes)). A maker was to forget its share once it had encrypted it; a signature made with it shows somebody did
    /// not. The sender is in what is signed, so a proof seen in flight is worth nothing to anyone else, and the tag is not
    /// the share proof's. Anyone may send one, until the seed is redeemed (`AlreadyRedeemed`): opening a redeemed lock
    /// decrypts every share of it, so a share of a redeemed seed shows nothing about its maker.
    /// Effects: the maker shares into no further lock (`Exposed`), so this gate lists no lock made after it; the seed is
    /// never listed (`Exposed`); and if its lock is listed and not reserved, it is reserved for `BURN`, so no payer can
    /// reserve it. A reservation made before stands. The maker keeps the fees already credited to it. Nothing can show that
    /// a share was forgotten: only that one was not.
    function expose(bytes32 seed, uint256 slot, bytes calldata proof) external virtual {
        if (redeemKeyOf[seed] != 0) revert AlreadyRedeemed();
        // a slot past the makers never holds a share
        Share storage s = shares[seed][slot];
        if (s.prefix == 0) revert Incomplete();
        bytes32 m =
            sha256(abi.encodePacked("tacit-taxis/exposed/v1", block.chainid, address(this), seed, uint8(slot), msg.sender));
        if (!Secp256k1.verify(uint256(s.x), m, proof)) revert BadShare();
        address maker = makers[slot];
        exposed[maker] = true;
        seedExposed[seed] = true;
        bytes32 key = outputKeyOf[seed];
        if (key != 0 && reservationOf[key].to == address(0)) reservationOf[key].to = BURN;
        emit ShareExposed(seed, maker, msg.sender);
    }

    /// Show a payment to a reserved lock: `TaxisLocks.show` checks that the transaction is on the relay's chain, pays this
    /// lock in output `vout` and carries one OP_RETURN for this gate naming the account (and optionally a reference), and
    /// that this payment is not already shown. Anyone may send this; the arguments are those of `TaxisLocks.claim`. The
    /// payment must be of exactly the reserved size, name exactly the lock's reservation, and the lock must not have
    /// issued or been redeemed. Nothing issues here: the payment is recorded in `pendingOf` for `finalize`. A revert
    /// undoes everything, so a payment refused uses nothing up. Returns the payment's id.
    function deposit(
        bytes32 outputKey,
        bytes calldata newHeaders,
        bytes calldata headers,
        uint256 height,
        bytes calldata rawTx,
        bytes calldata proof,
        uint256 index,
        uint256 vout
    ) external returns (bytes32 paymentId) {
        if (!_listed(outputKey)) revert NotListed();
        if (redeemKeyOf[seedOf[outputKey]] != 0) revert AlreadyRedeemed();
        if (nftOf[outputKey] != 0) revert AlreadyMinted();
        _onPending(seedOf[outputKey], true);
        Reservation memory r = reservationOf[outputKey];
        if (r.to == address(0)) revert NotReserved();
        uint64 sats;
        address to;
        bytes32 ref;
        bytes32 blockHash;
        (paymentId, sats, to, ref, blockHash) =
            locks.show(outputKey, newHeaders, headers, height, rawTx, proof, index, vout);
        // exactly the reserved size, which is one of the gate's (a lock closed by `expose` has none, and takes no
        // payment). The amount is a raw 64-bit field of the transaction
        if (sats == 0 || sats != r.sats) revert WrongAmount();
        if (to != r.to || ref != r.ref) revert NotTheReservation();

        uint256 since = locks.relay().canonicalSince(blockHash);
        if (since == 0) revert Interrupted();
        // the outpoint the NFT is named for: Bitcoin's double SHA-256 of the transaction, in internal byte order, and the
        // output. `show` took the payment under the hash of exactly these two, so they are what it checked
        bytes32 txid = sha256(abi.encodePacked(sha256(rawTx)));
        if (vout > type(uint32).max || keccak256(abi.encode(txid, vout)) != paymentId) revert BadOutpoint();
        pendingOf[paymentId] =
            Pending(to, uint48(block.timestamp), uint64(height), uint64(since), uint32(vout), sats, outputKey, blockHash, ref, txid);
        emit Shown(outputKey, to, paymentId, blockHash, height, sats);
    }

    /// Issue the NFT of a shown payment, no sooner than `MINT_WAIT` after it was shown: its block must have been on the
    /// relay's chain without interruption since, and have `MINT_CONFIRMATIONS` blocks on it, and its lock must not have
    /// issued. Reverts `Capped` while the day's issues are used up; the payment issues in a later call. Anyone may send
    /// this. The NFT is of this gate's class and named for the payment's outpoint, and goes to the account the payment
    /// named; a contract there takes it through `onERC721Received`. While any block up to the relay's tip is still in a
    /// quarantine (the relay dates it in the future) the call reverts `TooSoon`: confirmations the relay took in after it
    /// fell behind count from the quarantine's end.
    function finalize(bytes32 paymentId) external {
        Pending memory p = pendingOf[paymentId];
        if (p.to == address(0)) revert NotPending();
        if (nftOf[p.outputKey] != 0) revert AlreadyMinted();
        if (block.timestamp < uint256(p.shownAt) + MINT_WAIT) revert TooSoon();
        IBitcoinHeaderRelay relay = locks.relay();
        if (relay.canonicalSince(p.blockHash) != p.since) revert Interrupted();
        if (relay.tipHeight() < uint256(p.height) + MINT_CONFIRMATIONS) revert Shallow();
        // the blocks on the payment's count only once the relay dates none of them to a block still to come: those it took in
        // during a quarantine are dated to the quarantine's end, and the relay's dates never fall with height, so the tip's
        // date bounds them all
        if (relay.canonicalSince(relay.tip()) > block.number) revert TooSoon();

        // at most `perDay` in any 24 hours: the issue `perDay` places back must be a day old
        uint256 n = depositCount++;
        if (n >= perDay && block.timestamp < depositTime[n % perDay] + 1 days) revert Capped();
        depositTime[n % perDay] = block.timestamp;

        // everything is recorded before the NFT goes out: a recipient contract runs code when it takes it
        delete pendingOf[paymentId];
        bytes32 seed = seedOf[p.outputKey];
        uint256 id = lock.idOf(p.txid, p.vout);
        nftOf[p.outputKey] = id;
        paymentOf[paymentId] = Payment(p.to, p.sats, p.ref);
        emit Deposited(p.outputKey, p.to, paymentId, p.sats, p.ref, id);
        uint256 issued = lock.issue(
            p.to,
            TaxisLock.Record({
                txid: p.txid,
                vout: p.vout,
                sats: p.sats,
                matureAt: uint64(block.timestamp),
                seed: seed,
                outputKey: p.outputKey,
                commitment: ciphertextId(seed),
                classId: CLASS
            })
        );
        if (issued != id) revert BadNft();
    }

    /// Release a shown payment that can no longer issue from this showing: its block left the relay's chain after it was
    /// shown (whether or not it has come back). Anyone may. The payment can then be shown again while its lock has not issued.
    function expire(bytes32 paymentId) external {
        Pending memory p = pendingOf[paymentId];
        if (p.to == address(0)) revert NotPending();
        if (locks.relay().canonicalSince(p.blockHash) == p.since) revert StillValid();
        delete pendingOf[paymentId];
        locks.unshow(paymentId);
        _onPending(seedOf[p.outputKey], false);
        emit Expired(p.outputKey, paymentId);
    }

    /// Runs when a payment of the seed's lock is shown, and when one is released again (`expire`). It does nothing here,
    /// and `TaxisSeatGate` does not override it.
    function _onPending(bytes32 seed, bool shown) internal virtual {}

    /// Runs in `TaxisGate.redeem` and `redeemCommit` before the NFT is burned. A kind 2 gate refuses `redeem` here
    /// (`WrongKind`): the key it would record is a BIP-340 key, not the hash of a secret, so the gate program could never
    /// be shown the secret of it.
    function _onBurn(uint256, address, bytes32) internal virtual override {
        if (KIND == KIND_BURN_VERSIONED && msg.sig == TaxisGate.redeem.selector) revert WrongKind();
    }

    /// Kind 2's redeem; a kind 1 gate refuses it (`WrongKind`). The owner of the NFT names the key the lock is to be
    /// opened for, as 32 bytes this gate does not look into: the key is a hash (`sha256("tacit-taxis/redeem/v2" ‖ S ‖ r)`,
    /// S being `gateValues(seed)`), so there is no signature to check and no curve to check it against. The checks are
    /// `TaxisGate.redeem`'s otherwise: the caller owns the NFT (not the vault), the lock is mature, the call is before
    /// `expiry`, the key is not zero and the lock was not redeemed, and the NFT is burned and the key recorded under the
    /// lock's seed (`redeemKeyOf`, once).
    /// What this gives up is the check that a mistyped key reverts: a key that is not the hash of any secret the owner
    /// holds leaves the lock unopenable, and it cannot be undone. A wallet derives the key from its own secret, shows it
    /// before it sends, and it is sent once. The key is never the secret itself and never a public key: a caller that
    /// is not the wallet computes the hash above from `gateValues(seed)` and its secret (`taxis/ops/redeem-commit.sh`
    /// does), and keeps the secret, which is what opens the lock.
    function redeemCommit(uint256 id, uint64 expiry, bytes32 key) public {
        if (KIND != KIND_BURN_VERSIONED) revert WrongKind();
        address owner = lock.ownerOf(id);
        if (owner != msg.sender || owner == address(vault)) revert NotOwner();
        TaxisLock.Record memory r = lock.record(id);
        if (block.timestamp < r.matureAt || block.timestamp > expiry || key == 0 || redeemKeyOf[r.seed] != 0) {
            revert InvalidOpening();
        }
        uint64 epoch = lock.epoch(id);
        _onBurn(id, owner, key);
        lock.consume(id);
        redeemKeyOf[r.seed] = key;
        emit Released(r.seed, id, owner, key, epoch);
    }

    /// whether the gate is the lock's reserver, which only listing the lock (`_record`) makes it
    function _listed(bytes32 outputKey) private view returns (bool) {
        (,, address reserver,,) = locks.locks(outputKey);
        return reserver == address(this);
    }

    /// `v` as little-endian bytes
    function _le64(uint64 v) private pure returns (bytes8 out) {
        for (uint256 i; i < 8; ++i) {
            out |= bytes8(bytes1(uint8(v >> (8 * i)))) >> (8 * i);
        }
    }

    /// `v` as little-endian bytes
    function _le16(uint16 v) private pure returns (bytes2) {
        return bytes2(uint16((v >> 8) | (v << 8)));
    }

    /// `v` as little-endian bytes
    function _le32(uint32 v) private pure returns (bytes4 out) {
        for (uint256 i; i < 4; ++i) {
            out |= bytes4(bytes1(uint8(v >> (8 * i)))) >> (8 * i);
        }
    }

    /// `v` as little-endian bytes, as arkworks writes an Fr
    function _le256(uint256 v) private pure returns (bytes32) {
        v = ((v & 0xFF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00) >> 8)
            | ((v & 0x00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF00FF) << 8);
        v = ((v & 0xFFFF0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF0000) >> 16)
            | ((v & 0x0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF0000FFFF) << 16);
        v = ((v & 0xFFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000) >> 32)
            | ((v & 0x00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF00000000FFFFFFFF) << 32);
        v = ((v & 0xFFFFFFFFFFFFFFFF0000000000000000FFFFFFFFFFFFFFFF0000000000000000) >> 64)
            | ((v & 0x0000000000000000FFFFFFFFFFFFFFFF0000000000000000FFFFFFFFFFFFFFFF) << 64);
        return bytes32((v >> 128) | (v << 128));
    }
}
