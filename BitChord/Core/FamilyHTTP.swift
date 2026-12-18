import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Network)
import Network
#endif

/// HTTPS over one address family (IPv4 or IPv6), for YouTube's media links.
///
/// A googlevideo link is bound to the address that asked for it (its `ip=` parameter).
/// On networks with both IPv4 and IPv6 (Jio, Airtel and most mobile data), iOS may
/// open the player request over one family and a later byte-range request over the
/// other, and googlevideo then refuses the link: songs stopped after the first
/// megabyte, about a minute in. URLSession can't be told which family to use, so
/// those requests go through Network.framework here. BitChord 1.11.1 fixed the same
/// thing on Android with an IPv4 fallback.
enum FamilyHTTP {
    enum Family: String { case v4, v6 }

    /// The family a googlevideo URL was issued to, read from its `ip=` parameter.
    static func family(of url: URL) -> Family? {
        guard let ip = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "ip" })?.value, !ip.isEmpty else { return nil }
        if ip.contains(":") { return .v6 }
        if ip.contains(".") { return .v4 }
        return nil
    }

    enum Failure: Error { case unavailable, badResponse }

    #if canImport(Network)
    /// Sends `request` over `family` only. Throws `Failure.unavailable` when this
    /// network has no route for that family (the caller then uses URLSession).
    static func send(_ request: URLRequest, family: Family, timeout: TimeInterval = 20) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, let host = url.host else { throw Failure.badResponse }
        let port = UInt16(url.port ?? 443)

        let tls = NWProtocolTLS.Options()
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(min(timeout, 15))
        let params = NWParameters(tls: tls, tcp: tcp)
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = family == .v4 ? .v4 : .v6
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 443, using: params)

        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var path = parts?.percentEncodedPath ?? "/"
        if path.isEmpty { path = "/" }
        if let query = parts?.percentEncodedQuery, !query.isEmpty { path += "?" + query }
        var head = "\(request.httpMethod ?? "GET") \(path) HTTP/1.1\r\nHost: \(host)\r\n"
        for (k, v) in request.allHTTPHeaderFields ?? [:] where k.lowercased() != "host" && k.lowercased() != "connection" {
            head += "\(k): \(v)\r\n"
        }
        let body = request.httpBody ?? Data()
        if !body.isEmpty { head += "Content-Length: \(body.count)\r\n" }
        head += "Accept-Encoding: identity\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)

        let raw: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let once = Once(continuation)
                let queue = DispatchQueue(label: "fyt.familyhttp")
                var received = Data()

                func receive() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { data, _, complete, error in
                        if let data { received.append(data) }
                        if complete {
                            connection.cancel()
                            once.resume(.success(received))
                        } else if let error {
                            connection.cancel()
                            // A reset after the whole response arrived is still a response.
                            if FamilyHTTP.isComplete(received) { once.resume(.success(received)) }
                            else { once.resume(.failure(error)) }
                        } else {
                            if FamilyHTTP.isComplete(received) {
                                connection.cancel()
                                once.resume(.success(received))
                            } else {
                                receive()
                            }
                        }
                    }
                }

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: payload, completion: .contentProcessed { error in
                            if let error { connection.cancel(); once.resume(.failure(error)) } else { receive() }
                        })
                    case .waiting, .failed:
                        // No route for this family here (or it broke): let URLSession take over.
                        connection.cancel()
                        once.resume(.failure(Failure.unavailable))
                    case .cancelled:
                        once.resume(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    connection.cancel()
                    once.resume(.failure(URLError(.timedOut)))
                }
            }
        } onCancel: {
            connection.cancel()
        }
        return try parse(raw, url: url)
    }
    #else
    static func send(_ request: URLRequest, family: Family, timeout: TimeInterval = 20) async throws -> (Data, HTTPURLResponse) {
        throw Failure.unavailable
    }
    #endif

    /// Resumes a continuation only once, from whichever callback comes first.
    private final class Once: @unchecked Sendable {
        private var continuation: CheckedContinuation<Data, Error>?
        private let lock = NSLock()
        init(_ c: CheckedContinuation<Data, Error>) { continuation = c }
        func resume(_ result: Result<Data, Error>) {
            lock.lock(); let c = continuation; continuation = nil; lock.unlock()
            c?.resume(with: result)
        }
    }

    private static let separator = Data("\r\n\r\n".utf8)

    /// True once the headers and the whole Content-Length body have arrived.
    static func isComplete(_ data: Data) -> Bool {
        guard let split = data.range(of: separator) else { return false }
        let head = String(decoding: data[..<split.lowerBound], as: UTF8.self).lowercased()
        guard let line = head.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
              let length = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) else { return false }
        return data.count - split.upperBound >= length
    }

    static func parse(_ data: Data, url: URL) throws -> (Data, HTTPURLResponse) {
        guard let split = data.range(of: separator) else { throw Failure.badResponse }
        let lines = String(decoding: data[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        guard let status = lines.first?.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { throw Failure.badResponse }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).trimmingCharacters(in: .whitespaces)] =
                String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }
        var body = Data(data[split.upperBound...])
        let chunked = headers.first { $0.key.lowercased() == "transfer-encoding" }?.value.lowercased().contains("chunked") == true
        if chunked { body = dechunk(body) }
        else if let lengthText = headers.first(where: { $0.key.lowercased() == "content-length" })?.value,
                let length = Int(lengthText), body.count > length {
            body = body.prefix(length)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            throw Failure.badResponse
        }
        return (body, response)
    }

    private static func dechunk(_ data: Data) -> Data {
        var out = Data()
        var i = data.startIndex
        let crlf = Data("\r\n".utf8)
        while i < data.endIndex, let lineEnd = data.range(of: crlf, in: i..<data.endIndex) {
            let sizeText = String(decoding: data[i..<lineEnd.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size > 0 else { break }
            let start = lineEnd.upperBound
            let end = min(data.endIndex, start + size)
            out.append(data[start..<end])
            i = min(data.endIndex, end + 2)
        }
        return out
    }
}

/// Requests to YouTube media links, sent over the address family the link was issued
/// to when it says which, and through URLSession otherwise or when that family has
/// no route here.
enum MediaHTTP {
    static func data(for request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        if let url = request.url, let family = FamilyHTTP.family(of: url) {
            do {
                let (data, response) = try await FamilyHTTP.send(request, family: family,
                                                                 timeout: request.timeoutInterval > 0 ? request.timeoutInterval : 20)
                return (data, response)
            } catch FamilyHTTP.Failure.unavailable {
                // Fall through to URLSession.
            }
        }
        return try await session.data(for: request)
    }
}
