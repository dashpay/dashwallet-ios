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

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

extern NSTimeInterval const DW_INFO_HUD_DISPLAY_TIME;

@interface UIView (DWHUD)

- (void)dw_showProgressHUDWithMessage:(nullable NSString *)message;
/// `dw_showProgressHUDWithMessage:` that VoiceOver also cannot get past: the views under it are
/// hidden from it until the HUD hides.
- (void)dw_showBlockingProgressHUDWithMessage:(nullable NSString *)message;
- (void)dw_hideProgressHUD;

- (void)dw_showInfoHUDWithText:(NSString *)text;
- (void)dw_showInfoHUDWithText:(NSString *)text offsetForNavBar:(BOOL)shouldOffset;

@end

NS_ASSUME_NONNULL_END
