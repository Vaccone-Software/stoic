#if STOIC_CRYPTO
import Foundation
import Stoic
import StoicDownloads
import StoicHTTP
import StoicStore
import StoicTesting
import Testing

struct CrashReport: CustomStringConvertible {
    var name: String
    var operationCount = 0
    var images = 0
    var violations: [String] = []

    var description: String {
        "\(name): \(operationCount + 1) crash points, \(images) crash images, \(violations.count) violations"
            + violations.prefix(5).map { "\n  - \($0)" }.joined()
    }
}

func exploreDownloadCrashes(
    _ name: String,
    samples: Int = 4,
    setup: (SimulatedFileSystem) throws -> Void,
    operation: (SimulatedFileSystem) async throws -> Void,
    check: (SimulatedFileSystem, _ returned: Bool) async throws -> String?
) async throws -> CrashReport {
    let disk = SimulatedFileSystem()
    try setup(disk)
    disk.settle()
    try await operation(disk)
    var report = CrashReport(name: name)
    report.operationCount = disk.operationCount
    let operations = disk.operations
    let returnedAt = disk.checkpoints.first { $0.label == "returned" }?.operationCount ?? Int.max
    for point in 0...disk.operationCount {
        for image in disk.crashImages(afterOperation: point, samples: samples, seed: UInt64(point)) {
            report.images += 1
            let problem: String?
            do {
                problem = try await check(image.fileSystem, point >= returnedAt)
            } catch {
                problem = "the check threw \(error)"
            }
            if let problem {
                let after = point == 0 ? "the start" : operations[point - 1].description
                report.violations.append("crash point \(point) (after \(after)): \(problem)\n    disk: \(image.description)")
            }
        }
    }
    return report
}

func recover(_ disk: SimulatedFileSystem, data: [UInt8], request: Download, policy: DownloadPolicy) async throws -> DownloadResult {
    let transport = ScriptedTransport()
    transport.on(.get("/model.bin"), respond: [.serving(Resource(data, etag: "\"v1\""), chunkSize: 700)])
    let client = HTTPClient(base: modelsBase, transport: transport)
    return try await Downloader(client: client, fileSystem: disk, policy: policy, label: "recovery").download(request)
}
#endif
