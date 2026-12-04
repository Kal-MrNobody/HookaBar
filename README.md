# 🪝 HookaBar: MEV-Shielded Curated Liquidity Hook for Uniswap v4

> **UHI11 Hookathon** · Theme: *Active Management & Curation* (Vault & curated LP hooks) + MEV protection

HookaBar is a Uniswap v4 hook that turns a pool into a **curator-managed liquidity vault** with three layers of on-chain MEV protection:

| Layer | Attack it stops | How |
|---|---|---|
| **Reversal Tax** | Sandwich attacks / back-run extraction | A swap that *reverses* the price move that already happened in the current block pays a dynamic fee proportional to that move. The value goes to LPs. |
| **JIT Shield** | Just-in-time liquidity skimming LP fees | Direct `addLiquidity` is blocked; liquidity only enters through the vault, and shares are locked for `minLockBlocks` (the lock follows share transfers). |
| **Guarded Curation** | Sandwiching the curator's rebalance; share-price manipulation | `rebalance()` reverts if the price was pushed away from the block's anchor or from the curator's expected tick. Vault shares are priced pro-rata, never from spot price. |

🎬 **Demo video (3:58):** [`demo/HookaBar-demo.mp4`](demo/HookaBar-demo.mp4) · 📊 **Slides:** [`docs/HookaBar-deck.pptx`](docs/HookaBar-deck.pptx) · **Live app:** https://hookabar.vercel.app

---

## 1. The problem

* **Sandwich attacks** cost traders and LPs hundreds of millions of dollars. The attacker front-runs a victim, then **back-runs** by trading in the opposite direction to pocket the price impact the victim caused. On a normal pool the back-run pays the same 0.30% as everyone else.
* **Curated / actively managed liquidity** (the UHI11 theme) adds new attack surface:
  * the curator's **rebalance transaction can itself be sandwiched**: push the price, let the vault re-range at a bad price, push it back;
  * **JIT LPs** add liquidity just before a large swap and remove it right after, skimming fees from the long-term LPs;
  * vaults that price shares from **spot price** can be drained by manipulating the price around deposits and withdrawals.

HookaBar addresses all of these in a single hook, on-chain, with no oracle, auction infrastructure or off-chain service.

## 2. How it works

### 2.1 Reversal Tax (anti-sandwich)

For each pool the hook keeps an **anchor tick**: the tick at the start of the current anchor window (default: 1 block). In `beforeSwap`:

```
deviation = currentTick - anchorTick
reversing = (deviation > 0 && zeroForOne) || (deviation < 0 && !zeroForOne)

fee = baseFee                                                        if !reversing or |deviation| <= deadband
fee = min(maxFee, baseFee + (|deviation| - deadband) * feePerTick)   otherwise
```

The fee is returned with `OVERRIDE_FEE_FLAG` on a dynamic-fee pool.

Why this kills sandwiches and doesn't hurt the victim:

* **Front-run** (moves price, say, down) → pays `baseFee`.
* **Victim** (same direction, further down) → pays `baseFee`, so the victim's execution is **identical** to a vanilla pool.
* **Back-run** (up, reversing `a + v` ticks of movement) → pays roughly `(a + v)` bps, which is more than the spread the attacker captured (≈ `v` bps on the front-run size). **The sandwich is unprofitable and the attacker's spread becomes LP fees.**
* Normal flow in later blocks, and arbitrage that moves the price *to* a new level, pay the base fee.

With `feePerTick = 100` pips (1 bp per tick ≈ 1 bp of price), the tax roughly equals the price move being reversed.

### 2.2 Curated vault

* The hook owns a single concentrated position `[tickLower, tickUpper]` and issues ERC-20 shares (`hbLP`).
* **Deposit / withdraw are pro-rata**: shares ↔ the same fraction of the position's liquidity **plus** the same fraction of idle balances. No spot-price valuation means no oracle and no manipulation of the share price.
* Fees are realized ("poked") at the start of every vault action, so share math always includes them. A **performance fee** (≤ 20%, default 10%) goes to the curator.
* **Curator** (whitelisted by the owner/governance) calls `rebalance(newLower, newUpper, expectedTick, tolerance)`: pull all liquidity, re-range, redeploy the idle balances.
  * Reverts if `|tick - expectedTick| > tolerance` (protects against manipulation in earlier blocks).
  * Reverts if `|tick - anchorTick| > maxRebalanceDeviation` inside the current window (protects against a sandwich in the same block).
