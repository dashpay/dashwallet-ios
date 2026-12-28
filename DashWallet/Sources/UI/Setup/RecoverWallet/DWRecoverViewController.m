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

#import "DWRecoverViewController.h"

#import <UIViewController-KeyboardAdditions/UIViewController+KeyboardAdditions.h>

#import "DWPhraseRepairViewController.h"
#import "DWRecoverContentView.h"
#import "DWRecoverModel.h"
#import "DWUIKit.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

@interface DWRecoverViewController () <DWRecoverContentViewDelegate, DWPhraseRepairViewControllerDelegate>

@property (nonatomic, strong) DWRecoverModel *model;
@property (nullable, nonatomic, strong) DWRecoverContentView *contentView;

@end

@implementation DWRecoverViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    [self setupView];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];

    self.contentView.visibleSize = self.scrollView.bounds.size;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    [self ka_startObservingKeyboardNotifications];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    [self.contentView activateTextView];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];

    [self ka_stopObservingKeyboardNotifications];
}

#pragma mark - Actions

- (void)actionButtonAction:(id)sender {
    [self.contentView continueAction];
}

#pragma mark - DWRecoverContentViewDelegate

- (void)recoverContentView:(DWRecoverContentView *)view showIncorrectWord:(NSString *)incorrectWord {
    NSString *message = [NSString stringWithFormat:
                                      NSLocalizedString(@"\"%@\" is not a recovery phrase word",
                                                        @"Recover Wallet › Enter recovery phrase: error message. %@ = the typed word that is not a recovery phrase word."),
                                      incorrectWord];
    [self showAlertWithTitle:nil message:message];
}

- (void)recoverContentView:(DWRecoverContentView *)view offerToReplaceIncorrectWord:(NSString *)incorrectWord inPhrase:(NSString *)phrase {
    NSString *message = [NSString stringWithFormat:
                                      NSLocalizedString(@"\"%@\" is not a recovery phrase word. Would you like to try to recover the correct word that should be in its place?",
                                                        @"Recover Wallet › Enter recovery phrase: alert offering to repair the phrase. %@ = the typed word that is not a recovery phrase word."),
                                      incorrectWord];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Button, a verb: cancel the action and close the alert, sheet or screen.")
                                                           style:UIAlertActionStyleCancel
                                                         handler:^(UIAlertAction *_Nonnull action) {
                                                             [self.contentView activateTextView];
                                                         }];
    UIAlertAction *recoverAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"Recover",
                                                                                    @"Recover Wallet: alert button, a verb: find the missing words of the recovery phrase automatically.")
                                                            style:UIAlertActionStyleDefault
                                                          handler:^(UIAlertAction *_Nonnull action) {
                                                              DWPhraseRepairViewController *controller =
                                                                  [[DWPhraseRepairViewController alloc] initWithPhrase:phrase
                                                                                                         incorrectWord:incorrectWord];
                                                              controller.delegate = self;
                                                              [self presentViewController:controller animated:YES completion:nil];
                                                          }];
    [alert addAction:cancelAction];
    [alert addAction:recoverAction];
    [self presentViewController:alert animated:YES completion:nil];
    [self showAlertWithTitle:nil message:message];
}

- (void)recoverContentView:(DWRecoverContentView *)view usedWordsHaveInvalidCount:(NSArray *)words {
    if (words.count == 10 || words.count == 11) {
        NSString *message;
        if (words.count == 10) {
            message = NSLocalizedString(@"It would seem like you are attempting to restore your wallet a using a 12 word recovery phrase, however you have only entered 10 words, would you like to automatically recover missing words? This might take around an hour. We recommend plugging in your device.",
                                        @"Recover Wallet › Enter recovery phrase: alert message offering to find the 2 missing words; plugging in = connecting the device to a charger.");
        }
        else {
            message = NSLocalizedString(@"It would seem like you are attempting to restore your wallet a using a 12 word recovery phrase, however you have only entered 11 words, would you like to automatically recover the missing word?",
                                        @"Recover Wallet › Enter recovery phrase: alert message offering to find the 1 missing word of the recovery phrase.");
        }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Button, a verb: cancel the action and close the alert, sheet or screen.")
                                                               style:UIAlertActionStyleCancel
                                                             handler:^(UIAlertAction *_Nonnull action) {
                                                                 [self.contentView activateTextView];
                                                             }];
        UIAlertAction *recoverAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"Recover",
                                                                                        @"Recover Wallet: alert button, a verb: find the missing words of the recovery phrase automatically.")
                                                                style:UIAlertActionStyleDefault
                                                              handler:^(UIAlertAction *_Nonnull action) {
                                                                  DWPhraseRepairViewController *controller =
                                                                      [[DWPhraseRepairViewController alloc] initWithPhrase:[words componentsJoinedByString:@" "]
                                                                                                             incorrectWord:nil];
                                                                  controller.delegate = self;
                                                                  [self presentViewController:controller animated:YES completion:nil];
                                                              }];
        [alert addAction:cancelAction];
        [alert addAction:recoverAction];
        [self presentViewController:alert animated:YES completion:nil];
        [self showAlertWithTitle:nil message:message];
    }
    else {
        NSString *message = NSLocalizedString(@"Recovery phrase must have 12, 15, 18, 21 or 24 words",
                                              @"Recover Wallet › Enter recovery phrase: alert message when the number of entered words is wrong.");
        [self showAlertWithTitle:nil message:message];
    }
}

