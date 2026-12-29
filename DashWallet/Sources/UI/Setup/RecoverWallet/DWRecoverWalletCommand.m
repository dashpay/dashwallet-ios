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

#import "DWRecoverWalletCommand.h"

#import "DWGlobalOptions.h"
#import "DWSecureAllocator.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

@interface DWRecoverWalletCommand ()

@property (readonly, nonatomic, copy) NSString *phrase;

@end

@implementation DWRecoverWalletCommand

- (instancetype)initWithPhrase:(NSString *)phrase {
    NSParameterAssert(phrase);

    self = [super init];
    if (self) {
        _phrase = CFBridgingRelease(CFStringCreateCopy(DWSecureAllocator(), (CFStringRef)phrase));
    }
    return self;
}

- (void)execute {
    [self recoverWalletWithPhrase:self.phrase completion:nil];
}

- (void)executeWithCompletion:(void (^)(NSError *_Nullable error))completion {
    NSParameterAssert(completion);
    [self recoverWalletWithPhrase:self.phrase completion:completion];
}

#pragma mark - Private

- (void)recoverWalletWithPhrase:(NSString *)phrase completion:(void (^_Nullable)(NSError *_Nullable error))completion {
    [self importWalletIntoSwiftDashSDK:phrase completion:completion];

    // Every network: the phrase is provisioned on all of them, so no scope
    // narrows the gate (a stale keychain-recovery scope must not survive here).
    [DWGlobalOptions sharedInstance].resyncingWalletScopes = nil;
    [DWGlobalOptions sharedInstance].resyncingWallet = YES;

    // SwiftDashSDK SPV is started by SwiftDashSDKWalletCreator after the
    // imported wallet record is committed to SwiftData (see
    // SwiftDashSDKWalletCreator.swift). No DashSync startSync needed —
    // DashSync's parallel SPV was retired in M6.
}

- (void)importWalletIntoSwiftDashSDK:(NSString *)phrase completion:(void (^_Nullable)(NSError *_Nullable error))completion {
    if (phrase.length == 0) {
        [self failImport:completion];
        return;
    }

    NSString *pin = [DWAuthenticationService shared].currentPin;
    if (pin.length == 0) {
        [self failImport:completion];
        return;
    }

    DWSwiftDashSDKNetwork network;
    if (DWWalletEnvironment.isMainnet) {
        network = DWSwiftDashSDKNetworkMainnet;
    }
    else if (DWWalletEnvironment.isTestnet) {
        network = DWSwiftDashSDKNetworkTestnet;
    }
    else if (DWWalletEnvironment.isDevnet) {
        network = DWSwiftDashSDKNetworkDevnet;
    }
    else if (DWWalletEnvironment.isLocal) {
        network = DWSwiftDashSDKNetworkRegtest;
    }
    else {
        [self failImport:completion];
        return; // unreachable: networkKind is total over the four cases
    }

    if (completion) {
        [DWSwiftDashSDKWalletCreator importWalletWithMnemonic:phrase
                                                          pin:pin
                                                      network:network
                                                   completion:completion];
    }
    else {
        [DWSwiftDashSDKWalletCreator importWalletWithMnemonic:phrase pin:pin network:network];
    }
}

/// Reports an import that could not start. Asynchronous like a real result,
/// so callers always get it after `executeWithCompletion:` returns.
- (void)failImport:(void (^_Nullable)(NSError *_Nullable error))completion {
    if (!completion) {
        return;
    }
    NSError *error = [NSError errorWithDomain:@"org.dashfoundation.dash.recover-wallet"
                                         code:-1
                                     userInfo:@{
                                         NSLocalizedDescriptionKey : NSLocalizedString(@"An unknown error occurred. Please try again later.", nil),
                                     }];
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(error);
    });
}

@end

NS_ASSUME_NONNULL_END