* **Separation of powers**: the curator controls *where* liquidity sits; only the owner can change MEV parameters, which have hard caps (`maxFee ≤ 20%`, `perfFee ≤ 20%`).

### 2.3 JIT Shield

`beforeAddLiquidity` always reverts. The hook's own `modifyLiquidity` calls skip hook callbacks in v4, so only the vault can add liquidity. Vault deposits set `unlockBlock = block.number + minLockBlocks`, and `transfer` / `transferFrom` carry the lock to the receiver, so moving shares to a fresh address doesn't bypass it.

## 3. Architecture

```
            ┌──────────────── HookaBarHook (BaseHook + ERC20 shares + IUnlockCallback) ─────────────────┐
 trader ──► │ beforeSwap: roll anchor → compute reversal tax → return fee | OVERRIDE_FEE_FLAG          │
 LP ──────► │ deposit / withdraw ──► poolManager.unlock ──► poke fees → pro-rata add/remove → settle   │
 curator ─► │ rebalance (guarded) ─► poolManager.unlock ──► remove all → re-range → redeploy idle      │
 anyone ──► │ beforeAddLiquidity: revert (JIT shield)                                                  │
            └──────────────────────────────────────────────────────────────────────────────────────────┘
```

| File | Purpose |
|---|---|
| [`src/HookaBarHook.sol`](src/HookaBarHook.sol) | The hook: reversal tax, vault, curator, JIT shield |
| [`src/demo/SandwichSimulator.sol`](src/demo/SandwichSimulator.sol) | Demo helper that replays a sandwich bundle atomically (as a builder would) |
| [`test/HookaBarHook.t.sol`](test/HookaBarHook.t.sol) | 26 unit + fuzz tests, including a head-to-head comparison with a vanilla pool |
| [`script/DeployHookaBar.s.sol`](script/DeployHookaBar.s.sol) | Deploys tokens, mines the hook address, creates the HookaBar + vanilla reference pools |
| [`script/SandwichDemo.s.sol`](script/SandwichDemo.s.sol) | Runs the same sandwich on both pools on-chain and prints attacker PnL |
| [`frontend/index.html`](frontend/index.html) | No-build dApp: live fee/anchor dashboard, sandwich arena, swap, vault, curator console |

## 4. Results

Same pool (1000e18 liquidity on [-600, 600]), same sandwich (front-run 5 token0, victim 20 token0, back-run):

| Pool | Attacker PnL | Victim receives | LP fees (token1) |
|---|---|---|---|
| Vanilla 0.30% | **+0.1688** token0 ✅ attacker wins | 19.3586 token1 | 0.0149 |
| **HookaBar** | **−0.0804** token0 ❌ attacker loses | 19.3586 token1 (identical) | **0.2290 (~15×)** |

The fuzz test `testFuzz_sandwichNeverProfitable` checks that for any front-run in [0.5, 30] and any victim size in [0.5, 30] (256 runs), the sandwich always loses money on HookaBar.

![frontend](docs/frontend.png)

## 5. Running it