- (void)recoverContentViewBadRecoveryPhrase:(DWRecoverContentView *)view {
    NSString *message = NSLocalizedString(@"Bad recovery phrase", @"Recover Wallet › Enter recovery phrase: alert message when the entered phrase is not a valid recovery phrase.");
    [self showAlertWithTitle:nil message:message];
}

- (void)recoverContentViewDidRecoverWallet:(DWRecoverContentView *)view phrase:(NSString *)phrase {
    DWRecoverWalletCommand *recoverCommand = [[DWRecoverWalletCommand alloc] initWithPhrase:phrase];
    [self.delegate recoverViewControllerDidRecoverWallet:self recoverCommand:recoverCommand];
}

- (void)recoverContentViewDidVerifyPhraseForPinReset:(DWRecoverContentView *)view {
    if ([self.delegate respondsToSelector:@selector(recoverViewControllerDidVerifyPhraseForPinReset:)]) {
        [self.delegate recoverViewControllerDidVerifyPhraseForPinReset:self];
    }
}

- (void)recoverContentViewPerformWipe:(DWRecoverContentView *)view {
    BOOL isSupportWipe = self.action == DWRecoverAction_SupportWipe;
    UIAlertControllerStyle style = IS_IPAD ? UIAlertControllerStyleAlert : UIAlertControllerStyleActionSheet;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                   message:nil
                                                            preferredStyle:style];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Button, a verb: cancel the action and close the alert, sheet or screen.")
                                                           style:UIAlertActionStyleCancel
                                                         handler:^(UIAlertAction *action) {
                                                             [self.contentView activateTextView];
                                                         }];
    [alert addAction:cancelAction];
    NSString *destructiveTitle = isSupportWipe
                                     ? NSLocalizedString(@"Delete All",
                                                         @"Alert about wallets stored on this device: destructive button, a verb phrase: delete every wallet stored on this device.")
                                     : NSLocalizedString(@"Wipe", @"Recover Wallet › wipe shortcut: destructive alert button, a verb: delete this wallet from the device.");
    UIAlertAction *wipeAction = [UIAlertAction actionWithTitle:destructiveTitle
                                                         style:UIAlertActionStyleDestructive
                                                       handler:^(UIAlertAction *action) {
                                                           NSString *progressMessage = isSupportWipe
                                                                                           ? NSLocalizedString(@"Deleting All Wallets…",
                                                                                                               @"Progress text while every wallet stored on this device is being deleted.")
                                                                                           : NSLocalizedString(@"Deleting Wallet…",
                                                                                                               @"Progress text while the wallet is being deleted from this device.");
                                                           // Blocking progress renders in the app-wide lifecycle
                                                           // overlay window (shared with network/wallet switches),
                                                           // not a screen-local HUD. A rejected admission means
                                                           // another lifecycle operation is in flight — refuse to
                                                           // start a concurrent wipe.
                                                           if (![DWWalletLifecycleOverlayBridge beginWipingWithTitle:progressMessage]) {
                                                               // The user just confirmed a destructive action —
                                                               // never swallow the refusal silently.
                                                               [self showAlertWithTitle:nil
                                                                                message:NSLocalizedString(@"Another wallet operation is already in progress.",
                                                                                                          @"Wallet switch, delete or wipe: error when another wallet operation is still running.")];
                                                               [self.contentView activateTextView];
                                                               return;
                                                           }
                                                           [self.model wipeWallet];
                                                           __weak typeof(self) weakSelf = self;
                                                           [DWSwiftDashSDKWalletWiper
                                                               waitForPendingWipeWithCompletion:^(BOOL wipeSucceeded) {
                                                                   // Drop the overlay before anything self-dependent:
                                                                   // the wiping phase must never outlive the barrier,
                                                                   // even if this controller has gone away by the
                                                                   // time it completes.
                                                                   [DWWalletLifecycleOverlayBridge finishWiping];
                                                                   typeof(self) strongSelf = weakSelf;
                                                                   if (strongSelf == nil) {
                                                                       return;
                                                                   }
                                                                   if (wipeSucceeded) {
                                                                       [strongSelf.delegate recoverViewControllerDidWipe:strongSelf];
                                                                       return;
                                                                   }

                                                                   NSString *failureTitle = isSupportWipe
                                                                                                ? NSLocalizedString(@"Couldn’t Delete All Wallets",
                                                                                                                    @"Wipe all wallets: alert title, some wallets could not be deleted.")
                                                                                                : NSLocalizedString(@"Couldn’t Delete Wallet",
                                                                                                                    @"Delete wallet: alert title when the wallet could not be deleted.");
                                                                   NSString *failureMessage = isSupportWipe
                                                                                                  ? NSLocalizedString(@"Not all wallets could be deleted. Please try again.",
                                                                                                                      @"Wipe all wallets: alert message under 'Couldn’t Delete All Wallets'.")
                                                                                                  : NSLocalizedString(@"The wallet is still stored on this device. Please try again.",
                                                                                                                      @"Delete wallet: alert message under 'Couldn’t Delete Wallet'.");
                                                                   if (isSupportWipe) {
                                                                       UIAlertController *failureAlert =
                                                                           [UIAlertController alertControllerWithTitle:failureTitle
                                                                                                               message:failureMessage
                                                                                                        preferredStyle:UIAlertControllerStyleAlert];
                                                                       [failureAlert addAction:
                                                                                         [UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel",
                                                                                                                                          @"Button, a verb: cancel the action and close the alert, sheet or screen.")
                                                                                                                  style:UIAlertActionStyleCancel
                                                                                                                handler:^(UIAlertAction *action) {
                                                                                                                    [strongSelf.contentView activateTextView];
                                                                                                                }]];
                                                                       [failureAlert addAction:
                                                                                         [UIAlertAction actionWithTitle:NSLocalizedString(@"Retry",
                                                                                                                                          @"Button, a verb: try the failed action again.")
                                                                                                                  style:UIAlertActionStyleDefault
                                                                                                                handler:^(UIAlertAction *action) {
                                                                                                                    [strongSelf recoverContentViewPerformWipe:view];
                                                                                                                }]];
                                                                       [strongSelf presentViewController:failureAlert animated:YES completion:nil];
                                                                       return;
                                                                   }
                                                                   [strongSelf showAlertWithTitle:failureTitle message:failureMessage];
                                                               }];
                                                       }];
    [alert addAction:wipeAction];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)recoverContentViewWipeNotAllowed:(DWRecoverContentView *)view {
    NSString *title = NSLocalizedString(@"This wallet is not empty or sync has not finished, you may not wipe it without the recovery phrase",
                                        @"Recover Wallet › wipe shortcut: alert title when the wallet cannot be wiped without its recovery phrase.");
    NSString *message = NSLocalizedString(@"Enter the recovery phrase to continue.",
                                          @"Recover Wallet › wipe shortcut: alert message when the wallet cannot be wiped without its recovery phrase.");
    [self showAlertWithTitle:title message:message];
}

