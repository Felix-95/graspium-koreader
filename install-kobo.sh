#!/usr/bin/env bash
# graspium.koplugin: copy the plugin onto a Kobo that is plugged in over USB (macOS).
# Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later
#
#   bash install-kobo.sh                 (Kobo mounted at /Volumes/KOBOeReader)
#   KOBO_VOLUME=/Volumes/OTHER bash install-kobo.sh
#
# Copies graspium.koplugin into .adds/koreader/plugins/ on the reader. Refuses when the volume or
# KOReader's folder is missing. Replaces only files of this plugin; never deletes anything else.
# Afterwards: eject the Kobo in Finder, then restart KOReader on the reader.
set -euo pipefail
# Do not let macOS add ._* AppleDouble files next to ours on the FAT volume.
export COPYFILE_DISABLE=1

here="$(cd "$(dirname "$0")" && pwd)"
src="$here/graspium.koplugin"
volume="${KOBO_VOLUME:-/Volumes/KOBOeReader}"
koreader="$volume/.adds/koreader"
dest="$koreader/plugins/graspium.koplugin"

if [ ! -d "$src" ] || [ ! -f "$src/main.lua" ] || [ ! -f "$src/_meta.lua" ]; then
  echo "error: plugin source not found at $src" >&2
  exit 1
fi
if [ ! -d "$volume" ]; then
  echo "error: no reader mounted at $volume. Plug the Kobo in, tap Connect on its screen, then run this again." >&2
  exit 1
fi
if [ ! -d "$koreader" ]; then
  echo "error: $koreader does not exist, so KOReader does not seem to be installed on this reader." >&2
  echo "       Install KOReader first: https://github.com/koreader/koreader/wiki/Installation-on-Kobo-devices" >&2
  exit 1
fi
if [ ! -d "$koreader/plugins" ]; then
  echo "error: $koreader/plugins is missing; this does not look like a complete KOReader install." >&2
  exit 1
fi

mkdir -p "$dest"
echo "Copying to $dest"
count=0
for f in "$src"/*; do
  name="$(basename "$f")"
  [ -f "$f" ] || continue
  cp "$f" "$dest/$name"
  echo "  $name"
  count=$((count + 1))
done
sync
echo "Done: $count files copied. Eject the reader in Finder, then restart KOReader (top menu > Exit > Restart KOReader)."
