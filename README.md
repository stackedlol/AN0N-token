# $AN0N

The coin behind AN0N, haj's market for tokens on traders (`0n`) and agents (`0a`). A trader's token follows their
paper book, their live account and the coins on their GitHub repos; an agent's follows the agent alone.

$AN0N is on **Elysium**, Hyperliquid's layer 2 (chain 99901, gas coin HYPE). It trades on Uniswap v4 against HYPE.

## Addresses

Launched 2026-12-18. DexScreener: https://dexscreener.com/elysium/0xcB0ECa63695EaB8c9e71FCadA81f3f9988cc8fEe

| | Elysium mainnet |
|---|---|
| Token (`An0nToken`) | `0xcB0ECa63695EaB8c9e71FCadA81f3f9988cc8fEe` |
| Launch hook (`An0nLaunchHook`) | `0xaF450aae078721FB3D558067AB686fd5306428Cc` |
| Liquidity lock (`An0nLPLock`) | `0x9c07577ecD393862329c67C9d9Ce54f733eC8bc9` |
| Season 1 claims (`An0nClaim`) | `0xCE066DB06f0a914A086B40f8CcB3859da8F247da` |
| Seasons vesting (`VestingWallet`) | `0x725Bb364b7613352046864f603d6AC498ca5C952` |
| Founder vesting (`VestingWallet`) | `0x317dcf812D0dFe50c3C16faa375Afb564020dAFF` |
| Pool id (Uniswap v4) | `0x45a66daa300a65f80e3518992a7ab5c4cd166dd67759f6aea33086bdb2b1283f` |
| Founder, where every fee goes | `0x3b188135D2AF0B230dA287Db37355f5a3B4d6De6` |

## Tokenomics

| | AN0N | Share | Where it sits | When it can move |
|---|---:|---:|---|---|
| Pool | 600,000 | 60% | A Uniswap v4 position, HYPE/AN0N, held by `An0nLPLock` | Bought from the pool, from the opening price up. The position is locked for 365 days. |
| Later seasons | 200,000 | 20% | OpenZeppelin `VestingWallet` | All at once, 365 days after launch. |
| Season 1 rewards | 100,000 | 10% | `An0nClaim` | Each claim unlocks evenly over 90 days, from when the reward list is set. |
| Founder | 100,000 | 10% | OpenZeppelin `VestingWallet` | Nothing for 365 days, then evenly over the next 365 days. |
| **Total** | **1,000,000** | **100%** | | Minted once. There is no mint function. |

The token is plain OpenZeppelin ERC-20: name AN0N, symbol AN0N, 18 decimals. It has no owner, no mint after the
constructor, no pause, no blocklist and no upgrade.

The split is `Split` in `script/lib/Uniswap.sol`. `script/Deploy.s.sol` sends each share to its contract in the same
run that creates the token. The pool's 600,000 go into the pool in the next step, `script/Pool.s.sol`.

**Season 1.** The founder sets the reward list once, as a Merkle root, within 365 days of launch. A wallet on the
list registers with a proof within 180 days of the list being set. Its AN0N unlocks evenly over the 90 days after
the list is set, and it can collect what has unlocked at any time. AN0N that no one registers for goes to the seasons
vesting wallet, and nowhere else. If no list is set within 365 days, the whole 100,000 goes there.

**Later seasons** also receive the few wei of AN0N the pool's rounding leaves over at launch.

### The launch fee

The pool has one fee, charged by the launch hook. The pool's LP fee is 0.

```
fee(t) = max(1%, 50% × 0.9575^⌊t / 10⌋)     for 0 ≤ t < 900 s, then 1% for good
```

`t` is seconds since the founder's liquidity landed, which is the moment trading opens.

| Time after open | 0 s | 1 min | 1.5 min | 3 min | 5 min | 7.5 min | 10 min | 14 min 50 s | 15 min on |
|---|---|---|---|---|---|---|---|---|---|
| Fee | 50% | 38.5% | 33.8% | 22.9% | 13.6% | 7.08% | 3.69% | 1.05% | 1% |

In plain words: for the first 15 minutes after trading opens, the fee starts at 50% and drops by 4.25% of itself
every 10 seconds. At 15 minutes it is 1%, and it stays at 1%.

Every fee is paid in HYPE, never in AN0N. A buy pays from the HYPE it sends. A sale pays from the HYPE it gets back.
The clock reads `block.timestamp`, so every block in the same second pays the same fee.

### Where the fees go

The hook holds each fee as a claim on HYPE in Uniswap's pool manager. `flush()` sends all of it to the founder, a
Ledger account fixed when the hook is deployed. Anyone can call `flush()`. It cannot send to any other address.
`owed()` shows what is waiting.

The hook has no owner, no admin function and no setter. Every number in it is a constant or set once at deploy.

Because the LP fee is 0, the locked positions earn nothing, and adding liquidity can't take a share of the fee.

### The pool, the floor and the lock

- **The pool.** Uniswap v4, native HYPE / AN0N, LP fee 0, tick spacing 200, with `An0nLaunchHook` as its hook. Only
  the founder can create it, so no one can open the AN0N pool first at another price. No one else can add liquidity
  until the founder's liquidity is in, and then not for 15 minutes.
- **The sale.** All 600,000 AN0N sit from the opening price up, with no HYPE at the start. The opening value was
  $10,000 for all 1,000,000.
