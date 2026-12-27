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

#import "DWPaymentInputBuilder.h"

#import "DWPaymentInput+Private.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

@implementation DWPaymentInputBuilder

- (DWPaymentInput *)emptyPaymentInputWithSource:(DWPaymentInputSource)source {
    return [[DWPaymentInput alloc] initWithSource:source];
}

- (DWPaymentInput *)paymentInputWithParsedURI:(DWParsedPaymentURI *)parsedURI
                                       source:(DWPaymentInputSource)source {
    DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
    [paymentInput attachParsedURI:parsedURI];
    return paymentInput;
}

- (DWPaymentInput *)paymentInputWithBIP70Confirmation:(id)bip70Confirmation
                                               source:(DWPaymentInputSource)source {
    DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
    paymentInput.bip70Confirmation = bip70Confirmation;
    return paymentInput;
}

- (DWPaymentInput *)paymentInputWithBIP70Confirmation:(id)bip70Confirmation
                                            parsedURI:(DWParsedPaymentURI *)parsedURI
                                               source:(DWPaymentInputSource)source {
    DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
    [paymentInput attachParsedURI:parsedURI];
    paymentInput.bip70Confirmation = bip70Confirmation;
    return paymentInput;
}

- (DWPaymentInput *)paymentInputWithClearedRequest:(DWParsedPaymentURI *)clearedURI
                                            source:(DWPaymentInputSource)source {
    DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
    [paymentInput attachParsedURI:clearedURI];
    paymentInput.requestCleared = YES;
    return paymentInput;
}

- (nullable DWPaymentInput *)payToAddress:(NSString *)address
                                   amount:(uint64_t)amount {
    DWParsedPaymentURI *parsed = [DWParsedPaymentURI parsePaymentString:address];

    if (parsed.isAddressValidForCurrentNetwork) {
        DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:DWPaymentInputSource_PlainAddress];
        [paymentInput attachParsedURI:parsed];
        paymentInput.paymentIntent.amount = amount; // a send parameter, not a parse fact
        return paymentInput;
    }

    return nil;
}

- (void)payFirstFromArray:(NSArray<NSString *> *)array
                   source:(DWPaymentInputSource)source
               completion:(void (^)(DWPaymentInput *paymentInput))completion {
    NSUInteger i = 0;
    for (NSString *str in array) {
        // (The legacy "known txHash ⇒ not a hex private key" pre-filter is gone with the paper-
        // wallet sweep: a 64-hex txid parses as neither a valid address nor a payable URI, so it
        // is skipped by the checks below either way.)
        DWParsedPaymentURI *parsed = [DWParsedPaymentURI parsePaymentString:str];

        i++;

        // A Dash link that is not payable because of its own terms (an invalid amount, a request it requires but
        // cannot use), with or without an address: handed on, so the processor says why. A link the merchant's
        // request can still pay is valid and goes on to the fetch below.
        // A required request the transport refuses (not https) cannot be paid either, so it is handed on too, never
        // left for a later candidate.
        BOOL refusedByItsTerms = [parsed.scheme isEqualToString:@"dash"] &&
                                 ((!parsed.isValidDashPaymentIntent && (parsed.hasInvalidAmount || parsed.requiresRequest)) ||
                                  (parsed.requiresRequest && ![parsed.rURL.scheme.lowercaseString isEqualToString:@"https"]));
        if (parsed.isAddressValidForCurrentNetwork || parsed.hasUnsupportedRequirement || refusedByItsTerms) {
            // A requirement the wallet can't meet is handed on as is, for the processor to refuse.
            if (completion) {
                DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
                [paymentInput attachParsedURI:parsed];
                completion(paymentInput);
            }

            return;
        }
        else if (parsed.isFetchableDashRequest) { // may be BIP73 url: https://github.com/bitcoin/bips/blob/master/bip-0073.mediawiki
            DWBIP70InteractiveCoordinator *coordinator = [[DWBIP70InteractiveCoordinator alloc] init];
            // No callback scheme: a paste or an NFC tag is not an app asking, so none is called back.
            [coordinator fetchAndVerifyWithRequestURL:parsed.rURL
                                               scheme:parsed.scheme
                                       callbackScheme:nil
                                           completion:^(DWBIP70ConfirmationBox *_Nullable box, NSError *_Nullable error) {
                                               (void)coordinator;         // retain until completion
                                               if (error || box == nil) { // don't try any more BIP73 urls
                                                   NSIndexSet *filteredIndexes =
                                                       [array indexesOfObjectsPassingTest:^BOOL(id obj, NSUInteger idx, BOOL *stop) {
                                                           return (idx >= i && ([obj hasPrefix:@"dash:"] || [obj hasPrefix:@"pay:"] || ![NSURL URLWithString:obj]));
                                                       }];
                                                   NSArray<NSString *> *filteredArray = [array objectsAtIndexes:filteredIndexes];
                                                   [self payFirstFromArray:filteredArray source:source completion:completion];
                                               }
                                               else {
                                                   if (completion) {
                                                       DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
                                                       paymentInput.bip70Confirmation = box;
                                                       completion(paymentInput);
                                                   }
                                               }
                                           }];

            return;
        }
    }

    if (completion) {
        DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:source];
        completion(paymentInput);
    }
}

- (DWPaymentInput *)paymentInputWithURL:(NSURL *)url {
    // The parser normalizes `pay:`/`dashwallet:` → `dash:` natively, so the scheme fork is gone.
    DWParsedPaymentURI *parsed = [DWParsedPaymentURI parseOpenedLinkString:url.absoluteString];

    // A deep link carrying a valid Dash address is a "deep link"; otherwise it's a generic URL.
    DWPaymentInputSource sourceType = parsed.isAddressValidForCurrentNetwork
                                          ? DWPaymentInputSource_DeepLink
                                          : DWPaymentInputSource_URL;

    DWPaymentInput *paymentInput = [[DWPaymentInput alloc] initWithSource:sourceType];
    [paymentInput attachParsedURI:parsed];

    return paymentInput;
}


@end

NS_ASSUME_NONNULL_END
