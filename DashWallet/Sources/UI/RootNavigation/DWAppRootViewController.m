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

#import "DWAppRootViewController.h"

#import "DWLockScreenViewController.h"
#import "DWRootModel.h"
#import "DWSetupViewController.h"
#import "DWUIKit.h"
#import "DWURLParser.h"
#import "DWURLRequestHandler.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

NSNotificationName const DWAppDidUnlockNotification = @"DWAppDidUnlockNotification";

static NSTimeInterval const UNLOCK_ANIMATION_DURATION = 0.25;
// After a send's outcome is up (every outcome is shown within a main-queue hop or two of the
// slot's release) and past its presentation's animation, so a dialog goes on top of it.
static NSTimeInterval const SEND_OUTCOME_SETTLE_DELAY = 1.0;

@interface DWAppRootViewController () <DWSetupViewControllerDelegate,
                                       DWWipeDelegate,
                                       DWLockScreenViewControllerDelegate>

@property (readonly, nonatomic, strong) id<DWRootProtocol> model;

@property (null_resettable, nonatomic, strong) MainTabbarController *mainController;

@property (nullable, nonatomic, strong) UIImageView *overlayImageView;
@property (nonatomic, strong) UIWindow *lockWindow;
@property (nullable, nonatomic, weak) DWLockScreenViewController *lockController;
@property (nullable, nonatomic, weak) UIViewController *displayedLockNavigationController;

@property (nullable, nonatomic, strong) NSURL *deferredURLToProcess;
/// An invitation arrived while locked: it is already stored; after unlock
/// only Home is brought forward. The link itself (a voucher key) is never
/// kept for replay.
@property (nonatomic, assign) BOOL showsInvitationAfterUnlock;
/// A recipient scanned on the lock screen without an amount, its PIN already
/// given. The Send flow opens from the app once the lock screen is gone.
@property (nullable, nonatomic, copy) NSString *deferredSendAddress;
@property (nonatomic, assign) uint64_t deferredSendAmount;
@property (nullable, nonatomic, strong) DWPaymentIntent *deferredSendPaymentIntent;
@property (nonatomic, assign) BOOL walletWipeInProgress;

- (void)beginWipeWalletWithAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization;
- (void)presentWalletWipeFailureForAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization;

@property (nonatomic, assign) BOOL launchingWasDeferred;
/// Covers the app while a send waits for the network (`DWSendInFlight`).
@property (nullable, nonatomic, strong) UIWindow *sendingWindow;

@end

/// The root of the "Sending" window. It keeps the status bar as it was on screen when the send
/// started, so the bar does not change while the send waits.
@interface DWSendingWindowController : UIViewController
@property (nonatomic, assign) UIStatusBarStyle shownStatusBarStyle;
@property (nonatomic, assign) BOOL shownStatusBarHidden;
@end

@implementation DWSendingWindowController

- (UIStatusBarStyle)preferredStatusBarStyle {
    return self.shownStatusBarStyle;
}

- (BOOL)prefersStatusBarHidden {
    return self.shownStatusBarHidden;
}

@end

@implementation DWAppRootViewController

- (instancetype)init {
    return [self initWithModel:[[DWRootModel alloc] init]];
}

- (instancetype)initWithModel:(id<DWRootProtocol>)model {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _model = model;
    }
    return self;
}

#pragma mark - Public

+ (Class)mainControllerClass {
    return [MainTabbarController class];
}

- (void)setLaunchingAsDeferredController {
    self.launchingWasDeferred = YES;
}

#if DASHPAY
- (void)handleDeeplink:(NSURL *)url {
    // An invitation opened before the wallet exists is kept for it; the Home
    // card offers it once setup finishes. Nothing is shown during onboarding.
    if (self.model.hasAWallet == NO) {
        [DWInvitationEntry receive:url presenter:nil];
        return;
    }

    // While locked: store the invitation now and defer only bringing Home
    // forward. Keeping the URL for replay would let a wipe from the lock
    // screen be followed by the erased invitation being written back.
    // Deferring navigation also avoids an issue with too fast unlocking via
    // Face ID.
    // While a send waits for the network its screen stays: the invitation is stored, and Home
    // is not brought forward.
    if (DWSendInFlight.isActive) {
        DWLog(@"Invitation: stored without switching to Home, a send is waiting for the network");
        [DWInvitationEntry receive:url presenter:nil];
        return;
    }

    BOOL isLocked = [self.model shouldShowLockScreen] || self.lockController;
    if (isLocked) {
        if ([DWInvitationEntry receive:url presenter:nil]) {
            self.showsInvitationAfterUnlock = YES;
        }
        return;
    }

    if ([DWInvitationEntry receive:url presenter:self]) {
        [self.mainController showHomeForInvitation];
    }
}
#endif

