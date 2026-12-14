import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import StoicHTTP
import StoicTesting
import Synchronization
import Testing

extension URLSessionTransportTests {
    static func streamingTransport(
        bufferBytes: Int = 4 << 20, configure: (URLSessionConfiguration) -> Void = { _ in }
    ) -> URLSessionTransport {
        StubProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        configure(configuration)
        return URLSessionTransport(configuration: configuration, streamBufferBytes: bufferBytes)
    }

    static func loopbackTransport(bufferBytes: Int = 4 << 20) -> URLSessionTransport {
        URLSessionTransport(configuration: .ephemeral, streamBufferBytes: bufferBytes)
    }

    static func loopbackRequest(_ server: LoopbackServer, _ path: String) -> HTTPRequest {
        HTTPRequest(method: .get, target: .url(server.url(path)))
    }

    static func blockByte(at offset: Int) -> UInt8 { UInt8(truncatingIfNeeded: offset / 65_536) }

    struct BlockChecker {
        private(set) var offset = 0

        mutating func check(_ chunk: [UInt8]) {
            var index = 0
            while index < chunk.count {
                if chunk[index] != URLSessionTransportTests.blockByte(at: offset + index) {
                    Issue.record("byte \(offset + index) is \(chunk[index])")
                    break
                }
                index = index == chunk.count - 1 ? chunk.count : min(index + 1_024, chunk.count - 1)
            }
            offset += chunk.count
        }
    }

    @Test(.failureMode("design/19", "a body too large to hold is streamed"))
    func aBodyArrivesAsChunksNotAsOneBuffer() async throws {
        let transport = Self.streamingTransport()
        let response = try await transport.stream(Self.request("/chunks"), maxResponseBytes: 1_000_000)
        #expect(response.status == 200)
        #expect(response.headers["Content-Length"] == "100000")
        var bytes: [UInt8] = []
        var chunks = 0
        for try await chunk in response.body {
            #expect(!chunk.isEmpty)
            bytes.append(contentsOf: chunk)
            chunks += 1
        }
        #expect(bytes == (0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
        #expect(chunks > 1, "the delegate's chunks are delivered as they come")
    }

    @Test func aResponseWithNoBodyEndsAtOnce() async throws {
        let transport = Self.streamingTransport()
        let response = try await transport.stream(Self.request("/head-only"), maxResponseBytes: 10)
        #expect(response.headers["X-Answer"] == "42")
        var chunks = 0
        for try await _ in response.body { chunks += 1 }
        #expect(chunks == 0)
    }

