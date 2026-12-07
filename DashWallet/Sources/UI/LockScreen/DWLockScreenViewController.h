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

#import "dashwallet-Swift.h"

NS_ASSUME_NONNULL_BEGIN


typedef NS_ENUM(NSUInteger, DWLockScreenViewControllerUnlockMode) {
    DWLockScreenViewControllerUnlockMode_Instantly,
    DWLockScreenViewControllerUnlockMode_ApplicationDidBecomeActive,
};

@class DWLockScreenViewController;
@protocol DWReceiveModelProtocol;

@class DWPaymentIntent;

@protocol DWLockScreenViewControllerDelegate <NSObject>

- (void)lockScreenViewControllerDidUnlock:(DWLockScreenViewController *)controller;
/// The support-assisted global wipe has already completed successfully.
- (void)lockScreenViewControllerDidWipe:(DWLockScreenViewController *)controller;
/// A scan named a recipient but no amount, and the PIN asked for it was
/// given. Sent just before `lockScreenViewControllerDidUnlock:`; the delegate
/// opens the Send flow once the wallet is unlocked.
- (void)lockScreenViewController:(DWLockScreenViewController *)controller
         didRequestSendToAddress:(NSString *)address
                          amount:(uint64_t)amount
                   paymentIntent:(nullable DWPaymentIntent *)paymentIntent;

@end

@interface DWLockScreenViewController : DWBasePayViewController <DWNavigationFullscreenable>

@property (nonatomic, assign) DWLockScreenViewControllerUnlockMode unlockMode;
@property (nullable, nonatomic, weak) id<DWLockScreenViewControllerDelegate> delegate;

+ (instancetype)lockScreenWithUnlockMode:(DWLockScreenViewControllerUnlockMode)unlockMode
                                payModel:(id<DWPayModelProtocol>)payModel;
@end

NS_ASSUME_NONNULL_END
