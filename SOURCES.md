# Sources

Where every file of this repository was taken from. Assembled on 2026-12-30.

| Part | Repository | Branch | Commit | Commit date | Files |
|---|---|---|---|---|---|
| the repository root except the folders below: the V2 pool, bridge, txBTC, guest programs, circuit, wallet and tools, at their own paths | the Tacit V2 line (not public) | `v2-reprove` | `697d18fcef648a9f0825b1b08660e60bd9fd6bd1` | 2026-12-30T21:22:04Z | 1062 |
| `starfish/contracts/starfish/`, `starfish/contracts/starfish-swapzap/`, `starfish/docs/REPRODUCE-BETA.md`, `starfish/docs/TACITBLOCKS-V2.md` | `https://github.com/z0r0z/tacit` | `main` | `cef5391f437cb101192d51b409e28041b9e961d5` | 2026-12-30T10:27:19Z | 519 |
| the rest of `starfish/docs/`, `starfish/review/`, `starfish/ziren-review/`, `starfish/contracts/deployments/1.json` | `https://github.com/z0r0z/starfish-beta` | `main` | `acb3d7740525d673c5ebd867c7aa7659794ceb13` | 2026-12-19T21:50:34Z | 40 |
| `tidepool/contracts/`, `tidepool/lib/`, `tidepool/variants/`, `tidepool/VERIFIED.md` | Sourcify: the verified sources of the deployed contracts (`https://sourcify.dev/server/v2/contract/1/<address>`, addresses in `tidepool/VERIFIED.md`) | n/a | n/a | read 2026-12-27T18:40:00Z | 14 |
| `.gitignore`, `DEPLOYMENTS.md`, `README.md`, `SOURCES.md`, `TESTING.md`, `starfish/README.md`, `tidepool/README.md`, `whitepaper/README.md`, `whitepaper/tacit-v2.md`, `whitepaper/tacit-v2.pdf`, `whitepaper/tex/figures/fig-architecture.tex`, `whitepaper/tex/figures/fig-locksteps.tex`, `whitepaper/tex/figures/fig-making.tex`, `whitepaper/tex/figures/fig-modes.tex`, `whitepaper/tex/figures/fig-outback.tex`, `whitepaper/tex/figures/fig-reflection.tex`, `whitepaper/tex/figures/fig-seat.tex`, `whitepaper/tex/figures/fig-stream.tex`, `whitepaper/tex/figures/fig-swap.tex`, `whitepaper/tex/figures/fig-txbtc.tex`, `whitepaper/tex/tacit-v2.tex` | written for this repository | n/a | n/a | 2026-12-30 | 21 |

Each file of the first three rows is the git blob of that commit at the same path (below `starfish/` for rows two and three), with the same file mode.
No path was renamed. Where `z0r0z/tacit` and `z0r0z/starfish-beta` both hold a file of `contracts/starfish/`, the one here is `z0r0z/tacit`'s.

## Libraries the V2 tree pins as git submodules

`.gitmodules` names them. Their files are not copied into this repository.

| Path | Repository | Commit |
|---|---|---|
| `contracts/poolv2/lib/forge-std` | `https://github.com/foundry-rs/forge-std` | `c90c02ffa470b46d92ffaab093baeb296300870b` |
| `contracts/poolv2/lib/solady` | `https://github.com/Vectorized/solady` | `166f85b9576f311446b0f9b3082565bbe0c17af5` |

## Files of the selection that are not here

These files of the folders named above were left out of this repository. Each is in its source repository at the commit named above.

- `starfish/contracts/starfish-swapzap/script/deploy.sh`
- `starfish/contracts/starfish-swapzap/script/deploy2.sh`
- `starfish/contracts/starfish/e2e/README.md`
- `starfish/contracts/starfish/e2e/e2e-rest.sh`
- `starfish/contracts/starfish/e2e/e2e-v2.sh`
- `starfish/contracts/starfish/e2e/land-both.sh`
- `starfish/contracts/starfish/e2e/sp1-groth16.sh`
- `starfish/contracts/starfish/e2e/ziren-host.sh`
- `starfish/contracts/starfish/e2e/ziren-main-port.diff`
- `starfish/contracts/starfish/e2e/zmain-mutate.sh`
- `starfish/contracts/starfish/e2e/zmain-setup.sh`
- `starfish/contracts/starfish/e2e/zmain2-shrink.sh`
- `starfish/ziren-review/exporter/exporter.tar.gz`
- `starfish/ziren-review/fork/ziren-9dad0989.tar.gz`
- `taxis/ops/sepolia/deploy.env`
- `taxis/ops/sepolia/deploy-test-params.env`
