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

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DWBaseReceiveModel : NSObject

@property (readonly, nonatomic, assign) uint64_t amount;
@property (readonly, nonatomic, assign) CGSize qrCodeSize;

- (instancetype)initWithAmount:(uint64_t)amount NS_DESIGNATED_INITIALIZER;

/// The username a request shows, copies and carries in its link and QR code.
/// The request string is built from it; the copy action and the sheet's row
/// read that request.
- (nullable NSString *)ownUsername;

- (UIImage *)qrCodeImageWithRawQRImage:(UIImage *)rawQRImage hasAmount:(BOOL)hasAmount;

@end

NS_ASSUME_NONNULL_END
