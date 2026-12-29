#!/bin/bash
# AppKit resolves the toolbar accent in the main application bundle.
set -euo pipefail
contents="$1/Contents"
accent="$(/usr/bin/plutil -extract NSAccentColorName raw -expect string "$contents/Info.plist")"
minimum="$(/usr/bin/plutil -extract LSMinimumSystemVersion raw -expect string "$contents/Info.plist")"
output="$(dirname "$1")/Seat-colors"
mkdir "$output"
xcrun --sdk macosx actool --compile "$output" --platform macosx \
  --minimum-deployment-target "$minimum" --accent-color "$accent" \
  --output-partial-info-plist "$output/Accent.plist" --output-format human-readable-text \
  "$(dirname "$0")/../icon/Seat.xcassets"

# A missing named color only produces a warning. Require actool to resolve it.
if [[ ! -s "$output/Assets.car" || -z "$accent" ||
      "$(/usr/bin/plutil -extract NSAccentColorName raw -expect string "$output/Accent.plist")" != "$accent" ]]; then
  echo "Seat: failed to compile the app accent color '$accent'." >&2
  exit 1
fi
mv "$output/Assets.car" "$contents/Resources/"
