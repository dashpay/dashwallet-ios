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

typedef NS_ENUM(NSInteger, DWPaymentOutputBroadcastAuthorizationState) {
    DWPaymentOutputBroadcastAuthorizationStateNeedsAuthentication = 0,
    DWPaymentOutputBroadcastAuthorizationStateAlreadyAuthorized = 1,
};

@interface DWPaymentOutput : NSObject

@property (readonly, nonatomic, assign) uint64_t amount;
@property (readonly, nonatomic, assign) uint64_t fee;
@property (readonly, nonatomic, copy) NSString *address;
@property (readonly, nullable, nonatomic, copy) NSString *name;
@property (readonly, nullable, nonatomic, copy) NSString *memo;
/// The app's own notice for this payment (a BIP70 request repriced after the user confirmed
/// it). Never part of `memo`, which on an unsigned request is the issuer's text.
@property (readonly, nullable, nonatomic, copy) NSString *notice;
@property (readonly, nonatomic, assign) BOOL isSecure;
@property (readonly, nullable, nonatomic, copy) NSString *localCurrency;
@property (readonly, nonatomic, assign) DWPaymentOutputBroadcastAuthorizationState broadcastAuthorizationState;

/// YES for an app-side BIP70 merchant request (built from a verified `Confirmation`). The
/// confirm screen renders the merchant name + lock instead of the "send to" address only when
/// `isSecure` is also YES; an unsigned request keeps its address and is labelled unverified.
@property (readonly, nonatomic, assign) BOOL isMerchantRequest;

/// Opaque `DWBIP70ConfirmationBox` (Swift) carried so the broadcast step can call
/// `confirmAndSend` on the same prepared confirmation. nil for non-BIP70 outputs.
@property (readonly, nullable, nonatomic, strong) id bip70Confirmation;

/// Builds a merchant (BIP70) payment output from plain fields.
/// The tx is built later, inside `confirmAndSend`.
- (instancetype)initWithMerchantName:(nullable NSString *)merchantName
                            isSecure:(BOOL)isSecure
                              amount:(uint64_t)amount
                                 fee:(uint64_t)fee
                             address:(NSString *)address
                                memo:(nullable NSString *)memo
                              notice:(nullable NSString *)notice
                   bip70Confirmation:(id)bip70Confirmation;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
