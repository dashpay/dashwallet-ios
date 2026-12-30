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
#import "DWUIKit.h"
#import "DWURLParser.h"
#import "DWURLRequestHandler.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

NSNotificationName const DWAppDidUnlockNotification = @"DWAppDidUnlockNotification";
NSNotificationName const DWAppDidCheckLockOnActivationNotification = @"DWAppDidCheckLockOnActivationNotification";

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

/// The one payment entry held for the unlock: a link (`NSURL`) opened while locked, or a code scanned on the lock
/// screen (`DWPaymentInput`). One slot: a later link never replaces what is held; a scan on the lock screen, a
/// deliberate act in the wallet itself, replaces either kind.
@property (nullable, nonatomic, strong) id heldPaymentEntry;
/// An invitation arrived while locked: it is already stored; after unlock
/// only Home is brought forward. The link itself (a voucher key) is never
/// kept for replay.
@property (nonatomic, assign) BOOL showsInvitationAfterUnlock;
@property (nonatomic, assign) BOOL walletWipeInProgress;

- (void)beginWipeWalletWithAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization;
- (void)presentWalletWipeFailureForAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization;

@property (nonatomic, assign) BOOL launchingWasDeferred;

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
        [[DWDashConnectInbox shared] noteMissedLink:url];
        return;
    }

    // Defer URL until unlocked: a link opens Send, which shows the source balances and may contact a merchant, so
    // nothing of it runs while locked. Only the first entry is kept, and a later DashConnect link apart from it: any
    // other later link is dropped, never handled behind the lock and never replacing what is already held. A code
    // scanned on the lock screen does replace it (`didHoldScannedInputForUnlock:`).
    // This also prevents an issue with too fast unlocking via Face ID.
    BOOL isLocked = [self.model shouldShowLockScreen] || self.lockController;
    if (isLocked) {
        [self holdForUnlock:url];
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
            alertControllerWithTitle:NSLocalizedString(@"Unsupported URL", @"Alert title when the app is opened with a link it does not support. URL = a web link.")
                             message:url.absoluteString
                      preferredStyle:UIAlertControllerStyleAlert];
        UIAlertAction *okAction = [UIAlertAction
            actionWithTitle:NSLocalizedString(@"OK", @"Button that closes an alert or message after the user has read it.")
                      style:UIAlertActionStyleCancel
                    handler:nil];

        [alert addAction:okAction];

        UIApplication *application = [UIApplication sharedApplication];
        UIViewController *presentingController = [application.keyWindow.rootViewController topController];
        [presentingController presentViewController:alert animated:YES completion:nil];

        return;
    }

    if ([action isKindOfClass:DWURLScanQRAction.class]) {
        [DWExternalSendLauncher routeScannerOn:self.mainController
                                      isLocked:[self lockCheck]
                                 holdForUnlock:^{
                                     [self holdForUnlock:url];
                                 }];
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
        [DWExternalSendLauncher routeLink:paymentURL
                                       on:self.mainController
                                 isLocked:[self lockCheck]
                            holdForUnlock:^{
                                [self holdForUnlock:url];
                            }];
    }
    else if ([action isKindOfClass:DWURLDashConnectAction.class] && [DWExternalSendLauncher isRoutePending]) {
        // The modals being cleared for a payment would take the request's sheet with them.
        [self noteMissedEntry:url];
        [self presentMissedRequestNoticeOnceSettled];
    }
    else if ([action isKindOfClass:DWURLDashConnectAction.class]) {
        [self.mainController openDashConnect:[(DWURLDashConnectAction *)action uri]];
    }
    else {
        NSAssert(NO, @"Unhandled action", action);
    }
}

/// A wipe or a network switch: nothing received before it (an entry held for the unlock, an invitation to bring
/// forward or explain, an entry waiting for the modals to clear) is acted on after it. The one reset every such
/// boundary calls.
- (void)resetUnlockHolders {
    self.showsInvitationAfterUnlock = NO;
    self.heldPaymentEntry = nil;
#if DASHPAY
    [DWInvitationEntry discardHeldNotice];
#endif
    [[DWDashConnectInbox shared] discard];
    [DWExternalSendLauncher cancelPendingRoute];
}

/// Whether the app is locked now: an entry routed while it locked is held for the unlock instead.
- (BOOL (^)(void))lockCheck {
    __weak typeof(self) weakSelf = self;
    return ^BOOL {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        return strongSelf == nil || [strongSelf.model shouldShowLockScreen] || strongSelf.lockController != nil;
    };
}