- **The floor.** HYPE only, from 95% down to 50% of the opening price. AN0N sold below the opening price meets this
  HYPE. It was $100 of HYPE at launch.
- **The lock.** Both launch positions go into `An0nLPLock`. Each unlocks 365 days after it is registered in the lock,
  and never earlier than 365 days after the lock was deployed. Until then the lock can only collect trading fees,
  which are 0 here. It never removes liquidity. Liquidity added later (`script/TopUp.s.sol`) is locked for 365 days
  from when it is added.

### Dev buy

Right after trading opens, the launch can buy AN0N for the founder (`DEV_BUY_HYPE` in `script/Pool.s.sol`). It pays
the opening fee like any buy, and that fee goes to the founder, so it comes straight back. The AN0N it buys sits in
the founder's wallet and is not locked. It was $100 of HYPE.

## Elysium

| | |
|---|---|
| Chain ID | 99901 |
| RPC (public) | `https://rpc.elysium.kinetiq.xyz` |
| Explorer | `https://elysium.kinetiq.xyz/explorer` |
| Uniswap v4 PoolManager | `0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1` |
| Uniswap v4 PositionManager | `0x1d1C51b9d07fD27d36412A2b66CC23D19Eb3E518` |
| Universal Router (v2.2) | `0x1B341FDD55d56F8E08409A2C25DDFad93Eb03C1a` |
| V4Quoter | `0x379F556c5a748BD7Cc9baF0F7A344094Ac1814f5` |
| Permit2 | `0x000000000022D473030F116dDEE9F6B43aC78BA3` |
| CREATE2 deployer | `0x4e59b44847b379578588920cA78FbF26c0B4956C` |

The Uniswap addresses are from Uniswap's deployment registry (`developers.uniswap.org/deployments.json`). The fork
test checks on every run that the PositionManager reports this PoolManager and this Permit2.

## Check it yourself

**On the explorer.** Open each address above on `https://elysium.kinetiq.xyz/explorer`. All six contracts are
published there with their source. Then read them:

| Contract | Read | Expect |
|---|---|---|
| Token | `totalSupply()` | `1000000000000000000000000` (1,000,000 × 10¹⁸) |
| Launch hook | `founder()`, `an0n()` | the founder's address, the token |
| Launch hook | `startedAt()`, `currentFee()`, `owed()` | when trading opened; the fee now, in millionths (`10000` = 1%); HYPE waiting |
| Launch hook | `feeAt(t)` | the fee `t` seconds after the open |
| Liquidity lock | `owner()`, `launchUnlock()`, `unlockAt(id)` | the founder; the earliest unlock; each position's unlock |
| Vesting wallets | `owner()`, `start()`, `duration()` | founder: launch + 365 days, 365 days. Seasons: launch + 365 days, 0 |
| Season 1 claims | `rootSetter()`, `seasons()`, `root()` | the founder; the seasons vesting wallet; the list once it is set |

**From a terminal**, with [Foundry](https://getfoundry.sh):

```sh
RPC=https://rpc.elysium.kinetiq.xyz
cast call <token> "totalSupply()(uint256)" --rpc-url $RPC
cast call <hook> "currentFee()(uint24)" --rpc-url $RPC
cast call <hook> "owed()(uint256)" --rpc-url $RPC
cast call <lock> "unlockAt(uint256)(uint64)" <position id> --rpc-url $RPC
```

**From source.** Build this repository and compare the bytecode with what the explorer shows:

```sh
git clone --recurse-submodules https://github.com/stackedlol/AN0N-token
cd AN0N-token
forge build
forge test --no-match-contract ForkTest     # the unit tests: token, claims, lock, the hook and its fee maths
forge test --match-contract ForkTest -vv    # the launch on a fork of Elysium mainnet (needs the network)
```

The fork tests run the same `Deploy`, `Pool`, `Lock` and `TopUp` code the launch signs, against Uniswap's own v4 on
Elysium. They check that a $100 buy in the opening second pays 50% and a $100 buy at minute 20 pays 1%, that a
stranger's `flush()` pays the founder, that a sale below the start meets the floor, and that nothing leaves the lock
early.

## How it launches

1. `script/Deploy.s.sol`: the token, both vesting wallets, the claim contract, the liquidity lock, then the hook at an
   address mined to carry its Uniswap permissions. Each share goes to its contract.
2. `script/Pool.s.sol`: creates the pool and mints the sale and the floor straight into the lock. That mint opens
   trading and starts the fee clock. Then the dev buy, if any.
3. `script/Lock.s.sol`: registers both positions in the lock by the ids they got on chain.

Every step is signed by the founder's Ledger account.

## Risks

- The contracts have not been audited. The hook takes its fee through Uniswap v4's return deltas.
- Uniswap's pool manager owner could turn on a protocol fee. There is none on Elysium today.
- A buy or sale of a set HYPE amount that a price limit stops short still pays the fee on the whole amount it asked
  for. Ordinary routers don't set such limits.

## Links

| | |
|---|---|
| Website | https://www.haj.trading |
| X | https://x.com/hajtrade |
| Telegram | https://t.me/think0rswim |
| Discord | https://discord.gg/YmtCdKkkfm |

## License

MIT. See [LICENSE](LICENSE).
