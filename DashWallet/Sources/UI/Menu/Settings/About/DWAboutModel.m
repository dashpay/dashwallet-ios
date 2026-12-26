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

#import "DWAboutModel.h"

#import "DWAmountConstants.h"
#import "DWGlobalOptions.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

@interface DWAboutModel ()

@property id exploreDashDatabaseState;

@end

@implementation DWAboutModel

- (instancetype)init {
    self = [super init];

    if (self) {
        __weak typeof(self) wself = self;
        self.exploreDashDatabaseState = [[NSNotificationCenter defaultCenter]
            addObserverForName:@"databaseHasBeenUpdatedNotification"
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *_Nonnull note) {
                        [wself.delegate exploreDashDatabaseSyncStateChanged];
                    }];
    }

    return self;
}
+ (NSURL *)supportURL {
    NSURL *url = [NSURL URLWithString:@"https://support.dash.org/en/support/solutions"];
    return url;
}

- (NSString *)appVersion {
    NSString *networkString = @"";
    if (!DWWalletEnvironment.isMainnet) {
        networkString = [NSString stringWithFormat:@" (%@)", DWWalletEnvironment.networkDisplayName];
    }

    NSBundle *bundle = [NSBundle mainBundle];

    return [NSString stringWithFormat:@"DashWallet v%@ - %@%@",
                                      bundle.infoDictionary[@"CFBundleShortVersionString"],
                                      bundle.infoDictionary[@"CFBundleVersion"],
                                      networkString];
}

- (NSString *)exploreDashSyncState {
    static NSDateFormatter *dateFormatter = nil;
    if (!dateFormatter) {
        dateFormatter = [NSDateFormatter new];
        dateFormatter.dateStyle = NSDateFormatterMediumStyle;
        dateFormatter.timeStyle = NSDateFormatterShortStyle;
    }

    NSString *prefix = NSLocalizedString(@"Last device sync", @"Settings › About: label before the state or date of the last Explore Dash merchant data sync to this device.");
    SyncState state = [ExploreDashObjcWrapper syncState];
    switch (state) {
        case SyncStateInititialing:
        case SyncStateFetchingInfo:
            return [NSString stringWithFormat:@"%@: %@", prefix, NSLocalizedString(@"Fetching Info", @"Settings › About: state of the Explore Dash merchant data sync while the app asks the server about new data.")];
        case SyncStateSyncing:
            return [NSString stringWithFormat:@"%@: %@", prefix, NSLocalizedString(@"Syncing...",
                @"Shown instead of an amount, a price or a status while the data is still syncing. Present participle.")];
        case SyncStateSynced: {
            NSDate *date = [ExploreDashObjcWrapper lastSyncTryDate];
            NSString *str = [NSString stringWithFormat:@"%@: %@", prefix, [dateFormatter stringFromDate:date]];
            return str;
        }
        case SyncStateError: {
            NSDate *date = [ExploreDashObjcWrapper lastFailedSyncDate];
            NSString *str = [NSString stringWithFormat:@"%@: %@ %@", prefix, NSLocalizedString(@"Failed to sync on", @"Settings › About: words before a date when the Explore Dash data sync failed, as in Failed to sync on 27 Dec 2026."), [dateFormatter stringFromDate:date]];
            return str;
        }
    }
    return @"";
}

- (NSString *)exploreLastServerUpdateDate {
    static NSDateFormatter *dateFormatter = nil;
    if (!dateFormatter) {
        dateFormatter = [NSDateFormatter new];
        dateFormatter.dateStyle = NSDateFormatterMediumStyle;
        dateFormatter.timeStyle = NSDateFormatterNoStyle;
    }

    NSDate *date = [ExploreDashObjcWrapper lastServerUpdateDate];
    return [NSString stringWithFormat:@"%@: %@", NSLocalizedString(@"Last server update", @"Settings › About: label before the date the Explore Dash merchant data was last updated on the server."), [dateFormatter stringFromDate:date]];
}

- (NSString *)status {
    static NSDateFormatter *dateFormatter = nil;
    if (!dateFormatter) {
        dateFormatter = [NSDateFormatter new];
        dateFormatter.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"Mdjma" options:0 locale:[NSLocale currentLocale]];
    }

    NSString *rateString = [NSString stringWithFormat:NSLocalizedString(@"Rate: %@ = %@", @"Settings › About: line with the exchange rate. First %@ = one unit of the local currency (e.g. $1.00), second %@ = its value in Dash (e.g. 0.000009 DASH)."),
                                                      [CurrencyExchangerObjcWrapper localCurrencyStringForDashAmount:DW_DUFFS_PER_DASH / CurrencyExchangerObjcWrapper.localCurrencyDashPrice.doubleValue],
                                                      [CurrencyExchangerObjcWrapper stringForDashAmount:DW_DUFFS_PER_DASH / CurrencyExchangerObjcWrapper.localCurrencyDashPrice.doubleValue]];
    NSString *updatedString = [NSString stringWithFormat:NSLocalizedString(@"Updated: %@",
                                                                           @"Settings › About › technical info: when the info was last refreshed. %@ = a date and time (e.g. 27.12, 8:30)."),
                                                         [dateFormatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:[DWAuthenticationService shared].secureTime]].lowercaseString];
    // Block + connection lines read SwiftDashSDK SPV state (C1 cat 4) — the
    // DashSync chain heights and DSPeerManager are frozen/dead post-M6.
    NSString *blockString = [self blockSyncLine];
    NSString *spvString = [self spvConnectionLine];
    NSString *masternodeListString = [self masternodeListSyncLine];

    NSString *usernameString = @"";

#if DASHPAY
    if ([DWGlobalOptions sharedInstance].dashpayUsername) {
        usernameString = [NSString stringWithFormat:NSLocalizedString(@"Current user: %@",
                                                                      @"Settings › About › technical info: the DashPay user of this wallet. %@ = the username."),
                                                    [DWGlobalOptions sharedInstance].dashpayUsername];
    }
#endif

    NSArray<NSString *> *statusLines = @[ rateString, updatedString, blockString, spvString, masternodeListString, usernameString ];

    return [statusLines componentsJoinedByString:@"\n"];
}

- (NSArray<NSURL *> *)logFiles {
    return [[DWLogger sharedInstance] logFiles];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self.exploreDashDatabaseState];
}

@end

NS_ASSUME_NONNULL_END
