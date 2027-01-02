//! Execution RPC capability at one light-client checkpoint. No burn secret or prover.
use super::*;
use alloy_trie::{proof::verify_proof, Nibbles, TrieAccount};
use taxis_gate_core::alloy_rlp::encode;

#[derive(Debug, PartialEq, Eq)]
pub enum SlotState {
    Empty,
    Recorded,
}

pub async fn check(
    execution: &str,
    block: u64,
    state_root: B256,
    pool: Address,
    seed: B256,
) -> Result<SlotState> {
    // Require explicit versioned getters here. A missing getter must not silently
    // select the legacy flat-pool fallback for a seat gate.
    let PoolKind::V2 { .. } = pool_kind(execution, pool, block).await? else {
        bail!("preflight requires a versioned gate");
    };
    let slot = redeem_key_slot(seed);
    let reply = rpc(
        execution,
        "eth_getProof",
        json!([
            pool.to_string(),
            [format!("{slot:#x}")],
            format!("0x{block:x}")
        ]),
    )
    .await?;
    if let Some(error) = reply.get("error") {
        bail!("eth_getProof at block {block}: {error}");
    }
    verify(&reply["result"], state_root, pool, slot)
}

fn verify(p: &Value, state_root: B256, pool: Address, slot: B256) -> Result<SlotState> {
    let field = |k: &str| {
        p[k].as_str()
            .with_context(|| format!("eth_getProof: missing {k}"))
    };
    ensure!(Address::from_str(field("address")?)? == pool, "wrong gate");
    let [sp] = p["storageProof"]
        .as_array()
        .context("missing storageProof")?
        .as_slice()
    else {
        bail!("expected exactly one storage proof");
    };
    let key = U256::from_str(sp["key"].as_str().context("missing slot")?)?;
    ensure!(key == U256::from_be_bytes(slot.0), "wrong slot");
    let value = U256::from_str(sp["value"].as_str().context("missing value")?)?;
    let account = TrieAccount {
        nonce: u64::from_str_radix(field("nonce")?.trim_start_matches("0x"), 16)?,
        balance: U256::from_str(field("balance")?)?,
        storage_root: B256::from_str(field("storageHash")?)?,
        code_hash: B256::from_str(field("codeHash")?)?,
    };
    ensure!(account.code_hash != keccak256([]), "gate has no code");
    let nodes = |v: &Value| -> Result<Vec<Bytes>> {
        let list = v.as_array().context("missing proof nodes")?;
        ensure!(!list.is_empty(), "empty proof");
        list.iter()
            .map(|n| Ok(Bytes::from_str(n.as_str().context("proof node")?)?))
            .collect()
    };
    verify_proof(
        state_root,
        Nibbles::unpack(keccak256(pool)),
        Some(encode(&account)),
        &nodes(&p["accountProof"])?,
    )
    .map_err(|_| anyhow!("invalid gate account proof"))?;
    // A zero JSON value is only a claim. Verify exclusion at the authenticated storage root.
    let expected = (!value.is_zero()).then(|| encode(value));
    verify_proof(
        account.storage_root,
        Nibbles::unpack(keccak256(slot)),
        expected,
        &nodes(&sp["proof"])?,
    )
    .map_err(|_| anyhow!("invalid redemption slot proof"))?;
    Ok(if value.is_zero() {
        SlotState::Empty
    } else {
        SlotState::Recorded
    })
}

/// Opt-in only. Keep the default RPC and all burn-input reads unchanged.
pub struct Providers {
    client: reqwest::Client,
    primary: reqwest::Url,
    backup: reqwest::Url,
}

impl Providers {
    pub fn new(primary: &str, backup: &str) -> Result<Self> {
        let endpoint = |s: &str| {
            reqwest::Url::parse(s)
                .ok()
                .filter(|url| matches!(url.scheme(), "https" | "http") && url.fragment().is_none())
                .context("expected HTTP(S) execution endpoint without a fragment")
        };
        let (primary, backup) = (endpoint(primary)?, endpoint(backup)?);
        ensure!(primary != backup, "duplicate execution endpoint");
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(std::time::Duration::from_secs(30))
            .build()?;
        Ok(Self {
            client,
            primary,
            backup,
        })
    }