- (void)recoverContentViewWipeNotAllowedPhraseMismatch:(DWRecoverContentView *)view {
    NSString *message = NSLocalizedString(@"Recovery phrase doesn't match", @"Recover Wallet › wipe: alert message when the entered recovery phrase is not this wallet's phrase.");
    [self showAlertWithTitle:nil message:message];
}

- (void)recoverContentViewWipeBlockedByMultipleWallets:(DWRecoverContentView *)view {
    NSString *title = NSLocalizedString(@"Multiple wallets are stored on this device",
                                        @"Recover Wallet › wipe shortcut: alert title when the wipe is refused because several wallets are stored on this device.");
    NSString *message = NSLocalizedString(@"A single wallet's recovery phrase cannot authorize deleting multiple different wallets.",
                                          @"Recover Wallet › wipe shortcut: alert message; the wipe is refused because several wallets are stored on this device.");
    [self showAlertWithTitle:title message:message];
}

- (void)recoverContentViewWipeShortcutUnavailableOnTestnet:(DWRecoverContentView *)view {
    NSString *title = NSLocalizedString(@"The \"wipe\" shortcut is not available on testnet",
                                        @"Recover Wallet: alert title. The wipe shortcut = typing 'wipe' instead of a recovery phrase to delete an empty wallet; testnet = the test network.");
    NSString *message = NSLocalizedString(@"A zero testnet balance cannot prove this wallet is empty on mainnet. Enter the recovery phrase to continue.",
                                          @"Recover Wallet › wipe shortcut: alert message on testnet. Testnet = the test network, mainnet = the real Dash network.");
    [self showAlertWithTitle:title message:message];
}

