//// The MIT License (MIT)
//
// Copyright (c) Eclypses, Inc.
//
// All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation

/// The recovery action the SocketX v2 server communicates when it closes a
/// connection. Preferred from the close reason (`"<action>: <human reason>"`)
/// and otherwise derived from the close code.
///
/// This exists so a server-initiated close is reported as what it actually was.
/// Without it a protocol rejection surfaces only as the socket teardown that
/// follows it — e.g. an `invalid_upstream_pathname` close (1002) appearing as
/// `ENOTCONN "Socket is not connected"`, which hides the real cause.
enum RecoveryAction: String {
    case none = "none"
    case close = "close"
    case retrySetup = "retry_setup"
    case reconnectFreshPair = "reconnect_fresh_pair"
    case failPermanently = "fail_permanently"

    /// Resolve the action and the human-readable detail for a close frame.
    static func resolve(code: Int, reason: String?) -> (action: RecoveryAction, detail: String?) {
        if let parsed = parse(reason: reason) {
            return (parsed.action, parsed.detail)
        }
        return (from(closeCode: code), reason)
    }

    /// Parse `"<action>: <human reason>"` when the reason leads with a known token.
    private static func parse(reason: String?) -> (action: RecoveryAction, detail: String)? {
        guard let reason, let separator = reason.range(of: ": ") else { return nil }
        let token = String(reason[reason.startIndex..<separator.lowerBound])
        guard let action = RecoveryAction(rawValue: token) else { return nil }
        return (action, String(reason[separator.upperBound...]))
    }

    /// The server's close-code → action mapping.
    private static func from(closeCode: Int) -> RecoveryAction {
        switch closeCode {
        case 1000, 1001, 1005:       return .none              // normal / going away / no status
        case 1002, 1003, 1008, 1009: return .failPermanently   // peer fault, not retryable
        case 1013:                   return .retrySetup        // try again later
        case 1011:                   return .reconnectFreshPair // internal / codec fault
        default:                     return .retrySetup
        }
    }
}
