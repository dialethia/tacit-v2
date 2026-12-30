// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TaxisLocks, IBitcoinHeaderRelay} from "../src/TaxisLocks.sol";
import {RelayPinned} from "relay-pin/RelayPinned.sol";
import {TaxisWeGate} from "../src/TaxisWeGate.sol";
import {FeeTerms} from "../src/FeeTerms.sol";
import {TaxisLock} from "taxis-vault/TaxisLock.sol";
import {TaxisVault} from "taxis-vault/TaxisVault.sol";
import {TaxisToken} from "taxis-vault/TaxisToken.sol";

interface Vm {
    function startBroadcast(address) external;
    function stopBroadcast() external;
    function getNonce(address) external view returns (uint64);
    function envExists(string calldata) external view returns (bool);
    function envAddress(string calldata) external view returns (address);
    function envUint(string calldata) external view returns (uint256);
    function envBytes32(string calldata) external view returns (bytes32);
    function envAddress(string calldata, string calldata) external view returns (address[] memory);
    function envUint(string calldata, string calldata) external view returns (uint256[] memory);
    function getDeployedCode(string calldata) external view returns (bytes memory);
    function exists(string calldata) external view returns (bool);
    function readFile(string calldata) external view returns (string memory);
    function projectRoot() external view returns (string memory);
    function keyExistsJson(string calldata, string calldata) external view returns (bool);
    function parseJsonKeys(string calldata, string calldata) external view returns (string[] memory);
    function parseJson(string calldata, string calldata) external view returns (bytes memory);
}

interface IToken {
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
}

