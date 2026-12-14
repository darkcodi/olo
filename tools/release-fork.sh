#!/bin/bash
# Publish a release of this fork on GitHub: Olo's bundle for x86_64 and
# its checksums, and nothing else.
#
#   tools/release-fork.sh NOTES.md [--dry-run]
#
# A smaller tools/publish-release.sh for a personal fork. It builds on
# this computer, not in a Fedora 44 container, so the programs need this
# computer's glibc or a newer one. It runs no test suite and no library
# or crash-report checks, and publishes no installer, wallpapers,
# AppImage or host programs. An installed Olo upgrades from the release
# once About Olo > Software Update gets releases from the fork:
# olo-release needs only the archive and its checksum file, and an
# upgrade keeps the wallpapers already installed.
#
# NOTES.md is checked as publish-release.sh checks it (tools/
# release-notes-check: a 1 to 3 sentence summary before the first
# heading), and VERSION in it becomes the release's version. HEAD must be
# on origin/main, and this script and tools/release.sh must be committed:
# the release is built from a checkout of HEAD (tools/hooks/checkout-at,
# $WORK/src, its target/ kept between runs so a release builds only what
# changed). --dry-run builds and packs from HEAD as it is, with this
# tree's tools/release.sh, and publishes nothing.
#
# The release is named vYYYY.MM.DD, "Olo YYYY.MM.DD"; a second one on a
# day vYYYY.MM.DD.2, "Olo YYYY.MM.DD (update 2)", and so on. Older
# releases are kept: tools/release-prune.sh deletes them when asked.
#
# Run it in the background: the first build takes a long time. Each step
# is written to $WORK/release.log (WORK: OLO_RELEASE_WORK, else
# /var/tmp/olo-fork-release), with the build's own output. The last line
# is "published URL", "dry run: ..." or "failed: WHY", and the exit
# status is 0 only when the release is up whole.
set -euo pipefail
USAGE="usage: tools/release-fork.sh NOTES.md [--dry-run]"
NOTES=${1:?$USAGE}
DRY=0
for arg in "${@:2}"; do
    case $arg in
        --dry-run) DRY=1 ;;
        *) echo "release-fork: $arg? $USAGE" >&2; exit 2 ;;
    esac
done
[ -f "$NOTES" ] || { echo "release-fork: no notes at $NOTES" >&2; exit 1; }
NOTES=$(realpath "$NOTES")
cd "$(dirname "$0")/.."
REPO=$(pwd)
/usr/bin/python3 -I tools/release-notes-check "$NOTES"

WORK=${OLO_RELEASE_WORK:-/var/tmp/olo-fork-release}
mkdir -p "$WORK"
chmod 700 "$WORK"
LOG="$WORK/release.log"
: > "$LOG"
say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }
fail() { say "failed: $*"; exit 1; }

[ "$(uname -m)" = x86_64 ] || fail "this computer is $(uname -m): the script makes x86_64 releases"
for tool in gh jato git-lfs zstd strip; do
    command -v "$tool" > /dev/null || fail "$tool isn't installed (or isn't on PATH)"
done
gh auth status > /dev/null 2>&1 || fail "gh isn't signed in to GitHub (gh auth login)"
SLUG=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>> "$LOG") || fail "gh can't tell which repository to publish to (gh repo set-default OWNER/NAME)"
case "$SLUG" in
    [Bb]enmyles/[Oo]lo) fail "gh points at $SLUG, the official repository: this script is for a fork (gh repo set-default OWNER/NAME)" ;;
esac

SHA=$(git rev-parse HEAD)
# (What packs the release is the commit's own tools/release.sh, read from
# the checkout. A dry run tries this tree's as it is.)
TOOLS=(tools/release-fork.sh tools/release.sh)
OWN_TOOLS=0
changed=$(git status --porcelain=v1 -- "${TOOLS[@]}" | cut -c4- | tr '\n' ' ')
if [ -n "$changed" ]; then
    [ "$DRY" = 1 ] || fail "${changed% } differ from HEAD: commit and push them first, or try them with --dry-run"
    OWN_TOOLS=1
    say "dry run: this tree's ${changed% } used as they are, not HEAD's"
fi
if ! git fetch -q origin 2>> "$LOG"; then
    [ "$DRY" = 1 ] || fail "couldn't fetch origin (see $LOG)"
    say "dry run: origin couldn't be fetched, checked against origin/main as last fetched"
