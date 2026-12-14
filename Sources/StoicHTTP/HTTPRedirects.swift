internal import Foundation

struct Origin: Hashable, Sendable {
    var scheme: String
    var host: String
    var port: Int

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        guard let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : nil) else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = port
    }
}

enum Redirects {
    static let statuses: Set<Int> = [301, 302, 303, 307, 308]

    static let crossOriginHeaders: Set<String> = [
        "accept", "accept-encoding", "accept-language", "user-agent", "range", "if-range",
        "content-type", "content-encoding", "content-language",
    ]

    static let bodyHeaders: Set<String> = [
        "content-type", "content-length", "content-encoding", "content-language", "content-location",
    ]

    static func isRedirect(_ response: HTTPResponse) -> Bool {
        statuses.contains(response.status) && response.headers["Location"] != nil
    }

    struct Hop {
        var request: HTTPRequest
        var clientHeaders: Bool
        var changesOrigin: Bool
    }

    enum Next {
        case follow(Hop)
        case refuse(HTTPError.RedirectRefusal, location: String)
    }

    static func next(after response: HTTPResponse, to prepared: PreparedRequest, followed: Int, limit: Int) -> Next {
        let location = response.headers["Location"] ?? ""
        guard followed < limit else { return .refuse(.limit, location: location) }
        guard let current = prepared.request.url,
              let target = URL(string: location, relativeTo: current)?.absoluteURL,
              let to = Origin(target), to.scheme == "http" || to.scheme == "https", !to.host.isEmpty,
              let from = Origin(current) else {
            return .refuse(.invalidLocation, location: location)
        }
        if from.scheme == "https", to.scheme == "http" { return .refuse(.downgrade, location: location) }

        let source = prepared.source
        var method = source.method
        var headers = source.headers
        var body = source.body
        var key = prepared.sourceKey ?? source.idempotencyKey
        let status = response.status
        if (status == 303 && method != .get && method != .head) || ((status == 301 || status == 302) && method == .post) {
            method = .get
            body = nil
            key = nil
            headers = HTTPHeaders(headers.fields.filter {
                let name = $0.name.lowercased()
                return !bodyHeaders.contains(name) && name != HTTPRequest.idempotencyKeyHeader.lowercased()
            })
        }
        let changesOrigin = to != from
        if changesOrigin {
            key = nil
            headers = HTTPHeaders(headers.fields.filter { crossOriginHeaders.contains($0.name.lowercased()) })
        }
        let request = HTTPRequest(method: method, target: .url(target), headers: headers, body: body, idempotencyKey: key)
        return .follow(Hop(request: request, clientHeaders: prepared.carriesClientHeaders && !changesOrigin, changesOrigin: changesOrigin))
    }
}