- (void)recoverContentView:(DWRecoverContentView *)view phraseDidChange:(NSString *)phrase {
    BOOL isPhraseValid = [phrase wordsCount] >= 10 || [self.model isWipeAcceptancePhrase:phrase];
    [self.actionButton setEnabled:isPhraseValid];
}

#pragma mark - DWPhraseRepairViewControllerDelegate

- (void)phraseRepairViewControllerDidFindLastWords:(NSArray<NSString *> *)lastWords {
    if (lastWords.count > 0) {
        [self.contentView appendText:lastWords.firstObject];
    }
}

- (void)phraseRepairViewControllerDidFindReplaceWords:(NSArray<NSString *> *)words incorrectWord:(NSString *)incorrectWord {
    if (words.count > 0) {
        [self.contentView replaceText:incorrectWord replacement:words.firstObject];
    }
}

#pragma mark - Private

- (void)setupView {
    self.model = [[DWRecoverModel alloc] initWithAction:self.action];

    // ResetPin mode proves ownership before (re)setting the PIN; when no PIN
    // record exists (partial keychain restore, interrupted setup) there is
    // nothing to "reset", so the copy says "set".
    const BOOL hasPinSet = self.model.hasPinSet;
    switch (self.action) {
        case DWRecoverAction_Recover:
            self.title = NSLocalizedString(@"Recover Wallet", @"Welcome screen button and screen title, a verb phrase: restore an existing wallet from its recovery phrase.");
            break;
        case DWRecoverAction_Wipe:
            self.title = NSLocalizedString(@"Wipe Wallet",
                                           @"Screen title (Settings › Security › Reset wallet, Recover Wallet › wipe), a verb phrase: delete this wallet from the device.");
            break;
        case DWRecoverAction_ResetPin:
            self.title = hasPinSet
                             ? NSLocalizedString(@"Reset PIN",
                                                 @"Lock screen menu item and recovery phrase screen title, a verb phrase: set a new app PIN using the recovery phrase.")
                             : NSLocalizedString(@"Set PIN", @"Lock screen › Set PIN: title of the recovery phrase screen, a verb phrase: set an app PIN.");
            break;
        case DWRecoverAction_SupportWipe:
            self.title = NSLocalizedString(@"Wipe All Wallets", @"Lock screen menu item and screen title, a verb phrase: delete every wallet stored on this device.");
            break;
    }

    self.actionButton.enabled = NO;

    DWRecoverContentView *contentView = [[DWRecoverContentView alloc] initWithFrame:CGRectZero];
    contentView.translatesAutoresizingMaskIntoConstraints = NO;
    contentView.model = self.model;
    contentView.delegate = self;
    if (self.action == DWRecoverAction_ResetPin) {
        contentView.title = hasPinSet
                                ? NSLocalizedString(@"Enter your recovery phrase to reset your PIN",
                                                    @"Lock screen › Forgot PIN?: title of the recovery phrase screen used to reset the app PIN.")
                                : NSLocalizedString(@"Enter your recovery phrase to set a new PIN",
                                                    @"Lock screen › Set PIN: title of the recovery phrase screen used to set an app PIN when none is set.");
    }
    else {
        contentView.title = NSLocalizedString(@"Enter Recovery Phrase", @"Recover Wallet: screen title, a verb phrase: type the wallet's recovery phrase (its secret words).");
    }
    [self.scrollView addSubview:contentView];
    self.contentView = contentView;

    [NSLayoutConstraint activateConstraints:@[
        [contentView.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor],
        [contentView.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor],
        [contentView.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor],
        [contentView.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor],
        [contentView.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor],
    ]];
}

- (void)ka_keyboardShowOrHideAnimationWithHeight:(CGFloat)height
                               animationDuration:(NSTimeInterval)animationDuration
                                  animationCurve:(UIViewAnimationCurve)animationCurve {
    NSLayoutConstraint *bottomConstraint = [self contentBottomConstraint];
    NSParameterAssert(bottomConstraint);
    const CGFloat padding = [self.class deviceSpecificBottomPadding];
    if (height > 0.0) {
        bottomConstraint.constant = height + padding - self.view.safeAreaInsets.bottom;
    }
    else {
        bottomConstraint.constant = padding;
    }
    [self.view layoutIfNeeded];
}

- (void)showAlertWithTitle:(nullable NSString *)title message:(nullable NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *okAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"OK", @"Button that closes an alert or message after the user has read it.")
                                                       style:UIAlertActionStyleCancel
                                                     handler:^(UIAlertAction *_Nonnull action) {
                                                         [self.contentView activateTextView];
                                                     }];
    [alert addAction:okAction];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

NS_ASSUME_NONNULL_END
