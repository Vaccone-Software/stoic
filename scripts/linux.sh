#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

targets="Stoic StoicTesting StoicJSON StoicFuzzy StoicSchema StoicSchemaTesting StoicFoundation StoicSettings StoicStore StoicSealed StoicObservability StoicHTTP StoicDownloads StoicTime StoicLive StoicAttestation"

if [ "${1:-}" = "--docker" ]; then
    exec docker run --rm -v "$PWD":/src -w /src swift:6.4 scripts/linux.sh
fi

for target in $targets; do
    printf '== %s\n' "$target"
    swift build --traits Attestation --build-path /tmp/stoic-linux-build --target "$target"
done
printf '\nAll Linux targets built.\n'

printf '\n== tests\n'
SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-$(nproc)}
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH
swift test --traits Attestation --build-path /tmp/stoic-linux-build
printf '\nAll Linux tests passed.\n'

printf '\n== adoption\n'
scripts/adoption.sh
