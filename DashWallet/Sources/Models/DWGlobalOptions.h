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

#import "DWPaymentCurrency.h"
#import <DSDynamicOptions/DSDynamicOptions.h>

NS_ASSUME_NONNULL_BEGIN

/**
 A centralized place of User Defaults shared among several parts of the app

 To add a new option: add a property with UsedDefaults-supported type and mark it as @dynamic
 in the implementation
 */
/// Posted whenever `advancedModeEnabled` changes — including the reset in
/// `restoreToDefaults`, which is why the name lives here rather than only in
/// Swift. Mirrored as `Notification.Name.advancedModeDidChange`.
extern NSNotificationName const DWAdvancedModeDidChangeNotification;

@interface DWGlobalOptions : DSDynamicOptions

@property (nonatomic, assign) BOOL walletNeedsBackup;
@property (nonatomic, assign) BOOL userHasBalance;

/// Writes `walletNeedsBackup` for the wallet with this id (lowercase hex), not
/// the active one. A restore provisions the same phrase on both networks, and
/// only the active network's wallet is current when the restore ends.
- (void)setWalletNeedsBackup:(BOOL)walletNeedsBackup forWalletIdHex:(NSString *)walletIdHex;

/// Per-wallet: the instant the notification producers last completed a
/// catch-up scan for the active wallet. `nil` until the first one runs.
/// `TransactionNotificationProducer` widens its freshness window back to
/// this, so a payment mined while the process was suspended is still news
/// when a delayed background refresh finally runs.
@property (nonatomic, strong, nullable) NSDate *notificationCatchUpDate;
@property (nullable, nonatomic, strong) NSDate *balanceChangedDate;
@property (nonatomic, assign) BOOL walletBackupReminderWasShown;

@property (nonatomic, assign) BOOL biometricAuthConfigured;
@property (nonatomic, assign) BOOL biometricAuthEnabled;


/// Value in seconds
@property (nonatomic, assign) NSInteger autoLockAppInterval;

@property (nullable, nonatomic, copy) NSArray<NSNumber *> *shortcuts;

@property (nonatomic, assign) BOOL localNotificationsEnabled;
/// The "Don't remind me again" opt-out of the inactivity reminder
/// (`InactivityReminderScheduler`).
@property (nonatomic, assign) BOOL inactivityReminderDisabled;
/// Whether the wallet was last SEEN to hold funds, latched by
/// `InactivityReminderScheduler` from balances it knows to be real.
///
/// Deliberately not `userHasBalance`: that flag is written by
/// `BalanceModel.reloadBalance`, which maps an unavailable SDK balance to zero
/// — so a cold launch from the reminder's own "Remind me later" action could
/// erase the eligibility it was about to read and drop the reminder for a
/// funded wallet. This one only ever moves on a balance the scheduler knows.
@property (nonatomic, assign) BOOL inactivityReminderWalletHadBalance;

@property (nonatomic, assign) BOOL balanceHidden;
@property (nonatomic, assign) BOOL tapToHideBalanceShown;

/// Advanced surfaces are off by default and turned on once, automatically,
/// when a wallet is first seen holding a positive Platform balance — the
/// screens that show and move those funds live behind this flag, so leaving
/// it off hides money the wallet already has. Read it anywhere, but observe
/// `Notification.Name.advancedModeDidChange` rather than caching the value —
/// it can be flipped from Settings while any screen is on display.
/// Read-only by design: every write goes through one of the two methods
/// below, so no caller can move the flag without announcing it.
@property (nonatomic, readonly, assign) BOOL advancedModeEnabled;

/// YES once the user has set Advanced mode themselves. From that point the
/// automatic policy never moves the flag again, in either direction.
@property (nonatomic, readonly, assign) BOOL advancedModeUserManaged;

/// The user's own choice, from Settings. Persists it, hands them the
/// preference for good, and announces an actual change to all open screens.
- (void)setAdvancedModeEnabledByUser:(BOOL)enabled;

/// Turns Advanced mode on the first time a wallet is observed funded on
/// Platform, unless the user has already taken the preference over. A zero
/// balance leaves the decision pending; repeat observations are no-ops.
/// Call on the main thread.
- (void)enableAdvancedModeForPlatformBalance:(uint64_t)balance;

@property (nonatomic, assign) BOOL shouldDisplayOnboarding;
@property (nonatomic, assign) BOOL shouldDisplayReclassifyYourTransactionsFlow;
@property (nullable, nonatomic, strong) NSDate *dateReclassifyYourTransactionsFlowActivated;
@property (nullable, nonatomic, strong) NSDate *dateHistoricalRatesActivated;
@property (nonatomic, assign) NSInteger paymentsScreenCurrentTab;
@property (nonatomic, assign, getter=isResyncingWallet) BOOL resyncingWallet;
/// The persistence scopes (networks) whose historical scans armed `resyncingWallet`,
/// or nil when the phrase restore armed it for every network. Read and written through
/// `DWGlobalOptions.initialRestoreSyncGate` (Swift): a scope's `.syncDone` clears that
/// scope alone, and send surfaces are blocked only on an armed scope.
@property (nullable, nonatomic, copy) NSArray<NSString *> *resyncingWalletScopes;

@property (nonatomic, assign) DWPaymentCurrency selectedPaymentCurrency;

@property (nonatomic, assign) BOOL exploreDashMerchantsInfoShown;
@property (nonatomic, assign) BOOL coinbaseInfoShown;

/// Shortcut customization banner state:
/// 0 = not initialized, 1 = new install deferred, 2 = ready to show, 3 = dismissed
@property (nonatomic, assign) NSInteger shortcutBannerState;

#ifdef DASHPAY
@property (nonatomic, assign) BOOL dashPayRegistrationOpenedOnce;
@property (nonatomic, assign) BOOL dashpayRegistrationCompleted;
@property (nonatomic, assign) BOOL confirmationAcceptContactRequestIsOn;
@property (nullable, nonatomic, copy) NSString *dashpayUsername;
@property (nullable, nonatomic, strong) NSDate *mostRecentViewedNotificationDate;
/// Keys of the DashPay notification events the notifications screen has
/// shown (`DashPayNotificationsReadState.eventKey`). `nil` until the first
/// viewing records them; the date marker above answers until then.
@property (nullable, nonatomic, copy) NSArray<NSString *> *viewedNotificationEventKeys;
#endif
// Non-dynamic

- (BOOL)lockScreenDisabled;
- (void)setLockScreenDisabled:(BOOL)lockScreenDisabled;

- (BOOL)spendingConfirmationDisabled;
- (void)setSpendingConfirmationDisabled:(BOOL)spendingConfirmationDisabled;

- (void)setActivationDateForReclassifyYourTransactionsFlowIfNeeded:(NSDate *)date;
- (void)setActivationDateForHistoricalRates:(NSDate *)date;

// Methods

- (void)restoreToDefaults;

+ (instancetype)sharedInstance;

@end

NS_ASSUME_NONNULL_END