- (void)handleURL:(NSURL *)url {
    NSAssert([NSThread isMainThread], @"Main thread is assumed here");

    // While a send waits for the network, a link would replace the screen its outcome shows on,
    // or start a second payment. It is refused; the wait is usually under a second.
    if (DWSendInFlight.isActive) {
        DWLog(@"URL: dropped, a send is waiting for the network (scheme %@)", url.scheme);
        return;
    }

    // Defer URL until unlocked. Only the first one is kept; any later URL
    // that arrives while locked is dropped, never handled behind the lock.
    // This also prevents an issue with too fast unlocking via Face ID.
    BOOL isLocked = [self.model shouldShowLockScreen] || self.lockController;
    if (isLocked) {
        if (self.deferredURLToProcess == nil) {
            self.deferredURLToProcess = url;
            DWLog(@"URL: deferred until unlock (scheme %@)", url.scheme);
        }
        else {
            DWLog(@"URL: dropped, another one is already waiting for unlock (scheme %@)", url.scheme);
        }
        return;
    }

    [self processURL:url];
}

/// Acts on `url` without the lock check: callers have checked the wallet is
/// unlocked.
- (void)processURL:(NSURL *)url {
    DWURLAction *action = [DWURLParser actionForURL:url];
    if (!action) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:NSLocalizedString(@"Unsupported URL", nil)
                             message:url.absoluteString
                      preferredStyle:UIAlertControllerStyleAlert];
        UIAlertAction *okAction = [UIAlertAction
            actionWithTitle:NSLocalizedString(@"OK", nil)
                      style:UIAlertActionStyleCancel
                    handler:nil];

        [alert addAction:okAction];

        UIApplication *application = [UIApplication sharedApplication];
        UIViewController *presentingController = [application.keyWindow.rootViewController topController];
        [presentingController presentViewController:alert animated:YES completion:nil];

        return;
    }

    if ([action isKindOfClass:DWURLScanQRAction.class]) {
        [self.mainController performScanQRCodeAction];
    }
    else if ([action isKindOfClass:DWURLIntegrationAction.class]) {
        NSURL *url = [(DWURLIntegrationAction *)action url];
        [[NSNotificationCenter defaultCenter] postNotificationName:NSNotification.authURLReceived object:url];
    }
    else if ([action isKindOfClass:DWURLRequestAction.class]) {
        [DWURLRequestHandler handleURLRequest:(DWURLRequestAction *)action];
    }
    else if ([action isKindOfClass:DWURLPayAction.class]) {
        NSURL *paymentURL = [(DWURLPayAction *)action paymentURL];
        [self.mainController performPayTo:paymentURL];
    }
    else if ([action isKindOfClass:DWURLDashConnectAction.class]) {
        [self.mainController openDashConnect:[(DWURLDashConnectAction *)action uri]];
    }
    else {
        NSAssert(NO, @"Unhandled action", action);
    }
}

- (void)openPaymentsScreen {
    // This method is used to simulate user action in onboarding
    // Root controller configured to be non-lockable, so these controllers should be nil
    NSAssert(self.lockController == nil, @"Inconsistent state");
    NSAssert(self.displayedLockNavigationController == nil, @"Inconsistent state");
    NSAssert([self.model shouldShowLockScreen] == NO, @"Iconsistent state");

    [self.mainController openPaymentsScreen];
}

- (void)closePaymentsScreen {
    // This method is used to simulate user action in onboarding
    // Root controller configured to be non-lockable, so these controllers should be nil
    NSAssert(self.lockController == nil, @"Inconsistent state");
    NSAssert(self.displayedLockNavigationController == nil, @"Inconsistent state");
    NSAssert([self.model shouldShowLockScreen] == NO, @"Iconsistent state");

    [self.mainController closePaymentsScreen];
}