    @Test func aLaggingConsumerStillGetsEveryByteOnceAndInOrder() async throws {
        let transport = Self.streamingTransport(bufferBytes: 256 * 1024)
        let response = try await transport.stream(Self.request("/flood"), maxResponseBytes: 100 << 20)
        var iterator = response.body.makeAsyncIterator()
        var checker = BlockChecker()
        checker.check(try #require(try await iterator.next()))
        try await Task.sleep(for: .milliseconds(100))
        while let chunk = try await iterator.next() { checker.check(chunk) }
        #expect(checker.offset == 8 * 1024 * 1024)
    }

    #if canImport(Darwin)
    @Test(.failureMode("design/19", "a consumer reads slower than the body arrives"))
    func aSlowConsumerMakesTheServerWait() async throws {
        let total = 96 << 20
        let buffer = 512 * 1024
        let server = try LoopbackServer { connection in
            guard connection.writeHead(200, ["Content-Length": String(total)]) else { return }
            var offset = 0
            while offset < total {
                guard connection.write([UInt8](repeating: Self.blockByte(at: offset), count: 65_536)) else { return }
                offset += 65_536
            }
        }
        defer { server.stop() }
        let transport = Self.loopbackTransport(bufferBytes: buffer)
        let response = try await transport.stream(Self.loopbackRequest(server, "/model"), maxResponseBytes: total)

        var iterator = response.body.makeAsyncIterator()
        var checker = BlockChecker()
        checker.check(try #require(try await iterator.next()))
        await eventually("the transfer never stopped taking bytes") { transport.transfers.streams.suspensions >= 1 }
        var stable = 0
        var last = -1
        for _ in 0..<200 where stable < 6 {
            try await Task.sleep(for: .milliseconds(50))
            let now = server.bytesWritten
            stable = now == last ? stable + 1 : 0
            last = now
        }
        #expect(stable >= 6, "the server never stopped writing: \(last) bytes of \(total)")
        #expect(last < total / 2, "the server wrote \(last) bytes of \(total) to a reader that had stopped")
        #expect(transport.transfers.streams.peakBufferedBytes <= buffer, "the transport held more than its buffer")

        while let chunk = try await iterator.next() {
            #expect(chunk.count <= 65_536)
            checker.check(chunk)
        }
        #expect(checker.offset == total)
        #expect(transport.transfers.streams.resumptions >= 1)
        #expect(transport.transfers.streams.peakBufferedBytes <= buffer, "an exact bound, whatever the machine's load")
    }

    @Test func aBufferSmallerThanAChunkBoundsEveryChunk() async throws {
        let transport = Self.streamingTransport(bufferBytes: 1_000)
        let response = try await transport.stream(Self.request("/chunks"), maxResponseBytes: 1_000_000)
        var bytes: [UInt8] = []
        for try await chunk in response.body {
            #expect(chunk.count <= 1_000)
            bytes.append(contentsOf: chunk)
        }
        #expect(bytes == (0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
        #expect(transport.transfers.streams.peakBufferedBytes <= 1_000)
    }
    #endif

    @Test(.failureMode("design/19", "a streamed body trickles"))
    func aTrickleIsDeliveredAsItArrivesNotWhenAChunkFills() async throws {
        let received = ReaderProgress()
        let server = try LoopbackServer { connection in
            guard connection.writeHead(200, ["Content-Type": "text/event-stream"]) else { return }
            for index in 0..<5 {
                guard connection.write(Array("event \(index)\n".utf8)) else { return }
                guard received.wait(for: index, timeout: .seconds(10)) else { return }
            }
        }
        defer { server.stop() }
        let transport = Self.loopbackTransport()
        let response = try await transport.stream(Self.loopbackRequest(server, "/events"), maxResponseBytes: 1 << 20)
        var text = ""
        var iterator = response.body.makeAsyncIterator()
        for index in 0..<5 {
            while !text.contains("event \(index)\n") {
                guard let chunk = try await iterator.next() else {
                    Issue.record("the body ended before event \(index): \(text)")
                    return
                }
                text += String(decoding: chunk, as: UTF8.self)
            }
            received.reached(index)
        }
        #expect(try await iterator.next() == nil)
    }

    @Test(.failureMode("design/19", "a streamed body fails after its head"))
    func aConnectionLostMidBodyIsThrownAfterTheBytesThatArrived() async throws {
        let server = try LoopbackServer { connection in
            guard connection.writeHead(200, ["Content-Length": "1000000"]) else { return }
            for _ in 0..<5 { _ = connection.write([UInt8](repeating: 1, count: 60_000)) }
        }
        defer { server.stop() }
        let transport = Self.loopbackTransport()
        let response = try await transport.stream(Self.loopbackRequest(server, "/cut"), maxResponseBytes: 10_000_000)
        var delivered = 0
        do {
            for try await chunk in response.body { delivered += chunk.count }
            Issue.record("the body ended without failing")
        } catch {
            #expect(error is URLError, "got \(error)")
            #if canImport(Darwin)
            #expect((error as? URLError)?.code == .networkConnectionLost, "got \(error)")
            #endif
        }
        #expect(delivered <= 300_000, "delivered \(delivered)")
        var again = 0
        for try await chunk in response.body { again += chunk.count }
        #expect(again == 0, "after a failure the sequence has ended")
    }

    @Test(.failureMode("design/19", "the caller is cancelled while a body is read"))
    func cancellingTheReaderMidBodyDropsTheConnection() async throws {
        let server = try LoopbackServer { connection in
            guard connection.writeHead(200, ["Content-Length": String(1 << 30)]) else { return }
            while connection.write([UInt8](repeating: 1, count: 65_536)) {}
        }
        defer { server.stop() }
        let transport = Self.loopbackTransport(bufferBytes: 256 * 1024)
        let response = try await transport.stream(Self.loopbackRequest(server, "/endless"), maxResponseBytes: 1 << 30)
        let reading = Task { () async throws -> Int in
            var total = 0
            for try await chunk in response.body { total += chunk.count }
            return total
        }
        await eventually("the body never began") { server.bytesWritten > 1_000_000 }
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
        await eventually("the connection was never dropped") { server.peerGoneCount >= 1 }
        let second = try await transport.stream(Self.loopbackRequest(server, "/endless"), maxResponseBytes: 1 << 30)
        second.body.cancel()
        await eventually("the second connection was never dropped") { server.peerGoneCount >= 2 }
    }

    @Test(.failureMode("design/19", "a streamed response is abandoned unread"))
    func cancellingOrDroppingTheStreamCancelsTheDataTask() async throws {
        let transport = Self.streamingTransport()
        let response = try await transport.stream(Self.request("/big"), maxResponseBytes: 10_000_000)
        response.body.cancel()
        await eventually("the data task was never cancelled") { StubProtocol.hasStopped("/big") }
        await #expect(throws: CancellationError.self) {
            for try await _ in response.body {}
        }

        StubProtocol.reset()
        var dropped: HTTPStreamedResponse? = try await transport.stream(Self.request("/big"), maxResponseBytes: 10_000_000)
        #expect(dropped != nil)
        dropped = nil
        #expect(dropped == nil)
        await eventually("dropping the stream never cancelled the data task") { StubProtocol.hasStopped("/big") }
    }

    @Test func cancellingBeforeTheHeadCancelsTheRequestAndThrowsCancellationError() async throws {
        let transport = Self.streamingTransport()
        let task = Task { try await transport.stream(Self.request("/hang"), maxResponseBytes: 1000) }
        await eventually { StubProtocol.hasStarted("/hang") }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await eventually("the data task was never cancelled") { StubProtocol.hasStopped("/hang") }
    }

    @Test(.failureMode("design/19", "a streamed body is longer than its limit"))
    func aBodyPastTheLimitEndsTheStreamAndCancelsTheTask() async throws {
        let transport = Self.streamingTransport()
        let response = try await transport.stream(Self.request("/big"), maxResponseBytes: 100_000)
        var delivered = 0
        do {
            for try await chunk in response.body { delivered += chunk.count }
            Issue.record("the body ended without failing")
        } catch {
            #expect(error as? HTTPTransportError == .responseTooLarge(limit: 100_000))
        }
        #expect(delivered == 100_000, "up to the limit, and not a byte more")
        await eventually("the data task was never cancelled") { StubProtocol.hasStopped("/big") }
    }

    @Test func aDeclaredLengthOverTheLimitFailsBeforeTheFirstByte() async throws {
        let transport = Self.streamingTransport()
        await #expect(throws: HTTPTransportError.responseTooLarge(limit: 1000)) {
            try await transport.stream(Self.request("/declared"), maxResponseBytes: 1000)
        }
        await eventually { StubProtocol.hasStopped("/declared") }
    }