/// Holds `entry` for the unlock when nothing is held: a link opened while locked, or an entry the router hands back
/// because the app locked while it cleared the modals. Only a code scanned on the lock screen replaces what is held
/// (`didHoldScannedInputForUnlock:`). A DashConnect link that is not the first waits in `DWDashConnectInbox`, also when
/// what came first is a code scanned for DashConnect, which waits there.
- (void)holdForUnlock:(id)entry {
    if (self.heldPaymentEntry != nil || ([DWDashConnectInbox shared].isHolding && [self opensDashConnect:entry])) {
        DWLog(@"Entry not first, another one is already waiting for unlock");
        if ([entry isKindOfClass:[NSURL class]]) {
            [[DWDashConnectInbox shared] holdLink:entry];
        }
        return;
    }
    DWLog(@"Entry deferred until unlock");
    self.heldPaymentEntry = entry;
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
                           selector:@selector(sendInFlightDidEndNotification)
                               name:DWSendInFlight.didEndNotification
                             object:nil];
    [notificationCenter addObserver:self
                           selector:@selector(presentMissedRequestNoticeOnceSettled)
                               name:DWDashConnectInbox.requestWasMissedNotification
                             object:nil];

    __weak typeof(self) weakSelf = self;
    self.model.currentNetworkDidChangeBlock = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        [strongSelf resetUnlockHolders];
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
    [self resetUnlockHolders];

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
                                                message:NSLocalizedString(@"Another wallet operation is already in progress.",
                                                                          @"Wallet switch, delete or wipe: error when another wallet operation is still running.")
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"OK", @"Button that closes an alert or message after the user has read it.")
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
    [self resetUnlockHolders];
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
        [UIAlertController alertControllerWithTitle:NSLocalizedString(@"Couldn’t Delete All Wallets", @"Wipe all wallets: alert title, some wallets could not be deleted.")
                                            message:NSLocalizedString(@"Not all wallets could be deleted. Please try again.",
                                                                      @"Wipe all wallets: alert message under 'Couldn’t Delete All Wallets'.")
                                     preferredStyle:UIAlertControllerStyleAlert];

    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Retry", @"Button, a verb: try the failed action again.")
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
            // The lock is gone: a link replayed below is routed as one in the unlocked app, and one the router
            // defers again (the session ended meanwhile) is kept for the next unlock.
            self.lockController = nil;
            self.displayedLockNavigationController = nil;
            [DWWalletLifecycleOverlayBridge setLockScreenVisible:NO];

            // A Face ID unlock needs no touch, so it can end while a send still waits for the
            // network: the held link is then dropped like one that arrives during the wait.
            if (DWSendInFlight.isActive && (self.heldPaymentEntry || self.showsInvitationAfterUnlock)) {
                DWLog(@"URL: held entry dropped at unlock, a send is waiting for the network");
                [self noteMissedEntry:self.heldPaymentEntry];
                self.heldPaymentEntry = nil;
                self.showsInvitationAfterUnlock = NO;
            }
            BOOL showsInvitation = NO;
#if DASHPAY
            showsInvitation = self.showsInvitationAfterUnlock;
            self.showsInvitationAfterUnlock = NO;
            if (showsInvitation) {
                [self.mainController showHomeForInvitation];
            }
#endif
            // A scan or link held for the unlock opens only while the session that unlocked is still current: if
            // the app went to the background past the auto-lock meanwhile, both stay held for the next unlock.
            // A scan opens even when an invitation brought Home forward (its card stays there); a link does not
            // then, as before. Both are routed: every modal is cleared first, then Send opens; the router holds the
            // entry again if the app locked meanwhile.
            // Of the DashConnect requests that waited (codes scanned on the lock screen, links) the first opens, but
            // not over a payment that opens now: the user is told about every one that does not open.
            void (^openHeldEntry)(void) = ^{
                if ([self.model shouldShowLockScreen]) {
                    return;
                }
                id heldEntry = self.heldPaymentEntry;
                self.heldPaymentEntry = nil;
                BOOL opensPayment = !showsInvitation && [self opensPayment:heldEntry];
                BOOL opensRequest = !showsInvitation && [self opensDashConnect:heldEntry];
                if ([heldEntry isKindOfClass:[DWPaymentInput class]]) {
                    opensPayment = YES;
                    [DWExternalSendLauncher routeScanned:heldEntry
                                                      on:self.mainController
                                                isLocked:[self lockCheck]
                                           holdForUnlock:^{
                                               [self holdForUnlock:heldEntry];
                                           }];
                }
                else if ([heldEntry isKindOfClass:[NSURL class]]) {
                    if (showsInvitation) {
                        DWLog(@"Held link not opened: an invitation shows after this unlock");
                        [self noteMissedEntry:heldEntry];
                    }
                    else {
                        [self processURL:heldEntry];
                    }
                }
                [[DWDashConnectInbox shared] openHeldUnlessPaying:opensPayment
                                                           afterRequest:opensRequest
                                                              scansOnly:showsInvitation];
                [self presentMissedRequestNoticeOnceSettled];
            };
