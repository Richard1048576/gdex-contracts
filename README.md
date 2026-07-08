# Gravity Perp DEX

## FORKED FROM GMX v1 (MIT) - NOT AUDITED, TESTNET ONLY

This repository is a GMX v1 fork based on `gmx-io/gmx-contracts` (MIT). It is not based on `gmx-io/gmx-synthetics` / GMX v2. The original MIT `LICENSE` is preserved and `NOTICE` credits the upstream fork.

## v0 Scope

In scope:
- Gravity L1 EVM target, chainId `127001`
- Oracle-priced perpetuals using Gravity `NativeOracle`
- Single ERC-20 stablecoin collateral for longs and shorts
- Single stablecoin LP vault as counterparty
- Isolated margin, funding fees, liquidation math, and OI cap patterns retained from GMX v1
- Direct synchronous position open/close against on-chain oracle state

Out of scope:
- Multi-asset GLP basket
- Vault swaps
- USDG mint/burn
- Multi-collateral
- Cross-margin
- OrderBook / PositionRouter keeper order flow
- Governance token and cross-chain features

## What Changed

Kept from GMX v1:
- `Vault` position lifecycle, isolated margin accounting, funding fee flow, liquidation checks, and reserve accounting
- `VaultUtils.validateLiquidation`
- Global short accounting and OI cap style
- MIT SPDX headers

Replaced or cut:
- `NativeOracleAdapter` replaces `VaultPriceFeed` as the active `IVaultPriceFeed` implementation.
- Chainlink, FastPriceFeed/Pyth secondary, AMM/Pancake, and sequencer flag price paths are not used.
- `Vault.buyUSDG`, `Vault.sellUSDG`, and `Vault.swap` are disabled.
- `GlpManager` now mints/burns LP shares directly against the single stablecoin pool.
- Longs and shorts both post the configured stablecoin collateral.
- `Vault` now enforces mandatory `maxGlobalLongSizes` and `maxGlobalShortSizes`.
- Close/liquidation paths use TWAP price mode and reject same-block or same-oracle-nonce close/liquidation after opening.

## NativeOracle Threat Model

`NativeOracleAdapter` reads source type `3` (`PRICE_FEED`) records keyed by `(sourceType, sourceId, nonce)`.

Critical assumptions handled in code:
- `recordedAt` is EVM seconds, not microseconds. Adapter time parameters are capped as seconds-domain values.
- `getLatestNonce` and `isSyncedPast` are nonce-counter views only.
- A nonce can advance without a stored record when callback `shouldStore=false`.
- Freshness is derived only from `getRecord(...).recordedAt > 0`; missing, zero, stale, or empty records revert.
- Payload schema is local to this fork: `abi.encode(uint256 price, uint8 decimals, uint64 srcTs)`.
- `srcTs` is checked against `recordedAt` in both directions.
- Latest price reads enforce sanity bounds and adjacent-record deviation caps.
- Liquidation/close-out pricing uses short TWAP mode.

## Solidity Version

The GMX-derived core remains on Solidity `0.6.12` for v0 to avoid mixing a compiler migration with Vault accounting changes. The Gravity `INativeOracle` ABI is represented by a 0.6-compatible shim for the adapter. A 0.8.x migration should be a separate audit-sized change.

## Tests

Foundry is configured in `foundry.toml`.

Run:

```bash
forge build
forge test
```

Current Foundry coverage includes:
- no-price seam where latest nonce advanced but `recordedAt == 0`
- stale and zero price reverts
- source timestamp future and past divergence
- adjacent price deviation cap
- TWAP dampening of a single-block price spike
- stablecoin collateral for longs
- mandatory long OI cap
- same-block and same-price-nonce close guard
- TWAP liquidation behavior
- restricted LP pool withdrawal
- malicious-token reentrancy attempt on pool withdrawal
- invariant: reserved stablecoin never exceeds pool stablecoin; global OI stays within caps