/// @notice Deploys the txBTC gate: a TaxisLocks that only the gate reserves on, then the TaxisWeGate, which makes its own NFT
///         lock and its own vault. It has no owner, no setters and no upgrade path, so everything is fixed here, and nothing
///         about the deploy can be changed afterwards. The class token of the gate (`txBTC-0x...`, 8 decimals, one unit to a
///         satoshi) is made by the vault when the first NFT goes in, and takes its name from the class, so no symbol is set here.
///
///         The gate and its locks name each other (the locks' RESERVER is the gate; the gate reads it in its constructor), so
///         the gate's address is predicted from the deployer's nonce: locks at nonce n, the gate at n+1. The run refuses unless
///         the gate lands exactly there.
///
///         What it is wired to, and where each value comes from:
///           genesis       GENESIS_PIN: Bitcoin mainnet's genesis block hash, in the order explorers show it. The class of the
///                         gate is of that network.
///           header relay  HEADER_RELAY_PIN: a Bitcoin header relay with `canonicalSince` (`IBitcoinHeaderRelay` in
///                         taxis/sol/src/TaxisLocks.sol). It must have code.
///           kind          KIND_PIN: 1 (the lock opens with a signature by the key it is redeemed for) or 2 (the redeemer commits a key that
///                         is the hash of a secret it holds). For kind 2, LOCK_VERSION_PIN and HORIZON_PIN name what the lock rests on and
///                         the date (unix seconds, UTC) from which it is at risk, which must still be ahead when the gate is deployed; kind 1
///                         has neither, and none may be named for it.
///           lock version  For kind 2: 1 is the flat lock (a taproot output: `TaxisLocks` and `TaxisWeGate`).
///           gate vkey     GATE_VKEY_PIN: the SP1 program key of the gate program, an element of BLS12-381's scalar field.
///           words         `wordsPin()`: the encoder's nine header words, in `file::write_header` order. `unknowns` and `jr` come from
///                         the size of the BLS12-381 wrap key's Groth16 system.
///           TAC           TAC_PIN: the token reservation fees are paid in. It must have code; on Ethereum it must also have symbol TAC
///                         and 18 decimals.
///           makers        `makersPin()`: the fixed maker set, 2 to 16 distinct addresses.
///           size, cap     SIZE_PIN and PER_DAY_PIN, the locks' depth (CONFIRMATIONS_PIN, in Bitcoin blocks) and wait (DELAY_PIN, in Ethereum blocks), the gate's
///                         wait and depth for minting (MINT_WAIT_PIN in seconds, MINT_CONFIRMATIONS_PIN) and the reservation fee's terms
///                         (MIN_FEE_PIN in TAC wei, FEE_DOUBLING_PIN and FEE_STEP_PIN in seconds). The fee token and these terms are stored
///                         as immutables: no owner or admin can change them after the deploy.
///                         TaxisLocks itself refuses fewer than 6 confirmations or a delay under 300 blocks on chain id 1; TaxisWeGate refuses a
///                         mint wait under 1 hour or under 12 mint confirmations there.
///
///         On any chain but the test chains below, a zero pin makes the run refuse, and a TAXIS_* environment variable may only repeat
///         a pin. A TEST CHAIN (Sepolia, Holesky, Hoodi, anvil) takes each value from the environment, the pin being the default
///         (TAXIS_GENESIS, TAXIS_HEADER_RELAY, TAXIS_KIND, TAXIS_LOCK_VERSION, TAXIS_HORIZON, TAXIS_GATE_VKEY, TAXIS_WORDS and
///         TAXIS_MAKERS comma-separated, TAXIS_SIZE, TAXIS_PER_DAY, TAXIS_CONFIRMATIONS, TAXIS_DELAY, TAXIS_MINT_WAIT,
///         TAXIS_MINT_CONFIRMATIONS, TAXIS_TAC, TAXIS_MIN_FEE, TAXIS_FEE_DOUBLING, TAXIS_FEE_STEP), so a test deploy needs no edit
///         of this file. Nothing about a test deploy is a claim about a mainnet one.
///
///         A dry run needs no key:
///           TAXIS_DEPLOYER=0x... forge script script/DeployTaxisWeGate.s.sol --fork-url $SEPOLIA_RPC   (values as above)
///         The deploy adds --broadcast and the deployer's key (--private-key, or --account for a keystore).
///
///         A run that stopped after the locks is taken up by naming the landed locks in TAXIS_LOCKS: the gate is then predicted from
///         the deployer's current nonce, and the locks are held to the same wiring. Use TAXIS_GATE to name a landed gate and the run
///         only checks it.
contract DeployTaxisWeGate {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    /// Bitcoin mainnet's genesis block hash, in the order explorers show it. The class of the gate is of that network.
    bytes32 internal constant GENESIS_PIN = 0x000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f;
    /// The Bitcoin header relay, one with `canonicalSince`. Checked for code and for that function at run time.
    address internal constant HEADER_RELAY_PIN = 0x0000000000024B36941acB26F3a1B23049189947;
    /// The TAC ERC-20 on Ethereum mainnet (contracts/deployments/1.json tacToken).
    address internal constant TAC_PIN = 0xA1313eb9f3A445606D9583bcAc3ebeB56a858279;
    /// The gate program's SP1 key: the `vkey` of taxis/gate/mainnet-pin.json, which taxis/gate/build-mainnet.sh rebuilds
    /// from source (the deploy test ties the two). A change to the program unsets both: the file then holds no key, this
    /// is zero, and the run refuses a real chain until the new build's key is written to both.
    uint256 internal constant GATE_VKEY_PIN = 0x00696769857076d79a345ccce4a4af027f178d00815cc516c2c8b61748c48c81;
    uint256 internal constant KIND_PIN = 0;
    uint256 internal constant LOCK_VERSION_PIN = 0;
    uint256 internal constant HORIZON_PIN = 0;
    uint256 internal constant SIZE_PIN = 0;
    uint256 internal constant PER_DAY_PIN = 0;
    uint256 internal constant CONFIRMATIONS_PIN = 0;
    uint256 internal constant DELAY_PIN = 0;
    uint256 internal constant MINT_WAIT_PIN = 0;
    uint256 internal constant MINT_CONFIRMATIONS_PIN = 0;
    uint256 internal constant MIN_FEE_PIN = 0;
    uint256 internal constant FEE_DOUBLING_PIN = 0;
    uint256 internal constant FEE_STEP_PIN = 0;

    uint256 internal constant MAX_MAKERS = 16;
    /// the statement kinds a gate lists: `TaxisWeGate.KIND_BURN_PLAIN` and `TaxisWeGate.KIND_BURN_VERSIONED` (the deploy test ties both)
    uint256 internal constant KIND_BURN_PLAIN = 1;
    uint256 internal constant KIND_BURN_VERSIONED = 2;
    /// BLS12-381's scalar field: the gate vkey is a public input, an element of it (TaxisWeGate refuses one that is not)
    uint256 internal constant FR = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001;

    function genesisPin() public view virtual returns (bytes32) {
        return GENESIS_PIN;
    }

    function headerRelayPin() public view virtual returns (address) {
        return HEADER_RELAY_PIN;
    }

    function gateVkeyPin() public view virtual returns (uint256) {
        return GATE_VKEY_PIN;
    }

    /// The nine header words (`file::write_header` order: unknowns, n, k1, k2, jq, jr, k, d_r, g), set 2026-12-27: the level's
    /// own (`lock::TABLE4_G112`), and the unknowns and jr the encoder gives a lock's statement under the sealed key
    /// (`lock::check_pool_header`). The run refuses a zero word.
    function wordsPin() public view virtual returns (uint64[9] memory w) {
        w = [uint64(946_275), 4864, 152, 16, 11, 8, 75, 64, 111_128_001_578_143_158];
    }

    /// The fixed maker set. The run refuses unless it names 2 to 16 distinct addresses.
    function makersPin() public view virtual returns (address[] memory m) {}

    /// The sizes a payment may be of beside SIZE, largest first, each smaller than the one before. None here: a script
    /// that deploys a gate of several sizes names them.
    function smallerSizes() public view virtual returns (uint64[] memory) {
        return new uint64[](0);
    }

    function pin(string memory name) public view virtual returns (uint256) {
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("KIND")) return KIND_PIN;
        if (n == keccak256("LOCK_VERSION")) return LOCK_VERSION_PIN;
        if (n == keccak256("HORIZON")) return HORIZON_PIN;
        if (n == keccak256("SIZE")) return SIZE_PIN;
        if (n == keccak256("PER_DAY")) return PER_DAY_PIN;
        if (n == keccak256("CONFIRMATIONS")) return CONFIRMATIONS_PIN;
        if (n == keccak256("DELAY")) return DELAY_PIN;
        if (n == keccak256("MINT_WAIT")) return MINT_WAIT_PIN;
        if (n == keccak256("MINT_CONFIRMATIONS")) return MINT_CONFIRMATIONS_PIN;
        if (n == keccak256("MIN_FEE")) return MIN_FEE_PIN;
        if (n == keccak256("FEE_DOUBLING")) return FEE_DOUBLING_PIN;
        if (n == keccak256("FEE_STEP")) return FEE_STEP_PIN;
        revert("unknown pin");
    }

    /// Where the optional variables are read from (virtual so a test supplies its own without touching the process environment).
    /// A variable that is not set gives `dflt`; one that is set and does not parse stops the run (forge's `envOr` would give
    /// `dflt` for it, so a mistyped value would read as "not set").
    function envAddr(string memory name, address dflt) public view virtual returns (address) {
        return vm.envExists(name) ? vm.envAddress(name) : dflt;
    }

    function envNum(string memory name, uint256 dflt) public view virtual returns (uint256) {
        return vm.envExists(name) ? vm.envUint(name) : dflt;
    }

    function envB32(string memory name, bytes32 dflt) public view virtual returns (bytes32) {
        return vm.envExists(name) ? vm.envBytes32(name) : dflt;
    }

    function envAddrs(string memory name, address[] memory dflt) public view virtual returns (address[] memory) {
        return vm.envExists(name) ? vm.envAddress(name, ",") : dflt;
    }

    function envNums(string memory name, uint256[] memory dflt) public view virtual returns (uint256[] memory) {
        return vm.envExists(name) ? vm.envUint(name, ",") : dflt;
    }

    function deployer() public view virtual returns (address) {
        return vm.envAddress("TAXIS_DEPLOYER");
    }

    function isTestChain(uint256 id) public pure returns (bool) {
        return id == 11155111 || id == 17000 || id == 560048 || id == 31337;
    }

    struct Wiring {
        address deployer;
        IBitcoinHeaderRelay relay;
        bytes32 genesis;
        uint256 confirmations;
        uint256 delay;
        uint256 mintWait;
        uint256 mintConfirmations;
        uint64 size;
        uint64[] sizes;
        uint256 gateVkey;
        uint64[9] words;
        address[] makers;
        uint256 perDay;
        FeeTerms fees;
        TaxisWeGate.Version version;
    }

    struct Plan {
        address locks;
        bool deployLocks;
        address gate;
    }

    // ---- the value of one setting: pinned, or (on a test chain) from the environment with the pin as default

    function _num(string memory name, string memory envName) internal view returns (uint256 v) {
        uint256 p = pin(name);
        if (isTestChain(block.chainid)) {
            v = envNum(envName, p);
        } else {
            require(p != 0, string.concat("no value is pinned in this script yet for ", envName));
            v = envNum(envName, p);
            require(v == p, string.concat(envName, " is not the pin in the script"));
        }
    }

    function _addr(string memory envName, address p) internal view returns (address v) {
        if (isTestChain(block.chainid)) return envAddr(envName, p);
        require(p != address(0), string.concat("no value is pinned in this script yet for ", envName));
        v = envAddr(envName, p);
        require(v == p, string.concat(envName, " is not the pin in the script"));
    }

    function _b32(string memory envName, bytes32 p) internal view returns (bytes32 v) {
        if (isTestChain(block.chainid)) return envB32(envName, p);
        require(p != bytes32(0), string.concat("no value is pinned in this script yet for ", envName));
        v = envB32(envName, p);
        require(v == p, string.concat(envName, " is not the pin in the script"));
    }

    /// Off a test chain the locks are fixed to this relay for good, so it is the suite's own, from the pinned checkpoint.
    /// (Virtual so tests of the rest of the script can stand in a mock relay.)
    function _checkRelay(address relay) internal view virtual {
        RelayPinned.check(relay);
    }

    /// The wiring this run is told to build, with every refusal that does not need the deployer's nonce.
    function wiring() public view returns (Wiring memory w) {
        w.deployer = deployer();
        require(w.deployer != address(0), "TAXIS_DEPLOYER is not set");
        w.relay = IBitcoinHeaderRelay(_addr("TAXIS_HEADER_RELAY", headerRelayPin()));
        require(address(w.relay).code.length != 0, "there is no header relay at the relay address on this chain");
        (bool hasSince, bytes memory since) = address(w.relay).staticcall(abi.encodeCall(IBitcoinHeaderRelay.canonicalSince, (bytes32(0))));
        require(hasSince && since.length == 32, "the header relay has no canonicalSince");
        if (!isTestChain(block.chainid)) _checkRelay(address(w.relay));
        w.genesis = _b32("TAXIS_GENESIS", genesisPin());
        require(w.genesis != bytes32(0), "the genesis hash is zero");

        w.confirmations = _num("CONFIRMATIONS", "TAXIS_CONFIRMATIONS");
        w.delay = _num("DELAY", "TAXIS_DELAY");
        w.mintWait = _num("MINT_WAIT", "TAXIS_MINT_WAIT");
        w.mintConfirmations = _num("MINT_CONFIRMATIONS", "TAXIS_MINT_CONFIRMATIONS");
        require(w.mintConfirmations != 0, "TAXIS_MINT_CONFIRMATIONS must be at least 1");
        require(w.confirmations != 0, "TAXIS_CONFIRMATIONS must be at least 1");
        require(w.confirmations <= 432, "TAXIS_CONFIRMATIONS is above the locks' MAX_CONFIRMATIONS (432)");
        require(w.delay <= 50_400, "TAXIS_DELAY is above the locks' MAX_DELAY (50,400)");
        uint256 size = _num("SIZE", "TAXIS_SIZE");
        require(size != 0 && size <= 2_100_000_000_000_000, "TAXIS_SIZE is zero or above 21 million bitcoin in sats");
        w.size = uint64(size);
        // the sizes, largest first: SIZE, then the smaller ones this script names
        uint64[] memory smaller = smallerSizes();
        require(smaller.length < 8, "more than 8 sizes");
        w.sizes = new uint64[](1 + smaller.length);
        w.sizes[0] = w.size;
        for (uint256 i; i < smaller.length; ++i) {
            require(smaller[i] != 0 && smaller[i] < w.sizes[i], "a smaller size is zero or does not fall from the one before");
            w.sizes[i + 1] = smaller[i];
        }
        w.perDay = _num("PER_DAY", "TAXIS_PER_DAY");
        require(w.perDay != 0, "TAXIS_PER_DAY is zero");
        w.version = _version();
        w.fees = _feeTerms();

        // the gate key
        uint256 vkey = gateVkeyPin();
        if (isTestChain(block.chainid)) {
            w.gateVkey = envNum("TAXIS_GATE_VKEY", vkey);
        } else {
            require(vkey != 0, "no value is pinned in this script yet for the gate vkey");
            w.gateVkey = envNum("TAXIS_GATE_VKEY", vkey);
            require(w.gateVkey == vkey, "TAXIS_GATE_VKEY is not the pin in the script");
        }
        require(w.gateVkey != 0, "the gate vkey is zero");
        require(w.gateVkey < FR, "the gate vkey is not a field element");

        // the nine words
        uint64[9] memory pinned = wordsPin();
        uint256[] memory said = envNums("TAXIS_WORDS", new uint256[](0));
        if (isTestChain(block.chainid) && said.length != 0) {
            require(said.length == 9, "TAXIS_WORDS is nine numbers");
            for (uint256 i; i < 9; ++i) {
                require(said[i] <= type(uint64).max, "a word does not fit u64");
                w.words[i] = uint64(said[i]);
            }
        } else {
            w.words = pinned;
            if (said.length != 0) {
                require(said.length == 9, "TAXIS_WORDS is nine numbers");
                for (uint256 i; i < 9; ++i) require(said[i] == pinned[i], "TAXIS_WORDS is not the pin in the script");
            }
        }
        for (uint256 i; i < 9; ++i) {
            require(w.words[i] != 0, "the encoder words are not set (they come with the wrap key)");
        }

        // the makers
        address[] memory pm = makersPin();
        address[] memory sm = envAddrs("TAXIS_MAKERS", new address[](0));
        if (isTestChain(block.chainid) && sm.length != 0) {
            w.makers = sm;
        } else {
            w.makers = pm;
            if (sm.length != 0) {
                require(sm.length == pm.length, "TAXIS_MAKERS is not the pin in the script");
                for (uint256 i; i < sm.length; ++i) require(sm[i] == pm[i], "TAXIS_MAKERS is not the pin in the script");
            }
        }
        require(w.makers.length >= 2 && w.makers.length <= MAX_MAKERS, "the maker set must be 2 to 16 addresses");
        for (uint256 i; i < w.makers.length; ++i) {
            require(w.makers[i] != address(0), "a maker is the zero address");
            for (uint256 j; j < i; ++j) require(w.makers[i] != w.makers[j], "a maker is named twice");
        }
    }

    /// The kind of lock the gate lists. Kind 1 has no lock version and no horizon, and none may be named for it; kind 2 names both,
    /// and its horizon is a date still ahead.
    function _version() internal view returns (TaxisWeGate.Version memory v) {
        uint256 kind = _num("KIND", "TAXIS_KIND");
        require(
            kind == KIND_BURN_PLAIN || kind == KIND_BURN_VERSIONED,
            "TAXIS_KIND is 1 (a signed key) or 2 (a committed key)"
        );
        v.kind = uint32(kind);
        if (kind == KIND_BURN_PLAIN) {
            require(
                pin("LOCK_VERSION") == 0 && pin("HORIZON") == 0 && envNum("TAXIS_LOCK_VERSION", 0) == 0
                    && envNum("TAXIS_HORIZON", 0) == 0,
                "kind 1 has no lock version and no horizon"
            );
            return v;
        }
        uint256 lockVersion = _num("LOCK_VERSION", "TAXIS_LOCK_VERSION");
        uint256 horizon = _num("HORIZON", "TAXIS_HORIZON");
        require(lockVersion != 0 && lockVersion <= type(uint16).max, "TAXIS_LOCK_VERSION is zero or does not fit u16");
        require(horizon <= type(uint64).max, "TAXIS_HORIZON does not fit u64");
        require(horizon != 0, "TAXIS_HORIZON is zero: kind 2 names a date");
        v.lockVersion = uint16(lockVersion);
        v.horizon = uint64(horizon);
    }

    /// The fee token and the terms of the reservation fee. The token must have code, and off the test chains it must read back as TAC.
    function _feeTerms() internal view returns (FeeTerms memory f) {
        f.token = _addr("TAXIS_TAC", TAC_PIN);
        require(f.token.code.length != 0, "there is no token at the TAC address on this chain");
        if (!isTestChain(block.chainid)) {
            require(keccak256(bytes(IToken(f.token).symbol())) == keccak256("TAC"), "the token at the TAC address is not TAC");
            require(IToken(f.token).decimals() == 18, "TAC's decimals");
        }
        uint256 minFee = _num("MIN_FEE", "TAXIS_MIN_FEE");
        uint256 doubling = _num("FEE_DOUBLING", "TAXIS_FEE_DOUBLING");
        uint256 step = _num("FEE_STEP", "TAXIS_FEE_STEP");
        require(minFee != 0 && minFee <= type(uint96).max, "TAXIS_MIN_FEE is zero or does not fit u96");
        require(doubling != 0 && doubling <= type(uint32).max, "TAXIS_FEE_DOUBLING is zero or does not fit u32");
        require(step != 0 && step <= type(uint32).max, "TAXIS_FEE_STEP is zero or does not fit u32");
        f.minFee = uint96(minFee);
        f.doubling = uint32(doubling);
        f.step = uint32(step);
    }

    /// Where the locks and the gate will be, given the deployer's nonce and whether a landed locks contract was named.
    function plan(Wiring memory w) public view returns (Plan memory p) {
        uint64 n = vm.getNonce(w.deployer);
        p.locks = envAddr("TAXIS_LOCKS", address(0));
        if (p.locks == address(0)) {
            // locks at n, the gate at n+1
            p.deployLocks = true;
            p.locks = createAddress(w.deployer, n);
            p.gate = createAddress(w.deployer, uint256(n) + 1);
        } else {
            require(p.locks.code.length != 0, "TAXIS_LOCKS has no code on this chain");
            // the gate is the account the locks reserve for, and the deployer's next transaction: read it there
            address reserver = TaxisLocks(p.locks).RESERVER();
            require(reserver == createAddress(w.deployer, n), "TAXIS_LOCKS does not reserve for the gate this nonce predicts");
            p.gate = reserver;
        }
    }

    /// With TAXIS_GATE, only checks the landed gate. Otherwise deploys the locks (unless TAXIS_LOCKS names landed ones) and the
    /// gate, each at the address predicted from the deployer's nonce, then checks and prints the result.
    function run() external virtual returns (address locks, address gate, Wiring memory w) {
        w = wiring();
        address existing = envAddr("TAXIS_GATE", address(0));
        if (existing != address(0)) {
            // only check a gate that already landed; nothing is sent
            require(existing.code.length != 0, "TAXIS_GATE has no code on this chain");
            gate = existing;
            locks = address(TaxisWeGate(gate).locks());
            _check(gate, locks, w);
            _print(gate, locks, w);
            return (locks, gate, w);
        }
        // a gate is deployed only while its horizon is ahead; a landed one is checked whatever the date
        require(w.version.horizon == 0 || w.version.horizon > block.timestamp, "TAXIS_HORIZON is not a date ahead");
        Plan memory p = plan(w);
        locks = p.locks;
        gate = p.gate;
        vm.startBroadcast(w.deployer);
        if (p.deployLocks) {
            address made = _newLocks(w, gate);
            require(made == locks, "the locks landed at an address other than predicted");
        }
        address landed = _newGate(locks, w);
        vm.stopBroadcast();
        require(landed == gate, "the gate landed at an address other than predicted");
        _check(gate, locks, w);
        _print(gate, locks, w);
    }

    function _newLocks(Wiring memory w, address gate) internal returns (address) {
        return address(new TaxisLocks(w.relay, w.confirmations, w.delay, gate));
    }

    function _newGate(address locks, Wiring memory w) internal returns (address) {
        return address(
            new TaxisWeGate(
                w.genesis,
                TaxisLocks(locks),
                w.sizes,
                w.makers,
                w.gateVkey,
                w.words,
                w.perDay,
                w.mintWait,
                w.mintConfirmations,
                w.fees,
                w.version
            )
        );
    }

    /// Reverts unless the landed gate, its locks, its NFT lock, its vault and the vault's wrapper implementation are this
    /// build's code (the bytes of immutables aside), the gate and its locks read back the wiring asked for, and the gate's
    /// `PROFILE` is the one this wiring gives.
    function check(address gate, address locks, Wiring memory w) public view {
        _check(gate, locks, w);
    }

    /// the contract the gate is built from
    function _gateName() internal pure virtual returns (string memory) {
        return "TaxisWeGate";
    }

    function _check(address gate, address locks, Wiring memory w) internal view {
        require(gate.code.length != 0 && locks.code.length != 0, "the gate or its locks are not on chain");
        string memory name = _gateName();
        require(sameCode(gate, string.concat(name, ".sol"), name), string.concat("gate code is not this build's ", name));
        require(sameCode(locks, "TaxisLocks.sol", "TaxisLocks"), "locks code is not this build's TaxisLocks");
        TaxisWeGate g = TaxisWeGate(gate);
        TaxisLocks ll = TaxisLocks(locks);
        require(address(g.locks()) == locks, "gate locks");
        require(ll.RESERVER() == gate, "locks RESERVER is not the gate");
        require(ll.PROGRAM() == bytes2(0x5120), "locks PROGRAM");
        require(address(ll.relay()) == address(w.relay), "locks relay");
        require(ll.CONFIRMATIONS() == w.confirmations, "locks CONFIRMATIONS");
        require(ll.DELAY() == w.delay, "locks DELAY");
        require(g.MINT_WAIT() == w.mintWait, "gate MINT_WAIT");
        require(g.MINT_CONFIRMATIONS() == w.mintConfirmations, "gate MINT_CONFIRMATIONS");
        require(g.size() == w.size, "gate size");
        require(g.sizeCount() == w.sizes.length, "gate sizes");
        for (uint256 i; i < w.sizes.length; ++i) {
            require(g.sizes(i) == w.sizes[i], "gate sizes");
        }
        require(g.gateVkey() == w.gateVkey, "gate gateVkey");
        require(g.perDay() == w.perDay, "gate perDay");
        require(
            g.KIND() == w.version.kind && g.LOCK_VERSION() == w.version.lockVersion && g.HORIZON() == w.version.horizon,
            "gate version"
        );
        // the fee token and the terms of the fee are immutables: they are what was deployed, for good
        require(address(g.feeToken()) == w.fees.token, "gate fee token");
        require(g.minFee() == w.fees.minFee, "gate minFee");
        require(g.feeDoubling() == w.fees.doubling, "gate feeDoubling");
        require(g.feeStep() == w.fees.step, "gate feeStep");
        require(g.makerCount() == w.makers.length, "gate maker count");
        for (uint256 i; i < w.makers.length; ++i) require(g.makers(i) == w.makers[i], "gate makers");
        bytes memory prefix = "TXLOCK01";
        for (uint256 i; i < 9; ++i) prefix = abi.encodePacked(prefix, _le64(w.words[i]));
        require(keccak256(g.headerPrefix()) == keccak256(prefix), "gate header words");
        require(g.PROFILE() == _profile(g, ll, w, prefix), "gate profile");
        _checkNft(g, w);
    }

    /// The gate's `PROFILE` as its constructor computes it from this wiring and the locks it reads back.
    function _profile(TaxisWeGate g, TaxisLocks ll, Wiring memory w, bytes memory prefix) internal view virtual returns (bytes32 p) {
        p = keccak256(
            abi.encode(
                keccak256(
                    abi.encode(
                        "Taxis/WE/profile/v1",
                        w.version.kind,
                        w.version.lockVersion,
                        w.version.horizon,
                        w.gateVkey,
                        g.VK_ROOT(),
                        keccak256(prefix),
                        keccak256(abi.encodePacked(w.sizes)),
                        keccak256(abi.encodePacked(w.makers))
                    )
                ),
                keccak256(
                    abi.encode(
                        address(ll), address(w.relay), w.confirmations, w.delay, w.mintWait, w.mintConfirmations, w.perDay
                    )
                ),
                keccak256(abi.encode(w.fees))
            )
        );
    }

    /// The NFT lock and the vault the gate made for itself, and the wrapper implementation the vault made: this build's code,
    /// the NFT lock tied to the gate, the vault and the network asked for, the vault tied to that NFT lock, the implementation
    /// tied to the vault, and the gate's class.
    function _checkNft(TaxisWeGate g, Wiring memory w) internal view {
        TaxisLock nft = g.lock();
        address vault = address(g.vault());
        require(address(nft).code.length != 0 && vault.code.length != 0, "the NFT lock or the vault is not on chain");
        require(sameCode(address(nft), "TaxisLock.sol", "TaxisLock"), "NFT lock code is not this build's TaxisLock");
        require(sameCode(vault, "TaxisVault.sol", "TaxisVault"), "vault code is not this build's TaxisVault");
        require(nft.gate() == address(g) && nft.vault() == vault, "the NFT lock is not tied to this gate and its vault");
        require(nft.network() == w.genesis, "the NFT lock is of another network than the genesis asked for");
        require(address(TaxisVault(vault).lock()) == address(nft), "the vault is not tied to the gate's NFT lock");
        address impl = TaxisVault(vault).implementation();
        require(impl.code.length != 0, "the vault's wrapper implementation is not on chain");
        require(sameCode(impl, "TaxisToken.sol", "TaxisToken"), "wrapper implementation code is not this build's TaxisToken");
        require(TaxisToken(impl).vault() == vault, "the wrapper implementation is not tied to the vault");
        require(g.CLASS() == g.classOf(g.PROFILE()), "gate class");
    }

    function _le64(uint64 v) internal pure returns (bytes8 out) {
        bytes memory b = new bytes(8);
        for (uint256 i; i < 8; ++i) b[i] = bytes1(uint8(v >> (8 * i)));
        out = bytes8(b);
    }

    function createAddress(address from, uint256 nonce) public pure returns (address) {
        bytes memory rlp;
        if (nonce == 0) {
            rlp = abi.encodePacked(bytes1(0xd6), bytes1(0x94), from, bytes1(0x80));
        } else if (nonce <= 0x7f) {
            rlp = abi.encodePacked(bytes1(0xd6), bytes1(0x94), from, uint8(nonce));
        } else if (nonce <= 0xff) {
            rlp = abi.encodePacked(bytes1(0xd7), bytes1(0x94), from, bytes1(0x81), uint8(nonce));
        } else if (nonce <= 0xffff) {
            rlp = abi.encodePacked(bytes1(0xd8), bytes1(0x94), from, bytes1(0x82), uint16(nonce));
        } else if (nonce <= 0xffffff) {
            rlp = abi.encodePacked(bytes1(0xd9), bytes1(0x94), from, bytes1(0x83), uint24(nonce));
        } else {
            require(nonce <= type(uint32).max, "nonce too large");
            rlp = abi.encodePacked(bytes1(0xda), bytes1(0x94), from, bytes1(0x84), uint32(nonce));
        }
        return address(uint160(uint256(keccak256(rlp))));
    }

    struct ImmutableRef {
        uint256 length;
        uint256 start;
    }

    /// The path of the build artifact of contract `name` of source `file`, under the project root. A vendored file that two import paths reach is built twice, into
    /// "out/File.sol/Name.json" and "out/src/File.sol/Name.json" (the same build twice): `vm.getDeployedCode("File.sol:Name")` refuses that with "multiple matching
    /// artifacts found", so the artifact is named by its own path, and either copy does.
    function _artifact(string memory file, string memory name) internal view returns (string memory path) {
        path = string.concat("out/", file, "/", name, ".json");
        if (!vm.exists(path)) path = string.concat("out/src/", file, "/", name, ".json");
        require(vm.exists(path), "there is no build artifact for the contract");
    }

    /// Whether the code at `target` is this build's contract `name` of source `file`, the bytes of its immutables left out of the comparison.
    function sameCode(address target, string memory file, string memory name) public view returns (bool) {
        string memory path = _artifact(file, name);
        bytes memory want = vm.getDeployedCode(path);
        bytes memory got = target.code;
        if (got.length != want.length) return false;
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/", path));
        string memory refs = ".deployedBytecode.immutableReferences";
        if (vm.keyExistsJson(json, refs)) {
            string[] memory ids = vm.parseJsonKeys(json, refs);
            for (uint256 i; i < ids.length; ++i) {
                ImmutableRef[] memory r = abi.decode(vm.parseJson(json, string.concat(refs, ".", ids[i])), (ImmutableRef[]));
                bytes memory first = new bytes(r[0].length);
                for (uint256 j; j < r.length; ++j) {
                    // one immutable is one value everywhere: else what a getter returns is not what the code uses
                    for (uint256 k; k < r[j].length; ++k) {
                        if (r[j].length != r[0].length || (j != 0 && got[r[j].start + k] != first[k])) return false;
                        if (j == 0) first[k] = got[r[0].start + k];
                    }
                }
                for (uint256 j; j < r.length; ++j) {
                    for (uint256 k; k < r[j].length; ++k) {
                        got[r[j].start + k] = 0;
                        want[r[j].start + k] = 0;
                    }
                }
            }
        }
        return keccak256(got) == keccak256(want);
    }

    // ---- console output (the console's address, as forge-std's console does)

    address internal constant CONSOLE = 0x000000000000000000636F6e736F6c652e6c6f67;

    function _log(string memory s, address a) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,address)", s, a));
        ok;
    }

    function _log(string memory s, uint256 a) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,uint256)", s, a));
        ok;
    }

    function _log(string memory s, bytes32 a) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,bytes32)", s, a));
        ok;
    }

    function _print(address gate, address locks, Wiring memory w) internal view {
        TaxisWeGate g = TaxisWeGate(gate);
        _log("chain", block.chainid);
        _log("deployer", w.deployer);
        _log("taxis locks", locks);
        _log("taxis gate", gate);
        _log("nft lock", address(g.lock()));
        _log("vault", address(g.vault()));
        _log("class id", g.CLASS());
        _log("genesis", w.genesis);
        _log("header relay", address(w.relay));
        _log("kind", uint256(w.version.kind));
        _log("lock version", uint256(w.version.lockVersion));
        _log("horizon", uint256(w.version.horizon));
        _log("confirmations", w.confirmations);
        _log("delay", w.delay);
        _log("mint wait (s)", w.mintWait);
        _log("mint confirmations", w.mintConfirmations);
        _log("size (sats)", uint256(w.size));
        for (uint256 i = 1; i < w.sizes.length; ++i) {
            _log("  and a smaller size (sats)", uint256(w.sizes[i]));
        }
        _log("makers", w.makers.length);
        _log("per day", w.perDay);
        _log("fee token", w.fees.token);
        _log("min fee (wei)", w.fees.minFee);
        _log("fee doubling (s)", w.fees.doubling);
        _log("fee step (s)", w.fees.step);
        _log("gate vkey", w.gateVkey);
        _log("deployBlock (the block this ran against)", block.number);
    }
}
