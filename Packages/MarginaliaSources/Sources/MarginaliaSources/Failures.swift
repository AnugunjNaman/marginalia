import Foundation
import MarginaliaCore

enum Failures {
    static func from(_ error: any Error, host: String) -> any Error {
        if error is AppFailure || error is CancellationError { return error }
        guard let error = error as? URLError else {
            return AppFailure(.other, "Something went wrong while reading \(host). Try again.")
        }
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return AppFailure(.offline, "You’re offline. This continues by itself when you’re connected.")
        case .timedOut:
            return AppFailure(.temporary, "\(host) took too long to answer.")
        case .networkConnectionLost:
            return AppFailure(.temporary, "The connection to \(host) was lost.")
        case .cannotConnectToHost, .badServerResponse, .cannotLoadFromNetwork:
            return AppFailure(.temporary, "\(host) isn’t responding right now.")
        case .cannotFindHost, .dnsLookupFailed:
            return AppFailure(.notFound, "There is no website at \(host). Check the link for typos.")
        case .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return AppFailure(.other, "\(host) has no valid secure connection, so it wasn’t opened.")
        case .httpTooManyRedirects, .redirectToNonExistentLocation:
            return AppFailure(.other, "\(host) keeps sending this link in circles. Open it in your browser and copy the final address.")
        case .badURL, .unsupportedURL:
            return AppFailure(.other, "This link isn’t a web address that can be opened.")
        default:
            return AppFailure(.temporary, "\(host) couldn’t be reached.")
        }
    }

    static func from(_ response: URLResponse, host: String) -> AppFailure? {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return nil }
        let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(retryAfter)
        switch http.statusCode {
        case 404, 410:
            return AppFailure(.notFound, "This page no longer exists on \(host).")
        case 401, 402, 407:
            return AppFailure(.notFound, "This page on \(host) is private. It needs a login or a subscription.")
        case 403, 406, 451:
            return AppFailure(.unreadable, "\(host) doesn’t let apps read this page. You can still open it in your browser.")
        case 429:
            return AppFailure(.temporary, "\(host) asked for a short break because of too many requests.", retryAfter: wait)
        case 408, 425, 500...599:
            return AppFailure(.temporary, "\(host) is having problems right now.", retryAfter: wait)
        default:
            return AppFailure(.other, "\(host) answered with an error (\(http.statusCode)).")
        }
    }

    static func retryAfter(_ value: String) -> TimeInterval? {
        if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespaces)) { return max(0, seconds) }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}
