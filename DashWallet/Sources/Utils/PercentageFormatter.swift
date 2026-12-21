//
//  Created by Claude Code
//  Copyright © 2025 Dash Core Group. All rights reserved.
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

import Foundation

/// Utility for formatting percentage values with smart decimal precision
enum PercentageFormatter {

    /// Format a percentage value with appropriate decimal places
    /// - Parameters:
    ///   - percent: The percentage value (e.g., 0.5 for 0.5%, 10.0 for 10%)
    ///   - includeSign: Whether to include a leading "-" sign (default: false)
    ///   - includePercent: Whether to include the "%" symbol (default: true)
    /// - Returns: Formatted percentage string (e.g., "0.5%", "-13.5%", "10%")
    static func format(percent: Double, includeSign: Bool = false, includePercent: Bool = true) -> String {
        let sign = includeSign ? "-" : ""
        let percentSymbol = includePercent ? "%%" : ""

        // Check if the value has a meaningful decimal component
        let hasDecimal = (percent * 10).truncatingRemainder(dividingBy: 1) != 0 ||
                         percent.truncatingRemainder(dividingBy: 1) != 0

        // Use 1 decimal place if there's a fractional part, otherwise use whole numbers
        if hasDecimal && percent.truncatingRemainder(dividingBy: 1) != 0 {
            return String(format: "\(sign)%.1f\(percentSymbol)", percent)
        } else {
            return String(format: "\(sign)%.0f\(percentSymbol)", percent)
        }
    }

    /// Format a percentage from basis points with appropriate decimal places
    /// - Parameters:
    ///   - basisPoints: The value in basis points (e.g., 50 = 0.5%, 1000 = 10%)
    ///   - includeSign: Whether to include a leading "-" sign (default: false)
    ///   - includePercent: Whether to include the "%" symbol (default: true)
    /// - Returns: Formatted percentage string (e.g., "0.5%", "-10%", "10")
    static func format(basisPoints: Int, includeSign: Bool = false, includePercent: Bool = true) -> String {
        let percent = Double(basisPoints) / 100.0
        return format(percent: percent, includeSign: includeSign, includePercent: includePercent)
    }

    /// Format a non-negative percentage with up to 2 decimals and no trailing zeros, without sign or "%"
    /// (e.g. 4.75 → "4.75", 4.5 → "4.5", 5 → "5"). A 3rd decimal is cut off, never rounded up (4.756 → "4.75"),
    /// so a discount is never shown higher than its figure. A figure that passed through `Double` (4.35 → 4.3499999…)
    /// is first rounded to 6 decimals, so binary noise does not cost a hundredth.
    static func formatUpToTwoDecimals(percent: Decimal) -> String {
        var input = percent
        var cleaned = Decimal()
        NSDecimalRound(&cleaned, &input, 6, .plain)
        return twoDecimalsFormatter.string(from: cleaned as NSDecimalNumber) ?? "\(cleaned)"
    }

    private static let twoDecimalsFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        formatter.roundingMode = .down
        return formatter
    }()
}
