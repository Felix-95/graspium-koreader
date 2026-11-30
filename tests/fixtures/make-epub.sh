#!/usr/bin/env bash
# graspium.koplugin tests: builds a small but valid EPUB (about 180 KB, so an upload spans several
# 64 KiB chunks).
# Copyright (C) 2026 Graspium. SPDX-License-Identifier: AGPL-3.0-or-later
#   tests/fixtures/make-epub.sh <output.epub> [title]   (a different title gives a different file)
set -euo pipefail
out="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
title="${2:-Plugin Test Book}"
work="$(mktemp -d "${GRASPIUM_TEST_TMP:-/tmp}/epub.XXXXXX")"
mkdir -p "$work/META-INF" "$work/OEBPS"
printf 'application/epub+zip' > "$work/mimetype"
cat > "$work/META-INF/container.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>
XML
cat > "$work/OEBPS/content.opf" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="id">urn:uuid:9b0e3c1e-0000-4000-8000-graspiumtest</dc:identifier>
    <dc:title>$title</dc:title>
    <dc:creator>Test Author</dc:creator>
    <dc:language>en</dc:language>
    <meta property="dcterms:modified">2026-11-23T00:00:00Z</meta>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine><itemref idref="c1"/></spine>
</package>
XML
cat > "$work/OEBPS/nav.xhtml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Nav</title></head>
<body><nav epub:type="toc"><ol><li><a href="c1.xhtml">Chapter One</a></li></ol></nav></body></html>
XML
{
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter One</title></head><body><h1>%s</h1>\n' "$title"
  for i in $(seq 1 1500); do
    printf '<p>Paragraph %d. The lighthouse keeper counted the ships that never came, and wrote each name in a ledger of salt.</p>\n' "$i"
  done
  printf '</body></html>\n'
} > "$work/OEBPS/c1.xhtml"
rm -f "$out"
( cd "$work" && zip -X0q "$out" mimetype && zip -X0rq "$out" META-INF OEBPS )
echo "$out"