    // None means only the observed proof-window refusal. Never echo a URL or node error.
    async fn request(
        &self,
        url: &reqwest::Url,
        method: &str,
        params: Value,
    ) -> Result<Option<Value>> {
        let response = self
            .client
            .post(url.clone())
            .json(&json!({"jsonrpc":"2.0","id":1,"method":method,"params":params}))
            .send()
            .await
            .map_err(|_| anyhow!("{method}: transport failure"))?;
        ensure!(response.status().is_success(), "{method}: HTTP failure");
        let reply: Value = response
            .json()
            .await
            .map_err(|_| anyhow!("{method}: invalid JSON"))?;
        ensure!(
            reply["id"] == 1 && reply["jsonrpc"] == "2.0",
            "{method}: invalid RPC envelope"
        );
        match (reply.get("result"), reply.get("error")) {
            (Some(result), None) if !result.is_null() => Ok(Some(result.clone())),
            (None, Some(e))
                if method == "eth_getProof"
                    && e["code"] == -32603
                    && e["message"] == "distance to target block exceeds maximum proof window" =>
            {
                Ok(None)
            }
            _ => bail!("{method}: RPC error or invalid response"),
        }
    }

    async fn gate(
        &self,
        url: &reqwest::Url,
        chain: u64,
        pool: Address,
        tag: &str,
    ) -> Result<PoolKind> {
        let id = self.request(url, "eth_chainId", json!([])).await?;
        ensure!(
            id == Some(json!(format!("0x{chain:x}"))),
            "wrong execution chain"
        );
        let mut words = [U256::ZERO; 3];
        for (word, sig) in words
            .iter_mut()
            .zip(["KIND()", "LOCK_VERSION()", "HORIZON()"])
        {
            let data = format!("0x{}", hex::encode(&keccak256(sig.as_bytes())[..4]));
            let result = self
                .request(
                    url,
                    "eth_call",
                    json!([{"to":pool.to_string(),"data":data},tag]),
                )
                .await?;
            let raw = result
                .as_ref()
                .and_then(Value::as_str)
                .and_then(|s| s.strip_prefix("0x"))
                .context("missing gate word")?;
            let mut bytes = [0; 32];
            hex::decode_to_slice(raw, &mut bytes).context("invalid gate word")?;
            *word = U256::from_be_bytes(bytes);
        }
        ensure!(
            words[0] == U256::from(2),
            "preflight requires a versioned gate"
        );
        Ok(PoolKind::V2 {
            lock_version: u16::try_from(words[1]).map_err(|_| anyhow!("invalid lock version"))?,
            horizon: u64::try_from(words[2]).map_err(|_| anyhow!("invalid horizon"))?,
        })
    }

    pub async fn check(
        &self,
        chain: u64,
        block: u64,
        root: B256,
        pool: Address,
        seed: B256,
    ) -> Result<SlotState> {
        let tag = format!("0x{block:x}");
        let slot = redeem_key_slot(seed);
        let params = json!([pool.to_string(), [format!("{slot:#x}")], tag]);
        let gate = self.gate(&self.primary, chain, pool, &tag).await?;
        let proof = match self
            .request(&self.primary, "eth_getProof", params.clone())
            .await?
        {
            Some(p) => p,
            None => {
                eprintln!("Primary proof window exceeded. Checking fallback at block {block}.");
                ensure!(
                    gate == self.gate(&self.backup, chain, pool, &tag).await?,
                    "gate getters disagree"
                );
                self.request(&self.backup, "eth_getProof", params)
                    .await?
                    .context("fallback proof window exceeded")?
            }
        };
        verify(&proof, root, pool, slot).map_err(|_| anyhow!("invalid proof at block {block}"))
    }
}