    @Test func aHeadAndEmptyStatusesStreamTheirHeadersWhenTheDeclaredLengthExceedsTheLimit() async throws {
        let transport = Self.streamingTransport()
        let head = try await transport.stream(Self.request("/representation", method: .head), maxResponseBytes: 1_000)
        #expect(head.status == 200)
        #expect(head.headers["Content-Length"] == "20000000")
        #expect(head.headers["ETag"] == "\"model\"")
        var headBytes = 0
        for try await chunk in head.body { headBytes += chunk.count }
        #expect(headBytes == 0)

        let empty = try await transport.stream(Self.request("/no-content"), maxResponseBytes: 1_000)
        #expect(empty.status == 204)
        #expect(empty.headers["ETag"] == "\"gone\"")
        var emptyBytes = 0
        for try await chunk in empty.body { emptyBytes += chunk.count }
        #expect(emptyBytes == 0)

        let cached = try await transport.stream(Self.request("/not-modified"), maxResponseBytes: 1_000)
        #expect(cached.status == 304)
        #expect(cached.headers["ETag"] == "\"cached\"")

        let fat = try await transport.stream(Self.request("/head-bytes", method: .head), maxResponseBytes: 1_000)
        var delivered = 0
        do {
            for try await chunk in fat.body { delivered += chunk.count }
            Issue.record("the body ended without failing")
        } catch {
            #expect(error as? HTTPTransportError == .responseTooLarge(limit: 1_000))
        }
        #expect(delivered <= 1_000)
    }

