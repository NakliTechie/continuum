#!/usr/bin/env bash
# Build, sign and notarize a Continuum release on this Mac.
#
#   scripts/release.sh 0.1.0-alpha.4
#
# Releases are built here, not in CI, because the Developer ID private key lives in this
# Mac's keychain and the signing and notary keys stay off GitHub (Chirag, 2026-11-29).
#
# Output in dist/release-<version>/, the layout every release since v0.1.0-alpha.2 has used:
#   continuum_<version>_<os>_<arch>.tar.gz   for darwin/linux x arm64/amd64, each holding
#       continuum_<version>_<os>_<arch>/{continuum, menagerie-relay, LICENSE, NOTICE}
#       (menagerie-relay is a byte-identical copy: the binary answers by basename)
#   SHA256SUMS                               over the four archives
# The macOS binaries are signed before they are archived, so the checksums cover the
# signed bytes. A raw Mach-O cannot carry a stapled ticket, so Gatekeeper checks them
# online; they are signed and submitted because a signature is what that check reads.
# The submission id goes to dist/release-<version>/notarize.env. Publish afterwards with
# `gh release create v<version> --prerelease`.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="${1:?usage: scripts/release.sh X.Y.Z[-pre]}"
IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Chirag Patnaik (ZLDMS5J4CF)}"
PROFILE="${NOTARY_PROFILE:-apple-personal-notary}"
WAIT="${NOTARY_WAIT:-60m}"

grep -q "^var Version = \"$VERSION\"$" internal/cli/cli.go || {
	echo "release: internal/cli/cli.go does not say Version $VERSION" >&2; exit 1; }
grep -q "CONTINUUM_VERSION:-$VERSION}" scripts/install.sh || {
	echo "release: scripts/install.sh does not pin $VERSION" >&2; exit 1; }
# A clean tree, so the binaries carry vcs.modified=false and are the tagged source.
[ -z "$(git status --porcelain)" ] || { echo "release: the tree has uncommitted changes" >&2; exit 1; }

# The standard library is compiled into the binary, so a toolchain with a known
# vulnerability ships it. Pick a fixed one with GOTOOLCHAIN (0.1.0-alpha.4 used go1.26.11).
go version
govulncheck ./...

OUT="dist/release-$VERSION"
rm -rf "$OUT"
mkdir -p "$OUT"

for t in darwin/arm64 darwin/amd64 linux/amd64 linux/arm64; do
	os="${t%/*}"; arch="${t#*/}"
	name="continuum_${VERSION}_${os}_${arch}"
	echo "==> $os/$arch"
	mkdir -p "$OUT/$name"
	CGO_ENABLED=0 GOOS="$os" GOARCH="$arch" go build -trimpath -o "$OUT/$name/continuum" ./cmd/continuum
	if [ "$os" = darwin ]; then
		codesign --force --timestamp --options runtime --sign "$IDENTITY" "$OUT/$name/continuum"
		codesign --verify --strict --verbose=2 "$OUT/$name/continuum"
	fi
	cp -p "$OUT/$name/continuum" "$OUT/$name/menagerie-relay"
	cp LICENSE NOTICE "$OUT/$name/"
	# No AppleDouble or extended-attribute entries in the archive.
	( cd "$OUT" && COPYFILE_DISABLE=1 tar --no-mac-metadata -czf "$name.tar.gz" "$name" )
done
( cd "$OUT" && shasum -a 256 continuum_*.tar.gz > SHA256SUMS && cat SHA256SUMS )

ZIP="$OUT/continuum-$VERSION-notarize.zip"
( cd "$OUT" && ditto -c -k --keepParent "continuum_${VERSION}_darwin_arm64/continuum" "$(basename "$ZIP")" )
# The amd64 binary has the same file name, so it goes in under its own folder.
( cd "$OUT" && zip -qg "$(basename "$ZIP")" "continuum_${VERSION}_darwin_amd64/continuum" )

LOG="$OUT/notarize.log"
set +e
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait --timeout "$WAIT" 2>&1 | tee "$LOG"
CODE=${PIPESTATUS[0]}
set -e
ID="$(awk '/^ *id: /{print $2; exit}' "$LOG")"
STATUS="$(awk -F': ' '/^ *status: /{s=$2} END{print s}' "$LOG")"
[ -n "$ID" ] || { echo "release: Apple returned no submission id; read $LOG" >&2; exit 1; }

# Quoted, because the identity carries the team id in parentheses.
cat > "$OUT/notarize.env" <<REC
VERSION='$VERSION'
SUBMISSION_ID='$ID'
STATUS='$STATUS'
IDENTITY='$IDENTITY'
REC
rm -f "$ZIP"

if [ "$CODE" -ne 0 ] || [ "$STATUS" != Accepted ]; then
	echo "release: submission $ID is '$STATUS' (notarytool exit $CODE); publish only after Apple accepts it" >&2
	exit 1
fi
echo "release: continuum $VERSION signed and notarized (submission $ID); publish $OUT with gh release create v$VERSION --prerelease"
