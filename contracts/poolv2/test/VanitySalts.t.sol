// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {Test} from "forge-std/Test.sol";
import {DeployPoolV2} from "../script/DeployPoolV2.s.sol";
import {DeployBridgeGate} from "../script/DeployBridgeGate.s.sol";
import {DeployHeaderRelay} from "../script/DeployHeaderRelay.s.sol";
import {VanitySalts} from "../script/VanitySalts.sol";

/// The mined salts land where the site and the wallet are told the contracts will be, and all three scripts agree.
contract VanitySaltsTest is Test {
    address constant D = VanitySalts.DEPLOYER;

    function test_minedAddresses() public {
        DeployPoolV2 suite = new DeployPoolV2();
        DeployBridgeGate gate = new DeployBridgeGate();
        DeployHeaderRelay relay = new DeployHeaderRelay();
        string[7] memory n = ["bridge-gate-gen2", "escrow", "swap-router", "v2-router", "boxes", "header-relay", "txbtc-adapter"];
        address[7] memory a = [
            0x000000000002192bCE73D92EA396F86347138Da8,
            0x0000000000021c969E574cDA4fa00f87fc397774,
            0x0000000000021d938503f04F03736214D9065abD,
            0x000000000002409b44B5C28F738c6A7A81732D0D,
            0x00000000000240d3F7d301C84010aeEDe2b9eaB5,
            0x0000000000024B36941acB26F3a1B23049189947,
            0x0000000000026AE5223958137BaffEc6A7ee1EA0
        ];
        for (uint256 i; i < n.length; ++i) {
            assertEq(suite.predict(D, suite.saltOf(D, "v1", n[i])), a[i], n[i]);
            assertEq(gate.saltOf(D, "v1", n[i]), suite.saltOf(D, "v1", n[i]), n[i]);
        }
        assertEq(relay.predictRelay(D, "v1"), a[5]);
        // the pool: the bought address on mainnet, for both scripts; a salt address everywhere else
        vm.chainId(1);
        assertEq(suite.poolAddress(D, "v1"), VanitySalts.POOL);
        assertEq(gate.predictPool(D, "v1"), VanitySalts.POOL);
        assertTrue(suite.poolAddress(D, "v2") != VanitySalts.POOL);
        assertTrue(suite.poolAddress(address(1), "v1") != VanitySalts.POOL);
        vm.chainId(11155111);
        assertEq(suite.poolAddress(D, "v1"), suite.predict(D, suite.saltOf(D, "v1", "pool")));
        // another deployer or tag keeps the derived salt
        assertEq(bytes20(suite.saltOf(address(1), "v1", "pool")), bytes20(address(1)));
        assertTrue(suite.saltOf(D, "v2", "pool") != suite.saltOf(D, "v1", "pool"));
    }
}
