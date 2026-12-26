# Say where the money went after a failed Shielded username registration

**Owner:** romchornyi · Fixes [#1265](https://github.com/dashpay/dashwallet-ios/issues/1265); builds on [#1267](https://github.com/dashpay/dashwallet-ios/pull/1267)

## Why

A username registration paid from Shielded creates the identity with one Type-20 transition. When
the network rejects it in a block over a paid check (a public key already registered), the exit
has already left the shared pool: the network keeps a penalty and sends the rest (about 0.0285 DASH
for a 0.03 standard exit) to the wallet's lowest Platform Payment address (from
protocol 16, to its next post-quantum receiving address). A free rejection spends
nothing. Until now the wallet showed the SDK's raw error, never said that the money came back or
where, and a retry from Platform Payment failed because 0.0285 is below the 0.032 a standard name
needs from there. The money was safe but looked lost.

## What changed

- **A charged failure is recognised.** The failure of the Type-20 call is classified as charged,
  unknown outcome or other. Charged means the platform wallet SDK proved, at the node the create
  went to, that its inputs are spent and its identity was not created
  ([dashpay/platform#5853](https://github.com/dashpay/platform/pull/5853)). A node's rejection
  text is never trusted. [ADR-0086](../../adr/0086-classify-a-charged-shielded-registration-failure-by-the-sdks-proven-outcome.md).
- **Only the call itself proves it.** The SDK reports a charged failure only from the create call.
  When it cannot read the outcome then (connection lost after the create was sent), the call
  returns unconfirmed: the registration's row on Home and More shows the live confirmation
  warning, and after a relaunch, while neither the name nor its vote is found, the same row reads
  "Registration was interrupted". Neither states an amount. A later sync does not turn it into a
  charged failure.
- **The registration's row explains it.** On Home and More the row says "The registration did not
  go through." and "Checking where the money went…" until Platform address sync sees the funds.
  Then it states the returned amount and names the Platform balance as where it went. Once the
  Platform balances and the next receive address can be read, it also states that balance as it is
  now and how much to add there to try again, or that the name can be registered from it now;
  until then the returned amount stands alone, with no advice. A contested name
  gets its own figures (0.25 exit), and no word about a contest fee.
- **The returned amount is what arrived.** It is the first synced increase of the fallback address
  over a snapshot read after a Platform address sync just before the transition was sent, rounded
  down to the duff, and only an increase that can be the return: the denomination minus a penalty
  between 0.00132 and 0.005 DASH. Any other increase keeps the checking message. Once stated the
  amount never changes; if the sync before sending fails, no amount is stated for that attempt.
  The amount to add follows the Platform Payment balance as it is now.
  [ADR-0087](../../adr/0087-measure-returned-funds-as-the-fallback-address-increase.md).
- **The explanation survives a restart.** A small failure record in the app's defaults, scoped to
  one wallet on one network, keeps it until the next registration in that wallet is about to pay
  (a cancelled PIN, a refusal before paying or a wallet switch meanwhile keeps it), the wallet
  holds a name or one in a vote whose request is confirmed sent,
  or a registration succeeds. A second charged failure replaces it, never adds to it. Deleting a wallet removes only
  that wallet's record.
- **No raw technical text** for a Shielded-paid registration: a failure the wallet cannot classify
  reads "The registration did not go through.", and the name step's known causes (name taken, vote
  started, request limit, already requested, clock skew) get their own plain sentences. The SDK
  text goes to the log only. Dash and Platform Payment registrations keep today's wording.

## What it guarantees

- The wallet says money came back only after the network has decided the registration failed. An
  unknown outcome keeps the existing handling (the live confirmation warning, after a relaunch the
  "interrupted" row), with no amount.
- The stated amount equals the rise of the Platform Payment balance when nothing else moved the
  fallback address. A payment from elsewhere that reaches it before the return and still leaves the
  total inside the return's range is counted in; one outside that range keeps the checking message.
- One wallet's figures never show in another wallet or on the other network.

## Not in scope

- Letting a retry pay from the returned funds alone: the Platform Payment funding rule is unchanged.
- A button or preselected source on the failure: the explanation is text only.
- Returning the money to Shielded instead of Platform Payment.

## Operational notes

- No migration, no feature flag. The failure record is a new key in the app's defaults.
- Needs a platform pin with dashpay/platform#5853 (merged on `v5.2-dev` as `8459589f6c`), which
  `.platform-ref` names.
- Rollback: revert the PR; a left-over record key is ignored by builds without this change.
