# 0080 — Refuse dash-key and dash-st codes on every network

- **Status:** Accepted
- **Date:** 2026-11-30
- **Deciders:** romchornyi (owner)
- **Supersedes in part:** [0028](0028-answer-app-connect-v2-only-and-remove-the-two-scan-login.md): its "`dash-st` is taken only as a token purchase". The decision of 0028 (App Connect v2 only, the two-scan login removed) stands.

## Context

Three kinds of code reached DashConnect: `dashpay://connect`, the `dash-key:` version 2 code with the
same request body, and `dash-st:`, taken only as a token purchase
([ADR-0028](0028-answer-app-connect-v2-only-and-remove-the-two-scan-login.md)). The App Connect DIP
(dashpay/dips#181) lets a wallet take `dash-key:` version 2 on testnet and devnets and forbids it on
mainnet; it forbids `dash-st:` on mainnet and asks wallets to remove it.

[ADR-0053](0053-open-dashconnect-on-mainnet-and-gate-each-request-by-protocol-14.md) follows that for
`dash-key:`. An app built and tested with `dash-key:` on testnet therefore stops working on mainnet.
`dash-st:` had no network rule at all, so the wallet took it on mainnet too.

## Decision drivers

- What works on testnet works on mainnet.
- Requests follow the DIP on every network.
- One answer to an old code, whatever the wallet is doing.

## Considered options

1. **Refuse both schemes on every network and remove the token purchase.** Apps ask with
   `dashpay://connect` everywhere. Buying a token in an app has no replacement until a wallet
   supports `dashpay://sign`.
2. **Refuse both on mainnet only.** Follows the DIP, and keeps the difference between the networks.
3. **Refuse `dash-key:` everywhere and keep `dash-st:` on test networks.** Keeps the purchase for
   testing, with the same difference for it.

## Decision outcome

**Chosen:** option 1. The wallet refuses every `dash-key:` and `dash-st:` code by its scheme alone,
before its version, network or body is read, with one message that asks for a DashPay connect link.

- The refusal comes before the username and busy checks, on the sheet that is up or on the page.
  It reads no username and never waits for one.
- Like any newer request, a refused code replaces a login held for the names
  ([ADR-0089](0089-hold-a-login-while-the-username-is-unknown-and-answer-it-once-read.md)) or one
  still resolving; that login gets no answer. Over an approval on screen it is only a note there,
  and the approval stays.
- Both schemes stay registered, so a link of an older app gets the message.
- The parsers of both formats and the token purchase flow are removed. A purchase rebuilt from a
  parsed transition is not a start for `dashpay://sign`, which signs any transition as given.

## Consequences

**Positive**
- An app meets the same rule on every network.
- `dash-st:` is no longer taken on mainnet.

**Negative**
- The wallet cannot approve a token purchase for an app.
- An app that still shows `dash-key:` on testnet stops working with this wallet.

**Neutral**
- The scanners that read no DashConnect code (Send, the lock screen) still answer "Not a Dash QR
  code" to all of them.

## Links

- Feature summary: [docs/features/app-connect/README.md](../features/app-connect/README.md)
- [ADR-0028](0028-answer-app-connect-v2-only-and-remove-the-two-scan-login.md): v2 only; its
  "`dash-st` is taken only as a token purchase" no longer holds.
- [ADR-0053](0053-open-dashconnect-on-mainnet-and-gate-each-request-by-protocol-14.md): the gate by
  protocol 14 stays; its rule for `dash-key:` on mainnet now holds on every network.
- [ADR-0058](0058-answer-a-login-without-a-username-with-the-pages-own-state.md): its exception for
  `dash-st:` no longer applies.
- [ADR-0089](0089-hold-a-login-while-the-username-is-unknown-and-answer-it-once-read.md): the held
  login; neither refused code waits for it.