#pragma mark - Life Cycle

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor dw_backgroundColor];

    const CGRect screenBounds = [UIScreen mainScreen].bounds;
    UIWindow *lockWindow = [[UIWindow alloc] initWithFrame:screenBounds];
    lockWindow.backgroundColor = [UIColor blackColor];
    lockWindow.windowLevel = UIWindowLevelNormal;
    [DWWalletLifecycleOverlayBridge setLockScreenVisible:[self.model shouldShowLockScreen]];
    self.lockWindow = lockWindow;

    // Display main controller initially if there is a wallet and lock screen is disabled
    // Otherwise main controller will be set as current in `lockScreenViewControllerDidUnlock:`
    const BOOL hasAWallet = self.model.hasAWallet;
    UIViewController *controller = nil;
    if (hasAWallet) {
        if (![self.model shouldShowLockScreen]) {
            controller = [self mainController];
        }
    }
    // A DashSync-era wallet in the keychain with the async key migrator
    // still running means "no wallet" is a lie about to become true.
    // Deciding now would show Create/Recover to an upgrading user whose
    // wallet is milliseconds from appearing — and route their typed
    // phrase into the recover screen's wipe branch. Hand the launch to the
    // migration hold: it keeps the launch background, shows progress and a
    // blocking Try Again card on failure, and calls back only once a wallet
    // is present or there is nothing to migrate. Setup is never offered
    // while the old wallet is still in the keychain.
    const BOOL keyMigrationPending =
        !hasAWallet && [DWSwiftDashSDKKeyMigrator legacyWalletMaterialPendingMigration];
    if (!hasAWallet && !keyMigrationPending) {
        controller = [self setupController];
    }

    if (controller) {
        [self transitionToController:controller];
    }

    if (keyMigrationPending) {
        __weak typeof(self) weakSelf = self;
        [DWLegacyWalletMigrationLaunchHold beginWithCompletion:^(BOOL migratedWalletPresent) {
            [weakSelf presentInitialControllerAfterKeyMigration:migratedWalletPresent];
        }];
    }

    if (hasAWallet) {
        // Lock controller will be shown in applicationDidBecomeActiveNotification.
        // INFO: If we make the lockWindow key and visisble before our main window gets properly initialized
        // it will lead to weird bugs with keyboard (lockWindow will be visible, but main window remain key).
        //
        // Temporary cover root controller with overlay. It will be hidden after unlocking or
        // when unlocking is not needed
        UIImageView *overlayImageView = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"image_bg"]];
        overlayImageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        overlayImageView.frame = screenBounds;
        overlayImageView.contentMode = UIViewContentModeScaleAspectFill;
        [self.view addSubview:overlayImageView];
        self.overlayImageView = overlayImageView;
    }

    NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
    [notificationCenter addObserver:self
                           selector:@selector(applicationDidBecomeActiveNotification)
                               name:UIApplicationDidBecomeActiveNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(applicationWillResignActiveNotification)
                               name:UIApplicationWillResignActiveNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(applicationWillEnterForegroundNotification)
                               name:UIApplicationWillEnterForegroundNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(applicationDidEnterBackgroundNotification)
                               name:UIApplicationDidEnterBackgroundNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(windowDidBecomeKeyNotification:)
                               name:UIWindowDidBecomeKeyNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(sendInFlightDidBeginNotification)
                               name:DWSendInFlight.didBeginNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(sendInFlightDidEndNotification)
                               name:DWSendInFlight.didEndNotification
                             object:nil];

    __weak typeof(self) weakSelf = self;
    self.model.currentNetworkDidChangeBlock = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        // reset main controller stack
        strongSelf->_mainController = nil;

        UIViewController *controller = [strongSelf mainController];
        [strongSelf transitionToController:controller
                            transitionType:DWContainerTransitionType_ScaleAndCrossDissolve];
    };
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];

    if (!self.model.walletOperationAllowed) {
        [self showDevicePasscodeAlert];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];

    // If this controller was installed after launch (post-onboarding
    // setLaunchingAsDeferredController chain), perform the missed
    // UIApplicationDidBecomeActiveNotification notification action
    if (self.launchingWasDeferred) {
        self.launchingWasDeferred = NO;

        [self applicationDidBecomeActiveNotification];
    }
}

