#!/bin/sh
# Builds the release product and wraps it in .build/Caretaker.app, signed ad hoc (codesign --sign -).
# Uses no signing identity, Keychain, entitlements or network. Launches nothing.
#
# The bundle records its full runtime identity: the version from version.txt, the full Git revision
# and whether the source tree was dirty. `caretaker version` reports it.
# CFBundleVersion is Apple's numeric build version (the X.Y.Z from version.txt); the full Git SHA
# lives only in the custom CaretakerGitRevision key.
#
# version.txt must be exactly a stable ASCII numeric X.Y.Z (plus at most its normal single
# trailing newline); anything else is refused before the SDK build or signing runs.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

[ -f version.txt ] || { echo "build-app: version.txt is missing" >&2; exit 1; }
version="$(cat version.txt)"
reject_version() {
  echo "build-app: version.txt is not a stable X.Y.Z version: $version" >&2
  exit 1
}
# A stable ASCII numeric X.Y.Z, validated before the SDK build ever runs. Chars outside
# digits and dots are rejected first (also so the split below can never glob), and dot
# placement is checked on the string itself: a plain shell IFS split silently drops a
# trailing empty field, so `0.1.0.` would otherwise pass as three components. The file
# must be exactly this version with at most its normal single trailing newline (checked
# by byte count below): internal whitespace, trailing garbage or an extra newline is
# refused (Apple's CFBundleVersion rule: 1-3 period-separated integers, never zero).
case "$version" in
  '' | *[!0-9.]*) reject_version ;;
esac
case "$version" in
  .* | *. | *..*) reject_version ;;
esac
oldifs=$IFS
IFS=.
set -- $version
IFS=$oldifs
[ $# -eq 3 ] || reject_version
for component in "$@"; do
  case "$component" in
    *[!0-9]*) reject_version ;;
  esac
done
bytes=$(( $(wc -c < version.txt) ))
chars=${#version}
[ "$bytes" -eq "$chars" ] || [ "$bytes" -eq $((chars + 1)) ] || reject_version

revision="$(git rev-parse HEAD)"
if [ -n "$(git status --porcelain)" ]; then dirty=true; else dirty=false; fi
case "$revision" in
  *[!0-9a-f]*) echo "build-app: revision is not a full lowercase Git SHA: $revision" >&2; exit 1 ;;
esac
[ ${#revision} -eq 40 ] || { echo "build-app: revision is not a full Git SHA: $revision" >&2; exit 1; }

swift build -c release --product caretaker
binary="$(swift build -c release --show-bin-path)/caretaker"
app="$root/.build/Caretaker.app"

plutil -lint resources/Caretaker-Info.plist
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp resources/Caretaker-Info.plist "$app/Contents/Info.plist"
cp "$binary" "$app/Contents/MacOS/caretaker"

# Embed the runtime identity before signing; the plist is part of the signed bundle.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $version" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CaretakerGitRevision string $revision" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CaretakerSourceDirty bool $dirty" "$app/Contents/Info.plist"

codesign --sign - --force "$app"
codesign --verify --strict --verbose=2 "$app"

identifier=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
[ "$identifier" = "com.dungle-scrubs.caretaker-macos" ] || { echo "build-app: unexpected bundle identifier" >&2; exit 1; }
bundled_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")"
[ "$bundled_version" = "$version" ] || { echo "build-app: CFBundleVersion is $bundled_version, expected the numeric $version" >&2; exit 1; }
echo "built $app (version $version, revision $revision, source dirty: $dirty)"
