//
//  Created by Andrew Podkovyrin
//  Copyright © 2019 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

#import "DWPaymentProcessor.h"

#import "DWGlobalOptions.h"
#import "DWPaymentInput+Private.h"
#import "DWPaymentInput.h"
#import "DWPaymentOutput+Private.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

/// Display-order txid hex from a wire-order txid (bytes reversed). Replaces the DashSync
/// `[NSString hexWithData:data.reverse]` categories for the callback-scheme URL.
static NSString *DWReversedHexString(NSData *data) {
    const uint8_t *bytes = data.bytes;
    const NSUInteger length = data.length;
    NSMutableString *hex = [NSMutableString stringWithCapacity:length * 2];
    for (NSInteger i = (NSInteger)length - 1; i >= 0; i--) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return [hex copy];
}

@interface DWPaymentProcessor ()

@property (nullable, nonatomic, strong) DWPaymentInput *paymentInput;

/// Retains the BIP70 coordinator for the duration of an async fetch/confirm-and-send.
@property (nullable, nonatomic, strong) id bip70Coordinator;
/// The current payment's merchant-request fetch. Replaced or reset, the old one is cancelled
/// (on release) and its late answer ignored.
@property (nullable, nonatomic, strong) DWBIP70InteractiveCoordinator *fetchCoordinator;

@property (nonatomic, assign) uint64_t amount;
/// The app-side send carrier for a plain-dash: send, set on the URI path. C8 step 4.
@property (nullable, nonatomic, strong) DWPaymentIntent *paymentIntent;

@property (nonatomic, assign) BOOL didSendRequestDelegateNotified;

@end

@implementation DWPaymentProcessor

- (void)processPaymentInput:(DWPaymentInput *)paymentInput {
    NSParameterAssert(self.delegate);

#if DASHPAY
    // Row #18: the DashSync "re-build input for a DashPay username"
    // path is retired — it resolved the sender through the frozen
    // Core Data contact graph (matchingDashpayUserInContext +
    // DSFriendRequestEntity) that no longer syncs. Pay-to-contact
    // now flows through the SwiftUI contacts screen →
    // WalletSendService.prepareContactPayment, never through this processor.
#endif

    self.paymentInput = paymentInput;

    if (paymentInput.bip70Confirmation) {
        [self confirmBIP70Output:paymentInput.bip70Confirmation];
        return;
    }

    // App-side URI send path (scan / deeplink / pasteboard / plain-address). The scan/deeplink
    // case shows the amount screen (prefilled); everything else routes through the parsed URI
    // (BIP70 rURL / plain send → confirmPaymentIntent:). C8 step 4.
    if (paymentInput.paymentIntent) {
        if ((paymentInput.source == DWPaymentInputSource_ScanQR || paymentInput.source == DWPaymentInputSource_DeepLink) && paymentInput.parsedURI.isValidDashPaymentIntent && !paymentInput.parsedURI.hasInvalidAmount && !paymentInput.parsedURI.requiresRequest) {
            [self requestAmountForPaymentIntent:paymentInput.paymentIntent];
        }
        else {
            [self confirmParsedPaymentInput];
        }
    }
}

- (void)provideAmount:(uint64_t)amount {
    self.amount = amount;

    NSParameterAssert(self.paymentIntent);
    [self confirmPaymentIntent:self.paymentIntent];
}

- (void)confirmPaymentOutput:(DWPaymentOutput *)paymentOutput {
    self.didSendRequestDelegateNotified = NO;

    // App-side BIP70 path: build + broadcast + POST the Payment via the Swift orchestrator.
    if (paymentOutput.bip70Confirmation) {
        [self broadcastBIP70PaymentOutput:paymentOutput];
        return;
    }

    // SwiftDashSDK path: tx is already prepared, just broadcast.
    // (`performSwiftDashSDKBroadcast:` fails with an explicit error if the prepared tx is missing.)
    [self broadcastSwiftDashSDKPaymentOutput:paymentOutput];
}

