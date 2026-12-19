#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

step() { printf '\n== %s\n' "$1"; }

SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(sysctl -n hw.ncpu)}
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH

step "package graph: every dependency allowed by the layering, declared and used"
graph=$(mktemp)
swift package dump-package > "$graph"
swift scripts/package-graph.swift "$graph"
rm -f "$graph"

step "build"
swift build

step "tests"
swift test

step "tests under Thread Sanitizer: the concurrency primitives (data races the model tests cannot see)"
swift test --sanitize=thread \
    --filter 'Semaphore|Channel|SingleFlight|TaskSlot|Scope|RaceAndMap|Supervis|ServiceGraph|StateMachine|Simulation|Abandoning|Hedge|CircuitBreaker|RateLimiter|Bulkhead|AttemptKey|Perform|Operation|Urgency|StoicXPCTests|StoicProcessTests|Inactivity|ExpiringWork|Lifecycle|ReleaseScenario|OutboxRemember|RunBlocking|PollUntil|RevocableLock|Provenance|HTTPAuthenticator|AppAttester|StoicAttestedHTTPTests|Reconciler|StoicLiveTests|URLSessionTransportTests|StreamTransferTests' \
    --skip 'LifecycleCrashTests|OutboxRememberCrashTests|aSlowConsumerMakesTheServerWait'

step "tests under Address Sanitizer: every suite (memory errors the type system cannot rule out)"
swift test --sanitize=address \
    --skip 'openingTwentyThousandPendingEntriesIsFast|theTimeToOpenGrowsLinearlyNotQuadratically|didYouMeanIsComputedOnlyForIssuesThatAreRecorded|positionsOfAThousandIssuesOnOneLongLineCostOnePass|deepNestingIsRefusedNotACrash'

