# 0100 — Check the signer wherever a signed Core transaction can leave the device

- **Status:** Proposed
- **Date:** 2026-12-12 (#1624)
- **Deciders:** romchornyi (ADR author and author of the change), on the product owner's decisions of 2026-12-11 and 2026-12-12. Becomes Accepted only on a non-author Reviewer's approval of the PR that carries it (ADR-0001 rule 3).
- Extends [ADR-0093](0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md), whose Neutral section names the BIP70 sends and the masternode unban as not yet running the signer check.

## Context

ADR-0093 made every Core send that holds a prepared transaction (`PreparedStandardSend`) check, in the same main-actor operation that submits it, that the selected and running network, the host's wallet instance and the active wallet are still the ones it was signed with. Two routes were left out (dashwallet-ios#1624):

- **BIP70** (the interactive payment request and the CTX gift-card purchase). The build runs after the PIN, and the signed bytes go to the merchant in the Payment POST before the app broadcasts them; the merchant can broadcast them itself.
- **The masternode unban** (ProUpServTx). The wallet was read before the PIN and the SDK built and sent after it; with review on, the signed transaction waited on the review screen.

The unban adds one more case: until the ProUpServTx is mined, the masternode list still shows the node as banned, so a reopened sheet could send a second one and pay the fee twice.

## Decision drivers

- A wallet or network switch while a confirmation, a PIN prompt or a merchant round-trip is open never sends from the wrong wallet.
- When signed bytes may already be outside the device (a merchant holds them, or the broadcast may have reached the network), the user is told the outcome is unknown and is not offered a second payment.
- One check for one fact: the same signer and the same choke point (`broadcast(_:signedBy:)`) as ADR-0093.

## Considered options

1. **Capture the wallet and network when the flow starts, and check them before every step that lets signed bytes out** — at the build, before the merchant POST and at the broadcast.
2. **Check only at the broadcast**, as the issue first asked. A switch during the merchant POST would be refused by the app, while the merchant could still broadcast the bytes it received and the app would say nothing was sent.
3. **Leave the check to the SDK's own wallet-generation gate.** It does not see the app's selection (selected network, active wallet id), and a switch replaces the whole manager, so the gate does not cover it.

## Decision outcome

**Chosen:** option 1. A signed Core transaction is checked against the wallet and network it was signed with at every step where it can leave the device.

- **BIP70.** The wallet and network are captured when the request is prepared (`Confirmation.signingContext`). The build refuses unless they are still the active ones. The signer is checked again before the Payment POST and at the broadcast. A refusal after the merchant's acknowledgement is reported as an unknown outcome with the transaction hash, never as "nothing was sent". A request opened with no wallet bound is refused at its build and the user is told to open it again.
- **Masternode unban.** The wallet and network are captured before the PIN and checked after it, before the SDK builds. Both the one-tap and the reviewed unban build with the SDK's prepare and send through `broadcast(_:signedBy:)`. A send failure counts as "nothing sent" only in these cases:
  - the wallet says so (`payment.delivery == .notSent`), and it is retried only when the wallet allows it (`isRetryable`);
  - a network rejection that the wallet does not class as possibly sent. As the standard send does on a rejection, the one-tap unban may try again with a new transaction: the SDK marks the rejected transaction itself not retryable, and a new attempt builds another;
  - the send refused before the submit.

  Anything else ends the sheet with "don't retry". On every Core send, a rejection that the wallet classes as possibly sent counts as an unknown outcome (`classified(_:)`).
- **Sent-unban hold.** Before an unban is submitted, its node is held for an hour per network (`SentMasternodeUnbanStore`). The hold is lifted only when nothing went out. While it holds, the node's unban sheet opens ended.
- `broadcast(_:signedBy:)` takes a non-optional signer.

Option 2 leaves the merchant window open. Option 3 does not see the selection the user changed.

## Consequences

**Positive**
- Neither BIP70 nor the unban sends a signed Core transaction from a wallet or network the user has left. The standard sends already did not (ADR-0093).
- An unban that may be on the network cannot be repeated from the app before it is mined, or for an hour.

**Negative**
- A same-wallet runtime rebuild while a BIP70 confirmation is open refuses that payment ("start the payment again"). Nothing is sent.
- After an unban that sent nothing but failed with an error the wallet did not classify, the node stays held for the hour.
- The one-tap unban now waits for the network's answer on the main thread, like every Core broadcast since ADR-0093. Moving that wait off the main thread needs the runtime's teardown to drain broadcasts in flight. That is a separate change.

**Neutral**
- The CoinJoin sweep, the Core consolidation, identity registration and the asset-lock funding paths keep their own wallet checks. Bringing them onto the same signer is separate work.

## Links

- dashwallet-ios#1624, dashwallet-ios#1614
- [ADR-0093](0093-ask-for-the-pin-on-the-confirmations-send-for-the-whole-debit.md)
