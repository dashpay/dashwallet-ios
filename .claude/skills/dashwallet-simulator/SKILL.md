---
name: dashwallet-simulator
description: How to build, launch, drive and check the iOS Dash Wallet (the `dashpay` app from a `dashwallet-ios` checkout or worktree) in the iOS Simulator. Load it yourself, without being asked, before the first simulator step whenever a task in dashwallet-ios asks to run the app, click through a flow, take a screenshot, verify a fix or reproduce a bug in the simulator, or test an upgrade from an older build. Covers choosing a simulator without disturbing other sessions, a clean start on testnet, onboarding, test funds, wipe and restore, app data and logs. Not for SwiftExampleApp in the `platform` repository, and not for unit tests alone.
---

# Dash Wallet in the iOS Simulator

Drive the app with the Claude desktop app's simulator tool, `mcp__Claude_Code_iOS_Simulator__control`; read logs with `mcp__Claude_Code_iOS_Simulator__logs` (load it with ToolSearch). Use `xcrun simctl` only where a step below says so; without the tool, `simctl` can still install, launch and take screenshots, but it cannot tap. App: scheme `dashpay`, bundle id `org.dashfoundation.dash`. `$U` is your simulator's UDID and `$S` your scratchpad; shell variables do not survive between Bash calls, so set them again in each.

## 1. Get your own simulator

Other agents or test runs on the same Mac may be using the default simulators. Do not use the plain "iPhone 17": the test command in `AGENTS.md` targets it by name.

```bash
xcrun simctl list runtimes                                      # pick an installed iOS runtime
U=$(xcrun simctl create <task-name> "iPhone 17" <runtime-id>); echo $U   # e.g. com.apple.CoreSimulator.SimRuntime.iOS-27-2
```

- Call `attach` with `device: <UDID>` at once, before building: the user has to grant access to a new simulator in the panel, and can do it while you build.
- If the request is refused because another one was just made, wait about 90 s and try again. If it goes unanswered, the app will not ask again for at least 10 minutes: tell the user, or use a simulator the error text lists as allowed, but only one that is yours, or one that nobody is using and where `xcrun simctl get_app_container $U org.dashfoundation.dash` finds no wallet app: launching yours would replace it, and its wallet is not yours. If the first launch there shows a PIN prompt or a wallet instead of the welcome screen, the keychain still holds someone's wallet: stop using that simulator.
- Pass `device: <UDID>` in every call. Without it the call fails when several simulators run.
- Run unit tests on a different simulator: `xcodebuild test` can shut its device down.

## 2. Check the checkout, then build

- `../platform` must be at the commit in `.platform-ref` and hold `packages/swift-sdk/DashSDKFFI.xcframework`. For worktrees in `.claude/worktrees/`, `../platform` is one checkout that all of them share: do not switch its commit. If it is at the wrong one, make a separate pair of sibling folders (`<dir>/dashwallet-ios` and `<dir>/platform`).
- Missing or stale framework: `cd ../platform/packages/swift-sdk && ./build_ios.sh --target ios --target sim`, in the background. The script deletes the old framework first, so `--target sim` alone removes the device slice; use that only in a `platform` checkout of your own.
- `diff Podfile.lock Pods/Manifest.lock`; if they differ, `LANG=en_US.UTF-8 pod install`.
- A new worktree lacks the gitignored `DashWallet/*-Info.plist` files. `scripts/ci/make-placeholder-plists.sh` writes inert ones and keeps those that exist; Uphold, Coinbase and similar services need the real files, copied from a checkout that has them. Never commit or print them.

Build in the background, into your own DerivedData, so you know which app you launch:

```bash
xcodebuild -workspace DashWallet.xcworkspace -scheme dashpay -configuration Debug -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' ARCHS=arm64 -derivedDataPath $S/DD build > $S/build.log 2>&1
grep -E "error:|BUILD (SUCCEEDED|FAILED)" $S/build.log | sort -u
APP=$S/dashpay-<commit>.app
grep -q "BUILD SUCCEEDED" $S/build.log && rm -rf "$APP" && cp -Rc $S/DD/Build/Products/Debug-iphonesimulator/dashpay.app "$APP"
```

- Copy only after a successful build, because a failed one leaves the previous app in `$S/DD`, and remove the old copy first, because `cp` would put the new app inside it. Launch the copy, so that a later build does not change what you test.
- After the SDK in `../platform` changes, errors about missing members or a modified modulemap come from stale caches. In your own `$S/DD/Build` delete `Products/Debug-iphonesimulator/{include,SwiftDashSDK.*}` and `Intermediates.noindex/{SwiftExplicitPrecompiledModules,PrecompiledHeaders,SwiftDashSDK.build}`, then rebuild.
- Then run `git status --short`: a Debug build updates `DashWallet/Localizable.xcstrings` and can reformat `DWUpholdMainnetConstants.m`. Keep only what belongs to your change.

