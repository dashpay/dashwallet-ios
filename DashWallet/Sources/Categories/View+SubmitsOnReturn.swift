//
//  Copyright © 2026 Dash Core Group. All rights reserved.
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

import SwiftUI
import UIKit

/// Return in a field of one value. A multi-line `TextField` (`axis: .vertical`, and DashUIKit's
/// `AddressFieldView`) takes Return as a line break, so `onSubmit` never runs there.
enum SubmitsOnReturn {
    /// What an edit from `old` to `new` leaves in the field: `new` without its line breaks, and
    /// whether Return was pressed (the edit inserted one line break and nothing else). A pasted
    /// line break is taken out without submitting. nil when `new` holds no line break.
    static func edit(from old: String, to new: String) -> (text: String, isReturn: Bool)? {
        guard new.contains(where: \.isNewline) else { return nil }
        let text = new.filter { !$0.isNewline }
        return (text, new.count == old.count + 1 && text == old)
    }
}

extension View {
    /// Return in a field that holds one value: the line break it typed is taken out, the keyboard
    /// closes and `action` runs, as `onSubmit` does on a one-line field. A pasted line break is only
    /// taken out. Use it in place of `onSubmit` on a multi-line field.
    func submitsOnReturn(_ text: Binding<String>, perform action: @escaping () -> Void = {}) -> some View {
        onChange(of: text.wrappedValue) { oldValue, newValue in
            guard let edit = SubmitsOnReturn.edit(from: oldValue, to: newValue) else { return }
            text.wrappedValue = edit.text
            guard edit.isReturn else { return }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            action()
        }
    }
}
