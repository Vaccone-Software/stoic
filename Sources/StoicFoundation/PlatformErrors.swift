public import Foundation
public import Stoic

extension URLError: Retryable {
    public var retryDecision: RetryDecision {
        switch code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .notConnectedToInternet, .resourceUnavailable,
             .backgroundSessionWasDisconnected, .badServerResponse, .callIsActive,
             .zeroByteResource, .cannotLoadFromNetwork:
            return .retry
        case .badURL, .unsupportedURL, .userAuthenticationRequired, .userCancelledAuthentication,
             .cancelled, .cannotDecodeRawData, .cannotDecodeContentData, .cannotParseResponse,
             .fileDoesNotExist, .fileIsDirectory, .noPermissionsToReadFile, .dataLengthExceedsMaximum,
             .appTransportSecurityRequiresSecureConnection, .secureConnectionFailed,
             .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
             .dataNotAllowed, .internationalRoamingOff, .redirectToNonExistentLocation,
             .httpTooManyRedirects, .requestBodyStreamExhausted:
            return .stop
        default:
            return .retry
        }
    }

    /// True for the codes that fail before a connection exists: the host
    /// was not found, or nothing answered, or there is no network at all.
    /// Nothing was sent, so even an operation that is not safe to repeat
    /// may be tried again (design/22).
    public var neverReachedBackend: Bool {
        switch code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet:
            return true
        default:
            return false
        }
    }
}

extension POSIXError: Retryable {
    public var retryDecision: RetryDecision {
        switch code {
        case .EINTR, .EAGAIN, .ETIMEDOUT, .ECONNRESET, .ECONNREFUSED, .ECONNABORTED,
             .ENETDOWN, .ENETUNREACH, .ENETRESET, .EHOSTDOWN, .EHOSTUNREACH, .EPIPE, .EBUSY, .ENOBUFS:
            return .retry
        default:
            return .stop
        }
    }

    /// True for a refused connection and an unreachable network or host:
    /// the connection never opened, so nothing was sent (design/22).
    public var neverReachedBackend: Bool {
        switch code {
        case .ECONNREFUSED, .ENETUNREACH, .EHOSTUNREACH:
            return true
        default:
            return false
        }
    }
}

extension CocoaError: Retryable {
    public var retryDecision: RetryDecision {
        switch code {
        case .fileLocking, .ubiquitousFileUnavailable, .ubiquitousFileNotUploadedDueToQuota:
            return .retry
        default:
            return .stop
        }
    }
}

extension NSError: BridgedClassification {
    package var bridgedRetryable: (any Retryable)? {
        switch domain {
        case NSURLErrorDomain: URLError(_nsError: self)
        case NSPOSIXErrorDomain: POSIXError(_nsError: self)
        case NSCocoaErrorDomain: CocoaError(_nsError: self)
        default: nil
        }
    }
}
