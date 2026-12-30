// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {DeployTaxisSeatGate} from "../script/DeployTaxisSeatGate.s.sol";
import {TaxisSeatGate} from "../src/TaxisSeatGate.sol";
import {TaxisSeatDraw, ISeats, ISeatToken, SeatTerms} from "../src/TaxisSeatDraw.sol";
import {AnyBlock, StandInTac} from "./TaxisWeGate.t.sol";
import {LiveSeats} from "./LiveSeats.sol";

interface SDVm {
    function chainId(uint256) external;
    function expectRevert(bytes calldata) external;
    function expectRevert() external;
    function etch(address, bytes calldata) external;
}

/// the script with its pins and environment stood in by fields
contract SeatHarness is DeployTaxisSeatGate {
    address relayAt;
    address tacAt;
    address seatsAt;
    address gateAt;
    address[] said;
    mapping(string => uint256) nums;
    mapping(string => bool) set;

    function wire(address relay_, address tac_, address seats_) external { (relayAt, tacAt, seatsAt) = (relay_, tac_, seats_); }
    function setGate(address g) external { gateAt = g; }
    function setNum(string memory k, uint256 v) external { nums[k] = v; set[k] = true; }
    function sayMakers(address a, address b) external { said.push(a); said.push(b); }

    function deployer() public pure override returns (address) { return address(0xD00D); }
    function gateVkeyPin() public pure override returns (uint256) { return 7; }
    function checkVkeyPin() public view override returns (bytes32) { return bytes32(set["CHECK_VKEY"] ? nums["CHECK_VKEY"] : 9); }
    function wordsPin() public pure override returns (uint64[9] memory) { return [uint64(100), 128, 8, 8, 3, 1, 1, 64, 64]; }
    function pin(string memory n) public view override returns (uint256) { return set[n] ? nums[n] : super.pin(n); }
    function envAddr(string memory name, address dflt) public view override returns (address) {
        bytes32 h = keccak256(bytes(name));
        if (h == keccak256("TAXIS_HEADER_RELAY")) return relayAt;
        if (h == keccak256("TAXIS_TAC")) return tacAt;
        if (h == keccak256("TAXIS_SEATS")) return seatsAt == address(0) ? dflt : seatsAt;
        if (h == keccak256("TAXIS_GATE")) return gateAt;
        return dflt;
    }
    function envNum(string memory, uint256 dflt) public pure override returns (uint256) { return dflt; }
    function envB32(string memory, bytes32 dflt) public pure override returns (bytes32) { return dflt; }
    function envAddrs(string memory, address[] memory dflt) public view override returns (address[] memory) {
        return said.length != 0 ? said : dflt;
    }
    function envNums(string memory, uint256[] memory dflt) public pure override returns (uint256[] memory) { return dflt; }
}

/// the script with no check key pinned
contract NoCheckKey is DeployTaxisSeatGate {
    function checkVkeyPin() public pure override returns (bytes32) {
        return bytes32(0);
    }
}