step "compile-fail: a Scope, TaskScope or Saga handle cannot escape its body (design/04); a proof cannot be forged (design/28)"
bin=$(swift build --show-bin-path)
for file in scripts/compile-fail/*.swift; do
    expected=$(sed -n 's|^// expect-error: ||p' "$file" | head -1)
    status=0
    output=$(swiftc -emit-sil -o /dev/null -I "$bin" -I "$bin/Modules" -swift-version 6 \
        -enable-upcoming-feature ExistentialAny -enable-upcoming-feature NonisolatedNonsendingByDefault \
        "$file" 2>&1) || status=$?
    if [ -z "$expected" ]; then
        if [ "$status" -ne 0 ]; then
            printf '%s\n' "$output"
            printf 'FAIL %s: the control must compile\n' "$file"
            exit 1
        fi
    elif [ "$status" -eq 0 ]; then
        printf 'FAIL %s: it compiled, but must not (expected: %s)\n' "$file" "$expected"
        exit 1
    elif ! printf '%s\n' "$output" | grep 'error:' | grep -qF -- "$expected"; then
        printf '%s\n' "$output"
        printf 'FAIL %s: failed, but not with "%s"\n' "$file" "$expected"
        exit 1
    fi
    printf '  ok %s\n' "$file"
done

step "lint rule tests (Lint trait)"
swift test --traits Lint --filter StoicLintCoreTests

step "house style: the only comments are public API docs and those a tool reads (AGENTS.md)"
swift test --traits Lint --filter HouseStyleTests

step "self-lint, against Stoic's escape budget (design/13)"
swift run --traits Lint stoic-lint --baseline .stoic-lint-baseline.json Sources Plugins Package.swift

step "examples lint: what agents copy is clean, with no baseline"
swift run --traits Lint stoic-lint Examples

step "public API: no breaking change since the last release, unless allowed in writing"
if latest=$(git describe --tags --abbrev=0 2>/dev/null); then
    allowlist=""
    if [ -s api-breakage-allowlist.txt ]; then allowlist="--breakage-allowlist-path api-breakage-allowlist.txt"; fi
    swift package diagnose-api-breaking-changes "$latest" $allowlist
else
    echo "no release tag to compare with (CI checks out with tags; a shallow local clone may not)"
    exit 1
fi

step "allocations: no hot path's median call allocates more than recorded (Benchmarks/allocations.json)"
(cd Benchmarks && swift run -c release StoicBenchmarks --check allocations.json)

step "macros (Macros trait): expansion tests, usage tests, schemas against their hand-written twins"
swift build --traits Macros
swift test --traits Macros --filter StoicMacros

step "sealed storage (Crypto trait): StoicSealed and StoicSealedKeychain build and their tests pass, with swift-crypto"
swift build --traits Crypto
swift test --traits Crypto --filter 'StoicSealedTests|StoicSealedKeychainTests'
swift test --traits Crypto --sanitize=thread --filter 'StoicSealedTests|StoicSealedKeychainTests'
swift test --traits Crypto --sanitize=address --filter 'StoicSealedTests|StoicSealedKeychainTests'

step "downloads (Crypto trait): StoicDownloads builds and its tests pass: every failure-mode row, every crash point, the simulation"
swift test --traits Crypto --filter 'StoicDownloadsTests'
swift test --traits Crypto --sanitize=address --filter 'StoicDownloadsTests' --skip 'aCrashDuringTheRecoveryRunIsRecoverableToo'

step "App Attest (Attestation trait): StoicAttestation builds and its tests pass against Apple's real bytes and the stand-in; end to end with StoicAttestedHTTP"
swift build --traits Attestation
swift test --traits Attestation --filter 'StoicAttestationTests|StoicAttestedHTTPTests'
swift test --traits Attestation --sanitize=thread --filter 'AppAttestGateTests|EndToEndTests|AppAttestAuthenticatorTests'
swift test --traits Attestation --sanitize=address --filter 'StoicAttestationTests|StoicAttestedHTTPTests' \
    --skip 'theWindowMatchesTheModelOverAMillionSequences|randomBytesNeverTrapAndNeverReadTwoWays|mutationsOfARealAttestationNeverTrap|randomTextNeverTraps|AttestationCompileFailTests'
bin=$(swift build --traits Attestation --show-bin-path)
for file in scripts/compile-fail/attestation/*.swift; do
    expected=$(sed -n 's|^// expect-error: ||p' "$file" | head -1)
    status=0
    output=$(swiftc -emit-sil -o /dev/null -I "$bin" -I "$bin/Modules" -swift-version 6 \
        -enable-upcoming-feature ExistentialAny -enable-upcoming-feature NonisolatedNonsendingByDefault \
        "$file" 2>&1) || status=$?
    if [ -z "$expected" ]; then
        if [ "$status" -ne 0 ]; then
            printf '%s\n' "$output"
            printf 'FAIL %s: the control must compile\n' "$file"
            exit 1
        fi
    elif [ "$status" -eq 0 ]; then
        printf 'FAIL %s: it compiled, but must not (expected: %s)\n' "$file" "$expected"
        exit 1
    elif ! printf '%s\n' "$output" | grep 'error:' | grep -qF -- "$expected"; then
        printf '%s\n' "$output"
        printf 'FAIL %s: failed, but not with "%s"\n' "$file" "$expected"
        exit 1
    fi
    printf '  ok %s\n' "$file"
done

step "adoption: an app adopting every library, with no traits, fetches nothing and builds; with Crypto, only swift-crypto; with Attestation, only swift-crypto, swift-asn1 and swift-certificates"
scripts/adoption.sh

step "iOS: every library builds for iOS (UIKit paths compile only there)"
ios_sdk=$(xcrun --sdk iphoneos --show-sdk-path)
swift build --traits Crypto --target StoicSealed --sdk "$ios_sdk" --triple arm64-apple-ios27.0 --build-path .build/ios-sealed
swift build --traits Crypto --target StoicSealedKeychain --sdk "$ios_sdk" --triple arm64-apple-ios27.0 --build-path .build/ios-sealed
swift build --traits Crypto --target StoicDownloads --sdk "$ios_sdk" --triple arm64-apple-ios27.0 --build-path .build/ios-sealed
swift build --traits Attestation --target StoicAttestation --sdk "$ios_sdk" --triple arm64-apple-ios27.0 --build-path .build/ios-sealed
for scheme in Stoic StoicTesting StoicJSON StoicFuzzy StoicSchema StoicSchemaTesting StoicFoundation StoicStore StoicSettings StoicHTTP StoicTime StoicLive StoicApple StoicUIKit StoicAppKit StoicObservability StoicXPC StoicProcess StoicAttestedHTTP; do
    xcodebuild -quiet -scheme "$scheme" -destination 'generic/platform=iOS' \
        -derivedDataPath .build/ios build
done

step "documentation: DocC builds with no warnings, in every library (broken links, undocumented parameters)"
docs=$(mktemp)
for scheme in Stoic StoicTesting StoicJSON StoicFuzzy StoicSchema StoicSchemaTesting StoicFoundation StoicStore StoicSettings \
    StoicHTTP StoicTime StoicLive StoicObservability StoicApple StoicAppKit StoicUIKit StoicXPC StoicProcess StoicAttestedHTTP; do
    destination='platform=macOS'
    if [ "$scheme" = StoicUIKit ]; then destination='generic/platform=iOS'; fi
    xcodebuild docbuild -scheme "$scheme" -destination "$destination" -derivedDataPath .build/docs > "$docs" 2>&1 || {
        tail -30 "$docs"
        printf 'FAIL %s: docbuild failed\n' "$scheme"
        exit 1
    }
    warnings=$(grep -E "warning:" "$docs" | grep -v "(in target" | sort -u || true)
    if [ -n "$warnings" ]; then
        printf '%s\n' "$warnings"
        printf 'FAIL %s: DocC warnings\n' "$scheme"
        exit 1
    fi
    printf '  ok %s\n' "$scheme"
done
rm -f "$docs"

step "XPC services against real processes: an app bundle and its service, through launchd (design/25)"
scripts/xpc-integration.sh

if [ "${1:-}" = "--stress" ]; then
    step "stress: every suite, up to 100 repetitions"
    swift test --maximum-repetitions 100 --repeat-until fail
fi

printf '\nAll checks passed.\n'
