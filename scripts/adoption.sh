#!/bin/sh
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"

portable="Stoic StoicTesting StoicJSON StoicFuzzy StoicSchema StoicSchemaTesting StoicFoundation StoicStore StoicSettings StoicSealed StoicObservability StoicHTTP StoicDownloads StoicTime StoicLive StoicAttestation"
apple="StoicApple StoicAppKit StoicUIKit StoicSealedKeychain StoicXPC StoicProcess StoicAttestedHTTP"
case "$(uname -s)" in
    Darwin) products="$portable $apple" ;;
    *) products="$portable" ;;
esac

identity="$(basename "$root")"

resolve() {
    if [ -f "$root/Package.resolved" ]; then
        cp "$root/Package.resolved" Package.resolved
    fi
    swift package resolve
}

work="$(mktemp -d "${TMPDIR:-/tmp}/stoic-adoption.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/Sources/App"

dependencies=""
imports=""
count=0
for product in $products; do
    dependencies="$dependencies .product(name: \"$product\", package: \"$identity\"),"
    imports="${imports}import $product
"
    count=$((count + 1))
done

cat > "$work/Package.swift" <<EOF
// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "adopter",
    platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
    dependencies: [.package(path: "$root")],
    targets: [.executableTarget(name: "App", dependencies: [$dependencies])]
)
EOF
printf '%s\n' "$imports" > "$work/Sources/App/main.swift"

cd "$work"
resolve
if [ -f Package.resolved ] && grep -q '"identity"' Package.resolved; then
    echo "error: adopting Stoic without traits fetched remote packages:" >&2
    grep '"identity"' Package.resolved >&2
    exit 1
fi
if [ -n "$(ls -A .build/checkouts 2>/dev/null)" ]; then
    echo "error: adopting Stoic without traits checked out:" "$(ls .build/checkouts)" >&2
    exit 1
fi
swift build
echo "adopted $count Stoic libraries with no traits: nothing fetched, everything built"

crypto="$(mktemp -d "${TMPDIR:-/tmp}/stoic-adoption-crypto.XXXXXX")"
trap 'rm -rf "$work" "$crypto"' EXIT
mkdir -p "$crypto/Sources/App"
products='.product(name: "StoicSealed", package: "'"$identity"'"),'
case "$(uname -s)" in
    Darwin) products="$products .product(name: \"StoicSealedKeychain\", package: \"$identity\"), .product(name: \"StoicApple\", package: \"$identity\")," ;;
esac
cat > "$crypto/Package.swift" <<EOF
// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "adopter-crypto",
    platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
    dependencies: [.package(path: "$root", traits: ["Crypto"])],
    targets: [.executableTarget(name: "App", dependencies: [$products])]
)
EOF
cat > "$crypto/Sources/App/main.swift" <<'EOF'
import Foundation
import StoicSealed

let directory = NSTemporaryDirectory() + "stoic-adoption-" + UUID().uuidString
try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: directory) }

let testCustody = makeCustody()
let ring = try Keyring.open(name: "adoption.keyring", custody: testCustody, ifMissing: .create).keyring
let context = SealContext("adoption.note", "1")
let file = SealedFile(keyring: ring)
try file.write(Array("sealed".utf8), to: directory + "/note", context: context)
guard try file.read(directory + "/note", context: context) == Array("sealed".utf8) else { fatalError("a sealed file did not read back") }
let log = try SealedJournal.open(at: directory + "/log", context: context, keyring: ring)
try log.append(Array("record".utf8))
try log.compact(snapshot: Array("folded".utf8), rotatingKey: true)
guard try log.replay().snapshot?.bytes == Array("folded".utf8) else { fatalError("a sealed journal did not compact") }
print("adopted StoicSealed with the Crypto trait: sealed, opened and rotated")
EOF
case "$(uname -s)" in
    Darwin)
        line="$(grep -m1 '^let custody = SecretStoreCustody(' "$root/design/24-sealed-storage.md" || true)"
        if [ -z "$line" ]; then
            echo "error: the SecretStoreCustody line was not found in design/24-sealed-storage.md" >&2
            exit 1
        fi
        {
            printf 'import StoicApple\nimport StoicSealed\nimport StoicSealedKeychain\n\n'
            printf '%s\n' "$line"
            printf '\nfunc documentedCustody() -> any KeyCustody { custody }\n'
        } > "$crypto/Sources/App/Documented.swift"
        cat > "$crypto/Sources/App/Custody.swift" <<'EOF'
