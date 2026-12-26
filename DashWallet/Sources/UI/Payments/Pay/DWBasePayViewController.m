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

#import "DWBasePayViewController.h"

#import "DWPayModelProtocol.h"
#import "DWPaymentInputBuilder.h"
#import "DWPaymentProcessor.h"
#import "DWUIKit.h"
#import "UIView+DWHUD.h"
#import "UIViewController+DWEmbedding.h"
#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN

@interface DWBasePayViewController () <SuccessTxDetailViewControllerDelegate,
                                       PaymentControllerDelegate,
                                       PaymentControllerPresentationContextProviding>

@property (nonatomic, strong) PaymentController *paymentController;

@end

@implementation DWBasePayViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    NSParameterAssert(self.payModel);
}

/// Built on first use rather than in `viewDidLoad`.
///
/// A send flow can be opened PAST its address step — a scanned address
/// installs the source picker with this screen behind it, and a controller
/// that is never the top of the stack never loads its view. Continue on the
/// step above then reached `processPaymentInput:` with a nil controller, and
/// ObjC drops the message: no confirmation, no send, nothing on screen.
/// Going Back loaded the view and hid it. Paying must not depend on whether
/// the screen was ever shown.
- (PaymentController *)paymentController {
    if (_paymentController == nil) {
        _paymentController = [[PaymentController alloc] init];
        _paymentController.delegate = self;
        _paymentController.locksBalance = self.locksBalance;
        _paymentController.presentationContextProvider = self;
    }
    return _paymentController;
}


- (void)performScanQRCodeAction {
    // Not the Send form's payment (`performPayToAddress:amount:`): its link
    // must not mark or end the form's hand-off.
    self.paymentSendingDidChange = nil;

    if ([self.presentedViewController isKindOfClass:DWQRScannerController.class]) {
        return;
    }

    NSAssert(self.presentedViewController == nil, @"Attempt to present on VC which is already presenting %@",
             self.presentedViewController);

    DWQRScannerController *controller = [DWQRScannerController paymentScanner];
    controller.readsDashConnectCodes = self.readsDashConnectCodes;
    __weak typeof(self) weakSelf = self;
    controller.onPaymentInput = ^(DWPaymentInput *paymentInput) {
        [weakSelf didScanPaymentInput:paymentInput];
    };
    controller.onCancel = ^{
        [weakSelf dismissViewControllerAnimated:YES completion:nil];
    };
    [self presentViewController:controller animated:YES completion:nil];
}

- (BOOL)readsDashConnectCodes {
    return NO;
}

- (void)performPayToPasteboardAction {
    // Not the Send form's payment (`performPayToAddress:amount:`): its link
    // must not mark or end the form's hand-off.
    self.paymentSendingDidChange = nil;

    DWPaymentInput *paymentInput = self.payModel.pasteboardPaymentInput;
    NSParameterAssert(paymentInput);
    if (!paymentInput) {
        return;
    }

    [self processPaymentInput:paymentInput];
}

- (void)performNFCReadingAction {
    // Not the Send form's payment (`performPayToAddress:amount:`): its link
    // must not mark or end the form's hand-off.
    self.paymentSendingDidChange = nil;

    __weak typeof(self) weakSelf = self;
    [self.payModel performNFCReadingWithCompletion:^(DWPaymentInput *_Nonnull paymentInput) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        [strongSelf processPaymentInput:paymentInput];
    }];
}

- (void)performPayToURL:(NSURL *)url {
    // Not the Send form's payment (`performPayToAddress:amount:`): its link
    // must not mark or end the form's hand-off.
    self.paymentSendingDidChange = nil;

    DWPaymentInput *paymentInput = [self.payModel paymentInputWithURL:url];

    [self processPaymentInput:paymentInput];
}

- (void)performPayToAddress:(NSString *)address amount:(uint64_t)amount {
    DWPaymentInput *paymentInput = [[[DWPaymentInputBuilder alloc] init] payToAddress:address
                                                                               amount:amount];
    if (!paymentInput) {
        return;
    }

    [self processPaymentInput:paymentInput];
}

- (void)processPaymentInput:(DWPaymentInput *)input {
    [self.paymentController performPaymentWith:input];
}

#pragma mark - DWTxDetailFullscreenViewControllerDelegate

- (void)txDetailViewControllerDidFinishWithController:(SuccessTxDetailViewController *)controller {
    // The success screen has already dismissed itself; what is left underneath
    // is the send that produced it.
    [self finishSendFlow];
}

#pragma mark - Leaving a finished send

- (void)finishSendFlow {
    // What is left on screen is the send that just happened — an amount step,
    // a source picker, an address field. Handing those back would offer to
    // redo a payment already made, so leave for the history, which is where
    // the transaction now is.
    //
    // Presented as a modal there is something to dismiss; inside the payments
    // tab there is not, and the way back is the stack plus the tab. The tab
    // change waits for the pop — run together they animate over each other.
    //
    // Asked of the container as well as of self. A controller inside a
    // presented navigation stack does not reliably report a presenter of its
    // own — the navigation controller owns the presentation — and reading only
    // `self.presentingViewController` then took the in-tab branch: it popped a
    // controller that was already the root and called `showHome` on a tab
    // controller that is nil or someone else's, leaving the send modal on
    // screen after a payment that had gone through.
    UIViewController *presentedContainer = self.presentingViewController
                                               ? self
                                               : (self.navigationController.presentingViewController
                                                      ? self.navigationController
                                                      : nil);
    if (presentedContainer) {
        [presentedContainer dismissViewControllerAnimated:YES completion:nil];
        return;
    }

    // Both read before the pop — it takes `self` off the stack, and with it
    // the container references below.
    UINavigationController *navigationController = self.navigationController;
    MainTabbarController *tabBarController =
        [self.tabBarController isKindOfClass:MainTabbarController.class]
            ? (MainTabbarController *)self.tabBarController
            : nil;

    [navigationController popToRootViewControllerAnimated:YES];

    // The pop's own coordinator, not a CATransaction completion: a navigation
    // animation is run by the transition coordinator and is not guaranteed to
    // belong to the transaction open at the call site.
    id<UIViewControllerTransitionCoordinator> coordinator = navigationController.transitionCoordinator;
    if (coordinator) {
        [coordinator animateAlongsideTransition:nil
                                     completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
                                         [tabBarController showHome];
                                     }];
    }
    else {
        [tabBarController showHome];
    }
}