Requires [Foundry](https://getfoundry.sh) and Node (dependencies come from npm).

```bash
npm install          # @uniswap/v4-core, @uniswap/v4-periphery, solmate, forge-std
forge test -vv       # 26 tests
```

Local end-to-end demo:

```bash
anvil &
forge script script/DeployHookaBar.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
forge script script/SandwichDemo.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
python3 -m http.server 8080   # open http://localhost:8080/frontend/index.html
```

Testnet (Unichain Sepolia, Sepolia, Base Sepolia and Arbitrum Sepolia PoolManagers are wired in):

```bash
HOOKABAR_ADMIN=<your wallet> forge script script/DeployHookaBar.s.sol \
  --rpc-url https://sepolia.unichain.org --broadcast --private-key $PK
```

`HOOKABAR_ADMIN` receives the owner and curator roles plus 100k of each demo token, so it can use every frontend panel. Addresses are written to `deployments/<chainId>.json`, which the frontend loads automatically for the connected chain.

## 6. Deployments

**Ethereum Sepolia** (chain 11155111), deployed from the project wallet `0xC07d95248860eD400A3964154e9169903Cbfa8ce` through [`frontend/deploy.html`](frontend/deploy.html), which replays the `DeployHookaBar` broadcast via MetaMask (every contract is created through the canonical CREATE2 factory, so addresses are deterministic):

| Contract | Address |
|---|---|
| Uniswap v4 PoolManager | [`0xE03A1074c86CFeDd5C142C4F04F1a1536e203543`](https://sepolia.etherscan.io/address/0xE03A1074c86CFeDd5C142C4F04F1a1536e203543) |
| **HookaBarHook** | [`0x417cc330BD552bE68AC2276F5Cc2CC0614F5f880`](https://sepolia.etherscan.io/address/0x417cc330BD552bE68AC2276F5Cc2CC0614F5f880) |
| Token0 (HBA/HBB) | [`0x1E7Bd046d8BDB174C9B1a098D18A2a95b4c304ee`](https://sepolia.etherscan.io/address/0x1E7Bd046d8BDB174C9B1a098D18A2a95b4c304ee) |
| Token1 | [`0xFa349cA276dc49A8b0536504894c217B91047eb2`](https://sepolia.etherscan.io/address/0xFa349cA276dc49A8b0536504894c217B91047eb2) |
| PoolSwapTest router | [`0x5cAd4b260c8988c65f04BC77a21F149896ac3293`](https://sepolia.etherscan.io/address/0x5cAd4b260c8988c65f04BC77a21F149896ac3293) |
| SandwichSimulator (demo) | [`0x63D6593E8741beFDf588199D8c70Da7505f100c2`](https://sepolia.etherscan.io/address/0x63D6593E8741beFDf588199D8c70Da7505f100c2) |

Frontend: **Live frontend: https://hookabar.vercel.app** (dashboard + sandwich arena), wallet deploy page: https://hookabar.vercel.app/frontend/deploy.html

Verified on live Sepolia (read-only `eth_call` of the same sandwich bundle against both pools): vanilla attacker PnL **+0.1688** token0, HookaBar attacker PnL **−0.0804** token0, victim output identical (19.3586 token1).

## 7. Partner integrations

**No partner integrations.** HookaBar is pure Uniswap v4 (v4-core + v4-periphery `BaseHook`) and needs no oracle or off-chain infrastructure.

## 8. Design notes, trade-offs and limitations

* **Legit counter-flow in the same block** also pays the reversal tax. That's intentional: in a block where price was just moved, an opposite trade is either a back-run or arbitrage against a stale move, which is the value LPs normally leak (LVR-like). The tax is capped (`maxFee`) and resets every anchor window.
* **Reverse-direction griefing** (an attacker pushes the price opposite to the victim so the victim's swap counts as a "reversal") costs the attacker money, gives the victim a *better* price that roughly offsets the extra fee, and pays LPs. It doesn't profit the attacker.
* **Multi-block MEV**: a builder controlling consecutive blocks could back-run in the next block. `anchorWindow` (1–50 blocks) lets governance extend the anchor over several blocks for pairs where that matters.
* **Single pool per hook instance**: each vault is one hook deployment, which keeps share accounting simple and isolated.
* Only ERC-20 pairs are supported (no native ETH) in this version.
* Not audited. Hackathon code.

## 9. Credits

Built on [Uniswap v4-core / v4-periphery](https://github.com/Uniswap/v4-core) (`BaseHook`, `HookMiner`, test `Deployers`, `PoolSwapTest`) and [solmate](https://github.com/transmissions11/solmate) (`ERC20`, `SafeTransferLib`, `MockERC20`). All hook logic in `src/` was written for UHI11.
