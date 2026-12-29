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

#import <UIKit/UIKit.h>

#import "DWDemoDelegate.h"

NS_ASSUME_NONNULL_BEGIN

@class DWPaymentInput;
@protocol DWPayModelProtocol;

@interface DWBasePayViewController : UIViewController

@property (nonatomic, strong) id<DWPayModelProtocol> payModel;

@property (nonatomic, assign) BOOL demoMode;
@property (nullable, nonatomic, weak) id<DWDemoDelegate> demoDelegate;

@property (nonatomic, assign) BOOL locksBalance;

/// Whether this screen's scanner opens the Connections screen with a scanned
/// DashConnect code. NO here; Home says YES, so the lock screen and the Send
/// scanners keep treating these codes as not-a-payment.
@property (readonly, nonatomic) BOOL readsDashConnectCodes;

/// Told when a payment of the payment processor goes out (YES: the user
/// confirmed it) and when it is known to have sent nothing (NO: cancelled, or
/// failed with nothing broadcast). Set by the step that hands the payment over.
@property (nullable, nonatomic, copy) void (^paymentSendingDidChange)(BOOL sending);

- (void)performScanQRCodeAction;
/// Assume pasteboard contains needed data and pay
- (void)performPayToPasteboardAction;
- (void)performNFCReadingAction;
/// Opens the new Send flow for a scanned code. The lock screen overrides it: Send shows the source balances, so it
/// opens only after the wallet is unlocked.
- (void)presentScannedPaymentInput:(DWPaymentInput *)paymentInput;
/// Whether the scanner hands a code's payment request on unfetched (`DWQRScannerController.defersPaymentRequests`): YES on
/// the lock screen, where no merchant is contacted before the unlock.
- (BOOL)defersPaymentRequests;
/// Pay a send this flow has already fully specified — the address and the
/// amount are both known and there is nothing left to ask for.
///
/// Deliberately not a `dash:…?amount=` string through the payment processor: that
/// classifies a URI carrying a valid address as a DEEP LINK, and the processor
/// answers a deep link by pushing the legacy amount screen — prefilled with the
/// number the caller already collected. This routes straight to the
/// confirmation with the real fee instead.
- (void)performPayToAddress:(NSString *)address amount:(uint64_t)amount;

/// Hand an already-built input to the classic payment processor.
///
/// Declared for the Swift subclasses that override `didScanPaymentInput:` to
/// fill a form instead: an input their form cannot hold — a BIP70 request,
/// which carries a fetched confirmation rather than an address — still has to
/// go somewhere, and this is where the base class sends it. The QR router uses
/// it too, to keep a merchant request's outputs and metadata intact.
- (void)processPaymentInput:(DWPaymentInput *)input;

/// Leave a send that has finished: dismiss the modal that hosts it, or pop the
/// payments stack and go to Home where the flow was pushed into a tab.
///
/// Declared for the Swift subclasses that own the newer send routes. Those
/// confirm and broadcast inside `SendConfirmSheet` and never reach the success
/// screen's delegate, so a dismissal-only completion left the paid recipient
/// and amount on screen wherever the flow had been pushed rather than
/// presented. Both endings go through here.
- (void)finishSendFlow;

/// Present the shared send-success screen for an already-broadcast
/// transaction. `txidWire` is the wire-order txid (`Transaction.txHashData`
/// byte order).
///
/// Declared for the Swift subclasses whose send does NOT run through the
/// classic payment processor and therefore never reaches
/// `paymentControllerDidFinishTransaction:txidWire:` — the DashPay
/// pay-to-contact step, whose SDK call builds, signs and broadcasts in one
/// shot. This is the same presentation (and the same Close handling behind
/// it) an address send gets; the delegate wiring lives in the base class,
/// which is where the conformance is.
- (void)presentSendSuccessWithTxidWire:(NSData *)txidWire;

/// Scanner completion — dismisses the scanner and processes the input.
/// Subclasses override to take ownership of the scanned input (the send
/// screen and payments landing feed their own view models instead).
- (void)didScanPaymentInput:(DWPaymentInput *)paymentInput;

@end

NS_ASSUME_NONNULL_END