    @Test func theClientDoesNotRefuseAHeadForTheLengthItDeclares() async throws {
        let api = HTTPClient(
            base: URL(string: "https://api.example.com")!, policy: .testing(attempts: 1, maxResponseBytes: 1_000),
            transport: Self.streamingTransport())
        let response = try await api.stream(.head("/representation"), maxBytes: 1_000)
        #expect(response.status == 200)
        #expect(response.headers["Content-Length"] == "20000000")
        #expect(response.headers["Accept-Ranges"] == "bytes")
        var total = 0
        for try await chunk in response.body { total += chunk.count }
        #expect(total == 0)

        let empty = try await api.stream(.get("/no-content"), maxBytes: 1_000)
        #expect(empty.status == 204)
        let cached = try await api.stream(.get("/not-modified"), maxBytes: 1_000, accepting: [304])
        #expect(cached.status == 304)
        #expect(cached.headers["ETag"] == "\"cached\"")

        let refused = await #expect(throws: HTTPError.self) {
            try await api.stream(.get("/representation"), maxBytes: 1_000)
        }
        #expect(refused == .responseTooLarge(limit: 1_000, attempts: 1))
    }

    @Test func aNetworkFailureBeforeTheHeadIsTheURLError() async {
        let transport = Self.streamingTransport()
        let error = await #expect(throws: URLError.self) {
            try await transport.stream(Self.request("/offline"), maxResponseBytes: 1000)
        }
        #expect(error?.code == .notConnectedToInternet)
    }

    @Test func aCallersConfigurationReachesTheSessionForStreamingToo() async throws {
        let transport = Self.streamingTransport { configuration in
            #if canImport(Darwin)
            configuration.waitsForConnectivity = true
            configuration.allowsExpensiveNetworkAccess = false
            configuration.allowsConstrainedNetworkAccess = false
            #endif
            configuration.timeoutIntervalForRequest = 45
            configuration.httpAdditionalHeaders = ["X-From-Configuration": "yes"]
        }
        let response = try await transport.stream(Self.request("/ok"), maxResponseBytes: 1000)
        var bytes: [UInt8] = []
        for try await chunk in response.body { bytes.append(contentsOf: chunk) }
        #expect(String(decoding: bytes, as: UTF8.self) == "hello")
        #if canImport(Darwin)
        #expect(StubProtocol.seen.first?.headers["X-From-Configuration"] == "yes", "the session is the configuration's")
        #endif
    }

    @Test func aRealHeadAndEmptyStatusesAreNotRefusedForTheLengthTheyDeclare() async throws {
        let server = try LoopbackServer { connection in
            let fields = ["Content-Length": "20000000", "ETag": "\"model\""]
            switch (connection.method, connection.path) {
            case ("HEAD", "/model"):
                _ = connection.writeHead(200, fields)
            case (_, "/empty"):
                _ = connection.writeHead(204, fields)
            case (_, "/cached"):
                _ = connection.writeHead(304, fields)
            default:
                _ = connection.writeHead(404)
            }
        }
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let transport = URLSessionTransport(configuration: configuration)

        func call(_ method: HTTPMethod, _ path: String) -> HTTPRequest {
            HTTPRequest(method: method, target: .url(server.url(path)))
        }

        let head = try await transport.send(call(.head, "/model"), maxResponseBytes: 1_000)
        #expect(head.status == 200)
        #expect(head.headers["Content-Length"] == "20000000")
        #expect(head.headers["ETag"] == "\"model\"")
        #expect(head.body.isEmpty)

        let streamed = try await transport.stream(call(.head, "/model"), maxResponseBytes: 1_000)
        #expect(streamed.status == 200)
        #expect(streamed.headers["ETag"] == "\"model\"")
        var streamedBytes = 0
        for try await chunk in streamed.body { streamedBytes += chunk.count }
        #expect(streamedBytes == 0)

        let empty = try await transport.send(call(.get, "/empty"), maxResponseBytes: 1_000)
        #expect(empty.status == 204)
        #expect(empty.body.isEmpty)

        let cached = try await transport.send(call(.get, "/cached"), maxResponseBytes: 1_000)
        #expect(cached.status == 304)
        #expect(cached.body.isEmpty)
        #expect(cached.headers["ETag"] == "\"model\"")
    }

    @Test func theClientStreamsOverTheRealTransport() async throws {
        let api = HTTPClient(base: URL(string: "https://api.example.com")!, transport: Self.streamingTransport())
        let response = try await api.stream(.get("/chunks"), maxBytes: 1_000_000)
        var total = 0
        for try await chunk in response.body { total += chunk.count }
        #expect(total == 100_000)
        let missing = await #expect(throws: HTTPError.self) { try await api.stream(.get("/missing"), maxBytes: 1000) }
        #expect(missing?.statusCode == 404)
    }
}

final class ReaderProgress: Sendable {
    private let taken = Mutex(-1)

    func reached(_ index: Int) {
        taken.withLock { $0 = max($0, index) }
    }

    func wait(for index: Int, timeout: Duration) -> Bool {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: timeout)
        while clock.now < end {
            if taken.withLock({ $0 >= index }) { return true }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return false
    }
}