/// The confirmation's Send: authenticate (PIN / biometric), then broadcast the pre-signed
/// SwiftDashSDK transaction. The prompt is given the whole debit (amount plus fee), so the
/// biometric spending limit covers it. The confirmation is already closed when the prompt shows
/// (`PaymentController` dismisses it first); a cancelled prompt sends nothing, returns to the
/// amount step, and the released `paymentOutput` frees the prepared transaction's inputs.
- (void)broadcastSwiftDashSDKPaymentOutput:(DWPaymentOutput *)paymentOutput {
    DWPreparedStandardSend *preparedSend = paymentOutput.preparedStandardSend;
    if (preparedSend == nil) {
        // Fails with the explicit missing-transaction error; nothing to authorize.
        [self performSwiftDashSDKBroadcast:paymentOutput];
        return;
    }
    // The checks that need no PIN (connection, the wallet and network it was signed with) run
    // first, so a send that cannot go out neither prompts nor uses up the biometric allowance.
    NSError *notSendable = nil;
    if (![preparedSend checkSendableAndReturnError:&notSendable]) {
        [self failedWithError:notSendable
                        title:NSLocalizedString(@"Couldn't make payment", @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                      message:notSendable.localizedDescription];
        return;
    }
    [[DWWalletSendService sharedService] authorizeSpendOfAmount:preparedSend.debit
                                                     completion:^(NSError *_Nullable error) {
                                                         if (error == nil) {
                                                             [self performSwiftDashSDKBroadcast:paymentOutput];
                                                         }
                                                         else {
                                                             [self handleAuthorizationError:error];
                                                         }
                                                     }];
}

/// A refused send prompt: a cancel is not an error; a failure (lockout, timeout) is shown.
- (void)handleAuthorizationError:(NSError *)error {
    if ([DWWalletSendService isAuthenticationCancelledError:error]) {
        [self.delegate paymentProcessorDidCancelTransactionSigning:self];
        return;
    }
    [self failedWithError:error
                    title:NSLocalizedString(@"Couldn't make payment", @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                  message:error.localizedDescription];
}

- (void)performSwiftDashSDKBroadcast:(DWPaymentOutput *)paymentOutput {
    NSString *address = paymentOutput.address;
    DWPreparedStandardSend *preparedSend = paymentOutput.preparedStandardSend;

    if (!preparedSend) {
        NSError *error = [NSError errorWithDomain:@"DashWallet.PaymentProcessor"
                                             code:-1
                                         userInfo:@{NSLocalizedDescriptionKey : NSLocalizedString(@"Missing prepared transaction",
                                                                                                  @"Send: error message when the payment's transaction was not built before sending; an internal error.")}];
        [self failedWithError:error
                        title:NSLocalizedString(@"Couldn't make payment", @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                      message:error.localizedDescription];
        return;
    }

    // Kept until the outcome: the screen that owns the delegate can go away while the send waits
    // (a Face ID unlock releases the lock screen), and a failure must still be shown.
    id<DWPaymentProcessorDelegate> delegate = self.delegate;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        [preparedSend broadcastAndReturnError:&error];

        dispatch_async(dispatch_get_main_queue(), ^{
            (void)delegate;
            if (error) {
                NSString *title = NSLocalizedString(@"Couldn't make payment", @"Send: alert title when a payment could not be made; the reason follows as the alert's message.");
                if ([DWWalletSendService isBroadcastUnknownError:error]) {
                    title = NSLocalizedString(@"Transaction status unknown", @"Send: alert title when the app cannot tell whether the network accepted the payment.");
                }
                else if ([DWWalletSendService isBroadcastRejectedError:error]) {
                    title = NSLocalizedString(@"Transaction not sent", @"Send: alert title when the network refused the payment, so nothing was sent.");
                }
                [self failedWithError:error
                                title:title
                              message:error.localizedDescription];
            }
            else {
                [self sendCompletedToAddress:address
                                    txidWire:preparedSend.txidWire];
            }
        });
    });
}

#pragma mark - Private

/// Route a parsed payment URI: BIP70 request URL → fetch/verify; otherwise plain app-side send.
- (void)confirmParsedPaymentInput {
    DWParsedPaymentURI *parsed = self.paymentInput.parsedURI;

    if (parsed == nil) {
        // Defensive: every live input carries a parsed URI (`attachParsedURI:` is the only
        // `paymentIntent` producer). Fail visibly rather than guess a route.
        [self failedWithError:nil
                        title:NSLocalizedString(@"Not a valid Dash address",
                                                @"Send: alert title when the scanned or pasted text is not a valid Dash address or payment link.")
                      message:nil];
        return;
    }

    if (!parsed.isValidDashPaymentIntent && parsed.hasInvalidAmount) {
        // The payer asked for an amount the wallet can't pay: say so, rather than send nothing silently.
        NSString *title = NSLocalizedString(@"Invalid payment amount", @"Send: alert title when the payment link asks for an amount the wallet cannot pay.");
        NSError *error = [NSError errorWithDomain:@"DashWallet.PaymentProcessor"
                                             code:-2
                                         userInfo:@{NSLocalizedDescriptionKey : title}];
        [self failedWithError:error title:title message:nil];
    }
    else if (!parsed.isValidDashPaymentIntent && (parsed.requiresRequest || parsed.hasUnsupportedRequirement)) {
        // A required merchant request that can't be read (or was given twice), or a required parameter
        // the wallet doesn't understand: nothing to verify, and the address alone may not be paid.
        NSString *title = NSLocalizedString(@"Invalid Payment Request", @"QR scanner and Send: alert title when a scanned or opened payment request cannot be used.");
        NSError *error = [NSError errorWithDomain:@"DashWallet.PaymentProcessor"
                                             code:-3
                                         userInfo:@{NSLocalizedDescriptionKey : title}];
        [self failedWithError:error title:title message:nil];
    }
    else if (!parsed.isValidDashPaymentIntent) {
        // Not a payable dash: intent and no BIP70 request URL → reject. (Paper-wallet sweep — the old
        // WIF/BIP38 arm here — was dropped in C8 step 5; it needs an arbitrary-address UTXO FFI to return.)
        [self failedWithError:nil
                        title:NSLocalizedString(@"Not a valid Dash address",
                                                @"Send: alert title when the scanned or pasted text is not a valid Dash address or payment link.")
                      message:nil];
    }
    else if (parsed.rURL != nil) { // payment protocol over HTTP (app-side BIP70)
        __weak typeof(self) weakSelf = self;
        DWBIP70InteractiveCoordinator *coordinator = [[DWBIP70InteractiveCoordinator alloc] init];
        __weak DWBIP70InteractiveCoordinator *weakCoordinator = coordinator;
        DWPaymentIntent *intent = self.paymentInput.paymentIntent;
        self.fetchCoordinator = coordinator;
        [coordinator fetchAndVerifyWithRequestURL:parsed.rURL
                                           scheme:parsed.scheme
                                   callbackScheme:self.paymentInput.callbackScheme
                                       completion:^(DWBIP70ConfirmationBox *_Nullable box, NSError *_Nullable error) {
                                           __strong typeof(weakSelf) strongSelf = weakSelf;
                                           DWBIP70InteractiveCoordinator *strongCoordinator = weakCoordinator;
                                           if (!strongSelf || !strongCoordinator || strongSelf.fetchCoordinator != strongCoordinator) {
                                               return;
                                           }
                                           strongSelf.fetchCoordinator = nil;

                                           if (box) {
                                               [strongSelf confirmBIP70Output:box];
                                           }
                                           else if (parsed.isAddressValidForCurrentNetwork && !parsed.hasInvalidAmount && !parsed.requiresRequest && !parsed.hasUnsupportedRequirement) {
                                               // fetch failed but there's a valid fallback address → plain send (app-side, C8 step 4)
                                               [strongSelf confirmPaymentIntent:intent];
                                           }
                                           else {
                                               [strongSelf failedWithError:error
                                                                     title:NSLocalizedString(@"Couldn't make payment",
                                                                                             @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                                                                   message:error.localizedDescription];
                                           }
                                       }];
    }
    else { // plain send (valid dash intent, no BIP70 request URL) → app-side (C8 step 4)
        [self confirmPaymentIntent:self.paymentInput.paymentIntent];
    }
}

#pragma mark - App-side BIP70 (Swift orchestrator)

/// Build the confirm-screen output from a verified BIP70 `Confirmation` box (no build, no spend).
- (void)confirmBIP70Output:(id)bip70Confirmation {
    DWPaymentOutput *paymentOutput = [DWBIP70PaymentOutputFactory paymentOutputFromBox:bip70Confirmation];
    [self.delegate paymentProcessor:self confirmPaymentOutput:paymentOutput];
}

/// Authenticate (PIN / biometric), then build + broadcast + POST via the Swift orchestrator.
- (void)broadcastBIP70PaymentOutput:(DWPaymentOutput *)paymentOutput {
    // Another send is waiting for the network, or the wallet is stopping: refused before the PIN
    // rather than after it.
    NSError *refusal = DWSendInFlight.currentRefusal;
    if (refusal) {
        [self failedWithError:refusal
                        title:NSLocalizedString(@"Couldn't make payment", @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                      message:refusal.localizedDescription];
        return;
    }
    // An unsigned request always asks for the PIN / biometric, even with spending confirmation
    // turned off: nothing vouches for its recipient. So does any request made while the wallet is
    // locked: before the PIN or biometric has been given this session (the first send after
    // returning from the background), and on the lock screen even after a PIN given there for
    // another payment, as the lock screen stays up. The prompt is given the amount, so the
    // biometric spending limit applies to it.
    if ([self skipsAuthenticationForBIP70Output:paymentOutput]) {
        [self performBIP70Send:paymentOutput];
        return;
    }

    [[DWWalletSendService sharedService] authorizeSpendOfAmount:paymentOutput.amount + paymentOutput.fee
                                                     completion:^(NSError *_Nullable error) {
                                                         if (error == nil) {
                                                             [self performBIP70Send:paymentOutput];
                                                         }
                                                         else {
                                                             [self handleAuthorizationError:error];
                                                         }
                                                     }];
}

- (BOOL)skipsAuthenticationForBIP70Output:(DWPaymentOutput *)paymentOutput {
    BOOL unlocked = [DWAuthenticationService shared].didAuthenticate && !self.onLockScreen;
    return ![DWBIP70InteractiveCoordinator
        requiresAuthenticationForPaymentOutput:paymentOutput
                  spendingConfirmationDisabled:[[DWGlobalOptions sharedInstance] spendingConfirmationDisabled]
                          sessionAuthenticated:unlocked];
}

- (void)performBIP70Send:(DWPaymentOutput *)paymentOutput {
    DWBIP70InteractiveCoordinator *coordinator = [[DWBIP70InteractiveCoordinator alloc] init];
    self.bip70Coordinator = coordinator; // retain for the duration of the async send
    // Kept until the outcome, as for a standard send.
    id<DWPaymentProcessorDelegate> delegate = self.delegate;

    [coordinator confirmAndSend:paymentOutput.bip70Confirmation
                     completion:^(DWBIP70SendResultBox *_Nullable result, NSError *_Nullable error) {
                         (void)delegate;
                         self.bip70Coordinator = nil;

                         // The built fee was above the one confirmed: nothing was sent, so the
                         // confirm screen is shown again with the built fee.
                         id repriced = error.userInfo[DWBIP70InteractiveCoordinator.repricedConfirmationKey];
                         if (error.code == DWBIP70InteractiveCoordinator.feeChangedErrorCode && repriced) {
                             [self confirmBIP70Output:repriced];
                             return;
                         }

                         if (error || result == nil) {
                             [self failedWithError:error
                                             title:NSLocalizedString(@"Couldn't make payment",
                                                                     @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                                           message:error.localizedDescription];
                             return;
                         }

                         if (!self.didSendRequestDelegateNotified) {
                             self.didSendRequestDelegateNotified = YES;
                             [self.delegate paymentProcessor:self
                                         didSendWithTxidWire:result.txidWire];
                         }

                         if (result.callbackURL) {
                             [[UIApplication sharedApplication] openURL:result.callbackURL
                                                                options:@{}
                                                      completionHandler:nil];
                         }
                     }];
}

#pragma mark - App-side plain send (SwiftDashSDK)

/// App-side plain-dash: send (C8 step 4): read address/amount/display straight off the intent and
/// hand to the shared SwiftDashSDK build+confirm.
- (void)confirmPaymentIntent:(DWPaymentIntent *)intent {
    self.paymentIntent = intent;

    // A fixed send amount (payToAddress:) rides on the intent; the amount screen sets self.amount.
    if (self.amount == 0) {
        self.amount = intent.amount;
    }

    // Still no amount (a bare pasted/entered address) → ask, mirroring DashSync's amount round-trip.
    if (self.amount == 0) {
        [self requestAmountForPaymentIntent:intent];
        return;
    }

    NSString *address = intent.address;
    if (address.length == 0) {
        [self failedWithError:nil
                        title:NSLocalizedString(@"Not a valid Dash address",
                                                @"Send: alert title when the scanned or pasted text is not a valid Dash address or payment link.")
                      message:nil];
        return;
    }

    self.didSendRequestDelegateNotified = NO;
    [self confirmSwiftDashSDKSendToAddress:address
                                    amount:self.amount
                                      name:intent.label
                                      memo:intent.message
                             localCurrency:intent.fiatCurrencyCode];
}

/// Push the amount screen for an intent-driven send (destination is the plain address — no PKI/lock).
- (void)requestAmountForPaymentIntent:(DWPaymentIntent *)intent {
    self.paymentIntent = intent;
    [self.delegate paymentProcessor:self
        requestAmountWithDestination:intent.address ?: @""
                              amount:intent.amount];
}

/// Shared SwiftDashSDK build+sign then show the confirmation UI with the real fee. No PIN prompt
/// here: the confirmation's Send asks for it (`broadcastSwiftDashSDKPaymentOutput:`).
- (void)confirmSwiftDashSDKSendToAddress:(NSString *)address
                                  amount:(uint64_t)amount
                                    name:(nullable NSString *)name
                                    memo:(nullable NSString *)memo
                           localCurrency:(nullable NSString *)localCurrency {
    [[DWWalletSendService sharedService]
        prepareStandardSendForConfirmationWithAddress:address
                                               amount:amount
                                           completion:^(DWPreparedStandardSend *_Nullable preparedSend, NSError *_Nullable error) {
                                               if (error || !preparedSend) {
                                                   // No PIN has been given yet, and on the lock screen the balance is
                                                   // hidden: the build's error text can carry wallet figures, so a
                                                   // fixed message stands in for it there. A refusal below the
                                                   // minimum names only the minimum, and unlocking cannot fix it.
                                                   BOOL showsOwnText = !self.onLockScreen ||
                                                                       (error && [DWWalletSendService isOutputBelowMinimumError:error]);
                                                   NSString *message = !showsOwnText
                                                                           ? NSLocalizedString(@"The payment couldn't be prepared. Unlock the wallet and try again.",
                                                                                               @"Payment on the lock screen: building the transaction failed; its own error is not shown there because it can carry wallet figures")
                                                                           : error.localizedDescription;
                                                   [self failedWithError:error
                                                                   title:NSLocalizedString(@"Couldn't make payment",
                                                                                           @"Send: alert title when a payment could not be made; the reason follows as the alert's message.")
                                                                 message:message];
                                                   return;
                                               }

                                               // Legacy parity: the confirm sheet's display math assumes `amount` is the
                                               // all-in wallet debit (DashSync passed amountSent − amountReceived), so the
                                               // headline (`amount − fee`) shows what the recipient gets and "Total" shows
                                               // the true debit. `preparedSend.amount` keeps the recipient amount.
                                               DWPaymentOutput *paymentOutput = [[DWPaymentOutput alloc]
                                                        initWithAddress:address
                                                                 amount:amount + preparedSend.fee
                                                                    fee:preparedSend.fee
                                                                   name:name
                                                                   memo:memo
                                                               isSecure:NO
                                                          localCurrency:localCurrency
                                                   preparedStandardSend:preparedSend];

                                               [self.delegate paymentProcessor:self confirmPaymentOutput:paymentOutput];
                                           }];
}

#pragma mark - Handlers

/// Successful SwiftDashSDK broadcast: notify the delegate and fire the URI's callback scheme.
- (void)sendCompletedToAddress:(NSString *)address
                      txidWire:(NSData *)txidWire {
    [self.delegate paymentProcessor:self didSendWithTxidWire:txidWire];

    self.didSendRequestDelegateNotified = YES;

    [self handleCallbackSchemeIfNeeded:self.paymentIntent.callbackScheme
                               address:address
                              txidWire:txidWire];

    [self reset];
}

- (void)handleCallbackSchemeIfNeeded:(nullable NSString *)callbackScheme
                             address:(NSString *)address
                            txidWire:(NSData *)txidWire {
    if (callbackScheme) {
        // Same display-order hex as before the txid retype (wire bytes reversed).
        NSString *txid = DWReversedHexString(txidWire);
        NSURL *callbackURL = [DWCallbackScheme payAckURLWithScheme:callbackScheme
                                                           address:address
                                                              txid:txid];
        if (callbackURL) {
            [[UIApplication sharedApplication] openURL:callbackURL
                                               options:@{}
                                     completionHandler:nil];
        }
    }
}

- (void)failedWithError:(nullable NSError *)error title:(nullable NSString *)title message:(nullable NSString *)message {
    [self.delegate paymentProcessor:self didFailWithError:error title:title message:message];
    [self cancel];
}

- (void)cancel {
    self.amount = 0;
}

- (void)reset {
    self.fetchCoordinator = nil;
    self.paymentInput = nil;
    self.paymentIntent = nil;
    [self cancel];
}

@end

NS_ASSUME_NONNULL_END
