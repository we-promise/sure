# On-chain (self-custody) wallets

Sure can track wallets you hold the keys to — Bitcoin, six EVM networks,
Solana, Polkadot and six Cosmos SDK chains (Cosmos Hub, Osmosis, Injective,
Neutron, dYdX and Celestia) — from public addresses. The Bitcoin preview also
accepts an account-level **extended public key** for watch-only address discovery.
Sure never signs transactions or asks for private keys or seed phrases.
No chain requires an API key.

This document covers where the data comes from, what needs configuring, the
limits you will hit, and how to diagnose a wallet that looks wrong.

## What gets tracked

For an existing Crypto account containing several assets, the Bitcoin preview
updates only its BTC position. See [Multi-address Bitcoin accounts](#multi-address-bitcoin-accounts).

The single-address flow creates one Sure account per **asset**, per **address**, per **network**. A
wallet holding ETH and USDC on Ethereum becomes two accounts, both Crypto
accounts with the "wallet" subtype.

For each asset Sure records:

- the **quantity** held, read from the chain;
- a **holding** valued at the current price, or at zero when no price is
  available;
- the **transfers** in and out, as investment trades when the price for that day
  is known, so cost basis and the value chart reconstruct back to acquisition.
  When that day's price is not known, the transfer still appears as an excluded,
  zero-amount entry so you can see it happened without a made-up value entering
  your history — and it is upgraded to a trade on the first sync after the price
  becomes available.

Balances are read-only and always derived from the chain. Editing them by hand is
pointless: the next sync overwrites them.

## Prices need two settings, not one (read this first)

On-chain data sources report **quantities, not values**. Prices come from Sure's
market data providers, and the only provider that can quote bare crypto symbols
is **Binance public** (keyless).

If no crypto-capable market data provider is enabled, on-chain wallets are
tracked by quantity and **valued at zero**, except EVM tokens priced from the
indexer as a fallback (see "Limitations"); native coins, other tokens and
transfer cost basis still need the provider. This is by far the most common
support report for this feature, and it is a settings issue rather than a sync
failure.

The settings panel and the linking modal both warn you before you link
anything, and on a self-hosted instance an admin can fix it from the warning
itself with **Enable crypto prices** — that adds `binance_public` to the
enabled providers and leaves the others alone. Otherwise, enable it under
**Settings → Self hosting → Market data providers**, or set
`SECURITIES_PROVIDERS` to a comma-separated list including `binance_public`.
On a managed instance this is the operator's setting, so the button is not
offered.

### And an exchange rate, if your currency is not USD

The crypto provider quotes in USD, so valuing a wallet in any other family
currency needs one conversion — and Sure's default exchange rate provider
(`twelve_data`) requires an API key. With no key and a non-USD family, there is no
FX at all and every on-chain wallet is valued at zero for that second, separate
reason.

Set `EXCHANGE_RATE_PROVIDER` (or **Settings → Self hosting**) to a provider you
can actually use; `frankfurter` needs no API key. The linking UI warns about this
gap specifically, naming your currency, and a USD family never sees the warning
because it needs no conversion.

When an asset ends up valued at zero for either reason, it is recorded in
**Settings → Debug logs** under the `onchain_wallet` provider, with the reasons
listed, so the cause is visible without having to reproduce it.

## Data sources

| Network | Source | Key required | Override |
|---|---|---|---|
| Bitcoin | [mempool.space](https://mempool.space) REST API | No | `MEMPOOL_SPACE_URL` |
| Ethereum | Blockscout (`eth.blockscout.com`) | No | `BLOCKSCOUT_ETHEREUM_URL` |
| Base | Blockscout (`base.blockscout.com`) | No | `BLOCKSCOUT_BASE_URL` |
| Arbitrum | Blockscout (`arbitrum.blockscout.com`) | No | `BLOCKSCOUT_ARBITRUM_URL` |
| Optimism | Blockscout (`optimism.blockscout.com`) | No | `BLOCKSCOUT_OPTIMISM_URL` |
| Polygon | Blockscout (`polygon.blockscout.com`) | No | `BLOCKSCOUT_POLYGON_URL` |
| Gnosis | Blockscout (`gnosis.blockscout.com`) | No | `BLOCKSCOUT_GNOSIS_URL` |
| Avalanche C-Chain | Routescan (`api.routescan.io`) | No | `ROUTESCAN_AVALANCHE_URL` |
| Solana | Public JSON-RPC (`api.mainnet-beta.solana.com`) | No | `SOLANA_RPC_URL` |
| Solana token names | Jupiter token search (`lite-api.jup.ag`) | No | `SOLANA_TOKEN_LIST_URL` |
| Cosmos Hub | Public REST node (`cosmos-rest.publicnode.com`) | No | `COSMOS_REST_URL` |
| Osmosis | Public REST node (`osmosis-rest.publicnode.com`) | No | `OSMOSIS_REST_URL` |
| Injective | Public REST node (`injective-rest.publicnode.com`) | No | `INJECTIVE_REST_URL` |
| Neutron | Polkachu's public REST node (`neutron-api.polkachu.com`) | No | `NEUTRON_REST_URL` |
| dYdX | Public REST node (`dydx-rest.publicnode.com`) | No | `DYDX_REST_URL` |
| Celestia | Public REST node (`celestia-rest.publicnode.com`) | No | `CELESTIA_REST_URL` |
| Polkadot | Parity's public Asset Hub Sidecar | No | `POLKADOT_SIDECAR_URL` (must be an Asset Hub Sidecar) |

Every override expects the base URL of a compatible instance, without a trailing
slash — useful if you run your own indexer or node, or if a public endpoint rate
limits you.

### Optional Etherscan key

Ethereum, and only Ethereum, can be read through Etherscan instead of
Blockscout. A key buys nothing except a higher rate limit. Add it under
**Settings → Providers → On-chain wallets → Advanced**; it is stored encrypted,
per family.

A key only moves **transfer history** onto Etherscan. Balances and network
detection always come from the keyless indexer, because Etherscan has no free
endpoint that lists an address's tokens and summing transfer history would be
wrong for a rebasing token — and wrong outright for anything older than the
history cap. History is the paginated, rate-limited half of the work, so that is
where a key actually helps. Leave the field empty unless you are being rate
limited.

## Rate limits and request cost

All the default endpoints are free and shared, so they throttle. Each client
paces its own requests and retries a 429 with exponential backoff. Per sync, per
address, the cost is roughly:

| Network | Requests per sync |
|---|---|
| Bitcoin | 1 + up to 10 history pages |
| EVM | 1 summary + up to 10 pages of transfers + up to 10 pages of token transfers |
| Avalanche C-Chain | 1 balance + up to 10 pages of token balances + up to 10 pages of transfers + up to 10 pages of token transfers |
| Solana | ~4 + up to 25 transaction reads |
| Cosmos SDK chains | 4, plus a page per extra 200 validators staked with |
| Polkadot | 1 |

History is capped by default at 10 pages per source — 250 transactions for
Bitcoin, 10 pages per EVM collection (Avalanche's token list included) — and at
25 transactions for Solana, which spends one request per transaction rather than
per page. Wallets with more history than that keep their **current balance
correct** — balances come from an address summary, never from history — but
their oldest transfers are not imported.

Raise both caps with `ONCHAIN_HISTORY_MAX_PAGES` (default 10, maximum 200); the
Solana budget scales with it proportionally. The request cost in the table above
scales too, so raise it if you run your own node or indexer rather than against a
public endpoint.

**History is best effort; balances are not.** If a source refuses or times out
on the paginated history, the balances are still recorded and the history is
marked incomplete, rather than the whole read failing. This matters on the free
Solana endpoint, which routinely throttles `getTransaction`: without it a Solana
wallet would show nothing at all instead of showing what it holds.

When a cap is hit, the affected address says so in **Manage wallets**, and the
event is recorded in **Settings → Debug logs** under the `onchain_wallet`
provider — once per address per sync, not once per night forever.

### How many tokens one address surfaces

Real addresses are airdrop dumping grounds: a well-known Ethereum address holds
close to 8,000 ERC-20 tokens, and a comparable Solana one nearly 3,000 token
accounts. Listing all of them would make the review screen unusable, so one read
surfaces at most **200 tokens** per address, settable with
`ONCHAIN_MAX_TOKENS_PER_ADDRESS` (maximum 5,000).

The native coin is never affected, and anything already tracked keeps syncing
regardless. On EVM networks the tokens kept are ranked by the market cap the
indexer reports, then by holding value where it reports a price but no market
cap (Routescan, on Avalanche), so real assets survive the cap and airdrops fall
off the end. Avalanche's token list is itself paginated: when it stops on the
page cap, a tracked token missing from the pages read keeps its last known
balance rather than being zeroed. Solana RPC offers no such signal, so there
the order is by mint address — arbitrary, but identical between syncs, which is
what stops the cap from reshuffling a wallet every night. The cap is stated in the review screen and in
Manage wallets whenever it applies.

Detecting which network an address belongs to costs **one request per candidate
network**, and never reads history. Avalanche is the exception: when the address
holds no AVAX, a second request asks whether it holds tokens, because Routescan
has no single endpoint that answers both. If an explorer is down during
detection, that network simply reports "nothing found" instead of failing the
whole flow; you can still pick it by hand.

## Linking a wallet

**Settings → Providers → On-chain wallets → Add wallet.**

1. Paste the public address. Leave the network on "Detect automatically" unless
   you know which one you want.
2. If the address format belongs to several networks — every `0x` address is
   valid on all six EVM networks, and Bitcoin's Base58 shape overlaps Solana's —
   Sure probes each and asks you to choose, marking the ones where it found
   activity. Cosmos SDK addresses need no probe: their prefix (`cosmos1`,
   `osmo1`, `inj1`, `neutron1`, `dydx1`, `celestia1`) names the chain.
3. Pick the assets to track. The native coin and assets the data source treats
   as notable are ticked; everything else is listed unticked. "Notable" means a
   priced holding worth more than a dollar on EVM networks, or a place on
   Solana's verified token list — because airdrops use perfectly plausible
   symbols, so the symbol alone says nothing. On a heavily airdropped address
   this is the difference between a handful of pre-ticked assets and two hundred.
   You can still track anything listed; unpriceable assets show a quantity and a
   value of zero.

Nothing is imported that you did not tick.

## Managing a wallet

**Settings → Providers → On-chain wallets → Manage wallets.**

- **Review tokens** — reopens the asset selection with the address unchanged.
  This is how you start tracking a token that arrived later, or stop tracking one
  you no longer want.
- **Stop tracking** (per asset) — drops one asset.
- **Change address** — corrects the address while keeping the accounts, holdings
  and balance history attached to it.
- **Disconnect wallet** — drops every asset at one address.

Disconnecting never deletes an account. The provider link is removed, holdings
are detached, and what you can see stays as a manual account that no longer
updates. Delete the account itself if you want it gone.

An address can only be tracked once per network. To change which assets are
tracked, use Review tokens rather than adding the address again.

## Limitations

**Tokens are valued from the crypto price provider, which quotes by symbol; on
EVM networks a token it has never quoted can fall back to the indexer's price
(see below).** This is the largest limitation of the feature, so read it before
judging a number you disagree with. Valuation goes through a `CRYPTO:<SYMBOL>`
ticker, and a symbol is not a token's identity — its contract is. In practice the
provider covers major assets and little else: measured on a real Ethereum
address, of its ten largest token positions it quoted two. The other eight —
including holdings worth roughly $406,000, $141,000 and $74,000 — showed a value
of zero while their quantities were tracked correctly.

So: **a zero next to a token you know is worth something almost always means the
provider does not list that token, not that the balance is wrong.** Check the
quantity, which is read straight from the chain. Native coins (BTC, ETH, SOL,
POL, XDAI, AVAX) and large-cap tokens are the well-covered case.

**Fallback on EVM networks: the indexer's own price.** The EVM indexer
(Blockscout, or Routescan on Avalanche) reports a USD price per token. When
neither the crypto price provider nor an imported price has ever quoted a token
(stETH on Binance, for example), that price is stored as today's
**provisional** price for the token and used to value the holding. Provider
quotes always take precedence: provisional prices are the ones the price
importer replaces as soon as the provider returns a real quote, so a token the
provider starts listing switches to provider prices on its own, and a token it
quoted once (even one it has since stopped quoting) keeps its last provider
price rather than the indexer's. A few caveats:

- the indexer only knows today's price, so daily history back to the token's
  first transfer comes from [DefiLlama](https://defillama.com)'s keyless coins
  API, looked up by contract (`DEFILLAMA_COINS_URL` overrides it). These prices
  are provisional too, and a day DefiLlama does not know stays unpriced;
- while the wallet does not change, the indexer's price is read once a day, on
  the first sync of the day; a sync that sees the wallet change stores the
  latest price with it; a day the indexer could not be read keeps the last known
  price instead of restamping it;
- transfers are priced only from provider or DefiLlama data, never from the
  indexer's price: a transfer on a day neither knows stays display-only;
- growth with no transfer behind it, such as stETH rebasing, is recorded as one
  received movement dated today, up to 25% of the position and only when the
  transfer history is complete;
- prices are rounded to 4 decimal places, the precision prices are stored at; a
  token whose price rounds to zero (below 0.00005 USD), or is too large to store
  (10^15 USD or more), stays unpriced;
- securities are shared by symbol across networks and families, like every
  on-chain asset: two different tokens with the same symbol share one price;
- Solana mints are not covered: Jupiter's per-mint price is not used yet.

The indexer's price moves on every read, so it is kept out of the change digest:
an idle wallet stores it at most once a day per token, and assets valued this
way are revalued when it changes.

**DeFi positions are not seen at all.** Staked ETH, liquidity-pool tokens and
lending positions are invisible: only natively-held coins and fungible tokens
sitting at the address are read. A wallet holding most
of its value in a staking or lending protocol will report a fraction of it. This
is a scope limit, not a bug — nothing in the UI claims those positions were
checked.

**Bitcoin is one address at a time.** Extended keys (`xpub`, `ypub`, `zpub`) are
not supported and are rejected as addresses. This matters: most Bitcoin wallets
are HD wallets, where one extended key derives thousands of addresses and change
is sent to derived ones. Tracking a single address of such a wallet reports only
that address's balance, which is usually a fraction of the wallet. Supporting
extended keys would require BIP32 derivation — a dependency this codebase
deliberately avoids — or a descriptor-indexing backend. If you use a single-address
setup, or want to follow one specific address, this works exactly as expected.

**Solana token names depend on a token list.** RPC returns mints, not names, so
names come from Jupiter's token search — and only for mints it reports as
*verified*. Anyone can mint a token calling itself USDC, so an unverified or
unknown mint keeps a label built from its mint address and is tracked by quantity
only, rather than being handed the real asset's price. A handful of major mints
resolve without the list, so they keep working if it is unreachable. Names are
cached for 24 hours per mint, misses included.

**Solana native staking counts towards the SOL balance.** Every stake account
the address can withdraw from is added in full — activating, active,
deactivating or inactive, with the rewards the network compounds into it and
its rent reserve. Staking, unstaking and withdrawing back to the wallet are not
recorded as transfers, since the SOL never leaves the holder; withdrawing stake
to another address is. Stake accounts whose withdraw authority is another
address (a custodian, for instance) are not counted, so SOL staked into one is
recorded as sent. Handing a stake account's withdraw authority to someone else,
or receiving one, changes the balance without a transfer in the history.
Liquid staking tokens (JitoSOL, mSOL…) are ordinary SPL tokens and are read as
such. Stake accounts are found with `getProgramAccounts`; on a `SOLANA_RPC_URL`
node that does not serve it, the SOL at the address is still synced, staked SOL
is left out, and the gap is written to the debug log.

**Cosmos SDK chains have no transfer history.** Public nodes do not index
transactions, so only the native coin's balance is read: spendable, staked,
unbonding and unclaimed staking rewards (whole base units only), but not IBC or
other tokens — including staking rewards some chains pay in them, such as dYdX's
USDC. Past transfers are not imported, so claimed rewards and staking changes
appear as balance changes rather than as entries. Injective and dYdX count their
coin in 18 decimals rather than 6; Injective addresses are derived from an
Ethereum key, so the same key's `0x` address is a separate wallet on the EVM side.

**Polkadot has no transfer history.** No keyless source indexes transfers, so
only the DOT balance on Asset Hub is read, staked DOT included. Other Asset Hub
tokens are not. Past transfers are not imported.

**Fees are not itemised.** Network fees are included in the net effect of each
transfer rather than recorded separately. On Solana, native balance changes below
0.0001 SOL are treated as fees and ignored.

**Bridged assets are normalised.** USDC.e, USDbC, USDT0, WETH and similar
1:1-redeemable forms are tracked as their canonical asset, so the same asset held
on two networks is one Security rather than two.

**Prices are daily and USD-quoted.** Values are converted into your family
currency using Sure's exchange rates. A transfer whose day has no price becomes a
zero-amount excluded entry rather than a trade.

**NFTs are not tracked.** They are filtered out by token standard, so an NFT is
never mistaken for a balance of one fungible token.

## Multi-address Bitcoin accounts

An administrator with **Settings → Preferences → Preview features** enabled can
open the menu for a manual Crypto account they own or have full control over
and choose **Connect Bitcoin wallet**.
This preserves the existing account, its other assets and its cash balance.
An account that only has a balance typed by hand, with no holdings or
transactions, is taken to hold just these coins: tracking replaces that balance
with the wallet value, and its cash starts at zero.

The wallet must be the account's only provider. An account linked to an
exchange or another provider cannot track a Bitcoin wallet, and an account that
has tracked one cannot later be linked to another provider: its cash stays
anchored to the date the wallet was connected, even after disconnecting.

1. Choose the existing BTC position, if the account has more than one.
2. Paste a public address, or the account-level public key (xpub / zpub) of a
   Native SegWit (`bc1q…`) account. Keys of other account types are not
   supported; add their public addresses instead.
3. For a key, also supply a receive address independently verified on the
   hardware wallet. On Ledger Wallet, the public key is available in the Bitcoin
   account's advanced details. Never enter a recovery phrase, xprv, zprv or
   private key.
4. Wait for background discovery and review the wallet's value and BTC quantity.
5. Choose **Start tracking**. The observed quantity replaces the existing
   quantity; it is not added to it a second time.

![Bitcoin quantity preview](images/bitcoin-wallet-preview.png)

Each key covers one Bitcoin account, not every account on a physical Ledger.
Add additional account keys or addresses under **Manage Bitcoin wallet →
Addresses and sources**. Duplicate addresses within the aggregate are counted once.
The same address cannot be counted by another wallet in the household.

The key is stored using Active Record encryption. Configure all three encryption
keys or application credentials before adding an xpub; there is no plaintext
fallback. Keys are never returned by the status API or sent to the explorer.
Address derivation happens locally, but the selected explorer sees the address
queries. `MEMPOOL_SPACE_URL` can point to a compatible self-hosted indexer.

Discovery scans receive `/0/index` and change `/1/index`, including used addresses
whose balance is now zero. The default gap is 20 consecutive unused addresses per
branch. Increase it, up to 1000, if the wallet generated a larger unused gap.
Discovery checks at most 200 addresses per job, saves its cursor and continues in
another job. After a wallet is connected, hourly syncs re-check 20 addresses past
the last used address on each branch; the full configured gap is re-checked once
a day. Discovery looks up each address once, and the balance read that follows
looks it up again. The first scan and each daily re-check therefore cost about
four address lookups per gap step: roughly 4000 for an unused account with a gap
of 1000. Other hourly syncs cost about 80 per key, plus one per used address.
Point `MEMPOOL_SPACE_URL` at a self-hosted explorer to keep these reads private
and off the public rate limits. A wallet using addresses beyond the selected gap needs a larger gap
or explicit manual addresses; the UI does not claim to discover other accounts.

Current balance is the sum of confirmed address balances plus the net effect of
unique mempool transactions. Transactions appearing at several owned addresses
are imported once. Internal transfers and change stay within the aggregate;
only their network fee reduces the quantity. An exchange's batch transaction
credits only outputs belonging to this wallet.

The initial snapshot records a quantity reconciliation without a cash movement,
purchase or income. Existing history remains intact, and subsequent on-chain
movements are cash-neutral transfers. Further source-set changes reconcile the
new quantity without fabricating a new deposit for previously held coins.

BTC is published through the shared Sure holding and balance materializers.
Other securities keep their dated quantities, source ownership and manual cost
basis locks. Cash uses a dated reconciliation of its own; foreign transactions,
split operations, later total valuations and backdated edits use the usual Sure
rules. Replaced or reorganized wallet movements can correct their affected
postconnection dates without rewriting the earlier manual history.

The account keeps manual activity for its other assets. An active publisher's
BTC quantity and security mapping remain managed by that publisher; disconnect
it before changing or deleting that position. Refreshing a price keeps its
observed quantity intact. If no market quote or FX rate is available, the wallet
quantity remains visible and the previous account valuation is retained with a
warning instead of publishing a zero-valued BTC position.

Connected wallets update hourly, on a family sync and through **Read now**.
If new blocks arrive during a read, Sure checks which wallet addresses they
affected and refreshes those addresses and addresses with pending transactions.
If the chain reorganizes, the explorer returns incomplete data or the mempool
changes inconsistently, Sure keeps the last complete balance while it retries.
The status API reports freshness, source/address
counts and history completeness without revealing keys or address lists.
Wallet reads, discovery checkpoints and account materialization are linked in
the normal Sync tree, including retries, cancellation and the family timezone.
The dialog refreshes while work is pending, shows unconfirmed BTC separately,
and shows a bounded address list. A preview older than two hours
must be refreshed before connection.

![Connected Bitcoin wallet](images/bitcoin-wallet-connected.png)

Disconnecting (**Stop tracking**) retains the account, its current positions and
all imported entries; tracking becomes manual and the cash anchor stays. Turning Preview off hides the management UI
but does not disconnect an existing wallet or stop its background sync.
The normal account sync action remains available after Preview is disabled.

## Troubleshooting

**Every wallet shows a value of zero.** Either no crypto-capable market data
provider is enabled, or your family currency is not USD and no exchange rate
provider is configured. Both are covered above, and the linking UI says which one
applies. Without a crypto provider, only EVM tokens priced from the indexer (see
"Limitations") can still show a value.

**One token shows zero while the others in the same wallet are fine.** Different
cause: the price provider does not quote that token. Pricing is by symbol and
covers major assets. On EVM networks the indexer's own price is used as a
fallback when it has one (see "Limitations"); a token neither of them prices is
tracked by quantity and valued at zero.

**A Bitcoin balance is much lower than my wallet app shows.** You are tracking one
address of an HD wallet. See "Limitations".

**Sync says the explorer could not be reached.** The public endpoint is down,
throttling you, or too slow to answer. Retry later, or point the relevant
`*_URL` override at your own instance. This is the message for any transport
failure — a refused connection, a timeout, a TLS error — as opposed to the
generic "something went wrong", which means a bug worth reporting.

**Solana shows balances but no transfers.** The free endpoint throttles the
history methods; balances are kept and the history is marked incomplete. Set
`SOLANA_RPC_URL` to your own node or a paid endpoint to get the transfers.

**Solana times out entirely on a very large wallet.** `getTokenAccountsByOwner`
returns every token account in one response, and the public endpoint struggles
with wallets holding thousands of them (a well-known one has ~2,800). Same fix:
point `SOLANA_RPC_URL` at a real node.

**A token I received is not showing up.** New assets are never imported
automatically. Use **Review tokens** and tick it.

**A Solana token shows as `SPL:abcd…wxyz`.** The token list does not vouch for
that mint, so Sure will not name or price it. Tick it anyway to track the
quantity.

**Transfers appear with a value of 0 and are excluded from totals.** No price was
available for that date yet. Once market data covers the range, the next sync
upgrades those entries to trades automatically — they keep their identity, so
nothing is duplicated. If they stay at zero, the date is outside what your market
data provider can serve.

**Manage wallets says the history is incomplete.** The address has more transfers
than one sync reads. Balances are unaffected. Raise
`ONCHAIN_HISTORY_MAX_PAGES` if you need the full history and can afford the extra
requests.

**Balances are correct but nothing updates.** Syncs only rewrite an account when
the chain actually changed — an idle wallet is meant to produce no writes at all.
Check **Settings → Providers** for the last sync time, and
**Settings → Debug logs** (super admin), filtered to the `onchain_wallet`
provider, for recorded failures.
