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

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class DWPaymentInput;
@class DWPaymentProcessor;
@class DWPaymentOutput;
@class DWPaymentIntent;

@protocol DWPaymentProcessorDelegate <NSObject>

// User Actions

// The payer still has to settle the amount: a scanned or linked request, or an address that
// arrived without one. `intent.amount` is the requested amount in duffs (0 ⇒ none); the intent
// also carries the request's label, message and callback scheme, which
// `processPaymentIntent:amount:` uses when the payment is made.
- (void)paymentProcessor:(DWPaymentProcessor *)processor
    requestAmountForPaymentIntent:(DWPaymentIntent *)intent;

// Confirmation

- (void)paymentProcessor:(DWPaymentProcessor *)processor
    confirmPaymentOutput:(DWPaymentOutput *)paymentOutput;

- (void)paymentProcessorDidCancelTransactionSigning:(DWPaymentProcessor *)processor;

// Result

- (void)paymentProcessor:(DWPaymentProcessor *)processor
        didFailWithError:(nullable NSError *)error
                   title:(nullable NSString *)title
                 message:(nullable NSString *)message;

// `txidWire` is the broadcast transaction's wire-order txid (`Transaction.txHashData`
// convention) — the only datum consumers ever read off the old DSTransaction courier;
// the success screen resolves it to the persisted SDK row.
- (void)paymentProcessor:(DWPaymentProcessor *)processor
     didSendWithTxidWire:(NSData *)txidWire;

// Progress HUD

- (void)paymentProcessor:(DWPaymentProcessor *)processor
    showProgressHUDWithMessage:(nullable NSString *)message;
- (void)paymentInputProcessorHideProgressHUD:(DWPaymentProcessor *)processor;

@end

// Refactored version of old DWSendViewController logic

@interface DWPaymentProcessor : NSObject

@property (nullable, nonatomic, weak) id<DWPaymentProcessorDelegate> delegate;

/// The payment is made from the lock screen. The PIN / biometric given this session does not
/// count there: the wallet stays locked until the lock screen itself is unlocked.
@property (nonatomic, assign) BOOL onLockScreen;

- (void)processPaymentInput:(DWPaymentInput *)paymentInput;

- (void)provideAmount:(uint64_t)amount;

/// Pay `intent` — a request handed out through `requestAmountForPaymentIntent:` — with the amount
/// the payer settled on. Confirmation shows the intent's label and message, and a successful
/// broadcast fires its callback scheme. `amount` must be non-zero.
- (void)processPaymentIntent:(DWPaymentIntent *)intent amount:(uint64_t)amount;

- (void)confirmPaymentOutput:(DWPaymentOutput *)paymentOutput;

- (void)reset;

/// Whether a payment request is sent without asking for the PIN / biometric: only a signed one,
/// with spending confirmation turned off, while the wallet is unlocked (PIN or biometric given
/// this session, and not on the lock screen).
- (BOOL)skipsAuthenticationForBIP70Output:(DWPaymentOutput *)paymentOutput;

@end

NS_ASSUME_NONNULL_END
