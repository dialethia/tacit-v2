// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

/// what the draw reads of the seats contract (`TacitSeatsV2`, which says whose turn it is to land Starfish's blocks)
interface ISeats {
    function SLOT_BLOCKS() external view returns (uint256);
    function EPOCH_SLOTS() external view returns (uint256);
    function epoch() external view returns (uint256);
    function seats() external view returns (uint256);
    function seatAt(uint256 i, bool next) external view returns (address);
    function house() external view returns (address);
}

interface ISeatToken {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// the terms of a draw, fixed at deploy
struct SeatTerms {
    /// what asking for a lock leaves with the draw at first, in the token: the makers' pay once the listed lock is
    /// reserved. The steward can only lower it (`lowerDeposit`)
    uint256 deposit;
    /// the first steward (zero for none, for good): see `steward`
    address steward;
    /// the most seats drawn for a lock beside the house's maker, and the fewest a lock goes ahead with
    uint256 drawn;
    uint256 least;
    /// the most locks asked for in one epoch
    uint256 perEpoch;
    /// the most locks a drawn holder is at work on at once
    uint256 open;
    /// epochs a holder is left out of the draw for each lock it failed
    uint256 bench;
    /// blocks after a lock's draw in which its shares are taken, and in which its vouches are
    uint256 shareBlocks;
    uint256 listBlocks;
    /// the verification key of the program a share's proof is checked against, off chain (taxis/filecheck-guest)
    bytes32 checkVkey;
}

/// @title TaxisSeatDraw
/// @notice Who makes each txBTC lock: the house's maker, and makers drawn at random from the staked TAC seats of a
/// `TacitSeatsV2`.
///
/// The seats. The stake and the list of seats are the seats contract's, as it stands: this contract holds no stake and
/// can take none. A seat's holder opts in by naming its maker (`enlist`): the account that puts in the shares of its
/// locks and vouches for the others'. A holder that names none is never drawn, so a holder that only lands blocks has
/// no part in this. A holder may name another maker later (a lost key, say). A maker is named once, by one holder:
/// by itself, or by the holder it has said it acts for (`serve`), so nobody takes a maker's address ahead of its holder.
///
/// The commitments. A maker registers commitments to seeds ahead (`arm`), one for each lock it may be drawn for; a draw
/// uses its oldest, and a maker with none ready is passed over: so a maker is drawn for as many locks as it has said it
/// is good for, and no more. A share's file is checked against that commitment (taxis/src/filecheck.rs: the file's
/// integers are a stream keyed by the committed seed, the lock's beacon and the share's point). The commitment is from
/// before the beacon, the point is not: a maker can still try one stream for each point it tries, and what keeps a
/// file openable is that every stream is a hash's output, which the opening's search misses with chance below 2 e^-100
/// a try (taxis/src/search.rs), not the order of the two.
///
/// Asking. Anyone asks for a lock, for an account (`ask`), and leaves `askDeposit`: once the lock is listed the gate
/// reserves it for that account only, and a deposit that is given back goes to it. At most `PER_EPOCH` are asked for
/// in one epoch of the seats contract. Nobody picks a lock's seed: the draw makes it, from the epoch and the place the
/// lock was asked for in and the draw's randomness, so no seed can be made up that no maker can serve.
///
/// The draw. The locks asked for in one epoch are drawn in the next, strictly in the order they were asked for
/// (`draw`, anyone), with the randomness of that epoch's block `RAND_BLOCK` (`keep`, anyone, by showing the block's
/// header, or `keepNow` from inside that block). Everything a draw reads was fixed before its epoch began: the seats
/// (the seats contract's own rule), the house (the one in office when the first of those locks was asked for), and a
/// maker named, a commitment, a disarming, a bench, an exposure and the end of a holder's work on a lock, which all
/// count from the epoch after the one they are made in; what a draw of the same epoch adds (a commitment used, a lock begun) follows from the
/// order of the draws alone. So nobody who can know the randomness can still change what it picks. A lock's members
/// are the house's maker, always, then up to `DRAWN` holders picked by seat: each seat has the same odds, the house's
/// own seats are passed over, and a holder is picked once however many seats it has. A holder at work on `OPEN` locks
/// is passed over. A lock counts against a drawn holder from its draw until the house's maker and it have vouched for
/// each other's shares, or until the lock is dropped: so a holder whose share the house's maker does not stand behind,
/// or that does not vouch for the house's maker's, is drawn for no more than `OPEN` locks before its first bench, and
/// its failing takes no other holder's place. A holder past those two vouches is not held by this count: it can still
/// stop a lock that has other drawn makers by withholding its vouch from one of them, each time at the price of a file
/// that passes and of a bench, and as often as it has commitments registered. The draw looks at up to `TRIES * DRAWN` seats. A lock with fewer
/// than `LEAST` drawn, or with the house's maker not ready, lapses, and so does one that is not drawn within its
/// epoch: its asker takes the deposit back (`reclaim`).
///
/// After a draw. Each member puts its checked share in through the gate (`TaxisSeatGate.shareChecked`, which checks the
/// share's point and tells this contract, `put`), within `SHARE_BLOCKS` of the draw. Each member vouches here for each
/// of the others' (`vouch`), within `LIST_BLOCKS`: the checked share and the proof it fetched are the ones the share's
/// note names (`noteOf`), the proof verifies against `CHECK_VKEY`, the proof's public values are the checked share's
/// (`taxis::checked::Checked::proved`), it read that maker's whole file, the file passed the check against the claim,
/// the lock's beacon and the maker's commitment as drawn (`taxis::checked::check_share`), and it keeps the file.
/// Neither contract verifies a file or a proof: they record who vouched. A lock is complete when every member's share
/// is in and every member has vouched for every other's. The gate lists only a complete lock (`finish`). When the
/// lock is reserved the deposit is split between the members, and so is half of the fee paid to reserve it
/// (`credit`); a listed lock still not reserved `LIST_BLOCKS` after it was listed has its deposit split between
/// them then (`settle`). Each part is paid to the seat's holder (`claim`).
///
/// A lock that cannot be listed is dropped (`drop`, anyone), and its asker has the deposit back: when a share is
/// missing once the shares' time is over, when a vouch is missing once the vouches' time is over, and when it is
/// complete and still not listed after twice the vouches' time (its shares add up to no key, say, or it is tainted,
/// below). Who is left out of the draws for it, `BENCH` epochs for each lock, one after the other:
/// - a share was missing: each drawn holder whose maker put none in;
/// - a vouch was missing: each drawn holder whose share the house's maker did not vouch for, and each whose maker did
///   not vouch for the house's share or for a share the house's maker vouched for.
/// So a lock dropped for either benches at least one of its drawn holders. Nobody is benched for a lock the house's
/// maker put no share into (one whose statement does not fit the gate's words is such a lock: no maker can put a
/// share into it), or for a complete one. A tainted lock waits and benches by the same rules: its members still owe
/// it their shares and vouches.
///
/// A kept share. A share shown to be kept (`TaxisSeatGate.expose`) puts its seat's holder out of every draw for good,
/// from the next epoch, and taints every lock that holder is a member of, at once: a tainted lock is not listed, the
/// gate takes no reservation for one already listed and its deposit, if still held, goes back to its asker
/// (`settle`), the vault takes no receipt of one, and the holder is paid nothing more.
///
/// What this does not do. No stake answers for anything: a seat's TAC is the seats contract's, and nothing here can
/// touch it. A bench is all a failed lock costs its makers. A bench and an exclusion follow the holder's address: a
/// holder that leaves its seat and takes one under another address is a new holder, at the price of the seats
/// contract's exit delay. Whose fault a missing vouch is cannot be read from the chain: the house's maker's vouches
/// are taken as the measure, so a house's maker that vouches for a bad file, or withholds a vouch from a good one, has
/// drawn holders benched in its place, and a maker that gives its file to the house's maker alone has the others
/// benched while it is neither benched nor counted on the lock: so the house's maker passes on, to a lock's other
/// makers, every file it vouches for, and a vouch of its means that too. The house's maker is never benched, and it is in every lock: a lock it puts no share into is dropped at no
/// cost to anyone, so the house decides which of the drawn locks come to exist, and while its maker is not ready every
/// lock lapses. Its vouches also decide who stays in the draws: a holder it does not vouch for is benched lock after
/// lock, and stays at work on those locks until they are dropped, so the draw is even only among the holders the
/// house's maker has let stay. Seats are open to any address that stakes, so nothing on chain shows that a drawn holder
/// is not the house, or one party, under another address. What the draw gives is this: a lock is stolen only if the house's
/// maker and every drawn maker of it kept their shares, so every lock is safe if the house's maker destroyed its
/// shares; against a house that did not, a lock is as safe as its drawn makers are independent of the house, and a
/// party with a share f of the enlisted seats holds every drawn seat of a lock that has k of them with chance about
/// f to the power k (k is `DRAWN` at most, and as low as `LEAST`). That is the chance of one draw, not a bound: such a
/// house lets drop, at no cost, every lock whose drawn seats are not all its own, and another is asked for. The
/// randomness is a block's `prevrandao`: the proposer of the slot before it can skip its block to try another, once for
/// each skipped slot, at the cost of that block's reward.
contract TaxisSeatDraw {
    ISeats public immutable SEATS;
    /// the gate whose locks these are: only it puts a share in (`put`), lists a lock (`finish`), credits a reservation
    /// (`credit`) and reports a kept share (`exposed`)
    address public immutable GATE;
    /// the token of the deposit and of the fees the gate passes on
    ISeatToken public immutable TOKEN;
    /// what asking for a lock leaves here now. Only the steward changes it, and only downward (`lowerDeposit`): each
    /// asking keeps the amount it left, and that amount is what its lock pays or gives back
    uint256 public askDeposit;
    /// The one role over the terms of a lock: it lowers `askDeposit` here and the gate's `minFee`, and does nothing else.
    /// It raises neither, sets neither to zero, and holds no right over any lock, deposit or fee already paid. It passes
    /// its role on in two steps (`transferSteward`, `acceptSteward`) or gives it up for good (`renounceSteward`).
    address public steward;
    address public nextSteward;
    /// the most seats drawn for a lock, beside the house's maker, and the fewest a lock goes ahead with
    uint256 public immutable DRAWN;
    uint256 public immutable LEAST;
    /// blocks in an epoch of the seats contract
    uint256 public immutable SPAN;
    /// the most locks asked for in one epoch
    uint256 public immutable PER_EPOCH;
    /// the most locks a drawn holder is at work on at once
    uint256 public immutable OPEN;
    /// epochs a holder is left out of the draw for each lock it failed
    uint256 public immutable BENCH;
    /// blocks after a lock's draw in which its shares are taken, and in which its vouches are (the longer)
    uint256 public immutable SHARE_BLOCKS;
    uint256 public immutable LIST_BLOCKS;
    /// the verification key of the program a share's proof is checked against, off chain (taxis/filecheck-guest)
    bytes32 public immutable CHECK_VKEY;

    /// The block of an epoch whose randomness draws the locks asked for in the epoch before. Two beacon-chain epochs
    /// in: its randomness is known only once the block before it is, and what the draw reads was fixed 64 blocks
    /// earlier.
    uint256 public constant RAND_BLOCK = 64;
    /// seats looked at for each seat to draw
    uint256 public constant TRIES = 32;
    /// the most members of a lock, the house's maker among them (the gate's `MAX_MAKERS`)
    uint256 public constant MAX_MEMBERS = 16;
    address public constant BURN = 0x000000000000000000000000000000000000dEaD;
    /// EIP-2935's history of block hashes: the last 8,191, where `blockhash` reaches 256
    address public constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;

    /// None: no lock has this seed. Drawn: its members are at work. Listed: the gate listed it. Dead: it was dropped,
    /// and the deposit went back to its asker.
    enum State {
        None,
        Drawn,
        Listed,
        Dead
    }

    /// an asking: the account and the deposit it left, in one slot
    struct Asking {
        address asker;
        uint96 paid;
    }

    struct Lock {
        State state;
        uint64 askedIn; // the epoch
        uint64 drawnAt; // the block
        address asker;
        uint96 paid; // the deposit its asking left
        bytes32 beacon;
        address[] makers; // slot 0 is the house's
        address[] holders;
        bytes32[] commitments;
        uint64 listedAt; // the block it was listed in, while its deposit is still held; zero otherwise
    }

    /// a holder's maker, and the one that takes its place from epoch `nextFrom` on (none while it is 0)
    struct Named {
        address maker;
        address next;
        uint64 nextFrom;
    }

    /// a maker's commitments: the place its draws start at (`used`: those before it were used by a draw or given up),
    /// how many count (`count` before epoch `countNextFrom`, `countNext` from it on), and the place its draws skip to
    /// from epoch `skipFrom` on (`disarm`)
    struct Armed {
        uint64 used;
        uint64 count;
        uint64 countNext;
        uint64 countNextFrom;
        uint64 skipTo;
        uint64 skipFrom;
    }

    /// A holder's locks: how many it was drawn for, and for how many of those its work has ended (the house's maker
    /// and it vouched for each other's shares, or the lock was dropped). `closed` is the count in force before epoch `closingFrom`,
    /// `closing` the one from it on.
    struct Work {
        uint64 opened;
        uint64 closed;
        uint64 closing;
        uint64 closingFrom;
    }

    mapping(bytes32 seed => Lock) internal locks;
    /// the accounts locks were asked for in each epoch, in order (zero once the lock is drawn or the deposit given
    /// back), and how many of them the next epoch's draws have dealt with
    mapping(uint256 epoch => Asking[]) internal queue;
    mapping(uint256 epoch => uint256) public cursor;
    /// the house when the first lock of an epoch was asked for: the house of every lock asked for in that epoch
    mapping(uint256 epoch => address) public houseOf;
    /// the randomness kept for each epoch: zero until `keep` or `keepNow`
    mapping(uint256 epoch => bytes32) public randOf;

    mapping(address holder => Named) internal named;
    /// the holder a maker has said it acts for (`serve`): only that holder, or the maker itself, names it
    mapping(address maker => address) public actsFor;
    /// the holder that named a maker: a maker is one holder's, for good
    mapping(address maker => address) public holderOf;
    mapping(address maker => Armed) internal armedOf;
    mapping(address maker => bytes32[]) internal commitmentsOf;
    /// the epochs a holder is left out of: from `benchFrom` up to, not including, `benchTo`
    mapping(address holder => uint256) public benchFrom;
    mapping(address holder => uint256) public benchTo;
    /// the epoch from which a holder one of whose makers was shown to have kept a share is out of every draw (zero: it
    /// is not)
    mapping(address holder => uint256) public outFrom;
    mapping(address holder => Work) internal workOf;

    /// What each member put in with its share, by slot, which a vouch names: the keccak256 of the checked share (the
    /// gate's `CHECKED_BYTES`) followed by the sha256 of its proof's file (32 bytes), as the gate was given them
    /// (`TaxisSeatGate.shareChecked`). The proof is not on chain: its maker keeps it with the file. Zero: no share yet.
    mapping(bytes32 seed => mapping(uint256 slot => bytes32)) public noteOf;
    /// who vouched for the share in `slot`: bit v for the member in slot v
    mapping(bytes32 seed => mapping(uint256 slot => uint256)) public vouchesOf;
    /// how many shares and how many vouches a lock has, and whether one of its shares was shown to be kept
    mapping(bytes32 seed => uint256) public sharedCount;
    mapping(bytes32 seed => uint256) public vouchCount;
    mapping(bytes32 seed => bool) public seedOut;

    /// what each member of a listed lock has been credited, and what each slot has taken of it
    mapping(bytes32 seed => uint256) public eachOf;
    mapping(bytes32 seed => mapping(uint256 slot => uint256)) public takenOf;

    event Serves(address indexed maker, address indexed holder);
    event Enlisted(address indexed holder, address indexed maker, uint256 from);
    event ArmedTo(address indexed maker, uint256 count, uint256 from);
    event Disarmed(address indexed maker, uint256 skipTo, uint256 from);
    event DepositLowered(uint256 deposit);
    event StewardNamed(address indexed next);
    event StewardChanged(address indexed steward);
    event Asked(address indexed asker, uint256 indexed epoch, uint256 index);
    event Kept(uint256 indexed epoch, bytes32 rand);
    event Drawn(
        bytes32 indexed seed,
        uint256 indexed epoch,
        uint256 index,
        bytes32 beacon,
        address[] makers,
        address[] holders,
        bytes32[] commitments
    );
    event Lapsed(uint256 indexed epoch, uint256 index, address indexed asker);
    event Refunded(uint256 indexed epoch, uint256 index, address indexed asker);
    event Put(bytes32 indexed seed, uint256 slot, address indexed maker, bytes32 note);
    event Vouched(bytes32 indexed seed, uint256 slot, address indexed by);
    event Listed(bytes32 indexed seed);
    event Dropped(bytes32 indexed seed);
    event Benched(address indexed holder, uint256 from, uint256 to);
    event Out(address indexed holder, uint256 from);
    event Credited(bytes32 indexed seed, uint256 each);
    event Claimed(bytes32 indexed seed, uint256 slot, address indexed holder, uint256 amount);

    error BadTerms();
    error NotGate();
    error Taken();
    error NotAgreed();
    error Zero();
    error Full();
    error NotSteward();
    error OnlyDown();
    error NoRandomness();
    error AlreadyKept();
    error TooSoon();
    error GoneBy();
    error BadHeader();
    error Nothing();
    error NotLapsed();
    error NotDrawn();
    error NotListed();
    error NotMember();
    error TooLate();
    error IsOut();
    error AlreadyPut();
    error BadVouch();
    error AlreadyVouched();
    error Incomplete();
    error SeedOut();
    error TokenFailed();

    modifier onlyGate() {
        if (msg.sender != GATE) revert NotGate();
        _;
    }

    /// Everything given here is fixed for good. It reverts (`BadTerms`) on a seats contract or a token without code, a
    /// zero gate, deposit, `perEpoch`, `open`, `bench`, `least`, `shareBlocks` or `checkVkey`, a `least` above `drawn`,
    /// more members than `MAX_MEMBERS`, a `listBlocks` under twice `shareBlocks` (the vouches have at least as long
    /// as the shares), and a seats contract whose epoch is not longer than four times `RAND_BLOCK` or is not the block
    /// number over its length.
    constructor(ISeats seats, address gate, ISeatToken token, SeatTerms memory t) {
        if (address(seats).code.length == 0 || address(token).code.length == 0 || gate == address(0)) revert BadTerms();
        if (t.deposit == 0 || t.perEpoch == 0 || t.least == 0 || t.least > t.drawn || t.drawn + 1 > MAX_MEMBERS) {
            revert BadTerms();
        }
        if (t.open == 0 || t.bench == 0 || t.deposit > type(uint96).max) revert BadTerms();
        if (t.shareBlocks == 0 || t.listBlocks < 2 * t.shareBlocks || t.checkVkey == 0) revert BadTerms();
        uint256 span = seats.SLOT_BLOCKS() * seats.EPOCH_SLOTS();
        if (span <= 4 * RAND_BLOCK || seats.epoch() != block.number / span) revert BadTerms();
        SEATS = seats;
        GATE = gate;
        TOKEN = token;
        askDeposit = t.deposit;
        steward = t.steward;
        DRAWN = t.drawn;
        LEAST = t.least;
        SPAN = span;
        PER_EPOCH = t.perEpoch;
        OPEN = t.open;
        BENCH = t.bench;
        SHARE_BLOCKS = t.shareBlocks;
        LIST_BLOCKS = t.listBlocks;
        CHECK_VKEY = t.checkVkey;
    }

    /// the seats contract's epoch: the block number over `SPAN`
    function epoch() public view returns (uint256) {
        return block.number / SPAN;
    }

    // ── makers ──

    /// Say, as a maker, which seat holder you act for: only that holder, or you yourself, can then name you (`enlist`).
    /// A holder that is its own maker needs none of this. It can be said again; once a holder has named you it changes
    /// nothing.
    function serve(address holder) external {
        actsFor[msg.sender] = holder;
        emit Serves(msg.sender, holder);
    }

    /// Name your maker: the account that puts in your locks' shares, vouches and registers commitments. It is
    /// yourself, or an account that has said it acts for you (`serve`; `NotAgreed` otherwise, so nobody else can take
    /// its address first). It counts from the next epoch, and only in epochs in which you hold a seat (or are the
    /// house). Naming another later replaces it from the epoch after; the locks the old one was drawn for stay its
    /// own. A maker is named once, by one holder (`Taken`).
    function enlist(address maker) external {
        if (maker == address(0)) revert Zero();
        if (maker != msg.sender && actsFor[maker] != msg.sender) revert NotAgreed();
        if (holderOf[maker] != address(0)) revert Taken();
        holderOf[maker] = msg.sender;
        Named storage s = named[msg.sender];
        uint64 next = uint64(epoch() + 1);
        // the one in force now stays this epoch's
        if (s.nextFrom != 0 && s.nextFrom < next) s.maker = s.next;
        s.next = maker;
        s.nextFrom = next;
        emit Enlisted(msg.sender, maker, next);
    }

    /// a holder's maker in epoch `e`'s draws (zero: none)
    function _makerAt(address holder, uint256 e) private view returns (address) {
        Named storage s = named[holder];
        return s.nextFrom != 0 && s.nextFrom <= e ? s.next : s.maker;
    }

    /// Register commitments to seeds, as the maker that will use them: one for each lock you may be drawn for, used
    /// oldest first. They count from the next epoch. A zero commitment reverts (`Zero`).
    function arm(bytes32[] calldata commitments) external {
        bytes32[] storage list = commitmentsOf[msg.sender];
        for (uint256 i; i < commitments.length; ++i) {
            if (commitments[i] == 0) revert Zero();
            list.push(commitments[i]);
        }
        Armed storage a = armedOf[msg.sender];
        uint64 next = uint64(epoch() + 1);
        // the count in force now stays this epoch's
        if (a.countNextFrom != 0 && a.countNextFrom < next) a.count = a.countNext;
        a.countNext = uint64(list.length);
        a.countNextFrom = next;
        emit ArmedTo(msg.sender, list.length, next);
    }

    /// Give up every commitment you have registered so far and not used (their seeds are lost, say): from the next
    /// epoch your draws start after them.
    function disarm() external {
        Armed storage a = armedOf[msg.sender];
        uint64 next = uint64(epoch() + 1);
        // a skip in force now stays this epoch's: it becomes where the draws start
        if (a.skipFrom != 0 && a.skipFrom < next && a.used < a.skipTo) a.used = a.skipTo;
        a.skipTo = uint64(commitmentsOf[msg.sender].length);
        a.skipFrom = next;
        emit Disarmed(msg.sender, a.skipTo, next);
    }

    /// which of a maker's commitments a draw in epoch `e` would use, if it has one ready
    function _ready(address maker, uint256 e) private view returns (bool ready, uint64 place) {
        Armed storage a = armedOf[maker];
        place = a.used;
        if (a.skipFrom != 0 && a.skipFrom <= e && place < a.skipTo) place = a.skipTo;
        uint64 count = a.countNextFrom != 0 && a.countNextFrom <= e ? a.countNext : a.count;
        ready = place < count;
    }

    function _benched(address holder, uint256 e) private view returns (bool) {
        uint256 from = benchFrom[holder];
        return from != 0 && from <= e && e < benchTo[holder];
    }

    function _out(address holder, uint256 e) private view returns (bool) {
        uint256 from = outFrom[holder];
        return from != 0 && from <= e;
    }

    /// the locks a holder is at work on, as a draw in epoch `e` counts them: those it was drawn for, less those its
    /// work on ended before `e`
    function _working(address holder, uint256 e) private view returns (uint256) {
        Work storage w = workOf[holder];
        return w.opened - (w.closingFrom != 0 && w.closingFrom <= e ? w.closing : w.closed);
    }

    /// a holder's work on one of its locks ended in epoch `e`: it counts from the next
    function _close(address holder, uint256 e) private {
        Work storage w = workOf[holder];
        uint64 next = uint64(e + 1);
        // the count in force now stays this epoch's
        if (w.closingFrom != 0 && w.closingFrom < next) w.closed = w.closing;
        ++w.closing;
        w.closingFrom = next;
    }

    // ── the steward ──

    /// Lower what asking leaves, from now on. The steward only; not to zero, and never up.
    function lowerDeposit(uint256 to) external {
        if (msg.sender != steward) revert NotSteward();
        if (to == 0 || to >= askDeposit) revert OnlyDown();
        askDeposit = to;
        emit DepositLowered(to);
    }

    /// Name the next steward, which takes the role by `acceptSteward`. Zero withdraws a naming.
    function transferSteward(address to) external {
        if (msg.sender != steward) revert NotSteward();
        nextSteward = to;
        emit StewardNamed(to);
    }

    /// Take the role you were named for.
    function acceptSteward() external {
        if (msg.sender != nextSteward) revert NotSteward();
        steward = msg.sender;
        nextSteward = address(0);
        emit StewardChanged(msg.sender);
    }

    /// Give the role up for good: the terms stay as they are then.
    function renounceSteward() external {
        if (msg.sender != steward) revert NotSteward();
        steward = address(0);
        nextSteward = address(0);
        emit StewardChanged(address(0));
    }

    // ── asking and drawing ──

    /// Ask for a lock for `asker`, leaving `askDeposit` (approve this contract for it). It is drawn in the next epoch,
    /// which gives it its seed. The caller pays and may be another account than `asker` (a contract that pays on a
    /// user's behalf, say): the listed lock is reserved for `asker` only, and a deposit that is given back goes to
    /// `asker`. Returns the epoch and the place in it the lock was asked for in.
    function ask(address asker) external returns (uint256 e, uint256 index) {
        if (asker == address(0)) revert Zero();
        e = epoch();
        Asking[] storage q = queue[e];
        index = q.length;
        if (index >= PER_EPOCH) revert Full();
        // the house of this epoch's locks: the one in office now, whatever it does before they are drawn
        if (index == 0) houseOf[e] = SEATS.house();
        uint256 paid = askDeposit;
        q.push(Asking(asker, uint96(paid)));
        emit Asked(asker, e, index);
        if (!TOKEN.transferFrom(msg.sender, address(this), paid)) revert TokenFailed();
    }

    /// Keep this epoch's randomness: `blockHeader` is the header of the epoch's block `RAND_BLOCK`. Anyone may, once
    /// for each epoch, from the block after it until the epoch ends.
    function keep(bytes calldata blockHeader) external {
        uint256 e = epoch();
        if (randOf[e] != 0) revert AlreadyKept();
        uint256 b = e * SPAN + RAND_BLOCK;
        if (block.number <= b) revert TooSoon();
        bytes32 h = _hashOf(b);
        if (h == 0) revert GoneBy();
        if (keccak256(blockHeader) != h) revert BadHeader();
        _keep(e, _randao(blockHeader));
    }

    /// The same from inside that block, where the randomness is the block's own: it reads no header, so it stands
    /// whatever a block's header and hash become. `TooSoon` before the block, `GoneBy` after it.
    function keepNow() external {
        uint256 e = epoch();
        if (randOf[e] != 0) revert AlreadyKept();
        uint256 b = e * SPAN + RAND_BLOCK;
        if (block.number < b) revert TooSoon();
        if (block.number > b) revert GoneBy();
        _keep(e, bytes32(block.prevrandao));
    }

    function _keep(uint256 e, bytes32 randao) private {
        bytes32 rand = keccak256(abi.encode(randao, e));
        if (rand == 0) rand = bytes32(uint256(1));
        randOf[e] = rand;
        emit Kept(e, rand);
    }

    /// Draw the next of the locks asked for in the epoch before this one. Anyone may, once this epoch's randomness is
    /// kept. Returns the lock's seed and true, or zero and false when no lock came of it (it lapsed: `reclaim` gives
    /// the deposit back). The seed is this chain's, this contract's, the asking's and the randomness's: nobody picks it.
    function draw() external returns (bytes32 seed, bool drawn) {
        uint256 e = epoch();
        bytes32 rand = randOf[e];
        if (rand == 0) revert NoRandomness();
        if (e == 0) revert Nothing();
        Asking[] storage q = queue[e - 1];
        uint256 index = cursor[e - 1];
        if (index >= q.length) revert Nothing();
        cursor[e - 1] = index + 1;
        address asker = q[index].asker;
        seed = keccak256(abi.encode("tacit-taxis/seat/seed/v1", block.chainid, address(this), e - 1, index, rand));

        address[] memory makers = new address[](DRAWN + 1);
        address[] memory holders = new address[](DRAWN + 1);
        uint64[] memory places = new uint64[](DRAWN + 1);
        uint256 count;
        {
            address house = houseOf[e - 1];
            address maker = _makerAt(house, e);
            (bool ready, uint64 place) = _ready(maker, e);
            if (maker != address(0) && !_out(house, e) && ready) {
                makers[0] = maker;
                holders[0] = house;
                places[0] = place;
                count = _pick(keccak256(abi.encode(rand, seed)), e, house, makers, holders, places);
            }
        }
        if (count < LEAST + 1) {
            emit Lapsed(e - 1, index, asker);
            return (bytes32(0), false);
        }
        // the asking has become a lock: its deposit is the lock's from here
        Lock storage l = locks[seed];
        l.paid = q[index].paid;
        delete q[index];
        bytes32[] memory commitments = new bytes32[](count);
        for (uint256 j; j < count; ++j) {
            armedOf[makers[j]].used = places[j] + 1;
            commitments[j] = commitmentsOf[makers[j]][places[j]];
            l.makers.push(makers[j]);
            l.holders.push(holders[j]);
            l.commitments.push(commitments[j]);
            if (j != 0) ++workOf[holders[j]].opened;
        }
        assembly ("memory-safe") {
            mstore(makers, count)
            mstore(holders, count)
        }
        bytes32 beacon = keccak256(abi.encode("tacit-taxis/seat/beacon/v1", rand, seed));
        l.state = State.Drawn;
        l.askedIn = uint64(e - 1);
        l.drawnAt = uint64(block.number);
        l.asker = asker;
        l.beacon = beacon;
        emit Drawn(seed, e - 1, index, beacon, makers, holders, commitments);
        return (seed, true);
    }

    /// up to `DRAWN` distinct holders that `rand` points at, after the house in slot 0; returns how many members there are
    function _pick(
        bytes32 rand,
        uint256 e,
        address house,
        address[] memory makers,
        address[] memory holders,
        uint64[] memory places
    ) private view returns (uint256 count) {
        count = 1;
        uint256 n = SEATS.seats();
        if (n == 0) return count;
        uint256 tries = TRIES * DRAWN;
        for (uint256 i; i < tries && count <= DRAWN; ++i) {
            address holder = SEATS.seatAt(uint256(keccak256(abi.encode(rand, i))) % n, false);
            if (holder == house) continue;
            // a holder that named no maker first: most seats that are passed over are such, and it is the cheapest to tell
            address maker = _makerAt(holder, e);
            if (maker == address(0)) continue;
            if (_benched(holder, e) || _out(holder, e) || _working(holder, e) >= OPEN) continue;
            (bool ready, uint64 place) = _ready(maker, e);
            if (!ready) continue;
            bool seen;
            for (uint256 j = 1; j < count; ++j) {
                if (holders[j] == holder) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            makers[count] = maker;
            holders[count] = holder;
            places[count] = place;
            ++count;
        }
    }

    /// Give back the deposit of the asking in place `index` of epoch `e` that no lock came of: one its draw passed
    /// over (too few drawn, or the house's maker not ready), at once, and one no draw reached, once the epoch after
    /// `e` is over (`NotLapsed` before). Anyone may, once; it goes to the account the lock was asked for.
    function reclaim(uint256 e, uint256 index) external {
        Asking[] storage q = queue[e];
        if (index >= q.length) revert Nothing();
        address asker = q[index].asker;
        if (asker == address(0)) revert Nothing();
        if (index >= cursor[e] && e + 1 >= epoch()) revert NotLapsed();
        uint256 paid = q[index].paid;
        delete q[index];
        emit Refunded(e, index, asker);
        _send(asker, paid);
    }

    // ── after the draw: shares, vouches, and how the lock ended ──

    /// a drawn lock, its member count and `who`'s slot
    function _member(bytes32 seed, address who) private view returns (Lock storage l, uint256 n, uint256 slot) {
        l = locks[seed];
        if (l.state != State.Drawn) revert NotDrawn();
        n = l.makers.length;
        for (slot = 0; slot < n; ++slot) {
            if (l.makers[slot] == who) return (l, n, slot);
        }
        revert NotMember();
    }

    /// The gate took `maker`'s share of `seed`, with `note`: the keccak256 of the checked share and its proof's hash
    /// (`noteOf`). Once for each member, while the lock's shares are taken, and not from a holder shown to have kept a
    /// share (`IsOut`). Returns the member's slot and how many members the lock has.
    function put(bytes32 seed, address maker, bytes32 note) external onlyGate returns (uint256 slot, uint256 count) {
        if (note == 0) revert Zero();
        Lock storage l;
        (l, count, slot) = _member(seed, maker);
        if (block.number > uint256(l.drawnAt) + SHARE_BLOCKS) revert TooLate();
        if (outFrom[l.holders[slot]] != 0) revert IsOut();
        if (noteOf[seed][slot] != 0) revert AlreadyPut();
        noteOf[seed][slot] = note;
        ++sharedCount[seed];
        emit Put(seed, slot, maker, note);
    }

    /// Vouch for the share in `slot` of `seed`, as another of the lock's makers. `note` is that share's `noteOf`, so
    /// a vouch is for what was read. What you say with it:
    /// - you fetched the checked share and its proof, and they are the note's: the keccak256 of the checked share
    ///   followed by the sha256 of the proof's file is `note`;
    /// - the proof verifies against `CHECK_VKEY`;
    /// - the proof's public values are the ones the checked share gives, every byte of them
    ///   (`taxis::checked::Checked::proved`): a proof that verifies for other values says nothing of this share;
    /// - you read the share's whole file, and it passed the check against the claim, the lock's beacon and that
    ///   maker's commitment (`taxis::checked::check_share`, which takes the proof's public values and refuses others);
    /// - you keep the file.
    /// Once for each share, while the lock's vouches are taken. A drawn holder's work on the lock ends once the
    /// house's maker has vouched for its share and it has vouched for the house's maker's.
    function vouch(bytes32 seed, uint256 slot, bytes32 note) external {
        (Lock storage l, uint256 n, uint256 mine) = _member(seed, msg.sender);
        if (block.number > uint256(l.drawnAt) + LIST_BLOCKS) revert TooLate();
        if (slot >= n || slot == mine || note == 0 || noteOf[seed][slot] != note) revert BadVouch();
        uint256 bits = vouchesOf[seed][slot];
        if ((bits >> mine) & 1 != 0) revert AlreadyVouched();
        vouchesOf[seed][slot] = bits | (1 << mine);
        ++vouchCount[seed];
        // The second of the two vouches between the house's maker and a drawn maker: that maker's holder owes the lock
        // no more work that the house's maker can judge. Each vouch is made once, so this ends a holder's work once
        if (mine == 0) {
            if ((vouchesOf[seed][0] >> slot) & 1 != 0) _close(l.holders[slot], epoch());
        } else if (slot == 0) {
            if (vouchesOf[seed][mine] & 1 != 0) _close(l.holders[mine], epoch());
        }
        emit Vouched(seed, slot, msg.sender);
    }

    /// whether every member's share is in and every member has vouched for every other's
    function complete(bytes32 seed) public view returns (bool) {
        uint256 n = locks[seed].makers.length;
        return n != 0 && sharedCount[seed] == n && vouchCount[seed] == n * (n - 1);
    }

    /// The gate lists the lock: it must be drawn, complete and not tainted. Its deposit stays here until the lock is
    /// reserved (`credit`) or settled (`settle`). Returns how many members it has.
    function finish(bytes32 seed) external onlyGate returns (uint256 n) {
        Lock storage l = locks[seed];
        if (l.state != State.Drawn) revert NotDrawn();
        if (tainted(seed)) revert SeedOut();
        if (!complete(seed)) revert Incomplete();
        l.state = State.Listed;
        n = l.makers.length;
        // no work is closed here: in a complete lock the house's maker and every drawn maker have vouched for each
        // other, so every holder's work on it has ended (`vouch`)
        // the deposit is held from this block on: see `settle`
        l.listedAt = uint64(block.number);
        emit Listed(seed);
    }

    /// Pay out the deposit of a listed lock that has not been reserved. Anyone may. A tainted one can take no
    /// reservation, so its asker has the deposit back, at once; one that is not is the members' `LIST_BLOCKS` after it
    /// was listed (`TooSoon` before): its asker had that long to reserve it.
    function settle(bytes32 seed) external {
        Lock storage l = locks[seed];
        uint256 at = l.listedAt;
        if (at == 0) revert NotListed();
        if (tainted(seed)) {
            l.listedAt = 0;
            _send(l.asker, l.paid);
        } else {
            if (block.number <= at + LIST_BLOCKS) revert TooSoon();
            uint256 each = _split(l);
            eachOf[seed] += each;
            emit Credited(seed, each);
        }
    }

    /// each member's part of a listed lock's deposit; what does not divide is burned
    function _split(Lock storage l) private returns (uint256 each) {
        l.listedAt = 0;
        uint256 n = l.makers.length;
        uint256 paid = l.paid;
        each = paid / n;
        if (paid != each * n) _send(BURN, paid - each * n);
    }

    /// Drop a drawn lock that cannot be listed, and give its asker the deposit back. Anyone may: when a share is
    /// missing, after `SHARE_BLOCKS` (`TooSoon` before); when a vouch is, after `LIST_BLOCKS`; when it is complete and
    /// still not listed, after twice `LIST_BLOCKS`. The drawn holders that failed it are benched, as the contract's
    /// notes say; nobody is for a complete lock, or when the house's maker put no share in. A tainted lock is dropped
    /// and benches by the same rules, so its members still owe it their shares and vouches: otherwise a member failing
    /// it could end it with a second seat's kept share and owe nothing.
    function drop(bytes32 seed) external {
        Lock storage l = locks[seed];
        if (l.state != State.Drawn) revert NotDrawn();
        uint256 n = l.makers.length;
        bool missing = sharedCount[seed] != n;
        bool whole = !missing && vouchCount[seed] == n * (n - 1);
        uint256 wait = missing ? SHARE_BLOCKS : whole ? 2 * LIST_BLOCKS : LIST_BLOCKS;
        if (block.number <= uint256(l.drawnAt) + wait) revert TooSoon();
        l.state = State.Dead;
        emit Dropped(seed);
        uint256 e = epoch();
        uint256 forHouse = vouchesOf[seed][0];
        for (uint256 j = 1; j < n; ++j) {
            // the work the two vouches between the house's maker and this one did not end
            if (vouchesOf[seed][j] & 1 == 0 || (forHouse >> j) & 1 == 0) _close(l.holders[j], e);
        }
        if (!whole && noteOf[seed][0] != 0) {
            // who vouched for each share, and the shares the house's maker stands behind: its own and those it vouched for
            uint256[] memory by = new uint256[](n);
            uint256 good = 1;
            for (uint256 j; j < n; ++j) {
                by[j] = vouchesOf[seed][j];
                if (j != 0 && by[j] & 1 != 0) good |= 1 << j;
            }
            for (uint256 j = 1; j < n; ++j) {
                bool fine;
                if (missing) {
                    fine = noteOf[seed][j] != 0;
                } else {
                    fine = (good >> j) & 1 != 0;
                    for (uint256 k; fine && k < n; ++k) {
                        if (k != j && (good >> k) & 1 != 0 && (by[k] >> j) & 1 == 0) fine = false;
                    }
                }
                if (!fine) _bench(l.holders[j], e);
            }
        }
        _send(l.asker, l.paid);
    }

    /// The gate took a reservation of a listed lock: `each` more for every member, which the gate has sent here times
    /// the members, and the members' part of the deposit if it is still held
    function credit(bytes32 seed, uint256 each) external onlyGate {
        Lock storage l = locks[seed];
        if (l.state != State.Listed) revert NotListed();
        if (l.listedAt != 0) each += _split(l);
        eachOf[seed] += each;
        emit Credited(seed, each);
    }

    /// The share in `slot` of `seed` was shown to be kept: the seed is never listed, and that slot's holder is out of
    /// every draw from the next epoch on, with whatever maker, which taints every lock it is a member of. Returns the
    /// slot's maker.
    function exposed(bytes32 seed, uint256 slot) external onlyGate returns (address maker) {
        Lock storage l = locks[seed];
        maker = l.makers[slot];
        address holder = l.holders[slot];
        seedOut[seed] = true;
        if (outFrom[holder] == 0) {
            uint256 from = epoch() + 1;
            outFrom[holder] = from;
            emit Out(holder, from);
        }
    }

    /// Pay the holder of slot `slot` of a listed lock what it has been credited and not taken. Anyone may. A holder
    /// that is out for a kept share is paid nothing more (`IsOut`): what it had not taken stays here.
    function claim(bytes32 seed, uint256 slot) external returns (uint256 owed) {
        Lock storage l = locks[seed];
        if (slot >= l.holders.length) revert Nothing();
        address holder = l.holders[slot];
        if (outFrom[holder] != 0) revert IsOut();
        uint256 each = eachOf[seed];
        owed = each - takenOf[seed][slot];
        if (owed == 0) revert Nothing();
        takenOf[seed][slot] = each;
        emit Claimed(seed, slot, holder, owed);
        _send(holder, owed);
    }

    /// `BENCH` epochs more for a holder, from the next epoch or after the bench it already has: each lock it fails
    /// adds its own
    function _bench(address holder, uint256 e) private {
        if (benchTo[holder] > e) {
            // a bench that runs or is to come is made longer, so nothing changes in this epoch
            benchTo[holder] += BENCH;
        } else {
            benchFrom[holder] = e + 1;
            benchTo[holder] = e + 1 + BENCH;
        }
        emit Benched(holder, benchFrom[holder], benchTo[holder]);
    }

    function _send(address to, uint256 amount) private {
        if (!TOKEN.transfer(to, amount)) revert TokenFailed();
    }

    // ── views ──

    /// a holder's maker in this epoch's draws (zero: none)
    function makerOf(address holder) external view returns (address) {
        return _makerAt(holder, epoch());
    }

    /// a lock's state, the epoch it was asked for in, the block it was drawn in, its asker and its beacon
    function lockOf(bytes32 seed)
        external
        view
        returns (State state, uint256 askedIn, uint256 drawnAt, address asker, bytes32 beacon)
    {
        Lock storage l = locks[seed];
        return (l.state, l.askedIn, l.drawnAt, l.asker, l.beacon);
    }

    /// a drawn lock's makers, their holders and the commitments their files are checked against, by slot
    function membersOf(bytes32 seed)
        external
        view
        returns (address[] memory makers, address[] memory holders, bytes32[] memory commitments)
    {
        Lock storage l = locks[seed];
        return (l.makers, l.holders, l.commitments);
    }

    function countOf(bytes32 seed) external view returns (uint256) {
        return locks[seed].makers.length;
    }

    /// the account a lock was asked for: the only one the gate reserves it for
    function askerOf(bytes32 seed) external view returns (address) {
        return locks[seed].asker;
    }

    /// the accounts locks were asked for in an epoch, in order: zero where the lock was drawn or the deposit given back
    function queueOf(uint256 e) external view returns (address[] memory askers) {
        Asking[] storage q = queue[e];
        askers = new address[](q.length);
        for (uint256 i; i < askers.length; ++i) {
            askers[i] = q[i].asker;
        }
    }

    /// Whether a lock has a share shown to be kept, or a member whose holder is out for a share kept in any lock: such
    /// a lock is not listed, and the gate takes no reservation for it.
    function tainted(bytes32 seed) public view returns (bool) {
        if (seedOut[seed]) return true;
        address[] storage h = locks[seed].holders;
        for (uint256 i; i < h.length; ++i) {
            if (outFrom[h[i]] != 0) return true;
        }
        return false;
    }

    /// the locks a holder is at work on, as this epoch's draws count them
    function workingOn(address holder) external view returns (uint256) {
        return _working(holder, epoch());
    }

    /// a maker's commitments: how many it has registered (those registered in this epoch count from the next), the
    /// place its draws start at as stored (`used`: those before it were used by a draw or given up), and whether one
    /// is ready for a draw now. A `disarm` in force that no draw and no later `disarm` has passed is not in `used`;
    /// `ready` counts it.
    function armed(address maker) external view returns (uint256 registered, uint256 used, bool ready) {
        (ready,) = _ready(maker, epoch());
        return (commitmentsOf[maker].length, armedOf[maker].used, ready);
    }

    // ── a block's randomness, from its header ──

    function _hashOf(uint256 n) private view returns (bytes32 h) {
        h = blockhash(n);
        if (h == 0) {
            (bool ok, bytes memory out) = HISTORY.staticcall(abi.encode(n));
            if (ok && out.length == 32) h = bytes32(out);
        }
    }

    /// the `prevrandao` of a block header: its fourteenth field
    function _randao(bytes calldata b) private pure returns (bytes32) {
        uint256 p = uint8(b[0]) > 0xf7 ? uint256(uint8(b[0])) - 0xf6 : 1;
        for (uint256 i; i < 13; ++i) {
            uint256 c = uint8(b[p]);
            if (c < 0x80) ++p;
            else if (c < 0xb8) p += c - 0x7f;
            else if (c < 0xc0) {
                uint256 n = c - 0xb7;
                p += 1 + n + (uint256(bytes32(b[p + 1:p + 1 + n])) >> (256 - 8 * n));
            } else revert BadHeader();
        }
        if (uint8(b[p]) != 0xa0) revert BadHeader();
        return bytes32(b[p + 1:p + 33]);
    }
}
