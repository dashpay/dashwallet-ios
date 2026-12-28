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

#import "DWLockScreenViewController.h"

#import "DWLockActionButton.h"
#import "DWLockPinInputView.h"
#import "DWLockScreenModel.h"
#import "DWRecoverViewController.h"
#import "DWSetPinViewController.h"
#import "DWUIKit.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

static NSTimeInterval const ANIMATION_DURATION = 0.35;

static CGFloat DashLogoTopPadding(void) {
    if (IS_IPHONE_5_OR_LESS) {
        return 0.0;
    }
    else if (IS_IPHONE_6) {
        return 16.0;
    }
    else {
        return 42.0;
    }
}

static CGFloat KeyboardSpacingViewHeight(void) {
    const CGFloat homeIndicatorHeight = 34.0;

    if (IS_IPAD) { // All iPads including ones with home indicator
        return homeIndicatorHeight + 24.0;
    }
    else if (DEVICE_HAS_HOME_INDICATOR) { // iPhone X-like, XS Max, X
        return homeIndicatorHeight + 4.0;
    }
    else if (IS_IPHONE_6_PLUS) { // iPhone 6 Plus-like
        return 20.0;
    }
    else { // iPhone 5-like, 6-like
        return 0.0;
    }
}

static CGFloat ActionButtonsHeight(void) {
    if (IS_IPHONE_5_OR_LESS) {
        return 76.0;
    }
    else {
        return 96.0;
    }
}

@interface DWLockScreenViewController () <DWLockPinInputViewDelegate,
                                          DWLockScreenModelDelegate,
                                          DWRecoverViewControllerDelegate,
                                          DWSetPinViewControllerDelegate>

@property (strong, nonatomic) DWLockScreenModel *model;

@property (strong, nonatomic) IBOutlet DWLockPinInputView *pinInputView;
@property (strong, nonatomic) IBOutlet UIButton *forgotPinButton;
@property (strong, nonatomic) IBOutlet DWLockActionButton *quickReceiveButton;
@property (strong, nonatomic) IBOutlet DWLockActionButton *loginButton;
@property (strong, nonatomic) IBOutlet DWLockActionButton *scanToPayButton;
@property (strong, nonatomic) IBOutlet NumberKeyboard *keyboarView;

@property (strong, nonatomic) IBOutlet NSLayoutConstraint *dashLogoTopConstraint;
@property (strong, nonatomic) IBOutlet NSLayoutConstraint *keyboardSpacingViewHeightConstraint;
@property (strong, nonatomic) IBOutlet NSLayoutConstraint *actionButtonsHeightConstraint;

@property (nonatomic, assign) BOOL biometricsAuthorizationAttemptWasMade;

@end

@implementation DWLockScreenViewController

+ (instancetype)lockScreenWithUnlockMode:(DWLockScreenViewControllerUnlockMode)unlockMode
                                payModel:(id<DWPayModelProtocol>)payModel {
    UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"LockScreen" bundle:nil];
    DWLockScreenViewController *controller = [storyboard instantiateInitialViewController];
    controller.unlockMode = unlockMode;
    controller.payModel = payModel;

    return controller;
}

- (BOOL)locksBalance {
    return YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.model = [[DWLockScreenModel alloc] init];
    self.model.delegate = self;

    [self setupView];

    NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
    [notificationCenter addObserver:self
                           selector:@selector(applicationDidBecomeActiveNotification)
                               name:UIApplicationDidBecomeActiveNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(applicationDidEnterBackgroundNotification)
                               name:UIApplicationDidEnterBackgroundNotification
                             object:nil];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    [self.pinInputView activatePinField];
    [self.model startCheckingAuthState];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    if (self.unlockMode == DWLockScreenViewControllerUnlockMode_Instantly) {
        [self tryOnceToUnlockUsingBiometrics];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];

    [self.model stopCheckingAuthState];
}

#pragma mark - Actions

