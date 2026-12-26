import Foundation

/// Something that will stop every file in an upload or backup, not just the one it was noticed on.
/// The run should end with one clear message instead of failing thousands of files one by one.
public enum TransferProblem: LocalizedError, Equatable, Sendable {
    /// Flickr can't be reached. One failure can be a hiccup, so runs stop only after several in a row.
    case unreachable
    case signedOut
    case uploadLimitReached
    case startupDiskFull
    case backupDiskFull
    case backupFolderUnavailable

    public var errorDescription: String? {
        switch self {
        case .unreachable: "Flickr couldn\u{2019}t be reached. Check your internet connection."
        case .signedOut: "Flickr no longer accepts this sign-in. Reconnect your account in Settings."
        case .uploadLimitReached: "Your Flickr account has reached its upload limit."
        case .startupDiskFull: "This Mac\u{2019}s startup disk is full. Free up some space."
        case .backupDiskFull: "The backup disk is full. Free up some space or choose another folder."
        case .backupFolderUnavailable: "The backup folder can\u{2019}t be written to. Check that its disk is connected and not locked."
        }
    }

    /// The problem behind `error`, or nil if it concerns only the file it happened to.
    public init?(_ error: Error) {
        switch error {
        case let problem as TransferProblem:
            self = problem
        case let UploadError.unconfirmed(reason):
            guard let problem = TransferProblem(reason) else { return nil }
            self = problem
        case FlickrError.notAuthenticated, FlickrError.api(code: 98, _), FlickrError.api(code: 99, _):
            self = .signedOut
        case let error as URLError where Self.connectionCodes.contains(error.code):
            self = .unreachable
        default:
            guard Self.isOutOfSpace(error) else { return nil }
            self = .startupDiskFull
        }
    }

    private static let connectionCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed,
    ]

    static func isOutOfSpace(_ error: Error) -> Bool {
        contains(error, cocoa: [.fileWriteOutOfSpace], posix: [.ENOSPC, .EDQUOT])
    }

    static func isVolumeGone(_ error: Error) -> Bool {
        contains(error, cocoa: [.fileWriteVolumeReadOnly], posix: [.EROFS, .ENXIO, .ENODEV])
    }

    private static func contains(_ error: Error, cocoa: [CocoaError.Code], posix: [POSIXErrorCode]) -> Bool {
        var next: NSError? = error as NSError
        while let current = next {
            if current.domain == NSCocoaErrorDomain, cocoa.contains(where: { $0.rawValue == current.code }) { return true }
            if current.domain == NSPOSIXErrorDomain, posix.contains(where: { Int($0.rawValue) == current.code }) { return true }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

public extension FlickrClient {
    /// Whether Flickr answers at all, waiting up to `patience` for a lost connection to come back.
    func isReachable(within patience: Duration = .zero) async -> Bool {
        let deadline = ContinuousClock.now + patience
        while true {
            do {
                try await call("flickr.test.login")
                return true
            } catch {
                // Any answer will do, even a refusal.
                if !(error is CancellationError), !Task.isCancelled, TransferProblem(error) != .unreachable { return true }
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .seconds(3))
        }
    }
}