#pragma mark - Key migration launch hold

/// Completion of the migration hold: present the initial controller the
/// normal launch decision would have picked. Main (behind the lock screen —
/// `PinStore` reads DashSync's PIN records in place, so the migrated wallet
/// keeps its old PIN) when the wallet landed; setup only when the hold
/// reports that nothing was left to migrate. A failed import never reaches
/// this method — the hold keeps its blocking card up until a retry lands.
- (void)presentInitialControllerAfterKeyMigration:(BOOL)migratedWalletPresent {
    if (migratedWalletPresent && self.model.hasAWallet) {
        if ([self.model shouldShowLockScreen]) {
            [self showLockControllerIfNeeded];
        }
        else {
            [self transitionToController:[self mainController]];
        }
    }
    else {
        [self transitionToController:[self setupController]];
    }
}

#pragma mark - DWSetupViewControllerDelegate

- (void)setupViewControllerDidFinish:(DWSetupViewController *)controller {
    [self.model setupDidFinish];

    UIViewController *mainController = self.mainController;
    [self transitionToController:mainController
                  transitionType:DWContainerTransitionType_ScaleAndCrossDissolve];

#if DASHPAY
    [DWInvitationEntry walletSetupDidFinish];
    [DWInvitationEntry presentHeldNoticeFrom:self];
#endif
}

#pragma mark - DWWipeDelegate

- (void)didWipeWallet {
    // Nothing received before the wipe may be acted on after it.
    self.showsInvitationAfterUnlock = NO;
    self.deferredURLToProcess = nil;
#if DASHPAY
    [DWInvitationEntry discardHeldNotice];
#endif

    UIViewController *setupController = [self setupController];
    [self transitionToController:setupController
                  transitionType:DWContainerTransitionType_ScaleAndCrossDissolve];


    [self.model.homeModel walletDidWipe];
    // reset main controller stack
    _mainController = nil;
}

/// Coordinated path for an already-confirmed Delete All. Unlike the legacy
/// `didWipeWallet` notification, this transitions to the setup screen BEFORE
/// deleting state, then blocks that screen with a HUD until the SDK wiper's
/// FIFO barrier has completed. This avoids displaying a tappable-looking
/// onboarding screen while synchronous SDK deletion still occupies MainActor.
- (void)beginWipeWallet {
    [self beginWipeWalletWithAuthorization:DWSwiftDashSDKWalletWipeAuthorizationConfirmedDeleteAll];
}

- (void)beginDebugWipeWallet {
    [self beginWipeWalletWithAuthorization:DWSwiftDashSDKWalletWipeAuthorizationDebugReset];
}

- (void)beginWipeWalletWithAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization {
    if (self.walletWipeInProgress) {
        return;
    }
    // The admission gate rejects while another lifecycle operation (network
    // or wallet switch, removal) is in flight — a concurrent wipe would
    // mutate wallet state under that operation's teardown/rebuild. On
    // success the app-wide overlay window shows the blocking wipe card
    // (shared with network/wallet switches), replacing the screen-local HUD.
    if (![DWWalletLifecycleOverlayBridge beginWipingWithTitle:nil]) {
        // A silently swallowed confirm on a destructive action is worse than
        // a redundant alert — say why nothing happened.
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:nil
                                                message:NSLocalizedString(@"Another wallet operation is already in progress.", nil)
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"OK", nil)
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        [self.currentController presentViewController:alert animated:YES completion:nil];
        return;
    }
    self.walletWipeInProgress = YES;

    UIViewController *setupController = [self setupController];
    [self transitionToController:setupController
                  transitionType:DWContainerTransitionType_WithoutAnimation];

    [self.model.homeModel walletDidWipe];
    _mainController = nil;

    __weak typeof(self) weakSelf = self;
    // The SDK delete is synchronous on MainActor. Let UIKit commit the setup
    // screen and the overlay first; otherwise the first visible frame is only
    // drawn after the blocking deletion has already finished.
    dispatch_time_t startTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC));
    dispatch_after(startTime, dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) {
            // The gate was already taken above — release it, or `.wiping`
            // (and its blocking overlay) would outlive a wipe that never
            // started.
            [DWWalletLifecycleOverlayBridge finishWiping];
            return;
        }

        [DWSwiftDashSDKWalletWiper wipeWalletWithAuthorization:authorization];
        [DWSwiftDashSDKWalletWiper waitForPendingWipeWithCompletion:^(BOOL wipeSucceeded) {
            // Drop the overlay before anything self-dependent: the wiping
            // phase must never outlive the barrier, even if this controller
            // has gone away by the time it completes.
            [DWWalletLifecycleOverlayBridge finishWiping];
            typeof(self) completedSelf = weakSelf;
            if (completedSelf == nil) {
                return;
            }
            completedSelf.walletWipeInProgress = NO;
            if (!wipeSucceeded) {
                [completedSelf presentWalletWipeFailureForAuthorization:authorization];
            }
        }];
    });
}

- (void)presentWalletWipeFailureForAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:NSLocalizedString(@"Couldn’t Delete All Wallets", nil)
                                            message:NSLocalizedString(@"Not all wallets could be deleted. Please try again.", nil)
                                     preferredStyle:UIAlertControllerStyleAlert];

    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Retry", nil)
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *_Nonnull action) {
                                                [weakSelf beginWipeWalletWithAuthorization:authorization];
                                            }]];
    [self.currentController presentViewController:alert animated:YES completion:nil];
}

#pragma mark - DWLockScreenViewControllerDelegate

- (void)lockScreenViewControllerDidUnlock:(DWLockScreenViewController *)controller {
    NSParameterAssert(self.displayedLockNavigationController);

    [self hideAndRemoveOverlayImageView];

    if (self.currentController == nil) {
        UIViewController *controller = [self mainController];
        [self transitionToController:controller];
    }

    [UIView animateWithDuration:UNLOCK_ANIMATION_DURATION
        animations:^{
            self.lockWindow.alpha = 0.0;
        }
        completion:^(BOOL finished) {
            self.lockWindow.rootViewController = nil;
            self.lockWindow.hidden = YES;
            self.lockWindow.alpha = 1.0;
            [DWWalletLifecycleOverlayBridge setLockScreenVisible:NO];

            // A Face ID unlock needs no touch, so it can end while a send still waits for the
            // network: the held link is then dropped like one that arrives during the wait.
            if (DWSendInFlight.isActive && (self.deferredURLToProcess || self.showsInvitationAfterUnlock)) {
                DWLog(@"URL: held link dropped at unlock, a send is waiting for the network");
                self.deferredURLToProcess = nil;
                self.showsInvitationAfterUnlock = NO;
            }
            BOOL showsInvitation = NO;
#if DASHPAY
            showsInvitation = self.showsInvitationAfterUnlock;
            self.showsInvitationAfterUnlock = NO;
            if (showsInvitation) {
                [self.mainController showHomeForInvitation];
            }
            // Explain a link refused while locked (already has a username,
            // another invitation pending, could not be saved). Not over a send that waits for the
            // network: the notice stays held for the next unlock.
            if (!DWSendInFlight.isActive) {
                [DWInvitationEntry presentHeldNoticeFrom:self];
            }
#endif
            // The lock check is skipped on purpose: the lock controller may
            // still be alive here, and the URL was already held for this unlock.
            NSURL *deferredURL = self.deferredURLToProcess;
            self.deferredURLToProcess = nil;
            if (!showsInvitation && deferredURL) {
                [self processURL:deferredURL];
            }

            NSString *sendAddress = self.deferredSendAddress;
            uint64_t sendAmount = self.deferredSendAmount;
            DWPaymentIntent *sendIntent = self.deferredSendPaymentIntent;
            [self clearDeferredSend];
            if (!showsInvitation && !deferredURL && sendAddress) {
                [self.mainController performSendToAddress:sendAddress
                                                   amount:sendAmount
                                            paymentIntent:sendIntent];
            }

            [[NSNotificationCenter defaultCenter] postNotificationName:DWAppDidUnlockNotification
                                                                object:nil];
        }];
}

- (void)lockScreenViewController:(DWLockScreenViewController *)controller
         didRequestSendToAddress:(NSString *)address
                          amount:(uint64_t)amount
                   paymentIntent:(nullable DWPaymentIntent *)paymentIntent {
    self.deferredSendAddress = address;
    self.deferredSendAmount = amount;
    self.deferredSendPaymentIntent = paymentIntent;
}