- (IBAction)forgotPinButtonAction:(UIButton *)sender {
    [self.model stopCheckingAuthState];

    // No PIN record at all (partial keychain restore, interrupted setup):
    // there is nothing to forget and no fail counter can ever advance, so go
    // straight to the ownership proof. The phrase gate stays mandatory — the
    // PIN is the spending protection, so a missing record must not become a
    // free takeover of the wallet.
    if (!self.model.hasPinSet) {
        [self presentPinResetRecovery];
        return;
    }

    // Everyday forgot-PIN: prove ownership with the recovery phrase, then set a
    // new PIN and keep the wallet (app-owned DWRecoverViewController in
    // ResetPin mode). Only past the wipe threshold do we also offer a wipe —
    // matching DashSync, whose Wipe button appeared only once wiping was
    // allowed.
    if ([self.model isAllowedToWipe]) {
        UIAlertControllerStyle style = IS_IPAD ? UIAlertControllerStyleAlert : UIAlertControllerStyleActionSheet;
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil
                                                                       message:nil
                                                                preferredStyle:style];
        [sheet addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Reset PIN",
                                                                          @"Lock screen menu item and recovery phrase screen title, a verb phrase: set a new app PIN using the recovery phrase.")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self presentPinResetRecovery];
                                                }]];
        [sheet addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Wipe All Wallets",
                                                                          @"Lock screen menu item and screen title, a verb phrase: delete every wallet stored on this device.")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
                                                    [self confirmWipeWallet];
                                                }]];
        [sheet addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Button, a verb: cancel the action and close the alert, sheet or screen.")
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction *action) {
                                                    [self.model startCheckingAuthState];
                                                }]];
        [self presentViewController:sheet animated:YES completion:nil];
    }
    else {
        [self presentPinResetRecovery];
    }
}

- (void)presentPinResetRecovery {
    DWRecoverViewController *controller = [[DWRecoverViewController alloc] init];
    controller.action = DWRecoverAction_ResetPin;
    controller.delegate = self;
    UIBarButtonItem *cancelButton =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self
                                                      action:@selector(forgotPinRecoveryCancelAction:)];
    // This controller is the root of a modal navigation stack. Our shared
    // navigation controller clears left-side items for root controllers (to
    // suppress a back button), so keep the modal escape action on the right.
    controller.navigationItem.rightBarButtonItem = cancelButton;

    DWNavigationController *navigationController =
        [[DWNavigationController alloc] initWithRootViewController:controller];
    navigationController.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:navigationController animated:YES completion:nil];
}

- (void)forgotPinRecoveryCancelAction:(id)sender {
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 [self.model startCheckingAuthState];
                             }];
}

- (void)confirmWipeWallet {
    __weak typeof(self) weakSelf = self;
    [DWWalletDeleteAllConfirmationCoordinator
        presentFrom:self
        cancelHandler:^{
            typeof(self) strongSelf = weakSelf;
            [strongSelf.model startCheckingAuthState];
        }
        deleteAllHandler:^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf == nil) {
                return;
            }
            [strongSelf presentSupportWipeRecovery];
        }];
}

- (void)presentSupportWipeRecovery {
    DWRecoverViewController *controller = [[DWRecoverViewController alloc] init];
    controller.action = DWRecoverAction_SupportWipe;
    controller.delegate = self;
    UIBarButtonItem *cancelButton =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self
                                                      action:@selector(forgotPinRecoveryCancelAction:)];
    controller.navigationItem.rightBarButtonItem = cancelButton;

    DWNavigationController *navigationController =
        [[DWNavigationController alloc] initWithRootViewController:controller];
    navigationController.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:navigationController animated:YES completion:nil];
}

#pragma mark - DWRecoverViewControllerDelegate

- (void)recoverViewControllerDidVerifyPhraseForPinReset:(DWRecoverViewController *)controller {
    // Ownership proven, wallet untouched — dismiss the phrase screen and set a
    // new PIN. Unlock happens once the PIN is set.
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 [self presentSetNewPin];
                             }];
}