contract DeployTaxisSeatGateTest {
    SDVm constant vm = SDVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);
    address constant SEATS_AT = address(0x5EA75);
    address constant LIVE = 0x000000000001c30175A9c8d3f72CD1b756FcD312;
    SeatHarness h;

    function setUp() public {
        // the seats contract's own code: its epoch is what the draw holds itself to
        vm.etch(SEATS_AT, LiveSeats.CODE);
        h = harness();
        string[20] memory names = [
            "KIND", "LOCK_VERSION", "HORIZON", "SIZE", "PER_DAY", "CONFIRMATIONS", "DELAY", "MINT_WAIT", "MINT_CONFIRMATIONS",
            "MIN_FEE", "FEE_DOUBLING", "FEE_STEP", "DRAWN", "LEAST", "PER_EPOCH", "DEPOSIT", "BENCH", "SHARE_BLOCKS", "LIST_BLOCKS",
            "OPEN"
        ];
        uint256[20] memory values = [
            uint256(2), 1, 1_893_456_000, 10_000, 2, 6, 36, 1 hours, 12, 2e18, 1 days, 6 hours, 3, 2, 3, 60e18, 3, 200, 500, 6
        ];
        for (uint256 i; i < 20; ++i) h.setNum(names[i], values[i]);
        h.setNum("SIZE_2", 5_000);
        h.setNum("SIZE_3", 2_000);
        h.setNum("SIZE_4", 1_000);
        h.setNum("SIZE_5", 500);
    }

    function harness() internal returns (SeatHarness s) {
        s = new SeatHarness();
        s.wire(address(new AnyBlock()), address(new StandInTac()), SEATS_AT);
    }

    function expectFail(string memory why) internal {
        vm.expectRevert(abi.encodeWithSignature("Error(string)", why));
    }

    /// the draw, the locks and the gate, tied to each other, to the token and to the seats contract (`_checkStack` in the run)
    function test_it_lands_a_gate_whose_makers_the_draw_picks() public {
        (address locks, address gate,) = h.run();
        TaxisSeatDraw draw = h.stack().draw;
        TaxisSeatGate g = TaxisSeatGate(gate);
        require(address(g.DRAW()) == address(draw) && draw.GATE() == gate && address(h.stack().locks) == locks, "tied");
        // the gate's two makers stand for the drawn ones: the draw, which its profile then names, and the account 1
        require(g.makerCount() == 2 && g.makers(0) == address(draw) && g.makers(1) == address(1), "makers");
        require(address(draw.SEATS()) == SEATS_AT && address(draw.TOKEN()) == address(g.feeToken()), "seats and token");
        require(draw.SPAN() == LiveSeats.SPAN && draw.DRAWN() == 3 && draw.LEAST() == 2, "members");
        require(draw.askDeposit() == 60e18 && draw.PER_EPOCH() == 3 && draw.BENCH() == 3 && draw.OPEN() == 6, "terms");
        require(draw.SHARE_BLOCKS() == 200 && draw.LIST_BLOCKS() == 500 && draw.CHECK_VKEY() == bytes32(uint256(9)), "windows");
        // the same values check the landed one, and another value does not
        h.setGate(gate);
        h.run();
        h.setNum("DRAWN", 4);
        expectFail("draw members");
        h.run();
        h.setNum("DRAWN", 3);
        h.setNum("LEAST", 1);
        expectFail("draw members");
        h.run();
        h.setNum("LEAST", 2);
        h.setNum("DEPOSIT", 61e18);
        expectFail("draw terms");
        h.run();
        h.setNum("DEPOSIT", 60e18);
        h.setNum("PER_EPOCH", 5);
        expectFail("draw terms");
        h.run();
        h.setNum("PER_EPOCH", 3);
        h.setNum("BENCH", 4);
        expectFail("draw terms");
        h.run();
        h.setNum("BENCH", 3);
        h.setNum("OPEN", 7);
        expectFail("draw open locks");
        h.run();
        h.setNum("OPEN", 6);
        h.setNum("SHARE_BLOCKS", 201);
        expectFail("draw windows");
        h.run();
        h.setNum("SHARE_BLOCKS", 200);
        h.setNum("LIST_BLOCKS", 501);
        expectFail("draw windows");
        h.run();
        h.setNum("LIST_BLOCKS", 500);
        h.setNum("CHECK_VKEY", 10);
        expectFail("draw check key");
        h.run();
        h.setNum("CHECK_VKEY", 9);
        h.setNum("SIZE", 10_001);
        expectFail("gate size");
        h.run();
        h.setNum("SIZE", 10_000);
        h.setNum("SIZE_2", 5_001);
        expectFail("gate sizes");
        h.run();
        h.setNum("SIZE_2", 5_000);
        h.setNum("SIZE_5", 501);
        expectFail("gate sizes");
        h.run();
        h.setNum("SIZE_5", 500);
        h.run();
    }

    /// a landed gate is held to the seats contract it was asked to read
    function test_a_landed_gate_on_other_seats_refuses() public {
        (, address gate,) = h.run();
        h.setGate(gate);
        address other = address(0x5EA76);
        vm.etch(other, LiveSeats.CODE);
        h.wire(address(h.stack().locks.relay()), address(TaxisSeatGate(gate).feeToken()), other);
        expectFail("draw seats");
        h.run();
    }

    /// a gate that is not this build's seat gate is not taken for one
    function test_another_gate_is_not_checked_as_a_seat_gate() public {
        h.run();
        SeatHarness two = harness();
        // an account with code that is no gate
        two.setGate(SEATS_AT);
        vm.expectRevert();
        two.run();
    }

    function test_a_value_not_decided_yet_refuses() public {
        h.setNum("DEPOSIT", 0);
        expectFail("TAXIS_DEPOSIT is zero");
        h.terms();
        h.setNum("DEPOSIT", 60e18);
        h.setNum("CHECK_VKEY", 0);
        expectFail("the check key is zero");
        h.terms();
        // off a test chain the check key is the script's pin: a script that pins none refuses
        DeployTaxisSeatGate none = new NoCheckKey();
        vm.chainId(1);
        expectFail("no value is pinned in this script yet for TAXIS_CHECK_VKEY");
        none.terms();
        // and the script itself pins the key of the file-check program as repro/taxis-guests.sh builds it
        DeployTaxisSeatGate s = new DeployTaxisSeatGate();
        require(s.checkVkeyPin() == 0x009e0d49d3557dbaf8465dc3d43f93e77b110448c893f319f5dd81497b6c4852, "the check key the script pins");
        require(s.terms().checkVkey == s.checkVkeyPin(), "on Ethereum the draw's check key is the pin");
    }

    /// what the script itself pins, read as on Ethereum
    function test_the_values_the_script_pins() public {
        DeployTaxisSeatGate s = new DeployTaxisSeatGate();
        vm.chainId(1);
        require(s.pin("DRAWN") == 5 && s.pin("LEAST") == 1 && s.pin("PER_EPOCH") == 4, "members");
        require(s.pin("DEPOSIT") == 25e18 && s.pin("BENCH") == 9 && s.pin("OPEN") == 4, "pay, bench and work");
        require(s.pin("SHARE_BLOCKS") == 3600 && s.pin("LIST_BLOCKS") == 14_400, "windows");
        require(s.pin("SIZE") == 100_000_000, "a lock's largest size");
        uint64[] memory less = s.smallerSizes();
        require(less.length == 4 && less[0] == 10_000_000 && less[1] == 1_000_000, "the smaller sizes");
        require(less[2] == 100_000 && less[3] == 10_000, "and the two smallest");
        require(s.pin("PER_DAY") == 30 && s.pin("MIN_FEE") == 10e18, "gate");
        require(s.pin("KIND") == 2 && s.pin("LOCK_VERSION") == 1 && s.pin("HORIZON") == 1_893_456_000, "version");
        require(s.pin("CONFIRMATIONS") == 6 && s.pin("DELAY") == 300, "depth");
        require(s.pin("MINT_WAIT") == 6 hours && s.pin("MINT_CONFIRMATIONS") == 12, "issue");
        // the encoder words: unknowns, n, k1, k2, jq, jr, k, d_r, g (`lock::TABLE4_G112` under the sealed key)
        uint64[9] memory w = s.wordsPin();
        require(w[0] == 946_275 && w[1] == 4864 && w[2] == 152 && w[3] == 16 && w[4] == 11 && w[5] == 8, "the encoder words");
        require(w[6] == 75 && w[7] == 64 && w[8] == 111_128_001_578_143_158, "and the level's k, d_R and g");
        require(s.pin("FEE_DOUBLING") == 1 days && s.pin("FEE_STEP") == 2880, "fee steps");
        // the seats contract it pins is the code the tests run on, and other code there is refused
        require(s.seatsPin() == LIVE, "the seats contract");
        expectFail("there is no seats contract at the seats address on this chain");
        s.seats();
        vm.etch(LIVE, LiveSeats.CODE);
        require(address(s.seats()) == LIVE, "the pinned code");
        vm.etch(LIVE, type(StandInTac).runtimeCode);
        expectFail("the seats contract's code is not the pinned one");
        s.seats();
    }

    /// with every value the script pins, and only what it leaves empty supplied, the whole deploy lands and checks,
    /// and the draw takes the pinned terms
    function test_it_lands_on_its_own_pins() public {
        SeatHarness own = harness();
        (, address gate,) = own.run();
        TaxisSeatDraw draw = own.stack().draw;
        require(TaxisSeatGate(gate).size() == 100_000_000 && TaxisSeatGate(gate).perDay() == 30, "the gate's");
        require(TaxisSeatGate(gate).sizeCount() == 5 && TaxisSeatGate(gate).sizes(1) == 10_000_000, "and its second size");
        require(TaxisSeatGate(gate).sizes(2) == 1_000_000 && TaxisSeatGate(gate).sizes(3) == 100_000, "its third and fourth");
        require(TaxisSeatGate(gate).sizes(4) == 10_000, "and its smallest");
        require(draw.DRAWN() == 5 && draw.LEAST() == 1 && draw.PER_EPOCH() == 4 && draw.askDeposit() == 25e18, "the draw's");
        require(draw.BENCH() == 9 && draw.SHARE_BLOCKS() == 3600 && draw.LIST_BLOCKS() == 14_400, "the windows");
        require(draw.OPEN() == 4 && draw.TRIES() == 32, "work and looks");
    }

    /// the gate's makers are the draw and the account 1, whatever is said
    function test_makers_are_not_read() public {
        h.sayMakers(address(0xa0), address(0xa1));
        expectFail("the seat gate's makers are its draw and the account 1: TAXIS_MAKERS is not read");
        h.run();
    }

    function test_another_version_and_bad_terms_refuse() public {
        h.setNum("LOCK_VERSION", 2);
        expectFail("the seat gate is kind 2, lock version 1");
        h.run();
        h.setNum("LOCK_VERSION", 1);
        h.setNum("KIND", 1);
        h.setNum("HORIZON", 0);
        h.setNum("LOCK_VERSION", 0);
        expectFail("the seat gate is kind 2, lock version 1");
        h.run();
        h.setNum("KIND", 2);
        h.setNum("LOCK_VERSION", 1);
        h.setNum("HORIZON", 1_893_456_000);
        h.setNum("LEAST", 4);
        expectFail("TAXIS_LEAST is above TAXIS_DRAWN");
        h.run();
        h.setNum("LEAST", 2);
        h.setNum("LIST_BLOCKS", 399);
        expectFail("TAXIS_LIST_BLOCKS must be at least twice TAXIS_SHARE_BLOCKS: the vouches have as long as the shares");
        h.run();
        h.setNum("LIST_BLOCKS", 500);
        // the most the draw itself takes is 15 drawn: the script says so first, and 15 land
        h.setNum("DRAWN", 16);
        expectFail("TAXIS_DRAWN is above 15: a lock has at most 16 makers, the house's among them");
        h.run();
        h.setNum("DRAWN", 15);
        h.run();
        require(h.stack().draw.DRAWN() + 1 == h.stack().draw.MAX_MEMBERS(), "the draw's own limit");
    }
}
