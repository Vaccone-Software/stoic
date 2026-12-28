#!/bin/sh
set -eu
called_from=$PWD
cd "$(dirname "$0")/.."

repository=Vaccone-Software/stoic
asset=docs-root.tgz

usage() {
    cat >&2 <<USAGE
usage: scripts/release.sh X.Y.Z NOTES.md --prerelease|--stable [--dry-run]

Publishes HEAD as Stoic X.Y.Z, with its documentation attached as $asset.
NOTES.md is kept outside the repository, whose tree must be clean.
--dry-run checks everything and builds the documentation, then stops before
anything is written to GitHub.
USAGE
    exit 2
}

step() { printf '\n== %s\n' "$1"; }
fail() {
    printf 'FAIL %s\n' "$1" >&2
    exit 1
}

version=""
notes=""
kind=""
dry_run=false
for argument in "$@"; do
    case "$argument" in
        --prerelease | --stable)
            [ -z "$kind" ] || usage
            kind=${argument#--}
            ;;
        --dry-run) dry_run=true ;;
        -*) usage ;;
        *) if [ -z "$version" ]; then version=$argument; elif [ -z "$notes" ]; then notes=$argument; else usage; fi ;;
    esac
done
if [ -z "$notes" ] || [ -z "$kind" ]; then usage; fi
case "$notes" in /*) ;; *) notes=$called_from/$notes ;; esac
if [ "$kind" = prerelease ]; then prerelease=true; else prerelease=false; fi

stage=checking
drafted=false
work=$(mktemp -d "${TMPDIR:-/tmp}/stoic-release.XXXXXX")

state_on_github() {
    gh api --paginate "repos/$repository/releases?per_page=100" \
        --jq ".[] | select(.tag_name == \"$version\") | if .draft then \"draft\" else \"published\" end"
}

draft_is_left() {
    cat >&2 <<LEFT

Not published. A draft of $version is left on GitHub; it has no tag, and only
maintainers see it. Delete it, then run this script again:

    gh release delete $version --repo $repository --yes
LEFT
}

published_already() {
    cat >&2 <<LEFT

$version IS published: its tag and its files cannot be changed, and the version
cannot be used again. Do not run this script again for it. Look at what failed above, and at the release:

    gh release view $version --repo $repository
LEFT
}

leave() {
    status=$?
    trap - EXIT
    rm -rf "$work"
    if [ "$status" -eq 0 ]; then exit 0; fi
    case "$stage" in
        checking) printf '\nNothing was written to GitHub.\n' >&2 ;;
        writing)
            if ! state=$(state_on_github); then state=unknown; fi
            if [ -z "$state" ] && "$drafted"; then state=unknown; fi
            case "$state" in
                "") printf '\nNot published, and nothing is left on GitHub.\n' >&2 ;;
                draft) draft_is_left ;;
                published) published_already ;;
                *)
                    cat >&2 <<LEFT

GitHub does not say what is left of $version. Before running this again, look:

    gh release view $version --repo $repository --json isDraft,assets

"release not found": nothing is left. "isDraft": true: delete the draft with
gh release delete $version --repo $repository --yes. "isDraft": false: it is
published, and cannot be changed.
LEFT
                    ;;
            esac
            ;;
        published) published_already ;;
    esac
    exit "$status"
}
trap leave EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

step "ready to release"
printf '%s\n' "$version" | grep -qE '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' ||
    fail "$version is not a version: X.Y.Z, with no v"
[ -s "$notes" ] || fail "$notes: no such file, or no notes in it"
cp "$notes" "$work/notes.md"
[ -z "$(git status --porcelain)" ] || {
    git status --short >&2
    fail "the tree is not clean"
}
commit=$(git rev-parse HEAD)
git fetch --quiet origin '+refs/heads/main:refs/remotes/origin/main'
git merge-base --is-ancestor "$commit" refs/remotes/origin/main ||
    fail "HEAD ($commit) is not on origin/main"
tag=$(git tag --list "$version")
[ -z "$tag" ] || fail "the tag $version already exists here"
tag=$(git ls-remote --tags origin "refs/tags/$version")
[ -z "$tag" ] || fail "the tag $version already exists on origin"
access=$(gh api "repos/$repository" --jq .permissions.push)
[ "$access" = true ] || fail "the account gh is signed in to cannot release $repository"
state=$(state_on_github)
[ -z "$state" ] || fail "GitHub already has a $state release $version; delete it first if it is a leftover draft: gh release delete $version --repo $repository --yes"
printf '  ok %s is new, from %s\n' "$version" "$(git log -1 --format='%h %s')"

step "documentation: the reference for stoic.vaccone.software/docs"
mkdir "$work/source"
git archive "$commit" | tar -x -C "$work/source"
(
    cd "$work/source"
    xcodebuild docbuild -scheme Stoic -destination 'platform=macOS' -derivedDataPath "$work/derived" \
        > "$work/docbuild.log" 2>&1
) || {
    tail -30 "$work/docbuild.log" >&2
    fail "the documentation does not build"
}
xcrun docc process-archive transform-for-static-hosting \
    "$work/derived/Build/Products/Debug/Stoic.doccarchive" \
    --output-path "$work/docs" --hosting-base-path docs
theme=Sources/Stoic/Stoic.docc/theme-settings.json
cp "$work/source/$theme" "$work/docs/theme-settings.json"
tar -czf "$work/$asset" -C "$work/docs" .

mkdir "$work/unpacked"
tar -xzf "$work/$asset" -C "$work/unpacked"
cmp -s "$work/source/$theme" "$work/unpacked/theme-settings.json" || fail "$asset does not have Stoic's theme"
home=$work/unpacked/documentation/stoic/index.html
grep -qF 'var baseUrl = "/docs/"' "$home" || fail "$asset has no reference to serve at /docs"
for article in "$work/source/Sources/Stoic/Stoic.docc"/*.md; do
    name=$(basename "$article" .md | tr '[:upper:]' '[:lower:]')
    case "$name" in stoic | resources) continue ;; esac
    [ -f "$work/unpacked/documentation/stoic/$name/index.html" ] || fail "$asset has no page for $(basename "$article")"
done
pages=$(find "$work/unpacked/documentation" -name index.html | wc -l | tr -d ' ')
symbols=$(find "$work/unpacked/data/documentation" -name '*.json' | wc -l | tr -d ' ')
[ "$pages" -eq "$symbols" ] || fail "$asset has $pages pages for $symbols symbols and articles"
[ "$pages" -ge 1000 ] || fail "$asset has only $pages pages; Stoic's reference has more than 1000"
digest=sha256:$(shasum -a 256 "$work/$asset" | cut -d ' ' -f 1)
printf '  ok %s: %s pages, %s bytes\n' "$asset" "$pages" "$(wc -c < "$work/$asset" | tr -d ' ')"

if "$dry_run"; then
    step "dry run: stopping here"
    printf 'Would publish Stoic %s (%s) at %s, with %s.\nNothing was written to GitHub.\n' \
        "$version" "$kind" "$commit" "$asset"
    exit 0
fi

step "draft, with the documentation attached"
stage=writing
gh release create "$version" "$work/$asset" --repo "$repository" --draft --target "$commit" \
    --title "Stoic $version" --notes-file "$work/notes.md" --prerelease="$prerelease"
drafted=true
expected="true $prerelease $commit $asset uploaded $digest"
draft=$(gh release view "$version" --repo "$repository" --json isDraft,isPrerelease,targetCommitish,assets \
    --jq '[.isDraft, .isPrerelease, .targetCommitish, (.assets[] | .name, .state, .digest)] | map(tostring) | join(" ")')
[ "$draft" = "$expected" ] || {
    printf 'expected: %s\nfound:    %s\n' "$expected" "$draft" >&2
    fail "the draft is not the release this script made"
}
printf '  ok the draft has %s\n' "$asset"

step "publish"
gh release edit "$version" --repo "$repository" --draft=false
stage=published
tagged=$(gh api "repos/$repository/commits/$version" --jq .sha)
[ "$tagged" = "$commit" ] || fail "the tag $version is at $tagged, not $commit"
git fetch --quiet origin "refs/tags/$version:refs/tags/$version"

printf '\nStoic %s is published. The Release workflow now updates stoic.vaccone.software:\n    gh run list --repo %s --workflow release.yml\n' \
    "$version" "$repository"
