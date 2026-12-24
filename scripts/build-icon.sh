#!/bin/bash
# Build both Finder and Retina representations from the committed 1024px artwork.
set -euo pipefail
source_png="$1"
iconset="$2/Seat.iconset"
output="$3"
mkdir "$iconset"
for points in 16 32 128 256 512; do
  for scale in 1 2; do
    pixels=$((points * scale))
    suffix=""
    if [[ "$scale" == 2 ]]; then suffix="@2x"; fi
    /usr/bin/sips -z "$pixels" "$pixels" "$source_png" --out "$iconset/icon_${points}x${points}${suffix}.png" >/dev/null
  done
done
if ! /usr/bin/iconutil -c icns "$iconset" -o "$output"; then
  # Headless iconutil can reject even its own decoded iconset. Package the
  # same ten PNGs without re-encoding, then require the system decoder to
  # round-trip every Finder / Retina size before signing.
  echo "Using the PNG-based ICNS container fallback." >&2
  # With no output argument, verify the decoded PNGs against the same sizes.
  check_iconset() {
    /usr/bin/perl - "$@" <<'PERL'
use strict;
use warnings;
my ($folder, $target) = @ARGV;
my @types = qw(icp4 ic11 icp5 ic12 ic07 ic13 ic08 ic14 ic09 ic10);
my $body = "";
for my $size (16, 32, 128, 256, 512) {
    for my $suffix ("", '@2x') {
        my $name = "icon_${size}x${size}${suffix}.png";
        die "Invalid $name" unless -f "$folder/$name" && !-l "$folder/$name";
        open my $fh, "<:raw", "$folder/$name" or die "$name: $!";
        local $/;
        my $png = <$fh>;
        my $pixels = $size * ($suffix ? 2 : 1);
        die "Invalid $name" unless substr($png, 0, 8) eq "\x89PNG\r\n\x1a\n"
            && substr($png, 12, 4) eq "IHDR"
            && substr($png, 16, 8) eq pack("NN", $pixels, $pixels);
        $body .= pack("a4N", shift @types, length($png) + 8) . $png if defined $target;
    }
}
exit 0 unless defined $target;
open my $out, ">:raw", $target or die "$target: $!";
print $out pack("a4N", "icns", length($body) + 8), $body or die "$target: $!";
close $out or die "$target: $!";
PERL
  }
  check_iconset "$iconset" "$output"
  roundtrip="$(/usr/bin/mktemp -d "$2/Seat-roundtrip.XXXXXX")"
  decoded="$roundtrip/Seat.iconset"
  /usr/bin/iconutil -c iconset "$output" -o "$decoded"
  check_iconset "$decoded"
fi
