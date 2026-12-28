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

#import "DWBaseReceiveModel.h"
#import "DWReceiveModelProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface DWReceiveModel : DWBaseReceiveModel <DWReceiveModelProtocol>
@property (nonatomic, weak) id<DWReceiveModelDelegate> delegate; // NOTE: Temp solution to avoid using mvvm

/// `showsUsername` is NO on the lock screen's Quick Receive, which runs before unlock.
- (instancetype)initWithAmount:(uint64_t)amount showsUsername:(BOOL)showsUsername;
@end

NS_ASSUME_NONNULL_END
