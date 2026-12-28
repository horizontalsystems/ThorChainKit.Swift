# ThorChainKit.Swift

Native THORChain SDK for iOS — RUNE and THORChain-native assets (TCY, RUJI, secured assets).

- HD key derivation `m/44'/931'/0'/0/0`, bech32 `thor1...` addresses
- Cosmos-style protobuf transaction signing (`SIGN_MODE_DIRECT`) with THORChain's native `MsgSend` / `MsgDeposit`
- THORNode for balances, account state, fees, and broadcast; CometBFT for chain identity and height
- Midgard for transaction history
- Networks: `mainnet` (prefix `thor`) and `stagenet` (prefix `sthor`)

## Denoms

The kit is denom-agnostic: balances and sends work with plain bank denom strings.
All THORChain native assets are bank denoms with **8 decimals**:

| Denom | Asset | Kind |
|---|---|---|
| `rune` | `THOR.RUNE` | native |
| `tcy` | `THOR.TCY` | native token |
| `x/ruji` | `THOR.RUJI` | native token |
| `btc-btc` | `BTC-BTC` | secured asset |
| `btc/btc` | `BTC/BTC` | synth (deprecated) |

`Denom.asset(for:)` / `Denom.denom(for:)` convert between the two notations. Only the
denoms listed above round-trip exactly, so a send takes the bank denom itself instead of
deriving it from an asset. Naming and metadata for these tokens live on the wallet side;
the kit does not carry a token list.

The network fee is charged in RUNE whatever moves, so sending a token needs a RUNE balance
on top of the token balance.

## Usage

```swift
let address = try Signer.address(seed: seed, network: .mainnet)
let kit = try Kit.instance(address: address, walletId: walletId, endpoints: endpoints)
kit.start()

kit.balance(denom: .rune)                       // base units, 8 decimals
kit.transactions(descending: true, limit: 50)

// A send is quoted first: the quote pins the account state it was built from and
// expires, so nothing signs against a snapshot the chain has moved past.
let quote = try await kit.quote(to: recipient, amount: .exact(amount), denom: .rune)
let submission = try await kit.send(quote: quote, signer: signer)

// A deposit addresses the chain itself: it has no recipient, and the memo is the
// instruction rather than a note.
let deposit = try await kit.depositQuote(asset: .rune, denom: .rune, amount: .exact(amount), memo: memo)
```

`submission.state` is either `checkTxAccepted` or `unknown`. `unknown` means no node
confirmed the broadcast and the transaction may still be included — track it rather than
sending it again.

`Signer.instance(seed:)` and `Signer.instance(privateKey:)` build the conventional signer.
`ISigner` is the seam an external signer implements, so a hardware device or a test double
can drive the same pipeline without holding a seed.

## Bonding

RUNE can be bonded to a node whose operator has added the address as a bond provider. THORChain only:
Maya bonds liquidity units, so `Network.supportsBonding` is false there and the quotes are refused.

```swift
kit.bonds              // [Bond]: node, amount, node status; not part of `balances`
kit.totalBonded        // base units
kit.bondsKnown         // false until the nodes that list the address have been read once

let node = try await kit.fetchNode(address: nodeAddress)   // nil when the address is not a node
node?.isBondProvider(address)                              // whether this address may bond
node?.pendingReward(of: address)                           // what the next churn would pay, an estimate

let bond = try await kit.bondQuote(node: nodeAddress, amount: amount)
let unbond = try await kit.unbondQuote(node: nodeAddress, amount: 0)   // 0 returns the whole bond
let submission = try await kit.send(quote: unbond, signer: signer)
```

Midgard names the nodes that list the address; amounts and statuses come from the nodes themselves. An
unbond carries no coins: its amount travels in the memo, so the quote's own amount is 0. THORChain keeps
the network fee of a bond or an unbond it refuses, so check the node (`isBondProvider`, `canBond`,
`canUnbond`) before sending.

## Sent transactions

A sent transaction is in the history from before it is broadcast, also when the broadcast's answer is lost:
`status` is `pending` and `isSentLocally` is true. Midgard's record replaces it once indexed. Until then the
node is asked: a non-zero execution code, or no trace of the transaction half an hour after it was sent,
turns the row into `failed` when the account's sequence agrees. Without that the row stays pending. A later
Midgard record still overrides it.

`Kit.clear(exceptWalletIds:createdBefore:)` deletes the databases of every other wallet, except those created
since the ids were collected.

## Installation

Swift Package Manager:

```swift
.package(url: "https://github.com/horizontalsystems/ThorChainKit.Swift", exact: "1.4.0"),
```

Requires iOS 13 / macOS 10.15 and Swift 5.10.

## Modules

- `Sources/ThorChainKit` — the library
- `iOS Example` — sample app

## License

MIT