## 3. Launch on the right network

A fresh install starts on **mainnet**. Test on testnet, and set it before the first launch:

```bash
xcrun simctl boot $U; xcrun simctl bootstatus $U -b
xcrun simctl spawn $U defaults write org.dashfoundation.dash CURRENT_CHAIN_TYPE_KEY -int 1   # 0 mainnet, 1 testnet, 2 devnet, 3 local (only Debug builds with the local network mode)
```

- Then `control` `launch` with `app_path` and `device`. The welcome screen shows TESTNET.
- In a running app use More → Settings → "Network, Mainnet" → "Testnet", not `defaults`: the app reloads the wallet itself.
- Relaunch without reinstalling: `xcrun simctl terminate $U org.dashfoundation.dash; xcrun simctl launch $U org.dashfoundation.dash`.
- Upgrade test: launch the old build, set up the state, then `launch` the new build over it. The data stays and the app asks for the PIN.
- Clean state, only on a simulator you created: `xcrun simctl uninstall $U org.dashfoundation.dash; xcrun simctl keychain $U reset`. Uninstalling alone keeps the keychain, and with it the wallet; the reset clears the keychain of the whole simulator.

**Local dashmate network (protocol 16).** Only a Debug build that contains the local network mode can run on it. The mode was merged to `feature/pv16` ([1816](https://github.com/dashpay/dashwallet-ios/pull/1816), [1817](https://github.com/dashpay/dashwallet-ios/pull/1817)), and `develop` gets it when that branch is merged; a checkout has it if `DashWallet/Sources/Infrastructure/SwiftDashSDK/LocalNetworkConfiguration.swift` exists. Every other build refuses regtest and reads a stored `3` as mainnet, and Devnet mode pointed at a local network fails on its TLS certificate. With such a build, cover protocol 16 behaviour with unit tests or in SwiftExampleApp from the `platform` repository, and say that the wallet itself was not checked.

- Check the network first: `curl -s http://127.0.0.1:22444/masternodes` lists its nodes. The app takes its Core peers and Platform nodes from this service, so no address has to be typed. A different address goes in Settings → "Local Network Settings".
- On a clean simulator, run the `defaults write` line above with `-int 3` before the first launch. In a running app use More → Settings → Network → "Local". The welcome screen and the home balance show LOCAL.
- Once the app is installed, `simctl spawn … defaults write org.dashfoundation.dash` does not reach its settings. Switch in the app, or give `defaults write` the path `<data container>/Library/Preferences/org.dashfoundation.dash`.
- Send funds from the Core wallet of the network's seed node. Core addresses start with `y`, Platform addresses with `tdash1`.
- After the network is reset, enter a new chain label in "Local Network Settings". The genesis block of regtest is always the same, so the app cannot tell the new chain from the old one.
- A wallet made on Local exists only there: switching to Testnet fails with "No persisted SwiftDashSDK wallet found for Testnet", and "Switch Back" returns. To use both, make the wallet on Testnet and then switch to Local.
- A local wallet stays in the simulator's keychain after an uninstall. Code from before this mode refuses to wipe or restore over it, so reset the keychain before you test an older build on the same simulator.
- Clicked through once, on 2026-12-25: onboarding, funding, transfers, shielding, an identity with a username, wipe and restore, and network switches. Not tried: a new chain label after a real reset, contacts, and a withdrawal to Core.

## 4. Tapping and typing

- Take a `screenshot` of a new screen before you tap by x/y or type, and send the taps in the next reply. In auto mode, input without a screenshot of that screen is refused.
- `marker` must be the element's whole label, and rows join their texts ("Network, Mainnet", "Shielded, 0 Dash"). If two elements share a label ("Confirm", "Import Wallet"), tap by x/y. Give either `marker` or x/y, not both.
- `read_screen: true` on a tap returns the next screen as text and saves an `inspect`.
- PIN and text fields take `text`. Wait until "Enter PIN" is on screen, or the digits are lost. The amount keypad needs a tap for each digit.
- Sheets animate: read the screen again before you tap. If the keyboard covers a button, swipe up.
- Tap space on iPhone 17 is 721×1568. Tab bar at y 1475: Payments x 360; More x 515, or x 600 once the wallet has an identity and the Contacts tab appears.
- The simulator's region follows the Mac, so the fiat currency and the decimal separator differ between machines.
- Clipboard: `printf '%s' '<text>' | xcrun simctl pbcopy $U` and `xcrun simctl pbpaste $U`. Links: `xcrun simctl openurl $U "<uri>"`, then tap "Open".

## 5. New wallet and test funds

1. "Skip" → "Create a New Wallet" → a 4-digit PIN you choose, twice → "Skip" (Touch ID) → "Skip" (phrase backup) → "Don’t Allow" for notifications (curly apostrophe). If "Skip" is not found right after launch, use a screenshot and x/y.
2. On testnet, tap "1 tDash" on Home. The in-app faucet sends 1 tDASH in about 20–45 s; each new wallet can ask.
3. If that fails, open https://faucet.testnet.networks.dash.org/ in the built-in browser with the receive address. If it shows a CAPTCHA or is empty, stop and ask the user to fund the address.

Spend only testnet funds. On mainnet look, but send nothing.

## 6. Where things are

- More → Settings → "Advanced mode" (toggle at the right end of the row) shows the separate Platform balance and Receive → Platform.
- Payments has Receive, Internal and Send. Internal shows an intro once ("I got it") and defaults to Shielded; tap the destination row for Platform. A transfer is Continue → Confirm (x/y) → PIN.
- Funds just shielded cannot be spent for about 10 minutes.
- More → Wallets: "Add Wallet" creates or imports. The "…" menu of a row has "Switch to this wallet" (wait 5–8 s for the reload), "Rename", "Copy Seed (Debug)" and "Remove".

## 7. Recovery phrase, wipe and restore

Treat every phrase as a secret, test wallets included: no screenshot, full `inspect` or `read_screen` while it shows, and never put it, or a PIN, in a reply, file or log. If a task needs an existing wallet, the user enters its phrase.

- On the New Wallet screen use only `inspect` with the markers "I have written down my recovery phrase." and "Create Wallet". The checkbox reacts at the right side of its row.
- To move a phrase: "Copy Seed (Debug)" puts it in the simulator's clipboard. Check only the count, `xcrun simctl pbpaste $U | wc -w`, then long-press the field (`duration: 1`) and tap "Paste".
- Overwrite the clipboard afterwards: `printf x | xcrun simctl pbcopy $U`. Check that the Mac clipboard does not hold the phrase either (`pbpaste | wc -w`).
- Removing the only wallet wipes the app: Remove → Continue → phrase → Continue → "Wipe". Restore: "Recover Wallet" → phrase → Continue → PIN twice. Do this only with a wallet you created.
- After a restore, Platform and Shielded balances return in about 30 s; the Core rescan takes one to several minutes. Do not judge balances or history before it ends.

## 8. Data and logs

```bash
D=$(xcrun simctl get_app_container $U org.dashfoundation.dash data)      # changes with each install
sqlite3 -readonly "$D/Documents/store.db" .tables                        # app data
sqlite3 -readonly "$D/Documents/SwiftDashSDK/Platform/testnet/DashModel.sqlite" .tables   # SDK data
ls -t "$D/Library/Caches/Logs/"*.log | head -1                           # app log
ls -d "$D/Library/Logs/SwiftDashSDK/"*/ | tail -1                        # SDK logs: <crate>/run.log
```

- SDK crates worth reading: `dash_spv` (sync), `platform_wallet`, `grpc`, `dash_sdk`.
- Live app log: `logs` with `action: read`, `device`, `filter` and `tail`; add `bundle_id` if you started the app with `simctl`. Tags: `PLATFORM-ADDR`, `SPVCOORD`, `HOST`, `STORE-RESET`.
- `simctl spawn $U log show` also works but is slow.

## 9. Check, record, clean up

- For a fix, reproduce the bug on the "before" build first, launch the "after" build over it and repeat the same steps.
- Note balances and history before and after each step. If the screen looks wrong, relaunch the app and read the database: that tells a stale screen from wrong data.
- Before reporting a history problem, look for it in the open issues. Known: own transfers to Platform shown as "Received", and no row for a Platform send ([1419](https://github.com/dashpay/dashwallet-ios/issues/1419), [1430](https://github.com/dashpay/dashwallet-ios/issues/1430), [1688](https://github.com/dashpay/dashwallet-ios/issues/1688)).
- Evidence: `xcrun simctl io $U screenshot <file>.png`, kept outside the repository, which is public.
- Report the commit, SDK pin, network, what you saw, and what you did not check.
- Delete only what you made: `xcrun simctl shutdown $U; xcrun simctl delete $U`. On a borrowed simulator, terminate and uninstall only the app you installed, and do not reset its keychain.

## Not verified

These have not been tried, so treat them as open:

- the simulator tool's own `build` action with this workspace (`xcodebuild` was used);
- an app built with placeholder plists, driven by hand;
- the in-app faucet when it is rate limited (the code copies the address and opens the web faucet);
- a public Devnet in the wallet, and any protocol 16 behaviour in the wallet;
- "Recover Wallet" on an install that never had a wallet (seen only after a wipe);
- Touch ID and Face ID (always skipped), mainnet flows, and the `dashwallet` scheme;
- the coordinates above on any device other than iPhone 17 with iOS 27.2.