- (void)recoverViewControllerDidWipe:(DWRecoverViewController *)controller {
    if (controller.action == DWRecoverAction_SupportWipe) {
        [self dismissViewControllerAnimated:YES
                                 completion:^{
                                     [self.delegate lockScreenViewControllerDidWipe:self];
                                 }];
        return;
    }

    // ResetPin verifies ownership but never deletes wallet data.
    NSAssert(NO, @"ResetPin recovery never wipes");
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 [self.model startCheckingAuthState];
                             }];
}

- (void)recoverViewControllerDidRecoverWallet:(DWRecoverViewController *)controller
                               recoverCommand:(DWRecoverWalletCommand *)recoverCommand {
    // Unreachable in ResetPin mode (no wallet is recovered/re-imported here).
    NSAssert(NO, @"ResetPin recovery never recovers a wallet");
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 [self.model startCheckingAuthState];
                             }];
}

#pragma mark - DWSetPinViewControllerDelegate

- (void)presentSetNewPin {
    // Forgot-PIN changes an existing PIN; the no-PIN-record path sets the
    // first one — same screen, honest title.
    const DWSetPinIntent intent =
        self.model.hasPinSet ? DWSetPinIntent_ChangePin : DWSetPinIntent_SetPin;
    DWSetPinViewController *controller =
        [DWSetPinViewController controllerWithIntent:intent];
    controller.delegate = self;

    DWNavigationController *navigationController =
        [[DWNavigationController alloc] initWithRootViewController:controller];
    navigationController.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:navigationController animated:YES completion:nil];
}

- (void)setPinViewControllerDidSetPin:(DWSetPinViewController *)controller {
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 [self.delegate lockScreenViewControllerDidUnlock:self];
                             }];
}

- (void)setPinViewControllerDidCancel:(DWSetPinViewController *)controller {
    // Phrase was proven but the user backed out of setting a new PIN — return
    // to the lock screen in whatever state the keychain is in: the old PIN
    // still works on the forgot-PIN path, and the no-PIN-record path re-renders
    // its Set PIN routing.
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 [self.model startCheckingAuthState];
                             }];
}

- (IBAction)receiveButtonAction:(DWLockActionButton *)sender {
    // SwiftUI receive surface (Transparent / Platform / Shielded toggle),
    // narrowed to the Receive tab for the locked context.
    UIViewController *controller = [DWPaymentsLandingHostingController quickReceiveController];
    [self presentViewController:controller animated:YES completion:nil];
}

- (IBAction)loginButtonAction:(DWLockActionButton *)sender {
    [self performBiometricAuthentication];
}

- (IBAction)scanToPayButtonAction:(DWLockActionButton *)sender {
    [self performScanQRCodeAction];
}

#pragma mark - DWNavigationFullscreenable

- (BOOL)requiresNoNavigationBar {
    return YES;
}

#pragma mark - DWLockScreenModelDelegate

/// The app is still locked here: the new Send flow shows the source balances, so the wallet is unlocked first and
/// Send opens over the unlocked app. Opening Send on the lock window would leave it there after the app locks again.
/// No merchant is contacted while the app is locked: a scanned payment request is fetched by Send after the unlock.
- (BOOL)defersPaymentRequests {
    return YES;
}

/// The root holds the scan before anything is asked, and the lock screen's own unlock opens it: the keypad on screen,
/// or biometrics when the holder left them enabled (offered right away, as the login button does). A separate PIN
/// prompt is not started: it would sit under the lock window while the keypad above it unlocks without the scan.
- (void)presentScannedPaymentInput:(DWPaymentInput *)paymentInput {
    [self.delegate lockScreenViewController:self didHoldScannedInputForUnlock:paymentInput];
    [self performBiometricAuthentication];
}