fi
if ! git merge-base --is-ancestor "$SHA" origin/main; then
    [ "$DRY" = 1 ] || fail "HEAD ($SHA) isn't on origin/main: push it first"
    say "dry run: HEAD isn't on origin/main yet (a release needs it pushed)"
fi

DAY=$(date -u +%Y.%m.%d)
VERSION="$DAY-$(git rev-parse --short=8 "$SHA")"
TAG="v$DAY"
TITLE="Olo $DAY"
n=1
tag_taken() { gh release view -R "$SLUG" "$1" > /dev/null 2>&1 || git ls-remote --exit-code --tags origin "refs/tags/$1" > /dev/null 2>&1; }
while tag_taken "$TAG"; do
    n=$((n + 1))
    TAG="v$DAY.$n"
    TITLE="Olo $DAY (update $n)"
done
say "$SLUG: $TAG, \"$TITLE\" ($VERSION), from $SHA"

ROOT=$(tools/hooks/checkout-at "$SHA" "$WORK/src" 2>> "$LOG") || fail "couldn't check out $SHA (see $LOG)"
if [ "$OWN_TOOLS" = 1 ]; then
    cp "$REPO/tools/release.sh" "$ROOT/tools/release.sh"
fi
say "checked out in $ROOT"

say "building in release (the log has the build's output)"
began=$(date +%s)
# (Chained with &&: set -e doesn't stop a subshell whose status || reads.)
(
    cd "$ROOT" &&
        export OLO_RELEASE_TAG="$TAG" OLO_RELEASE_VERSION="$VERSION" &&
        jato build --manifest-path tools/armada-elevation/Cargo.toml --release --locked --target-dir target/elevation &&
        OLO_ARMADA_ELEVATION_PAYLOADS="$ROOT/target/elevation/release" jato build --release --workspace
) >> "$LOG" 2>&1 || fail "the build failed (see $LOG)"
say "built in $(( $(date +%s) - began )) s"

DIST="$WORK/dist"
rm -rf "$DIST"
(cd "$ROOT" && OLO_RELEASE_VERSION="$VERSION" OLO_RELEASE_BUNDLE_ONLY=1 sh tools/release.sh "$DIST") >> "$LOG" 2>&1 || fail "packing failed (see $LOG)"
ARCHIVE="$DIST/olo-$VERSION-x86_64.tar.zst"
FILES=("$ARCHIVE" "$ARCHIVE.sha256" "$ARCHIVE.sha512")
for f in "${FILES[@]}"; do
    [ -s "$f" ] || fail "$(basename "$f") wasn't made (see $LOG)"
done
SIZE=$(stat -c %s "$ARCHIVE")
# (GitHub takes files under 2 GiB.)
[ "$SIZE" -lt 2147483648 ] || fail "$(basename "$ARCHIVE") is $SIZE bytes: GitHub takes files under 2 GiB"
say "packed $(basename "$ARCHIVE"), $((SIZE / 1048576)) MiB"
sed "s/VERSION/$VERSION/g" "$NOTES" > "$WORK/notes.md"

if [ "$DRY" = 1 ]; then
    say "dry run: $TAG made in $DIST, nothing published"
    exit 0
fi

# (Another release may have taken the name while this one built.)
tag_taken "$TAG" && fail "$TAG was published while this release was building: run the script again"
gh release create -R "$SLUG" "$TAG" --title "$TITLE" --target "$SHA" --notes-file "$WORK/notes.md" --latest "${FILES[@]}" >> "$LOG" 2>&1 ||
    gh release view -R "$SLUG" "$TAG" > /dev/null 2>&1 || fail "GitHub didn't take the release (see $LOG)"
# Each file whole on GitHub (its size), else sent again, three tries.
size_on_github() { gh release view -R "$SLUG" "$TAG" --json assets -q ".assets[] | select(.name == \"$(basename "$1")\") | .size" 2>> "$LOG"; }
for f in "${FILES[@]}"; do
    want=$(stat -c %s "$f")
    for try in 1 2 3; do
        [ "$(size_on_github "$f")" = "$want" ] && break
        say "$(basename "$f") isn't up whole: sending it again ($try of 3)"
        gh release upload -R "$SLUG" "$TAG" "$f" --clobber >> "$LOG" 2>&1 || true
    done
    [ "$(size_on_github "$f")" = "$want" ] || fail "$(basename "$f") didn't reach GitHub whole (see $LOG)"
done
say "published $(gh release view -R "$SLUG" "$TAG" --json url -q .url)"
