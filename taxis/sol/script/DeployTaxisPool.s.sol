// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TaxisLocks, IBitcoinHeaderRelay} from "../src/TaxisLocks.sol";
import {TaxisPool, ICanonicalAssetFactory, FeeTerms} from "../src/TaxisPool.sol";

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
    function readFile(string calldata) external view returns (string memory);
    function projectRoot() external view returns (string memory);
    function keyExistsJson(string calldata, string calldata) external view returns (bool);
    function parseJsonKeys(string calldata, string calldata) external view returns (string[] memory);
    function parseJson(string calldata, string calldata) external view returns (bytes memory);
}

interface IToken {
    function symbol() external view returns (string memory);
    function MINTER() external view returns (address);
    function decimals() external view returns (uint8);
}

/// @notice Deploys the txBTC pool: a TaxisLocks that only the pool reserves on, the pool's token (etched by the canonical factory in a
///         transaction of its own, as a pool and its token do not fit one transaction under a per-transaction gas cap), then the
///         TaxisPool. It has no owner, no setters and no upgrade path, so everything is fixed here, and nothing about the deploy can be
///         changed afterwards.
///
///         The pool and its locks name each other (the locks' RESERVER is the pool; the pool reads it in its constructor), so the pool's
///         address is predicted from the deployer's nonce: locks at nonce n, the token's etch at n+1, the pool at n+2. The run refuses
///         unless the pool lands exactly there, because the token's id and address are derived from the pool's. The token's address does
///         not depend on who etches it, so one etched first by someone else is taken up: the etch's nonce then goes to a transfer of
///         nothing to the deployer itself, and the pool still lands at n+2.
///
///         What it is wired to, and where each value comes from:
///           factory       FACTORY_PIN (the v1 CanonicalAssetFactory; contracts/deployments/1.json). It must have code on the chain.
///           header relay  HEADER_RELAY_PIN: a Bitcoin header relay with `canonicalSince` (taxis/sol/src/TaxisLocks.sol IBitcoinHeaderRelay);
///                         the v1 relay at contracts/deployments/1.json headerRelay has none and cannot be used. It must have code.
///           gate vkey     GATE_VKEY_PIN: the SP1 program key of the gate program.
///           words         `wordsPin()`: the encoder's nine header words, in `file::write_header` order. `unknowns` and `jr` come from the
///                         size of the BLS12-381 wrap key's Groth16 system.
///           TAC           TAC_PIN: the token reservation fees are paid in (contracts/deployments/1.json tacToken). It must have code, and on
///                         chain id 1 symbol TAC and 18 decimals.
///           makers        `makersPin()`: the fixed maker set, 2 to 16 distinct addresses.
///           size, cap     SIZE_PIN, PER_DAY_PIN; the locks' depth and wait (CONFIRMATIONS_PIN, DELAY_PIN); the pool's wait and depth for
///                         minting (MINT_WAIT_PIN in seconds, MINT_CONFIRMATIONS_PIN); the reservation fee's terms (MIN_FEE_PIN in TAC wei,
///                         FEE_DOUBLING_PIN and FEE_STEP_PIN in seconds). The fee token and these terms are stored as immutables: no owner or
///                         admin can change them after the deploy. TaxisLocks itself refuses fewer than 6 confirmations or a delay under
///                         300 blocks on chain id 1; TaxisPool refuses a mint wait under 1 hour or under 12 mint confirmations there.
///
///         On any chain but the test chains, a zero or empty pin makes the run refuse, and a TAXIS_* environment variable may only repeat
///         a pin. A test chain (Sepolia, Holesky, Hoodi, anvil) takes every value from the environment instead (TAXIS_FACTORY,
///         TAXIS_HEADER_RELAY, TAXIS_GATE_VKEY, TAXIS_WORDS and TAXIS_MAKERS comma-separated, TAXIS_SIZE, TAXIS_PER_DAY,
///         TAXIS_CONFIRMATIONS, TAXIS_DELAY, TAXIS_MINT_WAIT, TAXIS_MINT_CONFIRMATIONS, TAXIS_TAC, TAXIS_MIN_FEE, TAXIS_FEE_DOUBLING,
///         TAXIS_FEE_STEP) with the pins as defaults, so a test deployment does not edit this file.
///
///         A dry run needs no key:
///           TAXIS_DEPLOYER=0x... forge script script/DeployTaxisPool.s.sol --fork-url $SEPOLIA_RPC   (values as above)
///         The deploy adds --broadcast and the deployer's key (--private-key, or --account for a keystore).
///
///         A run that stopped after the locks (or after the etch) is taken up by naming the landed locks in TAXIS_LOCKS: the pool is then
///         predicted from the deployer's current nonce, and the locks are held to the same wiring. A rerun after everything landed finds
///         the pool at its predicted address only if the nonce it is asked for is the original; use TAXIS_POOL to name a landed pool and
///         the run only checks it.
contract DeployTaxisPool {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    /// The v1 canonical ERC-20 factory (contracts/deployments/1.json). Checked for code at run time.
    address internal constant FACTORY_PIN = 0x0000000042c2D57499Df64BAF81bfA2C6E100535;
    /// The Bitcoin header relay, one with `canonicalSince`. Checked for code and for that function at run time.
    address internal constant HEADER_RELAY_PIN = address(0);

    /// The TAC ERC-20 on Ethereum mainnet (contracts/deployments/1.json tacToken).
    address internal constant TAC_PIN = 0xA1313eb9f3A445606D9583bcAc3ebeB56a858279;

    /// the pinned header relay (virtual so a test supplies its own)
    function headerRelayPin() public view virtual returns (address) {
        return HEADER_RELAY_PIN;
    }
    /// The gate program's SP1 key: the `vkey` of taxis/gate/mainnet-pin.json, which taxis/gate/build-mainnet.sh rebuilds
    /// from source (the deploy test ties the two). A change to the program unsets both: the file then holds no key, this
    /// is zero, and the run refuses a real chain until the new build's key is written to both.
    uint256 internal constant GATE_VKEY_PIN = 0x00696769857076d79a345ccce4a4af027f178d00815cc516c2c8b61748c48c81;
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
    /// BLS12-381's scalar field: the gate vkey is a public input, an element of it (TaxisPool refuses one that is not)
    uint256 internal constant FR = 0x73eda753299d7d483339d80809a1d80553bda402fffe5bfeffffffff00000001;
    string internal constant SYMBOL = "txBTC2";

    /// The nine header words (`file::write_header` order: unknowns, n, k1, k2, jq, jr, k, d_r, g); a zero word is refused.
    function wordsPin() public view virtual returns (uint64[9] memory w) {}

    /// The fixed maker set.
    function makersPin() public view virtual returns (address[] memory m) {}

    /// the pinned gate program key (virtual so a test supplies its own)
    function gateVkeyPin() public view virtual returns (uint256) {
        return GATE_VKEY_PIN;
    }

    /// the pinned number named SIZE, PER_DAY, CONFIRMATIONS, DELAY, MINT_WAIT, MINT_CONFIRMATIONS, MIN_FEE, FEE_DOUBLING or
    /// FEE_STEP
    function pin(string memory name) public view virtual returns (uint256) {
        bytes32 n = keccak256(bytes(name));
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

    function envAddrs(string memory name, address[] memory dflt) public view virtual returns (address[] memory) {
        return vm.envExists(name) ? vm.envAddress(name, ",") : dflt;
    }

    function envNums(string memory name, uint256[] memory dflt) public view virtual returns (uint256[] memory) {
        return vm.envExists(name) ? vm.envUint(name, ",") : dflt;
    }

    /// the account that deploys: TAXIS_DEPLOYER
    function deployer() public view virtual returns (address) {
        return vm.envAddress("TAXIS_DEPLOYER");
    }

    /// Sepolia, Holesky, Hoodi and anvil: the chains whose values come from the environment
    function isTestChain(uint256 id) public pure returns (bool) {
        return id == 11155111 || id == 17000 || id == 560048 || id == 31337;
    }

    struct Wiring {
        address deployer;
        ICanonicalAssetFactory factory;
        IBitcoinHeaderRelay relay;
        uint256 confirmations;
        uint256 delay;
        uint256 mintWait;
        uint256 mintConfirmations;
        uint64 size;
        uint256 gateVkey;
        uint64[9] words;
        address[] makers;
        uint256 perDay;
        FeeTerms fees;
    }

    struct Plan {
        address locks;
        bool deployLocks;
        address pool;
        bool etch;
    }

    // the value of one setting: pinned, or (on a test chain) from the environment with the pin as default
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

    /// The wiring this run is told to build, with every refusal that does not need the deployer's nonce.
    function wiring() public view returns (Wiring memory w) {
        w.deployer = deployer();
        require(w.deployer != address(0), "TAXIS_DEPLOYER is not set");
        w.factory = ICanonicalAssetFactory(_addr("TAXIS_FACTORY", FACTORY_PIN));
        w.relay = IBitcoinHeaderRelay(_addr("TAXIS_HEADER_RELAY", headerRelayPin()));
        require(address(w.factory).code.length != 0, "there is no factory at the factory address on this chain");
        require(address(w.relay).code.length != 0, "there is no header relay at the relay address on this chain");
        (bool hasSince, bytes memory since) = address(w.relay).staticcall(abi.encodeCall(IBitcoinHeaderRelay.canonicalSince, (bytes32(0))));
        require(hasSince && since.length == 32, "the header relay has no canonicalSince");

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
        w.perDay = _num("PER_DAY", "TAXIS_PER_DAY");
        require(w.perDay != 0, "TAXIS_PER_DAY is zero");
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

    function _feeTerms() internal view returns (FeeTerms memory f) {
        f.token = _addr("TAXIS_TAC", TAC_PIN);
        require(f.token.code.length != 0, "there is no token at the TAC address on this chain");
        if (block.chainid == 1) {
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

    /// Where the locks and the pool will be, given the deployer's nonce and whether a landed locks contract was named.
    function plan(Wiring memory w) public view returns (Plan memory p) {
        uint64 n = vm.getNonce(w.deployer);
        p.locks = envAddr("TAXIS_LOCKS", address(0));
        if (p.locks == address(0)) {
            // locks at n, the etch at n+1, the pool at n+2
            p.deployLocks = true;
            p.locks = createAddress(w.deployer, n);
            p.pool = createAddress(w.deployer, uint256(n) + 2);
            // the token's address follows from the pool's alone, so anyone may etch it first: the same token, which the pool
            // takes up. It is etched here only if it is not there yet
            p.etch = _tokenOf(w, p.pool) == address(0);
        } else {
            require(p.locks.code.length != 0, "TAXIS_LOCKS has no code on this chain");
            // The pool is the account the locks reserve for: read it there. The nonce alone cannot say where the pool will be,
            // because anyone may etch the token of any address, and a token already there for the address at nonce n would
            // read as an etch that landed. The pool is at n if our etch landed and at n + 1 if it is still to be sent.
            address reserver = TaxisLocks(p.locks).RESERVER();
            require(
                reserver == createAddress(w.deployer, n) || reserver == createAddress(w.deployer, uint256(n) + 1),
                "TAXIS_LOCKS does not reserve for the pool this nonce predicts"
            );
            p.pool = reserver;
            p.etch = _tokenOf(w, p.pool) == address(0);
        }
    }

    function _tokenOf(Wiring memory w, address pool) internal view returns (address) {
        bytes32 id = w.factory.deriveAssetId(pool, bytes32(0), SYMBOL, 18, bytes32(0));
        return w.factory.tokenOf(id, pool, SYMBOL, 18, bytes32(0));
    }

    /// Deploys the locks, the pool's token and the pool, and checks what landed; with TAXIS_POOL naming a landed pool, only
    /// checks it. Returns the locks, the pool and the wiring.
    function run() external returns (address locks, address pool, Wiring memory w) {
        w = wiring();
        address existing = envAddr("TAXIS_POOL", address(0));
        if (existing != address(0)) {
            // only check a pool that already landed; nothing is sent
            require(existing.code.length != 0, "TAXIS_POOL has no code on this chain");
            pool = existing;
            locks = address(TaxisPool(pool).locks());
            _check(pool, locks, w);
            _print(pool, locks, w);
            return (locks, pool, w);
        }
        Plan memory p = plan(w);
        locks = p.locks;
        pool = p.pool;
        vm.startBroadcast(w.deployer);
        if (p.deployLocks) {
            address made = address(new TaxisLocks(w.relay, w.confirmations, w.delay, pool));
            require(made == locks, "the locks landed at an address other than predicted");
        }
        if (p.etch) {
            (, address t) = w.factory.etchCanonical(pool, bytes32(0), pool, SYMBOL, 18, bytes32(0));
            require(t != address(0), "the factory made no token");
        } else if (createAddress(w.deployer, vm.getNonce(w.deployer)) != pool) {
            // somebody etched this pool's token first (it is the same token, whoever sends it): the etch's place in the
            // deployer's nonces is taken by a transfer of nothing to itself, so the pool still lands where its token is
            (bool sent,) = payable(w.deployer).call{value: 0}("");
            require(sent, "could not keep the pool's place in the deployer's nonces");
        }
        address landed = _newPool(locks, w);
        vm.stopBroadcast();
        require(landed == pool, "the pool landed at an address other than predicted: its token is not the etched one");
        _check(pool, locks, w);
        _print(pool, locks, w);
    }

    function _newPool(address locks, Wiring memory w) internal returns (address) {
        return address(
            new TaxisPool(
                w.factory,
                TaxisLocks(locks),
                w.size,
                w.makers,
                w.gateVkey,
                w.words,
                w.perDay,
                w.mintWait,
                w.mintConfirmations,
                w.fees
            )
        );
    }

    /// The landed pool and locks are this build's code, wired exactly as asked. Reverts on any difference.
    function _check(address pool, address locks, Wiring memory w) internal view {
        require(pool.code.length != 0 && locks.code.length != 0, "the pool or its locks are not on chain");
        require(sameCode(pool, "TaxisPool.sol", "TaxisPool"), "pool code is not this build's TaxisPool");
        require(sameCode(locks, "TaxisLocks.sol", "TaxisLocks"), "locks code is not this build's TaxisLocks");
        TaxisPool pp = TaxisPool(pool);
        TaxisLocks ll = TaxisLocks(locks);
        require(address(pp.locks()) == locks, "pool locks");
        require(ll.RESERVER() == pool, "locks RESERVER is not the pool");
        require(ll.PROGRAM() == bytes2(0x5120), "locks PROGRAM");
        require(address(ll.relay()) == address(w.relay), "locks relay");
        require(ll.CONFIRMATIONS() == w.confirmations, "locks CONFIRMATIONS");
        require(ll.DELAY() == w.delay, "locks DELAY");
        require(pp.MINT_WAIT() == w.mintWait, "pool MINT_WAIT");
        require(pp.MINT_CONFIRMATIONS() == w.mintConfirmations, "pool MINT_CONFIRMATIONS");
        require(pp.size() == w.size, "pool size");
        require(pp.gateVkey() == w.gateVkey, "pool gateVkey");
        require(pp.perDay() == w.perDay, "pool perDay");
        // the fee token and the terms of the fee are immutables: they are what was deployed, for good
        require(address(pp.feeToken()) == w.fees.token, "pool fee token");
        require(pp.minFee() == w.fees.minFee, "pool minFee");
        require(pp.feeDoubling() == w.fees.doubling, "pool feeDoubling");
        require(pp.feeStep() == w.fees.step, "pool feeStep");
        require(pp.makerCount() == w.makers.length, "pool maker count");
        for (uint256 i; i < w.makers.length; ++i) require(pp.makers(i) == w.makers[i], "pool makers");
        bytes memory prefix = "TXLOCK01";
        for (uint256 i; i < 9; ++i) prefix = abi.encodePacked(prefix, _le64(w.words[i]));
        require(keccak256(pp.headerPrefix()) == keccak256(prefix), "pool header words");
        address token = address(pp.token());
        require(token == _tokenOf(w, pool), "the pool's token is not the factory's token for it");
        require(IToken(token).MINTER() == pool, "the token's minter is not the pool");
        require(IToken(token).decimals() == 18, "the token's decimals");
    }

    function _le64(uint64 v) internal pure returns (bytes8 out) {
        bytes memory b = new bytes(8);
        for (uint256 i; i < 8; ++i) b[i] = bytes1(uint8(v >> (8 * i)));
        out = bytes8(b);
    }

    /// the address that a contract creation by `from` at `nonce` lands at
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

    /// Whether the code at `at` is this build's contract `name` of source `file`, the bytes of its immutables left out of the comparison.
    function sameCode(address at, string memory file, string memory name) public view returns (bool) {
        bytes memory want = vm.getDeployedCode(string.concat(file, ":", name));
        bytes memory got = at.code;
        if (got.length != want.length) return false;
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/out/", file, "/", name, ".json"));
        string memory refs = ".deployedBytecode.immutableReferences";
        if (vm.keyExistsJson(json, refs)) {
            string[] memory ids = vm.parseJsonKeys(json, refs);
            for (uint256 i; i < ids.length; ++i) {
                ImmutableRef[] memory r = abi.decode(vm.parseJson(json, string.concat(refs, ".", ids[i])), (ImmutableRef[]));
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

    // console output (the console's address, as forge-std's console does)

    address internal constant CONSOLE = 0x000000000000000000636F6e736F6c652e6c6f67;

    function _log(string memory s, address a) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,address)", s, a));
        ok;
    }

    function _log(string memory s, uint256 a) internal view {
        (bool ok,) = CONSOLE.staticcall(abi.encodeWithSignature("log(string,uint256)", s, a));
        ok;
    }

    function _print(address pool, address locks, Wiring memory w) internal view {
        _log("chain", block.chainid);
        _log("deployer", w.deployer);
        _log("taxis locks", locks);
        _log("taxis pool", pool);
        _log("token (txBTC2)", address(TaxisPool(pool).token()));
        _log("factory", address(w.factory));
        _log("header relay", address(w.relay));
        _log("confirmations", w.confirmations);
        _log("delay", w.delay);
        _log("mint wait (s)", w.mintWait);
        _log("mint confirmations", w.mintConfirmations);
        _log("size (sats)", uint256(w.size));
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