- (void)lockScreenModel:(DWLockScreenModel *)model
    shouldContinueAuthentication:(BOOL)shouldContinueAuthentication
                   authenticated:(BOOL)authenticated
                   shouldLockout:(BOOL)shouldLockout
                 attemptsMessage:(nullable NSString *)attemptsMessage {
    // A wallet without a PIN record (partial keychain restore, interrupted
    // setup) can never satisfy "Enter PIN" — every entry would fail as a
    // store error, permanently locking the user out. Present the honest
    // state instead and route to the phrase-gated Set PIN flow. This wins
    // over a stale lockout counter too: with no PIN there is nothing to
    // brute-force, and setting the new PIN zeroes the counters.
    if (!model.hasPinSet) {
        self.keyboarView.isEnabled = NO;
        self.scanToPayButton.enabled = NO;
        [self hideLoginButtonIfNeeded];
        [self.pinInputView setTitleText:NSLocalizedString(@"PIN Not Set", @"Lock screen: title above the keypad when the app has no PIN yet.")];
        // Keep this to one action phrase: the pin-input container is centered
        // without a width cap (LockScreen.storyboard), so an overlong single
        // line renders past the screen edges instead of wrapping.
        [self.pinInputView setAttemptsText:nil
                                 errorText:NSLocalizedString(@"Verify your recovery phrase to set a new PIN.",
                                                             @"Lock screen: error text when the PIN can no longer be used and the user must enter the recovery phrase.")];
        return;
    }

    self.keyboarView.isEnabled = shouldContinueAuthentication;
    self.scanToPayButton.enabled = shouldContinueAuthentication;

    [self hideLoginButtonIfNeeded];

    if (shouldContinueAuthentication) {
        [self.pinInputView setTitleText:NSLocalizedString(@"Enter PIN", @"PIN prompt and lock screen: title above the PIN keypad, a verb phrase: type the app PIN.")];
        [self.pinInputView setAttemptsText:attemptsMessage errorText:nil];
    }
    else {
        if (shouldLockout) {
            NSString *errorText = [self.model lockoutErrorMessage];
            [self.pinInputView setAttemptsText:nil errorText:errorText];
        }
        else if (!authenticated) {
            // error reading from the Keychain
            [self.pinInputView setAttemptsText:nil
                                     errorText:NSLocalizedString(@"Authentication is unvailable",
                                                                 @"Lock screen: error under the PIN field when the stored PIN could not be read from the device.")];
        }

        if (authenticated) {
            [self.delegate lockScreenViewControllerDidUnlock:self];
        }
        else {
            [self.pinInputView setTitleText:NSLocalizedString(@"Wallet disabled",
                                                              @"Lock screen: title above the keypad after too many wrong PINs; the wallet can only be recovered with the recovery phrase.")];
        }
    }
}

#pragma mark - DWLockPinInputViewDelegate

- (void)lockPinInputView:(DWLockPinInputView *)view didFinishInputWithText:(NSString *)text {
    BOOL isPinValid = [self.model checkPin:text];
    if (isPinValid) {
        [self.delegate lockScreenViewControllerDidUnlock:self];
    }
    else {
        [view clearAndShakePinField];
    }
}

#pragma mark - Notifications

- (void)applicationDidBecomeActiveNotification {
    [self tryOnceToUnlockUsingBiometrics];
    [self.model startCheckingAuthState];
}

- (void)applicationDidEnterBackgroundNotification {
    // If the user leave the app while on the lock screen reset flag to request biometrics on the next launch
    self.biometricsAuthorizationAttemptWasMade = NO;
    [self.model stopCheckingAuthState];
}

#pragma mark - Private

- (void)tryOnceToUnlockUsingBiometrics {
    if (!self.biometricsAuthorizationAttemptWasMade) {
        self.biometricsAuthorizationAttemptWasMade = YES;

        // Don't try to use biometrics if there any of quick actions screen is active
        if (self.presentedViewController) {
            return;
        }

        [self performBiometricAuthentication];
    }
}