import StoicApple
import StoicSealed
import StoicSealedKeychain

func makeCustody() -> any KeyCustody { SecretStoreCustody(InMemorySecretStore()) }
EOF
        ;;
    *)
        cat > "$crypto/Sources/App/Custody.swift" <<'EOF'
import StoicSealed

func makeCustody() -> any KeyCustody { InMemoryKeyCustody() }
EOF
        ;;
esac

cd "$crypto"
resolve
if [ ! -f Package.resolved ] || ! grep -q '"identity" : "swift-crypto"' Package.resolved; then
    echo "error: adopting StoicSealed with the Crypto trait did not resolve swift-crypto" >&2
    exit 1
fi
extra="$(grep '"identity"' Package.resolved | grep -v -e swift-crypto -e swift-asn1 || true)"
if [ -n "$extra" ]; then
    echo "error: the Crypto trait fetched more than swift-crypto:" >&2
    printf '%s\n' "$extra" >&2
    exit 1
fi
swift run App
echo "adopted StoicSealed with the Crypto trait: swift-crypto fetched, nothing else"

attestation="$(mktemp -d "${TMPDIR:-/tmp}/stoic-adoption-attestation.XXXXXX")"
trap 'rm -rf "$work" "$crypto" "$attestation"' EXIT
mkdir -p "$attestation/Sources/App"
cat > "$attestation/Package.swift" <<EOF
// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "adopter-attestation",
    platforms: [.macOS(.v27), .iOS(.v27), .tvOS(.v27), .watchOS(.v27), .visionOS(.v27)],
    dependencies: [.package(path: "$root", traits: ["Attestation"])],
    targets: [.executableTarget(name: "App", dependencies: [
        .product(name: "StoicAttestation", package: "$identity"), .product(name: "Stoic", package: "$identity"),
    ])]
)
EOF
cat > "$attestation/Sources/App/main.swift" <<'EOF'
import Stoic
import StoicAttestation

let gate = AppAttestGate(
    app: try AppID("A1B2C3D4E5.app.adopter"), environment: .production, authority: "api.adopter.example",
    challenges: try AppAttestChallenges(keys: [Secret(Array(repeating: 1, count: 32))]),
    ledger: InMemoryAppAttestLedger(), ifUnsupported: .refuse)
let challenge = gate.challenge(.requests)
_ = try gate.challenges.check(challenge.bytes, for: .requests)
let unsigned = SignedRequest(method: "POST", path: "/v1/x", query: "", headers: [], body: [])
do {
    _ = try await gate.verify(unsigned, account: nil)
    fatalError("an unsigned request was accepted")
} catch {
    guard error.code == "missing" else { fatalError("refused as \(error.code), not missing") }
}
guard AppAttestRoot.apple.fingerprint.count == 32 else { fatalError("Apple's root is not embedded") }
print("adopted StoicAttestation with the Attestation trait: a challenge issued and checked, an unsigned request refused")
EOF

cd "$attestation"
resolve
for package in swift-crypto swift-asn1 swift-certificates; do
    if [ ! -f Package.resolved ] || ! grep -q "\"identity\" : \"$package\"" Package.resolved; then
        echo "error: adopting StoicAttestation with the Attestation trait did not resolve $package" >&2
        exit 1
    fi
done
extra="$(grep '"identity"' Package.resolved | grep -v -e swift-crypto -e swift-asn1 -e swift-certificates || true)"
if [ -n "$extra" ]; then
    echo "error: the Attestation trait fetched more than swift-crypto, swift-asn1 and swift-certificates:" >&2
    printf '%s\n' "$extra" >&2
    exit 1
fi
swift run App
echo "adopted StoicAttestation with the Attestation trait: swift-crypto, swift-asn1 and swift-certificates fetched, nothing else"
