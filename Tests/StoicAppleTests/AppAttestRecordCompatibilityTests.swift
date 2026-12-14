#if canImport(DeviceCheck) && canImport(CryptoKit)
import Foundation
import Stoic
@testable import StoicApple
import Testing

@Suite("App Attest: the key records released builds kept")
struct AppAttestRecordCompatibilityTests {
    static let directory = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Compatibility/app-attest.record")

    static let named: [String: AppAttestRecord.Stage] = {
        let challenge = AppAttestChallenge(bytes: Array(0..<32), lifetime: .seconds(600))
        let at = Moment(sinceEpoch: .seconds(1_767_225_600))
        return [
            "generated": .generated(key: "key-id-1"),
            "attesting": .attesting(key: "key-id-1", challenge: challenge, at: at),
            "attested": .attested(key: "key-id-1", challenge: challenge, attestation: Array(repeating: 0xA5, count: 48)),
            "enrolled": .enrolled(key: "key-id-1"),
            "refused": .refused(code: "key_refused", until: at + .seconds(86_400)),
        ]
    }()

    @Test func aKeyRecordReadsAsTheReleaseWroteIt() throws {
        var read = 0
        for release in try FileManager.default.contentsOfDirectory(atPath: Self.directory.path).sorted() {
            let folder = Self.directory.appending(path: release)
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where file.hasSuffix(".json") {
                let name = String(file.dropLast(".json".count))
                let bytes = try Data(contentsOf: folder.appending(path: file))
                let record = try JSONDecoder().decode(AppAttestRecord.self, from: bytes)
                let stage = try #require(record.stage, "\(release)/\(name)")
                #expect(stage == Self.named[name], "\(release)/\(name)")
                let again = try JSONSerialization.jsonObject(with: try AppAttestRecord(stage).encoded()) as? NSDictionary
                let recorded = try JSONSerialization.jsonObject(with: bytes) as? NSDictionary
                #expect(again != nil && again == recorded, "\(release)/\(name) is written differently today")
                read += 1
            }
        }
        #expect(read >= Self.named.count)
    }
}
#endif