- (void)clearDeferredSend {
    self.deferredSendAddress = nil;
    self.deferredSendAmount = 0;
    self.deferredSendPaymentIntent = nil;
}

#pragma mark - Send in flight

/// A window of its own, above the app and the lock screen and below the lifecycle overlay: the
/// screen the send runs on may be covered or gone, and no touch may reach any screen until the
/// outcome. It never becomes key.
- (void)sendInFlightDidBeginNotification {
    if (self.sendingWindow) {
        return;
    }
    UIWindowScene *scene = self.view.window.windowScene;
    UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                             : [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.windowLevel = UIWindowLevelNormal + 1;
    window.backgroundColor = [UIColor clearColor];
    DWSendingWindowController *root = [[DWSendingWindowController alloc] init];
    UIStatusBarManager *statusBar = scene.statusBarManager;
    root.shownStatusBarStyle = statusBar ? statusBar.statusBarStyle : UIStatusBarStyleDefault;
    root.shownStatusBarHidden = statusBar ? statusBar.isStatusBarHidden : NO;
    root.view.backgroundColor = [UIColor clearColor];
    window.rootViewController = root;
    window.accessibilityViewIsModal = YES;
    window.hidden = NO;
    self.sendingWindow = window;

    NSString *message = NSLocalizedString(@"Sending", nil);
    UIViewController *sending = [DWSendingViewFactory makeControllerWithMessage:message];
    [root addChildViewController:sending];
    sending.view.frame = root.view.bounds;
    sending.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root.view addSubview:sending.view];
    [sending didMoveToParentViewController:root];
    // A screen change moves VoiceOver onto the new window and speaks the message.
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, message);
}

- (void)sendInFlightDidEndNotification {
    if (!self.sendingWindow) {
        return;
    }
    self.sendingWindow.hidden = YES;
    self.sendingWindow = nil;
    // VoiceOver goes back to the screen under it; an outcome shown next moves it on.
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, nil);
#if DASHPAY
    // An invitation refused during the wait, once unlocked, is explained after the outcome:
    // late enough for the outcome's own presentation to have settled. While locked it stays
    // held for the unlock.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SEND_OUTCOME_SETTLE_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       __strong typeof(weakSelf) strongSelf = weakSelf;
                       if (strongSelf == nil || DWSendInFlight.isActive || strongSelf.displayedLockNavigationController) {
                           return;
                       }
                       [DWInvitationEntry presentHeldNoticeFrom:strongSelf];
                   });
#endif
}

- (void)lockScreenViewControllerDidWipe:(DWLockScreenViewController *)controller {
    NSParameterAssert(self.displayedLockNavigationController);
    [self clearDeferredSend];

    [self hideAndRemoveOverlayImageView];

    self.lockWindow.rootViewController = nil;
    self.lockWindow.hidden = YES;
    self.lockWindow.alpha = 1.0;
    [DWWalletLifecycleOverlayBridge setLockScreenVisible:NO];

    // The support recovery controller reports success only after the serial
    // wiper has completed. Transition to setup without issuing a second wipe.
    [self didWipeWallet];
}

#pragma mark - Notifications

- (void)applicationDidBecomeActiveNotification {
    [self showLockControllerIfNeeded];
}

- (void)applicationDidEnterBackgroundNotification {
}

- (void)applicationWillEnterForegroundNotification {
}

- (void)applicationWillResignActiveNotification {
    [self.model applicationWillResignActiveNotification];
}

- (void)windowDidBecomeKeyNotification:(NSNotification *)notification {
    // Keeps the displayed lock window key. The post-onboarding reinstall flow
    // (Keep Wallet → transitionToAppRoot → deferred
    // applicationDidBecomeActiveNotification) calls makeKeyAndVisible while the
    // onboarding container transition and the Keep/Delete alert teardown are
    // still in flight; their completion can hand key status back to the main
    // window. The lock screen then stays visible but keyboard/first-responder
    // input routes to the main window underneath — the failure mode described
    // by the INFO note in viewDidLoad. Whenever the main window becomes key
    // while the lock window is displayed, take key (and front) back.
    UIWindow *mainWindow = (UIWindow *)notification.object;
    if (mainWindow != self.view.window) {
        return;
    }
    if (self.displayedLockNavigationController == nil || self.lockWindow.hidden) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        // Re-validate before acting: only take key back if the main window
        // still holds it. If key has already moved to another window
        // (software keyboard, LocalAuthentication prompt), leave it alone —
        // a later steal by the main window fires this observer again.
        if (mainWindow != strongSelf.view.window || !mainWindow.isKeyWindow) {
            return;
        }
        if (strongSelf.displayedLockNavigationController != nil &&
            !strongSelf.lockWindow.hidden &&
            !strongSelf.lockWindow.isKeyWindow) {
            [strongSelf.lockWindow makeKeyAndVisible];
        }
    });
}

