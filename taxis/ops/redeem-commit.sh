#!/usr/bin/env bash
# The NFT's owner: burn a lock's NFT and name the key the lock is to be opened for (`redeemCommit`).
#   redeem-commit.sh <nft id> <secret file> [send <prepared key>]
# The key is sha256("tacit-taxis/redeem/v2" ‖ gateValues(seed) ‖ r) for a secret r of 32 bytes. <secret file> holds r as
# 64 hex characters. Only preparation may create it (mode 600). The script prints the public key, never the secret.
# THE BURN CANNOT BE UNDONE, and the gate does not look into the key. Whoever holds r can make the proof that opens the
# lock, and nobody else can: back <secret file> up before sending, and keep it private until the coin is spent.
# EXPIRY: the unix time after which the call is refused (default: one hour after the latest block's time).
if [ "$#" -ne 2 ] && ! { [ "$#" -eq 4 ] && [ "$3" = send ] && [[ "$4" =~ ^0x[0-9a-fA-F]{64}$ ]]; }; then
  echo "usage: redeem-commit.sh <nft id> <secret file> [send <prepared key>]. Prepare and back up first." >&2
  exit 1
fi
. "$(dirname "$0")/lib.sh"
id=${1:?the NFT id}; rfile=${2:?the file that keeps the secret}; go=${3:-}
rec=$(call "$NFT" "record(uint256)((bytes32,uint32,uint64,uint64,bytes32,bytes32,bytes32,uint256))" "$id" 2>/dev/null) || die "there is no NFT $id (burned already, or never issued)"
# the record's 32-byte words in order: the payment's txid, the seed, the output key, the commitment
seed=$(grep -o '0x[0-9a-fA-F]\{64\}' <<<"$rec" | sed -n 2p); key32=$(grep -o '0x[0-9a-fA-F]\{64\}' <<<"$rec" | sed -n 3p)
[ -n "$seed" ] || die "no record for the NFT $id"
zero=0x0000000000000000000000000000000000000000000000000000000000000000
[ "$(word "$GATE" "redeemKeyOf(bytes32)(bytes32)" "$seed")" = "$zero" ] || die "the lock $seed is redeemed already"
owner=$(word "$NFT" "ownerOf(uint256)(address)" "$id" 2>/dev/null) || die "the NFT $id has no owner (burned)"
S=$(call "$GATE" "gateValues(bytes32)(bytes)" "$seed")
key=$(node -e '
  const c = require("crypto"), fs = require("fs");
  const [path, hex, gate, seed, mode] = process.argv.slice(1);
  function fail(message) { console.error(message); process.exit(1); }

  // Match the fixed kind-2 layout in statement_v2 before decoding any hex.
  const prefix = Buffer.from("tacit-taxis-statement-v2").toString("hex") + "0200000046000000";
  const params = hex.slice(2 + prefix.length).toLowerCase(); // chain ID, address, seed, version, horizon
  if (!/^0x[0-9a-fA-F]{40}$/.test(gate) || !/^0x[0-9a-fA-F]{64}$/.test(seed) ||
      !/^0x[0-9a-fA-F]+$/.test(hex) || params.length !== 140 ||
      !hex.slice(2).toLowerCase().startsWith(prefix) ||
      params.slice(16, 16 + 40 + 64) !== (gate.slice(2) + seed.slice(2)).toLowerCase())
    fail("invalid versioned gate statement");

  const flags = fs.constants;
  if (!flags.O_NOFOLLOW || !flags.O_NONBLOCK) fail("safe file access unavailable");
  if (mode !== "send" && !fs.existsSync(path)) {
    const fd = fs.openSync(path, "wx", 0o600);
    try {
      fs.writeFileSync(fd, c.randomBytes(32).toString("hex"));
      fs.fsyncSync(fd);
    } finally { fs.closeSync(fd); }
  }
  const fd = fs.openSync(path, flags.O_RDONLY | flags.O_NOFOLLOW | flags.O_NONBLOCK);
  const stat = fs.fstatSync(fd);
  if (!stat.isFile() || stat.size > 128) fail("expected a regular recovery file");
  const r = fs.readFileSync(fd, "utf8").replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, "").replace(/^0x/, "");
  fs.closeSync(fd);
  if (!/^[0-9a-fA-F]{64}$/.test(r)) fail("the secret file does not hold 64 hex characters");
  const all = Buffer.concat([Buffer.from("tacit-taxis/redeem/v2"), Buffer.from(hex.slice(2), "hex"), Buffer.from(r, "hex")]);
  process.stdout.write("0x" + c.createHash("sha256").update(all).digest("hex"));
' -- "$rfile" "$S" "$GATE" "$seed" "$go") || die "cannot prepare or read the recovery file; restore the original before sending"
if [ "$go" = send ]; then
  [ "$key" = "$(lower <<<"$4")" ] || die "prepared key mismatch: check the NFT, gate and recovery file"
fi
echo "seed $seed"
echo "output key $key32"
echo "owner $owner"
echo "statement $S"
echo "key $key"
[ "$go" = send ] || { echo "nothing sent. Back up the secret file and verify the backup before using send with the prepared key."; exit 0; }
# an hour past the chain's own clock (the latest block's time), which is what the gate compares it with
expiry=${EXPIRY:-$(( $(cast block --rpc-url "$ETH_RPC_URL" latest -f timestamp | awk '{print $1}') + 3600 ))}
[ "$(lower <<<"$owner")" = "$(me | lower)" ] || die "the NFT's owner is $owner, not this account: take it out of the vault first (vault-withdraw.sh)"
send "$GATE" "redeemCommit(uint256,uint64,bytes32)" "$id" "$expiry" "$key"
got=$(word "$GATE" "redeemKeyOf(bytes32)(bytes32)" "$seed")
[ "$got" = "$key" ] || die "the gate holds another key ($got)"
echo "burned: the gate holds the key for $seed. Save the proof's inputs once this block is finalized (taxis-gate-host inputs --pool $GATE --seed $seed --key $rfile --save <file>)"
