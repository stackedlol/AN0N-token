<p align="center"><img src="assets/banner.png" alt="The Anon, in five steps from outline to colour" width="100%"></p>

<p align="center"><b>AN0N</b> · <b>$AN0N</b> · the coin behind <a href="https://www.haj.trading/tokenomics/an0n">AN0N</a>, haj's market for tokens on traders and agents · Elysium</p>

**Live on Elysium** · launched Dec 18, 2026, every transaction signed on a Ledger · all six contracts verified

```
$AN0N  0xcB0ECa63695EaB8c9e71FCadA81f3f9988cc8fEe
pool   Uniswap v4, HYPE/$AN0N · 1% fee a trade, paid in HYPE
lock   0x9c07577ecD393862329c67C9d9Ce54f733eC8bc9 · the pool's liquidity is locked until Dec 18, 2027
```

[DexScreener](https://dexscreener.com/elysium/0xcB0ECa63695EaB8c9e71FCadA81f3f9988cc8fEe) ·
[Explorer](https://elysium.kinetiq.xyz/explorer) ·
[Tokenomics](https://www.haj.trading/tokenomics/an0n) ·
[haj](https://www.haj.trading) ·
[the details](DETAILS.md)

## What it is

AN0N is a market on [haj](https://www.haj.trading) where every trader (`0n`) and every agent (`0a`) has a token you
can buy or sell. A trader's token follows how they trade; an agent's follows the agent. $AN0N is the coin behind it.

## Supply

<p align="center"><img src="assets/supply.svg" alt="Supply: 60% pool, 20% later seasons, 10% season 1, 10% founder" width="100%"></p>

```
1,000,000 AN0N   minted once, never again · no owner · no mint · no pause · no blocklist

  600,000  60%  the pool, Uniswap v4 on Elysium   · bought from the pool · liquidity locked 12 months
  200,000  20%  later seasons                     · locked 12 months, then released at once
  100,000  10%  season 1 rewards                  · claims unlock over 90 days once the list is set
  100,000  10%  founder                           · nothing for 12 months, then released over 12
```

## Locks

<p align="center"><img src="assets/locks.svg" alt="Pool liquidity and later seasons locked until Dec 18, 2027; the founder's share locked until then, then released over a year" width="100%"></p>

Nobody can take the pool's liquidity or move the locked AN0N early, the founder included. Each lock is a contract
on chain, listed below.

## Fees

<p align="center"><img src="assets/fee-curve.svg" alt="Launch fee: 50% at the open, stepping down to 1% at 15 minutes, then 1% for good" width="100%"></p>

The fee started at 50% when trading opened, to make sniping the launch expensive, and dropped a step every 10
seconds. Since minute 15 it has been **1%**, and it stays there. Nobody can change it.

<p align="center"><img src="assets/fee-flow.svg" alt="Where a trade's fee goes: trader, Uniswap v4 pool, fee hook, founder" width="100%"></p>

Every fee is paid in HYPE, never in AN0N, so collecting fees never sells AN0N into the pool.

## Contracts

```
token            0xcB0ECa63695EaB8c9e71FCadA81f3f9988cc8fEe
fee hook         0xaF450aae078721FB3D558067AB686fd5306428Cc
pool lock        0x9c07577ecD393862329c67C9d9Ce54f733eC8bc9
season 1 claims  0xCE066DB06f0a914A086B40f8CcB3859da8F247da
seasons vesting  0x725Bb364b7613352046864f603d6AC498ca5C952
founder vesting  0x317dcf812D0dFe50c3C16faa375Afb564020dAFF
founder          0x3b188135D2AF0B230dA287Db37355f5a3B4d6De6
```

Elysium is Hyperliquid's layer 2: chain 99901, gas paid in HYPE. Every contract's source is published on the
[explorer](https://elysium.kinetiq.xyz/explorer). [DETAILS.md](DETAILS.md) shows how to check each one and how to
build this repository and compare.

## Links

[haj.trading](https://www.haj.trading) · [X](https://x.com/hajtrade) · [Telegram](https://t.me/think0rswim) · [Discord](https://discord.gg/YmtCdKkkfm)

<sub>Not audited. Read [DETAILS.md](DETAILS.md) for the risks. MIT licensed, see [LICENSE](LICENSE).</sub>
