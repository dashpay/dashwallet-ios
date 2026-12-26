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

#import "DWPaymentOutput+DWView.h"

#import <UIKit/UIKit.h>

#import "DWTitleDetailCellModel.h"
#import "DWTitleDetailItem.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

static NSString *sanitizeString(NSString *s) {
    NSMutableString *sane = [NSMutableString stringWithString:(s) ? s : @""];
    CFStringTransform((CFMutableStringRef)sane, NULL, kCFStringTransformToUnicodeName, NO);
    return sane;
}


/// Longest note shown from an unsigned payment request.
static const NSUInteger kUnverifiedNoteMaxLength = 140;

/// One line, capped: line breaks and runs of whitespace become a single space before the
/// text is sanitized, then the result is cut to `maxLength` UTF-16 units, the ellipsis included,
/// without splitting a composed character.
static NSString *singleLineString(NSString *s, NSUInteger maxLength) {
    NSArray<NSString *> *parts = [s componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSArray<NSString *> *words = [parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    NSString *line = sanitizeString([words componentsJoinedByString:@" "]);
    if (line.length > maxLength) {
        NSUInteger cut = [line rangeOfComposedCharacterSequenceAtIndex:maxLength - 1].location;
        line = [[line substringToIndex:cut] stringByAppendingString:@"…"];
    }
    return line;
}


@implementation DWPaymentOutput (DWView)

//- (id<DWTitleDetailItem> _Nullable)addressWith:(UIFont * _Nonnull)font tintColor:(UIColor * _Nonnull)tintColor {
//    return [self totalWith:font tintColor:tintColor];
//}
//
//- (id<DWTitleDetailItem> _Nullable)feeWith:(UIFont * _Nonnull)font tintColor:(UIColor * _Nonnull)tintColor {
//    return [self totalWith:font tintColor:tintColor];
//}
//
//- (id<DWTitleDetailItem> _Nonnull)totalWith:(UIFont * _Nonnull)font tintColor:(UIColor * _Nonnull)tintColor {
//    return [self totalWith:font tintColor:tintColor];
//}

- (BOOL)hasCommonName {
    return self.name != nil;
}

- (uint64_t)amountToDisplay {
    if (self.isMerchantRequest) {
        // BIP70 is fee-on-top: the merchant receives the full `amount` and the fee is charged on
        // top. Subtracting it would understate the headline (and underflow when amount < fee).
        return self.amount;
    }
    return self.amount - self.fee;
}

- (nullable id<DWTitleDetailItem>)nameInfo {
    NSString *name = [self nameString];
    if (name == nil) {
        return nil;
    }

    DWTitleDetailCellModel *model =
        [[DWTitleDetailCellModel alloc] initWithStyle:DWTitleDetailItemStyle_Default
                                  plainCenteredDetail:name];

    return model;
}

- (nullable id<DWTitleDetailItem>)generalInfo {
    NSString *detail = [self generalInfoString];
    if (detail == nil) {
        return nil;
    }

    DWTitleDetailCellModel *model =
        [[DWTitleDetailCellModel alloc] initWithStyle:DWTitleDetailItemStyle_Default
                               plainLeftAlignedDetail:detail];

    return model;
}

- (nullable id<DWTitleDetailItem>)addressWithFont:(UIFont *)font tintColor:(UIColor *)tintColor {
    if (self.isMerchantRequest && self.isSecure) {
        // A validly signed BIP70 request names its recipient by certificate, so the name row
        // stands in for the address. An unsigned one names itself, so its address stays visible.
        return nil;
    }
    else {
        NSString *title = NSLocalizedString(@"Send to", @"Send › Confirm payment: row title above the recipient's Dash address. Send to = the address the payment goes to.");
        const NSInteger recipientCount = [self merchantRecipientCount];
        if (recipientCount > 1) {
            // This row shows the request's first address only. Its title says so, because the
            // row stays in place while the list of all the addresses scrolls above it.
            title = [NSString localizedStringWithFormat:NSLocalizedString(@"Send to (1 of %ld)",
                                                                          @"Send › Confirm payment: address row title when a request pays several addresses. %ld = how many addresses the request pays."),
                                                        (long)recipientCount];
        }
        {
            NSString *address = self.address;
            NSAttributedString *detail = [NSAttributedString dw_dashAddressAttributedString:address withFont:font];
            DWTitleDetailCellModel *model =
                [[DWTitleDetailCellModel alloc] initWithStyle:DWTitleDetailItemStyle_TruncatedSingleLine
                                                        title:title
                                             attributedDetail:detail
                                                 copyableData:address];
            return model;
        }
    }
}

- (nullable id<DWTitleDetailItem>)feeWithFont:(UIFont *)font tintColor:(UIColor *)tintColor {
    const uint64_t feeValue = self.fee;
    if (feeValue == 0) {
        return nil;
    }

    NSAttributedString *feeString = [NSAttributedString dw_dashAttributedStringForAmount:feeValue
                                                                               tintColor:tintColor
                                                                                    font:font];

    DWTitleDetailCellModel *fee =
        [[DWTitleDetailCellModel alloc] initWithStyle:DWTitleDetailItemStyle_Default
                                                title:NSLocalizedString(@"Network fee", @"Send › Confirm payment: row title: the fee paid to the network for this payment.")
                                     attributedDetail:feeString];

    return fee;
}

- (id<DWTitleDetailItem>)totalWithFont:(UIFont *)font tintColor:(UIColor *)tintColor {
    // For a fee-on-top BIP70 merchant request the true wallet debit is amount + fee; other paths
    // already carry the all-in amount, so leave them unchanged.
    const uint64_t totalValue = self.isMerchantRequest ? (self.amount + self.fee) : self.amount;
    NSAttributedString *detail = [NSAttributedString dw_dashAttributedStringForAmount:totalValue
                                                                            tintColor:tintColor
                                                                                 font:font];
    DWTitleDetailCellModel *total =
        [[DWTitleDetailCellModel alloc] initWithStyle:DWTitleDetailItemStyle_Default
                                                title:NSLocalizedString(@"Total",
                                                                        @"Send › Confirm payment: row title: the full amount of the payment, including the fee for merchant requests.")
                                     attributedDetail:detail];
    return total;
}

- (uint64_t)feeDuffs {
    return self.fee;
}

- (uint64_t)totalDuffs {
    // Mirrors `totalWithFont:tintColor:` — a fee-on-top BIP70 merchant request
    // is the one case where the debit is not the amount already carried.
    return self.isMerchantRequest ? (self.amount + self.fee) : self.amount;
}

- (BOOL)copyAddressToPasteboard {
    NSString *address = self.address;
    NSParameterAssert(address);
    if (!address) {
        return NO;
    }

    [UIPasteboard generalPasteboard].string = address;

    return YES;
}

#pragma mark - Private

- (nullable NSString *)nameString {
    if (self.isMerchantRequest && !self.isSecure) {
        // Unsigned BIP70 request: the name is whatever the issuer typed into `pki_data`, so it
        // is labelled as unverified — and the label shows even when no name was sent.
        if (self.name.length > 0) {
            return [NSString stringWithFormat:NSLocalizedString(@"Unverified recipient: %@",
                                                                @"Send › Confirm payment: name given by an unsigned (unverified) payment request. %@ = the name, as the request states it."),
                                              sanitizeString(self.name)];
        }
        return NSLocalizedString(@"Unverified recipient", @"Payment confirmation: unsigned payment request without a name");
    }

    if (self.name.length > 0) {
        NSString *sanitizedName = sanitizeString(self.name);
        if (self.isSecure) {
            return [NSString stringWithFormat:@"🔒 %@", sanitizedName];
        }
        else {
            return sanitizedName;
        }
    }

    return nil;
}

/// Number of different addresses a BIP70 request pays; 0 for a non-BIP70 output.
- (NSInteger)merchantRecipientCount {
    if (![self.bip70Confirmation isKindOfClass:[DWBIP70ConfirmationBox class]]) {
        return 0;
    }
    return ((DWBIP70ConfirmationBox *)self.bip70Confirmation).recipientCount;
}

- (nullable NSString *)generalInfoString {
    BOOL hasInfo = NO;
    NSString *info = @"";
    if (self.notice.length > 0) {
        // The app's own words (a repriced request: nothing was sent), so they come first and
        // never under the issuer's "Unverified note" label.
        info = self.notice;
        hasInfo = YES;
    }
    if (self.memo.length > 0) {
        if (info.length > 0) {
            info = [info stringByAppendingString:@"\n"];
        }
        if (self.isMerchantRequest && !self.isSecure) {
            // The note of an unsigned request is the issuer's own text: shown on one line,
            // capped, and labelled, so it cannot pass for the app's wording.
            NSString *note = singleLineString(self.memo, kUnverifiedNoteMaxLength);
            info = [info stringByAppendingFormat:NSLocalizedString(@"Unverified note: %@",
                                                                   @"Send › Confirm payment: note given by an unsigned (unverified) payment request. %@ = the note text, as the request states it."),
                                                 note];
        }
        else {
            info = [info stringByAppendingString:sanitizeString(self.memo)];
        }
        hasInfo = YES;
    }

    const NSInteger recipientCount = [self merchantRecipientCount];
    if (recipientCount > 1) {
        // The confirm screen names one recipient, but the request pays every address it lists.
        if (info.length > 0) {
            info = [info stringByAppendingString:@"\n"];
        }
        info = [info stringByAppendingString:[NSString localizedStringWithFormat:NSLocalizedString(@"This payment goes to %ld addresses.",
                                                                                                   @"Send › Confirm payment: line saying a payment request pays several addresses. %ld = how many addresses."),
                                                                                 (long)recipientCount]];
        if (!self.isSecure) {
            // No signer answers for an unsigned request's outputs, so each address is listed
            // with the amount it receives.
            for (NSString *line in ((DWBIP70ConfirmationBox *)self.bip70Confirmation).recipientLines) {
                info = [info stringByAppendingFormat:@"\n%@", line];
            }
        }
        hasInfo = YES;
    }

    if (self.localCurrency && ![self.localCurrency isEqualToString:DWApp.localCurrencyCode]) {
        NSString *requestedAmount = [CurrencyExchangerObjcWrapper fiatCurrencyString:self.localCurrency forDashAmount:self.amount];
        if (info.length > 0) {
            info = [info stringByAppendingString:@"\n"];
        }
        info = [info stringByAppendingFormat:NSLocalizedString(@"Local requested amount: %@",
                                                               @"Send › Confirm payment: the requested amount in the currency the payment request used. %@ = a money amount with its currency sign (e.g. €10.00)."),
                                             requestedAmount];
        hasInfo = YES;
    }

    return hasInfo ? info : nil;
}


@end

NS_ASSUME_NONNULL_END
