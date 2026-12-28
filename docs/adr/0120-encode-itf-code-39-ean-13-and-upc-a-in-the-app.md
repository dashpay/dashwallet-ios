# 0120 — Encode ITF, Code 39, EAN-13 and UPC-A in the app

- **Status:** Proposed
- **Date:** 2026-12-21
- **Deciders:** romchornyi (ADR author)

## Context

CardsRelay names eight barcode formats. CoreImage draws Code 128 (also used for code128a), PDF417 and QR, and none of the other four. Today an unknown format is silently drawn as Code 128.

## Decision drivers

- Spec §6: barcodes of the 8 named formats read back equal to their value, 8 of 8.
- AC-03: no barcode of another format is drawn.
- The app holds wallet keys, so a new dependency is a real cost.

## Considered options

1. **Four small encoders in the app**, beside CoreImage for the rest.
2. **A third-party barcode library** such as ZXingObjC.

## Decision outcome

**Chosen:** option 1, the owner's choice. A CardsRelay barcode renderer switches over `CardsRelayBarcodeFormat` with every case named; an unknown format, or a value the format cannot hold, yields no picture and the value is shown as text. A test reads every drawn picture back with the Vision framework.

## Consequences

**Positive**
- No new dependency; the four symbologies are fixed, published tables.
- The formats and their refusals are explicit.

**Negative**
- The app owns the correctness of the tables, check digits and quiet zones.
- Reading back with Vision does not prove a shop's till accepts them (spec §8).

**Neutral**
- Vision reports a UPC-A picture as EAN-13 with a leading zero, which the test allows for.
- CTX and PiggyCards keep their present drawing code.

## Links

- Spec: [spec.md](../spec.md)
- SAD: [sad.md](../sad.md) §5
- Related: [ADR-0117](0117-keep-what-cardsrelay-answered-in-its-own-table-keyed-by-the-payment-txid.md)