- (void)setupView {
    NSParameterAssert(self.model);

    self.pinInputView.delegate = self;
    [self.pinInputView configureWithKeyboard:self.keyboarView];

    // The button is the single escape hatch in both states; with no PIN
    // record "Forgot PIN?" would be a lie — nothing was forgotten. A PIN
    // set while this screen is alive immediately unlocks (delegate), so the
    // title never needs to flip back.
    const BOOL hasPinSet = self.model.hasPinSet;
    NSString *escapeTitle = hasPinSet
                                ? NSLocalizedString(@"Forgot PIN?", @"Lock screen: button under the PIN keypad that starts resetting the PIN with the recovery phrase.")
                                : NSLocalizedString(@"Set PIN", @"Lock screen: button when the app has no PIN, a verb phrase: set an app PIN using the recovery phrase.");
    [self.forgotPinButton setTitle:escapeTitle forState:UIControlStateNormal];
    self.forgotPinButton.accessibilityIdentifier = hasPinSet ? @"lock_forgot_pin_button" : @"lock_set_pin_button";
    self.quickReceiveButton.accessibilityIdentifier = @"lock_quick_receive_button";
    self.loginButton.accessibilityIdentifier = @"lock_biometric_login_button";
    self.scanToPayButton.accessibilityIdentifier = @"lock_scan_to_send_button";

    self.quickReceiveButton.title = NSLocalizedString(@"Quick Receive", @"Lock screen: button that shows a receiving address QR code without unlocking the app.");
    self.quickReceiveButton.image = [UIImage imageNamed:@"icon_lock_receive"];

    switch (self.model.biometryType) {
        case LABiometryTypeFaceID: {
            self.loginButton.title = NSLocalizedString(@"Login with Face ID",
                                                       @"Lock screen button and the biometric login setup screen title: unlock the app with Face ID. Face ID is an Apple name, keep as is.");
            self.loginButton.image = [UIImage imageNamed:@"icon_lock_faceid"];

            break;
        }
        case LABiometryTypeTouchID: {
            self.loginButton.title = NSLocalizedString(@"Login with Touch ID",
                                                       @"Lock screen button and the biometric login setup screen title: unlock the app with Touch ID. Touch ID is an Apple name, keep as is.");
            self.loginButton.image = [UIImage imageNamed:@"icon_lock_touchid"];

            break;
        }
        default: {
            self.loginButton.hidden = YES;

            break;
        }
    }
    [self hideLoginButtonIfNeeded];

    self.scanToPayButton.title = NSLocalizedString(@"Scan to Send", @"Lock screen: button that opens the QR scanner to pay, a verb phrase.");
    self.scanToPayButton.image = [UIImage imageNamed:@"icon_lock_scan_to_pay"];

    [self.keyboarView configureFunctionButtonAsHidden];

    self.dashLogoTopConstraint.constant = DashLogoTopPadding();
    self.keyboardSpacingViewHeightConstraint.constant = KeyboardSpacingViewHeight();
    self.actionButtonsHeightConstraint.constant = ActionButtonsHeight();
}

- (void)performBiometricAuthentication {
    // No biometric unlock while no PIN record exists: it would bypass the
    // missing PIN into a wallet where every downstream auth gate (spend,
    // change-PIN) is unsatisfiable. The Set PIN route repairs the state first.
    if (!self.model.hasPinSet) {
        return;
    }

    if (self.model.isBiometricAuthenticationAllowed) {
        [self.model authenticateUsingBiometricsOnlyCompletion:^(BOOL authenticated) {
            if (authenticated) {
                [self.delegate lockScreenViewControllerDidUnlock:self];
            }
            else {
                [self hideLoginButtonIfNeeded];
            }
        }];
    }
}

- (void)hideLoginButtonIfNeeded {
    self.loginButton.hidden = !self.model.hasPinSet || !self.model.isBiometricAuthenticationAllowed;
}

@end

NS_ASSUME_NONNULL_END
