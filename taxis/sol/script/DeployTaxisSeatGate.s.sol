// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DeployTaxisWeGate} from "./DeployTaxisWeGate.s.sol";
import {TaxisWeGate} from "../src/TaxisWeGate.sol";
import {TaxisLocks} from "../src/TaxisLocks.sol";
import {TaxisSeatDraw, ISeats, ISeatToken, SeatTerms} from "../src/TaxisSeatDraw.sol";
import {TaxisSeatGate} from "../src/TaxisSeatGate.sol";
import {TaxisArt} from "taxis-vault/TaxisArt.sol";

/// @notice Deploys the txBTC gate whose locks are made by the house's maker and makers drawn from staked seats:
///         `TaxisSeatDraw`, `TaxisLocks`, `TaxisSeatGate` and `TaxisArt`, in that order, from four consecutive nonces of the deployer.
///         None has an owner. Everything is fixed here but two amounts, the deposit and the least fee, which one role, the
///         steward, can lower and never raise or set to zero (`TaxisSeatDraw.steward`).
///
///         The gate's own values (relay, size, fees, vkey, words and the rest) come as in `DeployTaxisWeGate`, with kind 2 and
///         lock version 1 only. Its makers are not read from anywhere: they are the draw, whose address is predicted from
///         the deployer's nonce, and the account 1 (`TaxisSeatGate`), and TAXIS_MAKERS is refused. What this adds, each a pin
///         or, on a test chain, a TAXIS_* variable of the same name:
///           SEATS                     the seats contract the draw reads: Starfish's `TacitSeatsV2`. On every chain but the
///                                     test chains its code must hash to `SEATS_CODE_HASH` (the code `test/LiveSeats.sol` holds and the tests run on).
///           DRAWN, LEAST              the most seats drawn for a lock beside the house's maker, and the fewest a lock goes
///                                     ahead with: 5 and 1. So every lock has the house's maker and one to five drawn makers.
///           PER_EPOCH                 locks asked for in one epoch of the seats contract (800 blocks): 4, about 36 a day
///           DEPOSIT                   what asking leaves, in wei of TAC: the makers' pay once the listed lock is reserved,
///                                     or LIST_BLOCKS after it is listed
///           STEWARD                   the first steward: on mainnet the ops multisig (`stewardPin`)
///           SIZE_2 to SIZE_5          the four sizes a lock may be of below SIZE, falling: 1, 0.1, 0.01, 0.001 and
///                                     0.0001 BTC in all, one class of the vault
///           OPEN                      the most locks a drawn holder is at work on at once: 4
///           BENCH                     epochs a holder is left out of the draw for each lock it failed: 9, about a day
///           SHARE_BLOCKS, LIST_BLOCKS blocks after a draw for the shares, and for the vouches (the longer)
///           CHECK_VKEY                the key of the program a share's proof is checked against (taxis/filecheck-guest)
///         These have their values in `pin`, set 2026-12-27: the deposit rests on the price of TAC on 2026-12-25, and the
///         two windows on how long a maker takes to make a full-size file and to check the others' (on a machine of 128
///         threads a full-size file took 1 h 47 min to make, its check proof 56 min and 106 GiB, and the check of it that
///         another maker runs 48 min and 84 GiB). Of these only the deposit can change once deployed, and only downwards. The pool's deploy holds a gate
///         to the same values (`seatValues` in contracts/poolv2/script/DeployPoolV2.s.sol), so a value changed here is
///         changed there too. The check key is `CHECK_VKEY_PIN` and the encoder words are `wordsPin`. The header relay
///         is empty: the run refuses that off a test chain.
///
///         On Ethereum mainnet, from taxis/sol, after `forge build` and with `HEADER_RELAY_PIN` set to the landed relay:
///           TAXIS_DEPLOYER=<deployer> forge script script/DeployTaxisSeatGate.s.sol:DeployTaxisSeatGate --rpc-url <rpc> \
///             --broadcast --account <keystore name> --offline --skip-simulation --gas-estimate-multiplier 105 --slow
///         Four creations, the largest (the gate) with a limit of about 9.5 million gas. The gate is built with the
///         addresses the deployer's next nonces give the draw and the art contract, so from the start of the run until
///         the fourth creation is mined the deployer's key signs nothing else: a transaction of its own in between takes
///         a nonce, the creation that wanted it is refused, and a gate that names an address with no code stays that way
///         (forge does not report it; the check below and the pool's `seatValues` do). Another account's transactions
///         change nothing.
///
///         TAXIS_GATE names a landed gate, and the run then only checks it and what it is wired to. A run that stopped
///         midway is not taken up again: nothing holds value before the last contract lands, so run it afresh.
contract DeployTaxisSeatGate is DeployTaxisWeGate {
    /// Starfish's `TacitSeatsV2` on Ethereum, and the keccak256 of its code there (read 2026-12-25)
    address internal constant SEATS_PIN = 0x000000000001c30175A9c8d3f72CD1b756FcD312;
    bytes32 internal constant SEATS_CODE_HASH = 0xb49dfb74329965aebd77e35733e4cb6c748c68c6c203c153b243db215783a0cf;
    /// The check program's key: the SP1 program key of taxis/filecheck-guest as repro/taxis-guests.sh builds it (ELF sha256
    /// 76d8f39d9cace8e20834b3b57716ada58676a6af7a49817c7f72a4e42f7205ce), as `taxis-filecheck-prove vkey` prints it
    bytes32 internal constant CHECK_VKEY_PIN = 0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852;
    /// what `TaxisSeatGate` adds to its class's profile
    bytes32 internal constant SEAT_PROFILE = keccak256("tacit-txbtc/seat/profile/v1");
    /// the most members of a lock, the house's maker among them (`TaxisSeatDraw.MAX_MEMBERS`; the deploy test ties the two)
    uint256 internal constant MAX_MEMBERS = 16;

    struct Stack {
        TaxisSeatDraw draw;
        TaxisLocks locks;
        TaxisSeatGate gate;
    }

    Stack internal _stack;
    /// where this run's draw is, or will be: the first of the gate's two makers
    address internal _drawAt;
    /// where this run's art contract is, or will be
    address internal _artAt;

    function stack() external view returns (Stack memory) {
        return _stack;
    }

    function seatsPin() public view virtual returns (address) {
        return SEATS_PIN;
    }

    /// The reserve zap the gate takes reservations from, for the zap's own caller: a `TaxisReserveZap` of this build,
    /// deployed before the gate with its router. Zero: no zap, and a lock is reserved by its asker alone.
    function zapPin() public view virtual returns (address) {
        return address(0);
    }

    function checkVkeyPin() public view virtual returns (bytes32) {
        return CHECK_VKEY_PIN;
    }

    /// a lock takes 1 BTC (`SIZE`) or 0.1, 0.01, 0.001 or 0.0001 BTC (`SIZE_2` to `SIZE_5`): the fee and the deposit are
    /// the same for each
    function smallerSizes() public view virtual override returns (uint64[] memory s) {
        s = new uint64[](4);
        s[0] = _smaller("SIZE_2", "TAXIS_SIZE_2");
        s[1] = _smaller("SIZE_3", "TAXIS_SIZE_3");
        s[2] = _smaller("SIZE_4", "TAXIS_SIZE_4");
        s[3] = _smaller("SIZE_5", "TAXIS_SIZE_5");
    }

    function _smaller(string memory name, string memory envName) private view returns (uint64) {
        uint256 v = _num(name, envName);
        require(v != 0 && v <= type(uint64).max, "a smaller size is zero or does not fit");
        return uint64(v);
    }

    function pin(string memory name) public view virtual override returns (uint256) {
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("KIND")) return KIND_BURN_VERSIONED;
        if (n == keccak256("LOCK_VERSION")) return 1;
        // 2030-01-01 00:00 UTC
        if (n == keccak256("HORIZON")) return 1_893_456_000;
        // a payment: 6 Bitcoin blocks and 300 Ethereum blocks, then 6 hours and 12 Bitcoin blocks before it is issued
        if (n == keccak256("CONFIRMATIONS")) return 6;
        if (n == keccak256("DELAY")) return 300;
        if (n == keccak256("MINT_WAIT")) return 6 hours;
        if (n == keccak256("MINT_CONFIRMATIONS")) return 12;
        // a reservation made FEE_STEP (48 minutes) or more after the one before pays the least fee, so 30 a day evenly
        // spaced, as many as PER_DAY issues, leave it there; faster ones raise it, and a day's worth of heat doubles it
        if (n == keccak256("FEE_DOUBLING")) return 1 days;
        if (n == keccak256("FEE_STEP")) return 2880;
        // a lock of 1 BTC, 0.1, 0.01, 0.001 or 0.0001; at most 30 locks issued in 24 hours (30 BTC a day if every one is
        // of the largest size), and a reservation from 10 TAC
        if (n == keccak256("SIZE")) return 100_000_000;
        if (n == keccak256("SIZE_2")) return 10_000_000;
        if (n == keccak256("SIZE_3")) return 1_000_000;
        if (n == keccak256("SIZE_4")) return 100_000;
        if (n == keccak256("SIZE_5")) return 10_000;
        if (n == keccak256("PER_DAY")) return 30;
        if (n == keccak256("MIN_FEE")) return 10e18;
        // the house's maker and one to five drawn; four asked for an epoch; 25 TAC to the makers of a listed lock, paid
        // at its reservation or LIST_BLOCKS after it is listed
        if (n == keccak256("DRAWN")) return 5;
        if (n == keccak256("LEAST")) return 1;
        if (n == keccak256("PER_EPOCH")) return 4;
        if (n == keccak256("DEPOSIT")) return 25e18;
        // a drawn holder is at work on four locks at most; epochs of 800 blocks: about a day out of the draw a failed lock
        if (n == keccak256("OPEN")) return 4;
        if (n == keccak256("BENCH")) return 9;
        // blocks of 12 seconds: 12 hours for the shares, 48 from the draw for the vouches
        if (n == keccak256("SHARE_BLOCKS")) return 3600;
        if (n == keccak256("LIST_BLOCKS")) return 14_400;
        return super.pin(name);
    }

    /// the gate's two makers: the draw and the account 1 (before a run, the draw this deployer's next nonce gives)
    function makersPin() public view virtual override returns (address[] memory m) {
        m = new address[](2);
        m[0] = _drawAt != address(0) ? _drawAt : createAddress(deployer(), vm.getNonce(deployer()));
        m[1] = address(1);
    }

    function _gateName() internal pure override returns (string memory) {
        return "TaxisSeatGate";
    }

    function _profile(TaxisWeGate g, TaxisLocks ll, Wiring memory w, bytes memory prefix) internal view override returns (bytes32) {
        return keccak256(abi.encode(super._profile(g, ll, w, prefix), SEAT_PROFILE));
    }

    function _set(string memory name) internal view returns (uint256 v) {
        v = _num(name, string.concat("TAXIS_", name));
        require(v != 0, string.concat("TAXIS_", name, " is zero"));
    }

    /// The seats contract. It must have code; off the test chains it must be the code the tests run on.
    function seats() public view returns (ISeats s) {
        s = ISeats(_addr("TAXIS_SEATS", seatsPin()));
        require(address(s).code.length != 0, "there is no seats contract at the seats address on this chain");
        if (!isTestChain(block.chainid)) {
            require(address(s).codehash == SEATS_CODE_HASH, "the seats contract's code is not the pinned one");
        }
    }

    /// The first steward: on Ethereum the ops multisig (contracts/deployments/1.json `engineAdmin`).
    function stewardPin() public view virtual returns (address) {
        return block.chainid == 1 ? 0x006CD14F36F65eCbB29b2519cCBe63A0DC8549F2 : address(0);
    }

    function terms() public view returns (SeatTerms memory t) {
        t.deposit = _set("DEPOSIT");
        t.steward = _addr("TAXIS_STEWARD", stewardPin());
        require(t.steward != address(0) || isTestChain(block.chainid), "no steward: off the test chains one is pinned");
        t.drawn = _set("DRAWN");
        t.least = _set("LEAST");
        t.perEpoch = _set("PER_EPOCH");
        t.open = _set("OPEN");
        t.bench = _set("BENCH");
        t.shareBlocks = _set("SHARE_BLOCKS");
        t.listBlocks = _set("LIST_BLOCKS");
        t.checkVkey = _b32("TAXIS_CHECK_VKEY", checkVkeyPin());
        require(t.checkVkey != bytes32(0), "the check key is zero");
        require(t.drawn + 1 <= MAX_MEMBERS, "TAXIS_DRAWN is above 15: a lock has at most 16 makers, the house's among them");
        require(t.least <= t.drawn, "TAXIS_LEAST is above TAXIS_DRAWN");
        require(t.listBlocks >= 2 * t.shareBlocks, "TAXIS_LIST_BLOCKS must be at least twice TAXIS_SHARE_BLOCKS: the vouches have as long as the shares");
    }

    function run() external override returns (address locks, address gate, Wiring memory w) {
        require(envAddr("TAXIS_LOCKS", address(0)) == address(0), "a stopped run is not taken up here: run it afresh");
        require(
            envAddrs("TAXIS_MAKERS", new address[](0)).length == 0, "the seat gate's makers are its draw and the account 1: TAXIS_MAKERS is not read"
        );
        address existing = envAddr("TAXIS_GATE", address(0));
        Stack memory s;
        if (existing != address(0)) {
            require(existing.code.length != 0, "TAXIS_GATE has no code on this chain");
            s.gate = TaxisSeatGate(existing);
            s.draw = s.gate.DRAW();
            s.locks = s.gate.locks();
            _drawAt = address(s.draw);
            w = wiring();
            _checkStack(s, w, terms());
        } else {
            address from = deployer();
            require(from != address(0), "TAXIS_DEPLOYER is not set");
            uint256 n = vm.getNonce(from);
            _drawAt = createAddress(from, n);
            address gateAt = createAddress(from, n + 2);
            _artAt = createAddress(from, n + 3);
            w = wiring();
            require(w.version.kind == KIND_BURN_VERSIONED && w.version.lockVersion == 1, "the seat gate is kind 2, lock version 1");
            require(w.version.horizon > block.timestamp, "TAXIS_HORIZON is not a date ahead");
            SeatTerms memory t = terms();
            ISeats seats_ = seats();
            vm.startBroadcast(from);
            s.draw = new TaxisSeatDraw(seats_, gateAt, ISeatToken(w.fees.token), t);
            s.locks = TaxisLocks(_newLocks(w, gateAt));
            s.gate = _newSeatGate(s, w);
            address artAt = address(new TaxisArt());
            vm.stopBroadcast();
            require(artAt == _artAt, "the art contract landed at an address other than predicted");
            require(address(s.draw) == _drawAt, "the draw landed at an address other than predicted");
            require(address(s.gate) == gateAt, "the gate landed at an address other than predicted");
            _checkStack(s, w, t);
        }
        _stack = s;
        (locks, gate) = (address(s.locks), address(s.gate));
        _print(gate, locks, w);
        _log("draw", address(s.draw));
        _log("seats", address(s.draw.SEATS()));
        _log("blocks in an epoch", s.draw.SPAN());
        _log("seats drawn at most", s.draw.DRAWN());
        _log("seats drawn at least", s.draw.LEAST());
        _log("asked for in an epoch at most", s.draw.PER_EPOCH());
        _log("locks a holder is at work on at most", s.draw.OPEN());
        _log("deposit (wei)", s.draw.askDeposit());
        _log("steward", s.draw.steward());
        _log("bench (epochs)", s.draw.BENCH());
        _log("share blocks", s.draw.SHARE_BLOCKS());
        _log("list blocks", s.draw.LIST_BLOCKS());
        _log("check vkey", s.draw.CHECK_VKEY());
        _log("reserve zap (zero: none)", s.gate.ZAP());
        _log("art", s.gate.art());
    }

    function _newSeatGate(Stack memory s, Wiring memory w) internal returns (TaxisSeatGate) {
        return new TaxisSeatGate(
            w.genesis, s.locks, s.draw, w.sizes, w.makers, w.gateVkey, w.words, w.perDay, w.mintWait, w.mintConfirmations, w.fees, w.version, zapPin(), _artAt
        );
    }

    /// The gate and its locks as `DeployTaxisWeGate` checks them (the gate's makers are the draw and the account 1, and its
    /// profile is the seat gate's), then the draw: this build's code, tied to the gate, the token and the seats contract, with
    /// the terms asked for.
    function _checkStack(Stack memory s, Wiring memory w, SeatTerms memory t) internal view {
        require(w.version.kind == KIND_BURN_VERSIONED && w.version.lockVersion == 1, "the seat gate is kind 2, lock version 1");
        _check(address(s.gate), address(s.locks), w);
        require(sameCode(address(s.draw), "TaxisSeatDraw.sol", "TaxisSeatDraw"), "draw code is not this build's TaxisSeatDraw");
        require(address(s.gate.DRAW()) == address(s.draw) && s.draw.GATE() == address(s.gate), "the gate and the draw do not name each other");
        require(address(s.draw.TOKEN()) == w.fees.token, "draw token");
        ISeats seats_ = seats();
        require(address(s.draw.SEATS()) == address(seats_), "draw seats");
        require(s.draw.SPAN() == seats_.SLOT_BLOCKS() * seats_.EPOCH_SLOTS(), "draw epoch");
        require(s.draw.steward() == t.steward && s.draw.nextSteward() == address(0), "steward");
        require(s.draw.askDeposit() == t.deposit && s.draw.PER_EPOCH() == t.perEpoch && s.draw.BENCH() == t.bench, "draw terms");
        require(s.draw.OPEN() == t.open, "draw open locks");
        require(s.draw.DRAWN() == t.drawn && s.draw.LEAST() == t.least, "draw members");
        require(s.draw.SHARE_BLOCKS() == t.shareBlocks && s.draw.LIST_BLOCKS() == t.listBlocks, "draw windows");
        require(s.draw.CHECK_VKEY() == t.checkVkey, "draw check key");
        require(sameCode(s.gate.art(), "TaxisArt.sol", "TaxisArt"), "art code is not this build's TaxisArt");
        address zap = zapPin();
        require(s.gate.ZAP() == zap, "the gate's zap is not the one pinned");
        require(zap == address(0) || sameCode(zap, "TaxisReserveZap.sol", "TaxisReserveZap"), "zap code is not this build's TaxisReserveZap");
    }
}
