//  
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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
import DashUIKit

struct TextInput: View {
    @FocusState private var isFocused: Bool
    
    let label: String
    @Binding var text: String
    var isError: Bool = false
    var keyboardType: UIKeyboardType = .default
    var autocapitalization: TextInputAutocapitalization? = .sentences
    var isEnabled: Bool = true
    var trailingIcon: Image?
    var trailingAction: (() -> Void)?
    /// What VoiceOver calls the trailing button; "Clear" when it clears.
    var trailingAccessibilityLabel: String?
    var onSubmit: (() -> Void)?
    var focus: FocusState<Bool>.Binding? = nil
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .leading) {
                Text(label)
                    .font(.subhead)
                    .foregroundColor(.dash.secondaryText)
                    .offset(y: labelOffset)
                    .scaleEffect(labelScale, anchor: .leading)
                    .animation(.spring(response: 0.2, dampingFraction: 0.8), value: hasFocus || !text.isEmpty)
                    // Spoken as the field's own label instead.
                    .accessibilityHidden(true)
                
                TextField("", text: $text)
                    .keyboardType(keyboardType)
                    .textInputAutocapitalization(autocapitalization)
                    .focused(focusBinding)
                    .autocorrectionDisabled(true)
                    .font(.subhead)
                    .padding(.top, 15)
                    .disabled(!isEnabled)
                    .accessibilityLabel(Text(label))
                    .onSubmit {
                        onSubmit?()
                    }

                HStack {
                    Spacer()
                    Button(action: {
                        trailingAction?() ?? clearText()
                    }) {
                        (trailingIcon ?? Image(systemName: "xmark.circle.fill"))
                            .foregroundColor(.dash.tertiaryText)
                    }
                    .opacity(text.isEmpty ? 0 : 1)
                    .accessibilityLabel(Text(trailingAccessibilityLabel ?? NSLocalizedString("Clear", comment: "")))
                    .accessibilityHidden(text.isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 60)
        .background(backgroundColor)
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(borderColor, lineWidth: 1)
        )
        .overlay(
            Group {
                if hasFocus && !isError {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.dash.blue.opacity(0.1), lineWidth: 3)
                        .padding(-2)
                }
            }
        )
        .onTapGesture {
            focusBinding.wrappedValue = true
        }
    }

    private var focusBinding: FocusState<Bool>.Binding {
        focus ?? $isFocused
    }

    private var hasFocus: Bool {
        focusBinding.wrappedValue
    }
    
    
    private var labelOffset: CGFloat {
        hasFocus || !text.isEmpty ? -16 : 0
    }
    
    private var labelScale: CGFloat {
        hasFocus || !text.isEmpty ? 0.85 : 1
    }
    
    private var backgroundColor: Color {
        if isError {
            return Color.dash.red.opacity(0.1)
        }
        
        if hasFocus {
            return Color.clear
        }
        
        return Color.dash.gray400.opacity(0.13)
    }
    
    private var borderColor: Color {
        if isError {
            return .dash.red
        }
        
        if hasFocus {
            return .dash.blue
        }
        
        return Color.clear
    }
    
    private func clearText() {
        text = ""
    }
}

// Preview
struct TextInput_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 20) {
            TextInput(label: "Username", text: .constant(""))
            TextInput(label: "Password", text: .constant("password"))
            TextInput(
                label: "Email", 
                text: .constant("user@example.com"), 
                isError: true,
                onSubmit: {
                    print("Submit pressed on email field")
                }
            )
        }
        .padding()
    }
}
