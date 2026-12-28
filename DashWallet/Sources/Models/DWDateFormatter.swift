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

@objc
class DWDateFormatter: NSObject {
    @objc
    static let sharedInstance = DWDateFormatter()

    private let shortDateFormatter: DateFormatter
    private let longDateFormatter: DateFormatter
    private let iso8601DateFormatter: DateFormatter
    private let timeOnlyFormatter: DateFormatter
    private let dayOfWeekFormatter: DateFormatter
    private let longDateTimeFormatter: DateFormatter

    private override init() {
        let locale = Locale.current

        shortDateFormatter = DateFormatter()
        shortDateFormatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "dd MMMM", options: 0, locale: locale)

        longDateFormatter = DateFormatter()
        longDateFormatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "dd MMMM, yyyy", options: 0, locale: locale)

        iso8601DateFormatter = DateFormatter()
        let enUSPOSIXLocale = Locale(identifier: "en_US_POSIX")
        iso8601DateFormatter.locale = enUSPOSIXLocale
        iso8601DateFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        iso8601DateFormatter.calendar = Calendar(identifier: .gregorian)
        
        timeOnlyFormatter = DateFormatter()
        timeOnlyFormatter.timeStyle = .short
        timeOnlyFormatter.dateStyle = .none
        timeOnlyFormatter.locale = Locale.current
        
        dayOfWeekFormatter = DateFormatter()
        dayOfWeekFormatter.dateFormat = "EEEE"

        longDateTimeFormatter = DateFormatter()
        longDateTimeFormatter.dateFormat = DateFormatter.dateFormat(fromTemplate: "dd MMMM yyyy jmm", options: 0, locale: locale)
    }

    func dateOnly(from date: Date, useRelative: Bool = true) -> String {
        let calendar = Calendar.current
        
        if useRelative {
            if calendar.isDateInToday(date) {
                return String(localized: "Today", comment: "Transaction list: date shown instead of today's date. Adverb/noun, as in 'Today, 10:30'.")
            }
            
            if calendar.isDateInYesterday(date) {
                return String(localized: "Yesterday", comment: "Transaction list: date shown instead of yesterday's date. Adverb/noun, as in 'Yesterday, 10:30'.")
            }
        }
        
        let nowYear = calendar.component(.year, from: Date())
        let dateYear = calendar.component(.year, from: date)

        let desiredFormatter = (nowYear == dateYear) ? shortDateFormatter : longDateFormatter
        return desiredFormatter.string(from: date)
    }

    func longString(from date: Date) -> String {
        return longDateFormatter.string(from: date)
    }

    /// Full date with the time of day in the user's locale and 12/24-hour
    /// setting, e.g. "8 December 2026 at 10:25".
    func longDateAndTime(from date: Date) -> String {
        return longDateTimeFormatter.string(from: date)
    }

    /// Date and time together, for deadlines where the hour matters. A
    /// contested-name vote closes ~90 minutes after submission on testnet, so
    /// a bare date tells the user nothing about when to look again.
    func dateAndTime(from date: Date) -> String {
        String(localized: "\(dateOnly(from: date)) at \(timeOnly(from: date))",
            comment: "Date and time shown together, e.g. a voting deadline: 'Dec 26, 2026 at 3:40 PM'. First %@ = the date, second %@ = the time of day.")
    }

    func iso8601String(from date: Date) -> String {
        return iso8601DateFormatter.string(from: date)
    }
    
    func timeOnly(from dateTime: Date) -> String {
        return timeOnlyFormatter.string(from: dateTime)
    }
    
    func dayOfWeek(from date: Date) -> String {
        return dayOfWeekFormatter.string(from: date).capitalized
    }
}

@objc extension DWDateFormatter {
    @objc func shortStringFromDate(_ date: Date?) -> String {
        guard let date else { return "" }
        return dateOnly(from: date)
    }
}
