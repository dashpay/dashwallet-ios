import SwiftUI
import DashUIKit

struct ConfirmSpendDialog: View {
    @State private var isAccepted: Bool = false
    
    let username: String
    let amount: Int64
    var onCancel: () -> Void
    var onConfirm: () -> Void
    
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Spacer()
                Rectangle()
                    .fill(Color.dash.grabberFill)
                    .frame(width: 36, height: 5)
                    .cornerRadius(2.50)
                Spacer()
            }
            
            Text(String(localized: "Confirm", comment: "Confirm spend dialog: title of the dialog where the user accepts the terms before paying. Confirm is a verb."))
                .font(.subheadline)
                .fontWeight(.semibold)
                .padding(.top, 15)
            
            DashAmount(amount: amount, font: .largeTitle, dashSymbolFactor: 0.7, showDirection: false)
                .padding(.top, 15)
            FormattedFiatText(from: amount)
            
            VStack(spacing: 4) {
                Text(String(localized: "You chose “\(username)” as your username.",
                    comment: "DashPay › username request confirmation: text above the warning. %@ = the username the user typed."))
                    .font(.subhead)
                Text(String(localized: "Please note that the username can NOT be changed once it is registered.",
                    comment: "DashPay › username request confirmation: warning that a registered username cannot be changed; keep 'NOT' emphasized."))
                    .font(.subhead)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 15)
            
            Toggle(isOn: $isAccepted) {
                Text(String(localized: "I accept", comment: "Checkbox or switch label confirming the user accepts the terms just shown (spending confirmation, username request)."))
                    .font(.system(size: 15))
                    .padding(.leading, 4)
            }
            .onTapGesture {
                isAccepted.toggle()
            }
            .toggleStyle(CheckboxToggleStyle())
            .padding(.top, 19)
            
            Spacer()
            
            ButtonsGroup(
                orientation: .horizontal,
                size: .large,
                positiveActionEnabled: isAccepted,
                positiveButtonText: String(localized: "Confirm", comment: "Confirm spend dialog: button, a verb: confirm the payment after accepting the terms."),
                positiveButtonAction: {
                    if isAccepted {
                        onConfirm()
                    }
                },
                negativeButtonText: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                negativeButtonAction: {
                    onCancel()
                }
            )
            .padding(.horizontal)
            
        }
        .padding()
    }
    
    @ViewBuilder
    private func FormattedFiatText(from dashAmount: Int64) -> some View {
        let text = (try? CurrencyExchanger.shared.convertDash(amount: abs(dashAmount.dashAmount), to: App.fiatCurrency).formattedFiatAmount) ?? String(localized: "Not available",
            comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.")
        Text(text)
            .font(.subhead)
            .foregroundStyle(Color.dash.secondaryText)
    }
}

struct CheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            Image(configuration.isOn ? "icon_checkbox_square_checked" : "icon_checkbox_square")
                .onTapGesture {
                    configuration.isOn.toggle()
                }
            configuration.label
        }
    }
}