#if DASHPAY
            // Explain a link refused while locked (already has a username, another invitation pending, could not be
            // saved) only at an unlock with no entry held or being routed, while the app stays unlocked: what an
            // entry opens (Send, Connections, a refusal Toast) or the dismissals it causes would take the notice
            // away unread or cover it. Otherwise the notice stays held for a later unlock, until the app quits, a
            // wipe or a network switch, or a newer receipt taken while locked or onboarding replaces it.
            BOOL showsHeldNotice = self.heldPaymentEntry == nil && ![DWDashConnectInbox shared].isHolding &&
                                   ![self.model shouldShowLockScreen] && ![DWExternalSendLauncher isRoutePending] &&
                                   !DWSendInFlight.isActive;
            if (showsHeldNotice) {
                [DWInvitationEntry presentHeldNoticeFrom:self];
            }
            openHeldEntry();
#else
            openHeldEntry();
#endif

            [[NSNotificationCenter defaultCenter] postNotificationName:DWAppDidUnlockNotification
                                                                object:nil];
        }];
}

- (void)lockScreenViewController:(DWLockScreenViewController *)controller
    didHoldScannedInputForUnlock:(DWPaymentInput *)paymentInput {
    if (self.heldPaymentEntry != nil) {
        DWLog(@"Scan on the lock screen replaces the entry waiting for unlock");
        [self noteMissedEntry:self.heldPaymentEntry];
    }
    self.heldPaymentEntry = paymentInput;
}

#pragma mark - DashConnect requests that did not open

/// `entry` will not open: if it is a DashConnect link, the user is told once nothing covers the notice.
- (void)noteMissedEntry:(nullable id)entry {
    if ([entry isKindOfClass:[NSURL class]]) {
        [[DWDashConnectInbox shared] noteMissedLink:entry];
    }
}

/// Whether the held link `entry` opens Send or a scanner.
- (BOOL)opensPayment:(nullable id)entry {
    if (![entry isKindOfClass:[NSURL class]]) {
        return NO;
    }
    DWURLAction *action = [DWURLParser actionForURL:entry];
    return [action isKindOfClass:DWURLPayAction.class] || [action isKindOfClass:DWURLScanQRAction.class];
}

/// Whether the held link `entry` is a DashConnect request.
- (BOOL)opensDashConnect:(nullable id)entry {
    return [entry isKindOfClass:[NSURL class]] &&
           [[DWURLParser actionForURL:entry] isKindOfClass:DWURLDashConnectAction.class];
}

/// Tells the user about a DashConnect request that did not open, once the screen has settled: not while an entry clears
/// the modals or a screen still comes up, which would take the notice away unread. While the app is locked or a send
/// waits for the network it stays, and the unlock or the end of the send calls this again.
- (void)presentMissedRequestNoticeOnceSettled {
    if (![DWDashConnectInbox shared].hasMissedOne) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SEND_OUTCOME_SETTLE_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       __strong typeof(weakSelf) strongSelf = weakSelf;
                       if (strongSelf == nil || DWSendInFlight.isActive || [strongSelf lockCheck]()) {
                           return;
                       }
                       if (![DWExternalSendLauncher isRoutePending]) {
                           [[DWDashConnectInbox shared] presentMissedNoticeFrom:strongSelf];
                       }
                       [strongSelf presentMissedRequestNoticeOnceSettled];
                   });
}

#pragma mark - Send in flight

- (void)sendInFlightDidEndNotification {
    [self presentMissedRequestNoticeOnceSettled];
#if DASHPAY
    // An invitation refused during the wait, once unlocked, is explained after the outcome:
    // late enough for the outcome's own presentation to have settled. While locked, or while an
    // entry is held or being routed, it stays held, as at an unlock.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SEND_OUTCOME_SETTLE_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       __strong typeof(weakSelf) strongSelf = weakSelf;
                       if (strongSelf == nil || DWSendInFlight.isActive || strongSelf.displayedLockNavigationController ||
                           strongSelf.heldPaymentEntry != nil || [DWExternalSendLauncher isRoutePending]) {
                           return;
                       }
                       [DWInvitationEntry presentHeldNoticeFrom:strongSelf];
                   });
#endif
}

- (void)lockScreenViewControllerDidWipe:(DWLockScreenViewController *)controller {
    NSParameterAssert(self.displayedLockNavigationController);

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
    [[NSNotificationCenter defaultCenter] postNotificationName:DWAppDidCheckLockOnActivationNotification object:nil];
}

- (void)applicationDidEnterBackgroundNotification {
}

- (void)applicationWillEnterForegroundNotification {
}

- (void)applicationWillResignActiveNotification {
    // Until the next activation's lock decision, the lock state of this one no longer holds.
    [DWWalletLifecycleOverlayBridge markLockDecisionPending];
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
        alertControllerWithTitle:NSLocalizedString(@"Turn device passcode on", @"App launch: alert title when the device has no passcode set.")
                         message:NSLocalizedString(@"A device passcode is needed to safeguard your wallet. Go to settings and turn passcode on to continue.",
                                                   @"App launch: alert message shown when the device has no passcode set; the wallet does not open without one.")
                  preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *closeButton = [UIAlertAction
        actionWithTitle:NSLocalizedString(@"Close App", @"Security alert (jailbroken device or no device passcode): button, a verb phrase: quit the app.")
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
