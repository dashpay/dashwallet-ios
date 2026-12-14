//
//  SwapKitFailureDetail.swift
//  DashWallet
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

import Foundation

/// One log line about a failed SwapKit request. `HTTPClientError.statusCode` renders as
/// "Status Code: 403, Data Length: 4545", which cannot tell SwapKit's own refusal (a JSON body) from
/// a page served in front of it (an HTML block page). This names the status, the path (never the
/// query or the headers, so never the API key) and the body's size and kind (html, json, text or
/// binary), never its text, which can quote the request's addresses and amounts. Any other error
/// is written as its Error summary.
enum SwapKitFailureDetail {
    static func describe(_ error: Error) -> String {
        guard let clientError = error as? HTTPClientError, case .statusCode(let response) = clientError else {
            return AppLogMessage.errorSummary(error)
        }
        let path = response.request?.url?.path ?? "?"
        return "HTTP \(response.statusCode) \(path) (\(response.data.count) bytes, \(kind(of: response.data)))"
    }

    private static func kind(of data: Data) -> String {
        guard let body = String(data: data, encoding: .utf8) else { return "binary" }
        let start = body.drop { $0.isWhitespace }.lowercased()
        if start.hasPrefix("{") || start.hasPrefix("[") { return "json" }
        if start.hasPrefix("<!doctype html") || start.hasPrefix("<html") { return "html" }
        return "text"
    }
}