#pragma mark - Scanner completion

- (void)didScanPaymentInput:(DWPaymentInput *)paymentInput {
    self.view.userInteractionEnabled = NO;
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 // A bech32m Platform/Shielded destination can't ride the classic
                                 // L1 payment processor — open the Send screen prefilled instead
                                 // (its route model handles all destination forms). Base58 Core
                                 // scans keep the legacy processor path unchanged.
                                 DWParsedPaymentURI *parsed = paymentInput.parsedURI;
                                 if (parsed.requiresSendScreenRouting && parsed.address != nil) {
                                     // The Send screen shows every balance and the clipboard; while
                                     // the wallet is locked it stays closed.
                                     if (self.locksBalance) {
                                         DWLog(@"Scan to Send: Platform/shielded address refused on the lock screen");
                                         [self showUnlockRequiredAlert];
                                     }
                                     else {
                                         [self routeScannedBech32Address:parsed];
                                     }
                                 }
                                 else {
                                     [self processPaymentInput:paymentInput];
                                 }

                                 self.view.userInteractionEnabled = YES;
                             }];
}

/// Present the Send screen prefilled with a scanned bech32m destination —
/// same presentation chrome as the payments landing (hidden-bar navigation
/// controller, full screen; the screen draws its own X/title header).
///
/// Opened on the From picker, with the address step behind it: the scan named
/// the recipient, so that step has nothing left to ask, and a BIP21 amount
/// does not become visible until the step after it. Same rule as the landing's
/// own scan (`pushScannedSend`). An address that did not decode stays on the
/// address step, which is the screen that says so.
- (void)routeScannedBech32Address:(DWParsedPaymentURI *)parsed {
    DWSendScreenViewController *controller = [[DWSendScreenViewController alloc] init];
    [controller prefillWithAddress:parsed.address amountDuffs:parsed.amount requiresAmount:parsed.requiresAmount];
    DWNavigationController *navigationController =
        [[DWNavigationController alloc] initWithRootViewController:controller];
    if (controller.hasResolvedDestination) {
        [navigationController setViewControllers:@[ controller, [controller makeSourceStep] ]
                                        animated:NO];
    }
    navigationController.navigationBarHidden = YES;
    navigationController.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:navigationController animated:YES completion:nil];
}

- (void)showUnlockRequiredAlert {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:nil
                                            message:NSLocalizedString(@"Unlock with your wallet PIN to continue.",
                                                                      @"PIN prompt message before a protected wallet action (backup, reset, send).")
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"OK", @"Button that closes an alert or message after the user has read it.")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - PaymentControllerDelegate

- (void)paymentControllerWillSendTransaction:(PaymentController *_Nonnull)controller {
    if (self.paymentSendingDidChange) {
        self.paymentSendingDidChange(YES);
    }
}

- (void)paymentControllerDidCancelTransaction:(PaymentController *_Nonnull)controller {
    if (self.paymentSendingDidChange) {
        self.paymentSendingDidChange(NO);
    }
    self.paymentSendingDidChange = nil;
}

- (void)paymentControllerDidFailTransaction:(PaymentController *)controller {
    if (self.paymentSendingDidChange) {
        self.paymentSendingDidChange(NO);
    }
}

- (void)paymentControllerDidFinishTransaction:(PaymentController *_Nonnull)controller txidWire:(NSData *_Nonnull)txidWire {
    self.paymentSendingDidChange = nil;
    [self presentSendSuccessWithTxidWire:txidWire];
}

#pragma mark - Send success

- (void)presentSendSuccessWithTxidWire:(NSData *)txidWire {
    void (^presentSuccess)(void) = ^{
        DWTxDetailModel *model = [[DWTxDetailModel alloc] initWithTxidWire:txidWire];
        SuccessTxDetailViewController *vc = [[SuccessTxDetailViewController alloc] initWithModel:model];
        vc.delegate = self;
        // Only Close leaves: it runs `finishSendFlow`, which takes the sent
        // payment off the form. A swipe would leave it there, ready to send
        // again.
        vc.modalInPresentation = YES;
        [self presentViewController:vc
                           animated:YES
                         completion:nil];
    };

    if (self.presentedViewController) {
        [self dismissViewControllerAnimated:YES completion:presentSuccess];
    }
    else {
        // Nothing is presented from self (PaymentController already dismissed
        // the confirm sheet). A bare `dismissViewControllerAnimated:` here
        // forwards to the presenting controller and tears down THIS
        // controller's own modal stack — on the modally-presented Send screen
        // that detached `self` and UIKit refused the follow-up present
        // ("whose view is not in the window hierarchy"), so the success
        // screen never appeared. Present directly instead.
        presentSuccess();
    }
}

#pragma mark - PaymentControllerPresentationContextProviding

- (UIViewController *_Nonnull)presentationAnchorForPaymentController:(PaymentController *_Nonnull)controller {
    return self;
}


@end

NS_ASSUME_NONNULL_END
