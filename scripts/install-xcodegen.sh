#!/bin/bash
set -euo pipefail

# Pin the official release and verify both downloaded and restored archives.
version=2.49.0
sha256=ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53
archive="$HOME/.cache/adbreeze/xcodegen.zip"
destination="${RUNNER_TEMP:?}/xcodegen-$version"
mkdir -p "$(dirname "$archive")" "$destination"

verify_archive() {
  echo "$sha256  $archive" | shasum -a 256 -c -
}

if [[ ! -s "$archive" ]] || ! verify_archive; then
  curl --fail --silent --show-error --location --retry 3 --max-time 90 \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$version/xcodegen.zip" \
    --output "$archive"
  verify_archive
fi

unzip -qo "$archive" -d "$destination"
binary=$(find "$destination" -type f -name xcodegen -print -quit)
[[ -n "$binary" ]] || { echo 'Missing xcodegen executable' >&2; exit 1; }
chmod +x "$binary"
"$binary" --version
dirname "$binary" >> "${GITHUB_PATH:?}"
