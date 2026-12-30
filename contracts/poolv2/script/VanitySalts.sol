// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// The vanity market's side of what the pool's landing uses. `deploy` is the token owner's alone: it burns the token and
/// creates `initcode` at the token's address.
interface IVanityMarket {
    function ownerOf(uint256 id) external view returns (address);
    function deploy(uint256 id, bytes calldata initcode) external;
}

/// The mainnet suite's vanity addresses. The pool's was bought on the vanity market (token POOL_ID, held by DEPLOYER). The
/// others are mined CreateX CREATE3 salts, five leading zero bytes, ground by the prover pool: each is permissioned to
/// DEPLOYER (bytes 0..19, then 0x00), so no other account can use it, and the address in each comment is where CreateX
/// lands it for DEPLOYER. A name without an entry keeps its derived salt.
library VanitySalts {
    address internal constant DEPLOYER = 0x68575B073DE49a94e3E3ACf6F3A0d6E3b66267C7;
    IVanityMarket internal constant MARKET = IVanityMarket(0x000000000000b361194cfe6312EE3210d53C15AA);
    uint256 internal constant POOL_ID = 0x00000000000785882df83d4cc6ed45c21eb1176c00513fd4c307f9bcf0925f7b;
    address internal constant POOL = 0x0000000000001A8F284750553C1c010E80aa98f8;

    /// POOL for DEPLOYER's "v1" suite on mainnet, where the token is; zero everywhere else.
    function boughtPool(address deployer, string memory tag) internal view returns (address) {
        return block.chainid == 1 && deployer == DEPLOYER && keccak256(bytes(tag)) == keccak256("v1") ? POOL : address(0);
    }

    function of_(address deployer, string memory tag, string memory name) internal pure returns (bytes32) {
        if (deployer != DEPLOYER || keccak256(bytes(tag)) != keccak256("v1")) return bytes32(0);
        bytes32 n = keccak256(bytes(name));
        if (n == keccak256("bridge-gate-gen2")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c700512311b38b57aeaa08a59f; // 0x000000000002192bce73d92ea396f86347138da8
        if (n == keccak256("escrow")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c7005132e5eb7aaa790028a80f; // 0x0000000000021c969e574cda4fa00f87fc397774
        if (n == keccak256("swap-router")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c7005128650000742349bdd15c; // 0x0000000000021d938503f04f03736214d9065abd
        if (n == keccak256("v2-router")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c700514205059693aa5dc7a056; // 0x000000000002409b44b5c28f738c6a7a81732d0d
        if (n == keccak256("boxes")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c7005127c70000d638a18983ec; // 0x00000000000240d3f7d301c84010aeede2b9eab5
        if (n == keccak256("header-relay")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c7005125030396915591b04cad; // 0x0000000000024b36941acb26f3a1b23049189947
        if (n == keccak256("txbtc-adapter")) return 0x68575b073de49a94e3e3acf6f3a0d6e3b66267c700512f6119344fb635fab57c; // 0x0000000000026ae5223958137baffec6a7ee1ea0
        return bytes32(0);
    }
}
