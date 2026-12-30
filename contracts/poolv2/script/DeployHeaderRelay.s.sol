// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script, console2} from "forge-std/Script.sol";
import {BitcoinHeaderRelay, BitcoinHeaderRelayBase} from "../src/BitcoinHeaderRelay.sol";
import {RelayPinned} from "./RelayPinned.sol";
import {VanitySalts} from "./VanitySalts.sol";
import {ICreateX} from "./DeployPoolV2.s.sol";

/// @notice Deploys the pool v2 Bitcoin header relay (`BitcoinHeaderRelay`) through CreateX's CREATE3, on a salt permissioned to
///         the deployer in the pool suite's namespace ("tacit.pool-v2.<tag>.header-relay"), with Bitcoin mainnet's proof-of-work
///         limit. The relay has no owner: its checkpoint is a constructor argument, so seeding and deployment are the same
///         transaction.
///
///         Environment: POOL_V2_DEPLOYER (the account that broadcasts, and the only one that can deploy on the salt),
///         POOL_V2_SALT_TAG (the tag in the salt; default "v1", and on mainnet nothing else: the pool, bridge and txBTC scripts
///         look for the relay under "v1") and the checkpoint. The checkpoint is built from raw 80-byte
///         Bitcoin headers, so no hash, timestamp or target is typed by hand:
///           RELAY_EPOCH_HEADERS_FILE  a file that holds 0x + every header from the first block of the checkpoint's difficulty
///                                 epoch (height - height % 2016) up to and including the checkpoint block, oldest first; under
///                                 a folder foundry.toml lets scripts read (test/fixtures)
///           RELAY_EPOCH_HEADERS   the same bytes in the variable itself, in place of the file (one of the two, not both). An
///                                 epoch's headers can be 322 KB of hex text (up to 2,015 headers of 160 characters) and
///                                 Linux takes no more than 128 KB in one variable ("Argument list too long"), so the
///                                 pinned checkpoint's go by the file
///           RELAY_ANCHOR_HEIGHT   the checkpoint block's height, between 10 and 2014 blocks into its epoch
///           RELAY_ANCHOR_WORK     the checkpoint block's cumulative chainwork (Bitcoin Core `getblockheader` chainwork)
///         The script checks that each header meets the proof of work of its own nBits, that they all link and share one nBits,
///         and that there are as many as the height puts between the epoch's first block and the checkpoint. It cannot check that
///         the headers, the height and the work are Bitcoin mainnet's: the relay trusts them, and the script prints the checkpoint
///         it built (hash in internal byte order, height, work, timestamps, epoch start and target). Run it without
///         `--broadcast` first and compare the printed hash, height and work with two independent sources; the first header
///         must be the block at the epoch's start.
///
///         The relay counts as fed for MAX_CREDIT (3 hours) after deployment: a first tip change after that starts a quarantine
///         of QUARANTINE_BLOCKS Ethereum blocks, and every block it makes canonical is dated to the quarantine's end.
///         DeployBridgeGate needs the relay to hold GATE_GENESIS_ANCHOR (the checkpoint or a block above it) with the gate's
///         confirmations on top of it, so the relay is caught up with `advanceTip` (batches of headers) before DeployBridgeGate
///         runs.
///
///         A rerun finds the relay landed and holds it to this build's code and the same checkpoint.
///
///         On Ethereum mainnet the relay is the first contract of the suite to land, from the pinned checkpoint (RelayPinned.sol:
///         Bitcoin block 981,000, its headers in test/fixtures/relay-epoch-headers-981000.hex) and nothing else. From
///         contracts/poolv2, after `forge build`:
///           POOL_V2_DEPLOYER=<deployer> RELAY_ANCHOR_HEIGHT=981000 RELAY_ANCHOR_WORK=109641621312908234248343716092 \
///             RELAY_EPOCH_HEADERS_FILE=test/fixtures/relay-epoch-headers-981000.hex \
///             forge script script/DeployHeaderRelay.s.sol --rpc-url <rpc> --broadcast --account <keystore name> --offline
///         One transaction of about 2.5 million gas, so forge's default gas flags serve; `--offline` keeps forge from asking
///         outside services about the addresses in the run. The headers go in by file: the 1,225 of them (Bitcoin blocks
///         979,776 to 981,000) are 196,002 characters of hex, more than one environment variable holds on Linux (131,072
///         bytes). The same line without --broadcast and the key is the dry run. Then feed it with `advanceTip` within
///         MAX_CREDIT, past the first difficulty retarget above the checkpoint (Bitcoin block 981,792) and 24 blocks beyond
///         the gate's anchor: DeployBridgeGateGen2 requires both. A header costs about 111,000 gas under Osaka's rules, and
///         one call takes at most 150 within EIP-7825's 16,777,216: send 144 a call (a day of blocks, 95 % of the cap), with
///         an explicit gas limit under the cap, from a key that is not the deployer's. Under Amsterdam's rules a header costs about 374,000
///         and one call takes at most 44 (go-ethereum `evm`: AUDIT-SCOPE.md, "What was run").
contract DeployHeaderRelay is Script {
    /// CreateX's deployment address; `run` requires code there.
    ICreateX internal constant CREATEX = ICreateX(0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed);
    /// Bitcoin mainnet's proof-of-work limit (nBits 0x1d00ffff): the relay's `MAX_TARGET`, and the easiest target a checkpoint
    /// header may carry.
    uint256 public constant MAINNET_MAX_TARGET = 0x00000000ffff0000000000000000000000000000000000000000000000000000;
    /// keccak256 of the 16-byte proxy creation code (0x67363d3d37363d34f03d5260086018f3) that CreateX deploys for each CREATE3
    /// deployment.
    bytes32 internal constant CREATE3_PROXY_INITCODE_HASH = 0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f;

    /// The relay's salt: permissioned to `deployer` (bytes 0..19 = the deployer, byte 20 = 0x00, so only the deployer can deploy on it
    /// and no chain id is in it), then the first 11 bytes of keccak256("tacit.pool-v2.<tag>.header-relay").
    function saltOf(address deployer, string memory tag) public pure returns (bytes32) {
        bytes32 mined = VanitySalts.of_(deployer, tag, "header-relay");
        if (mined != bytes32(0)) return mined;
        return bytes32(abi.encodePacked(deployer, bytes1(0), bytes11(keccak256(bytes(string.concat("tacit.pool-v2.", tag, ".header-relay"))))));
    }

    /// Where CreateX lands the relay's salt for `deployer` (its guard: keccak256(abi.encode(deployer, salt)) for a permissioned salt
    /// without the cross-chain flag; then the CREATE3 proxy at that salt, whose first CREATE is the contract).
    function predictRelay(address deployer, string memory tag) public pure returns (address) {
        bytes32 guarded = keccak256(abi.encode(deployer, saltOf(deployer, tag)));
        address proxy = address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(CREATEX), guarded, CREATE3_PROXY_INITCODE_HASH))))
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", proxy, hex"01")))));
    }

    /// The salt tag: POOL_V2_SALT_TAG, default "v1". Mainnet takes "v1" alone, as DeployPoolV2 does: the tag moves the relay's
    /// address, and every other script of the suite predicts it under "v1".
    function saltTag() public view returns (string memory) {
        return tagOf(vm.envOr("POOL_V2_SALT_TAG", string("v1")), block.chainid);
    }

    /// `said` as the tag of a run on chain `chainId`: on Ethereum mainnet it must be "v1".
    function tagOf(string memory said, uint256 chainId) public pure returns (string memory) {
        require(
            chainId != 1 || keccak256(bytes(said)) == keccak256("v1"),
            "on mainnet POOL_V2_SALT_TAG must be unset or v1 (another tag is another set of addresses)"
        );
        return said;
    }

    /// The checkpoint epoch's headers: the file RELAY_EPOCH_HEADERS_FILE names, or the bytes in RELAY_EPOCH_HEADERS. Exactly one
    /// of the two is set.
    function epochHeaders() public view returns (bytes memory) {
        bool file = vm.envExists("RELAY_EPOCH_HEADERS_FILE");
        require(file != vm.envExists("RELAY_EPOCH_HEADERS"), "set RELAY_EPOCH_HEADERS_FILE or RELAY_EPOCH_HEADERS (one of the two)");
        return file ? headersIn(vm.envString("RELAY_EPOCH_HEADERS_FILE")) : vm.envBytes("RELAY_EPOCH_HEADERS");
    }

    /// The headers a file holds as hex text (0x, then 160 hex digits a header; space and line ends around it are dropped).
    function headersIn(string memory file) public view returns (bytes memory) {
        return vm.parseBytes(vm.trim(vm.readFile(file)));
    }

    /// Reads the environment, deploys the relay if nothing is at its predicted address (and requires it to land there), then checks
    /// the landed relay against the checkpoint and prints its address and the checkpoint.
    function run() external returns (address relay) {
        address deployer = vm.envAddress("POOL_V2_DEPLOYER");
        string memory tag = saltTag();
        (BitcoinHeaderRelayBase.Checkpoint memory c, bytes32[] memory hashes, uint32[] memory times) = checkpointFrom(
            epochHeaders(),
            vm.envUint("RELAY_ANCHOR_HEIGHT"),
            vm.envUint("RELAY_ANCHOR_WORK")
        );
        require(address(CREATEX).code.length != 0, "CreateX not on this chain");
        relay = predictRelay(deployer, tag);
        bool fresh = relay.code.length == 0;
        if (fresh) {
            vm.startBroadcast(deployer);
            address got = CREATEX.deployCreate3(saltOf(deployer, tag), initCode(c, hashes, times));
            vm.stopBroadcast();
            require(got == relay, "header-relay: landed at an address other than predicted");
        } else {
            console2.log("already landed: header-relay", relay);
        }
        check(relay, c, hashes, times, fresh);
        // mainnet takes the pinned checkpoint only; forge simulates the whole run first, so a refusal broadcasts nothing
        if (block.chainid == 1) RelayPinned.check(relay);

        console2.log("chain", block.chainid);
        console2.log("header relay", relay);
        console2.log("checkpoint height", c.height);
        console2.log("checkpoint hash (internal byte order; explorers show it reversed)");
        console2.logBytes32(c.hash);
        console2.log("checkpoint work", c.work);
        console2.log("checkpoint timestamp", uint256(c.timestamp));
        console2.log("epoch start height", c.epochStart);
        console2.log("epoch start timestamp", c.epochStartTimestamp);
        console2.log("epoch target");
        console2.logBytes32(bytes32(c.target));
    }

    /// The relay's creation code followed by its constructor arguments: `MAINNET_MAX_TARGET`, the checkpoint, and the hashes and
    /// timestamps of the 10 blocks below it.
    function initCode(BitcoinHeaderRelayBase.Checkpoint memory c, bytes32[] memory hashes, uint32[] memory times)
        public
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(type(BitcoinHeaderRelay).creationCode, abi.encode(MAINNET_MAX_TARGET, c, hashes, times));
    }

    /// The constructor arguments for a checkpoint given as raw headers: every header from the first block of the difficulty
    /// epoch up to and including the checkpoint block, oldest first. Each must meet the proof of work of its own nBits, link to
    /// the one before and share the epoch's nBits, and their count must be `height % 2016 + 1`. The first header is taken to be
    /// the epoch's first block (nothing here can check that), and its timestamp sets the relay's first retarget. `hashes` and
    /// `times` are the 10 blocks below the checkpoint, its parent first. Reverts on headers that do not hold together.
    function checkpointFrom(bytes memory headers, uint256 height, uint256 work)
        public
        pure
        returns (BitcoinHeaderRelayBase.Checkpoint memory c, bytes32[] memory hashes, uint32[] memory times)
    {
        uint256 into = height % 2016;
        require(into >= 10 && into <= 2014, "RELAY_ANCHOR_HEIGHT must be 10..2014 blocks into its epoch");
        require(work != 0, "RELAY_ANCHOR_WORK must be set");
        require(headers.length == (into + 1) * 80, "RELAY_EPOCH_HEADERS must run from the epoch's first block to RELAY_ANCHOR_HEIGHT");

        hashes = new bytes32[](10);
        times = new uint32[](10);
        bytes32 h;
        uint32 ts;
        uint32 epochBits;
        for (uint256 i; i <= into; ++i) {
            if (i != 0) require(_prevOf(headers, i) == h, "the checkpoint headers do not link");
            uint32 bits;
            uint256 target;
            (h, ts, bits, target) = _read(headers, i);
            if (i == 0) {
                (epochBits, c.target, c.epochStartTimestamp) = (bits, target, ts);
            } else {
                require(bits == epochBits, "a checkpoint header is not at the epoch header's difficulty");
            }
            if (i < into && i + 10 >= into) (hashes[into - 1 - i], times[into - 1 - i]) = (h, ts);
        }
        c.epochStart = height - into;
        c.height = height;
        c.work = work;
        c.hash = h;
        c.timestamp = ts;
    }

    /// The parent hash field (bytes 4..35) of header `i` in `headers`, as the header carries it.
    function _prevOf(bytes memory headers, uint256 i) internal pure returns (bytes32 prev) {
        uint256 at = 36 + i * 80;
        assembly ("memory-safe") {
            prev := mload(add(headers, at))
        }
    }

    /// The hash (internal byte order), timestamp and nBits of header `i`, and the target its nBits encodes. Reverts unless nBits
    /// has an exponent of 4..32, a clear sign bit and a non-zero mantissa, the target is at most `MAINNET_MAX_TARGET`, and the
    /// hash, read as a little-endian number, is at most the target.
    function _read(bytes memory headers, uint256 i) internal pure returns (bytes32 hash, uint32 ts, uint32 bits, uint256 target) {
        bytes memory h = new bytes(80);
        for (uint256 k; k < 80; ++k) {
            h[k] = headers[i * 80 + k];
        }
        hash = sha256(abi.encodePacked(sha256(h)));
        ts = _le32(h, 68);
        bits = _le32(h, 72);
        uint256 exp = bits >> 24;
        require(exp > 3 && exp <= 32 && bits & 0x00800000 == 0, "a header carries an unusable nBits");
        target = uint256(bits & 0x7fffff) << (8 * (exp - 3));
        require(target != 0 && target <= MAINNET_MAX_TARGET, "a header's target is outside mainnet's range");
        uint256 asNumber;
        for (uint256 k; k < 32; ++k) {
            asNumber |= uint256(uint8(hash[k])) << (8 * k);
        }
        require(asNumber <= target, "a header does not meet its own proof of work");
    }

    /// The little-endian uint32 at byte `at` of `b`.
    function _le32(bytes memory b, uint256 at) internal pure returns (uint32) {
        return uint32(uint8(b[at])) | uint32(uint8(b[at + 1])) << 8 | uint32(uint8(b[at + 2])) << 16 | uint32(uint8(b[at + 3])) << 24;
    }

    /// The landed relay is this build's code at the given checkpoint. A relay that landed earlier may have moved its tip, so the tip
    /// is held to the checkpoint only when `fresh`.
    function check(address relay, BitcoinHeaderRelayBase.Checkpoint memory c, bytes32[] memory hashes, uint32[] memory times, bool fresh)
        public
        view
    {
        BitcoinHeaderRelay r = BitcoinHeaderRelay(relay);
        require(_sameCode(relay), "header-relay code is not this build's BitcoinHeaderRelay");
        require(r.MAX_TARGET() == MAINNET_MAX_TARGET, "header-relay MAX_TARGET");
        require(r.anchorTip() == c.hash, "header-relay checkpoint hash");
        require(r.blockHeight(c.hash) == c.height, "header-relay checkpoint height");
        require(r.blockWork(c.hash) == c.work, "header-relay checkpoint work");
        require(r.blockTarget(c.hash) == c.target, "header-relay checkpoint target");
        require(r.blockTimestamp(c.hash) == c.timestamp, "header-relay checkpoint timestamp");
        require(r.epochStartTs(c.hash) == c.epochStartTimestamp, "header-relay epoch start timestamp");
        bytes32 child = c.hash;
        for (uint256 i; i < hashes.length; ++i) {
            require(r.blockParent(child) == hashes[i] && r.blockTimestamp(hashes[i]) == times[i], "header-relay median-time window");
            child = hashes[i];
        }
        if (fresh) require(r.tip() == c.hash, "header-relay tip");
    }

    /// Where an immutable sits in the deployed code: its length and start offset, as the compiler's artifact lists them.
    struct ImmutableRef {
        uint256 length;
        uint256 start;
    }

    /// The code at `at` is this build's BitcoinHeaderRelay, byte for byte outside the compiler's immutables.
    function _sameCode(address at) internal view returns (bool) {
        bytes memory want = vm.getDeployedCode("BitcoinHeaderRelay.sol:BitcoinHeaderRelay");
        bytes memory got = at.code;
        if (got.length != want.length) return false;
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/out/BitcoinHeaderRelay.sol/BitcoinHeaderRelay.json"));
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
}
