# UHI11 Hookathon: submission kit for HookaBar

Copy and paste these into the Tally form. Fields marked ✏️ need your input.

| Field | Answer |
|---|---|
| Project ID | ✏️ `HK-UHI11-____` (from your idea-submission email) |
| Project Title | **HookaBar: MEV-Shielded Curated Liquidity Hook** |
| Email | ✏️ |
| X handle(s) | ✏️ |
| Cohort | ✏️ UHI11 if you're in the current cohort (otherwise the cohort you graduated from) |
| Submission type | Uniswap Hook Incubator (UHI) |
| Thumbnail | `docs/frontend.png` (or a screenshot of the sandwich arena) |
| Partners integrated | **None** (leave all partner boxes unticked) |
| How did you integrate partners | No partner integrations. |
| Addresses the theme? | **Yes**: a curator-managed vault hook (Vault & Curated LP / Auto-Rebalancing) |
| Tags | MEV Protection, Anti-Sandwich, Dynamic Fees, Curated Liquidity Vault, JIT Protection, Active Liquidity Management, LP Value Recapture |
| GitHub repo | https://github.com/Kal-MrNobody/HookaBar (branch `main`) |
| Repo public? | Yes |
| Demo video | ✏️ your Loom/YouTube link (≤ 5 min, **your own voice**) |
| Project link (frontend) | `https://kal-mrnobody.github.io/HookaBar/frontend/` (after enabling GitHub Pages) · Hook on Sepolia: `0x417cc330BD552bE68AC2276F5Cc2CC0614F5f880` |

### 1–2 sentence description
HookaBar is a Uniswap v4 hook that turns a pool into a curator-managed liquidity vault with built-in MEV protection. A same-block "reversal tax" makes sandwich back-runs pay their spread to LPs, direct JIT liquidity is blocked, and the curator's rebalances revert if the price has been manipulated.

### Problem / Background
Sandwich attacks extract value from traders and LPs on every AMM because the attacker's back-run pays the same flat fee as everyone else. Actively managed and curated liquidity, this hookathon's theme, adds new attack surface: the curator's rebalance can itself be sandwiched, JIT LPs skim fees from long-term depositors, and vaults that value shares at spot price can be drained through price manipulation. I wanted curated liquidity that is safe by construction, with no oracle, auction infrastructure or off-chain service.

### Impact: what makes it unique
- **Asymmetric, direction-aware fee**: only swaps that reverse the block's price movement pay more. The victim's execution is byte-for-byte identical to a vanilla pool, while the attacker's back-run is taxed by roughly the size of the move. In tests, a sandwich that earns +0.169 on a vanilla 0.30% pool loses −0.080 on HookaBar, and LPs earn about 15× more fees from it. A fuzz test shows the sandwich is never profitable across sizes.
- **MEV-hardened curation**: the curator's `rebalance` checks both a same-block anchor and the curator's expected tick, so a manager cannot be sandwiched into re-ranging at a manipulated price.
- **JIT shield + oracle-free pro-rata share accounting**: deposits and withdrawals cannot be gamed with price manipulation, and JIT liquidity cannot dilute long-term LPs.
- Fully on-chain, runs on any chain with v4, and composes with any curator strategy (off-chain signals, keepers and so on can drive `rebalance`).

### Challenges
- Designing a fee that punishes the back-run without punishing the victim. A plain volatility fee would tax the victim too, so the hook has to reason about direction relative to an intra-block anchor.
- Writing the vault's unlock-callback accounting: realizing fees first, netting several `modifyLiquidity` deltas (poke + add/remove) into one settle/take, and rounding in the vault's favour.
- Making the demo realistic on a live chain, where each tx lands in its own block: I wrote a `SandwichSimulator` that replays the bundle atomically, the way a builder orders it.

### Team
Solo. Plans to continue: Yes.

---

# Demo video script (≤ 5 minutes, record in your own voice; no AI voice)

**0:00–0:40 · Problem.** Show the README top section. "Sandwich attacks: the attacker front-runs, the victim trades, the attacker back-runs. On Uniswap the back-run pays the same 0.3%. Curated vaults add more attack surface: the curator's rebalance can be sandwiched, JIT LPs skim fees, and spot-priced shares get manipulated."

**0:40–1:50 · How HookaBar works.** Show `src/HookaBarHook.sol`, `_beforeSwap` and `_computeFee`. "The hook records the block's opening tick. A swap that moves with the price pays the base fee. A swap that reverses the move, which is exactly what a back-run does, pays a fee proportional to the move. The victim pays the normal fee. The tax goes to LPs." Then show `_beforeAddLiquidity` (JIT shield) and `rebalance` (the two guards).

**1:50–3:00 · Tests.** Run `forge test -vv --mt sandwich`. Point at the vanilla profit (+0.169) vs. HookaBar (−0.080), the identical victim output, and LP fees about 15× higher. Mention the fuzz test.

**3:00–4:20 · Live demo (frontend).** Open the frontend and connect your wallet.
1. Sandwich the vanilla pool → the attacker wins (red).
2. Sandwich the HookaBar pool → the attacker loses (green). Point at the "taxed swaps" counter.
3. Do a big swap → watch the opposite-direction fee jump in the fee panel.
4. Curator console → rebalance to [-1200, 1200].
5. Vault → deposit, then try to withdraw immediately → reverts (locked).

**4:20–5:00 · Impact & next steps.** "No oracles and no off-chain infrastructure. It drops into any curated vault. Next: multi-block anchors per pair, keeper/Reactive-driven curator strategies, and multi-pool vaults."