#pragma mark - Demo Mode

- (BOOL)demoMode {
    return NO;
}

- (void)setDemoDelegate:(nullable id<DWDemoDelegate>)demoDelegate {
    NSAssert(self.demoMode, @"Invalid usage. Demo delegate is to be used in the onboarding");

    _demoDelegate = demoDelegate;
}

#pragma mark - Private

- (void)showLockControllerIfNeeded {
    if (self.displayedLockNavigationController) {
        return;
    }

    if (![self.model shouldShowLockScreen]) {
        [DWWalletLifecycleOverlayBridge setLockScreenVisible:NO];
        [self hideAndRemoveOverlayImageView];

        return;
    }

    [self showLockControllerWithMode:DWLockScreenViewControllerUnlockMode_Instantly];
}

- (void)hideAndRemoveOverlayImageView {
    self.overlayImageView.hidden = YES;
    [self.overlayImageView removeFromSuperview];
    self.overlayImageView = nil;
}

- (void)showDevicePasscodeAlert {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:NSLocalizedString(@"Turn device passcode on", @"Alert title")
                         message:NSLocalizedString(@"A device passcode is needed to safeguard your wallet. Go to settings and turn passcode on to continue.", nil)
                  preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *closeButton = [UIAlertAction
        actionWithTitle:NSLocalizedString(@"Close App", nil)
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *action) {
                    [[NSNotificationCenter defaultCenter] postNotificationName:DWApp.applicationTerminationRequestNotification
                                                                        object:nil];
                }];
    [alert addAction:closeButton];
    [self presentViewController:alert animated:NO completion:nil];
}

- (UIViewController *)setupController {
    DWSetupViewController *controller = [DWSetupViewController controller];
    controller.delegate = self;

    if (self.launchingWasDeferred) {
        [controller setLaunchingAsDeferredController];
    }

    DWNavigationController *navigationController = [[DWNavigationController alloc] initWithRootViewController:controller];

    return navigationController;
}

- (MainTabbarController *)mainController {
    if (_mainController == nil) {
        id<DWHomeProtocol> homeModel = self.model.homeModel;
        MainTabbarController *controller = [[MainTabbarController alloc] initWithHomeModel:self.model.homeModel];
        controller.wipeDelegate = self;
        controller.isDemoMode = self.demoMode;
        controller.demoDelegate = self.demoDelegate;

        _mainController = controller;
    }

    return _mainController;
}

- (void)showLockControllerWithMode:(DWLockScreenViewControllerUnlockMode)mode {
    NSAssert(self.displayedLockNavigationController == nil, @"Inconsistent state");

    id<DWHomeProtocol> homeModel = self.model.homeModel;
    id<DWPayModelProtocol> payModel = homeModel.payModel;
    DWLockScreenViewController *controller = [DWLockScreenViewController lockScreenWithUnlockMode:mode
                                                                                         payModel:payModel];
    controller.delegate = self;

    DWNavigationController *navigationController =
        [[DWNavigationController alloc] initWithRootViewController:controller];
    navigationController.modalPresentationStyle = UIModalPresentationFullScreen;

    [DWWalletLifecycleOverlayBridge setLockScreenVisible:YES];
    // A window created without a scene is not shown; attach it to the app window's scene.
    if (self.lockWindow.windowScene == nil) {
        self.lockWindow.windowScene = self.view.window.windowScene
                                          ?: [UIApplication sharedApplication].delegate.window.windowScene;
    }
    self.lockWindow.rootViewController = navigationController;
    [self.lockWindow makeKeyAndVisible];

    self.lockController = controller;
    self.displayedLockNavigationController = navigationController;
}

@end

NS_ASSUME_NONNULL_END
