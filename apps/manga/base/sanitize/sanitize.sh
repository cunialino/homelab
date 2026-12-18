#!/bin/sh
# Sanitizes a manga/novel library in place:
#   1. freshclam refreshes the virus definitions.
#   2. clamscan moves infected files into .quarantine/.
#   3. Files touched since the last run are sanitized:
#      - cbz/zip/cbr/rar/7z/epub: unpacked, stripped to reader content
#        (images; for EPUBs the web assets and fonts, plus the mandatory
#        mimetype entry rebuilt first and uncompressed), repacked as zip.
#        CBZ/ZIP archives get a ComicInfo.xml written so readers (Kavita)
#        group by folder and order by chapter instead of guessing the series
#        from inconsistent download filenames.
#      - pdf: rewritten through ghostscript, which drops embedded JavaScript,
#        launch actions and other interactive baggage.
# Idempotent: every step is a no-op when re-run on already-clean files.
set -eu

DATA="${DATA:-/data}"
STAMP="$DATA/.sanitize-stamp"
QUARANTINE="$DATA/.quarantine"

mkdir -p "$QUARANTINE"
[ -f "$STAMP" ] || touch -d "1970-01-01 00:00:00" "$STAMP"

freshclam --quiet --stdout=no \
  || echo "freshclam failed; scanning with the definitions on disk" >&2

clamscan -r --no-summary --exclude-dir='\.quarantine' "$DATA" \
  | awk -F': ' '/FOUND$/{print $1}' \
  | while read -r f; do
      rel="${f#"$DATA"/}"
      mkdir -p "$QUARANTINE/$(dirname "$rel")"
      mv "$f" "$QUARANTINE/$rel"
      echo "quarantined: $rel"
    done

lower() {
  printf '%s' "$1" | tr 'A-Z' 'a-z'
}

is_image() {
  case "$1" in
    *.jpg|*.jpeg|*.png|*.gif|*.webp|*.bmp|*.avif) return 0 ;;
    *) return 1 ;;
  esac
}

# Best-effort chapter number from a download filename: prefer an explicit
# ch/chapter/ep/episode marker (its number), else the first number present.
# Empty when none, in which case ComicInfo omits <Number>.
parse_chapter_number() {
  n=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  v=$(printf '%s' "$n" | sed -nE 's/.*(chapter|episode|ch\.?|ep\.?)[ ._-]*([0-9]+([.,][0-9]+)?).*/\2/p' | head -1 | tr ',' '.')
  [ -n "$v" ] || v=$(printf '%s' "$n" | sed -nE 's/[^0-9]*([0-9]+([.][0-9]+)?).*/\1/p' | head -1)
  printf '%s' "$v"
}

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# Kavita writes database backups into its config dir, which sits inside the shared
# PVC and therefore inside the scan tree. They are zips, so repack would otherwise
# unpack them, find no images, and rewrite a backup as an empty archive.
skip_path() {
  case "$1" in
    */kavita-config/*|*/backups/*) return 0 ;;
    *) return 1 ;;
  esac
}

repack() {
  src="$1"
  low=$(lower "$src")
  tmp=$(mktemp -d)

  case "$low" in
    *.7z)        7z x -o"$tmp" -y "$src" >/dev/null ;;
    *.rar|*.cbr) bsdtar -xf "$src" -C "$tmp" ;;
    *)           unzip -o -q "$src" -d "$tmp" ;;
  esac

  find "$tmp" -name '__MACOSX' -type d -exec rm -rf {} + 2>/dev/null || true

  epub=0
  case "$low" in
    *.epub) epub=1 ;;
  esac

  find "$tmp" -depth -type f | while read -r x; do
    xlow=$(lower "$x")
    keep=0
    is_image "$xlow" && keep=1
    if [ "$epub" -eq 1 ]; then
      # Markup, styles and the fonts they reference are reader content.
      case "$xlow" in
        *.html|*.htm|*.xhtml|*.xml|*.css|*.opf|*.ncx|*.svg|*.otf|*.ttf|*.woff|*.woff2) keep=1 ;;
      esac
    fi
    [ "$keep" -eq 1 ] || rm -f "$x"
  done

  # Deleting empty directories prunes the tree to nothing when an archive held no
  # reader content, taking $tmp with it. Recreate it so the zip step has somewhere
  # to work and produces an empty archive rather than failing outright.
  find "$tmp" -depth -type d -empty -delete
  [ -d "$tmp" ] || mkdir -p "$tmp"

  if [ -z "$(ls -A "$tmp")" ]; then
    echo "no reader content in: $src (left untouched)" >&2
    rm -rf "$tmp"
    return 0
  fi

  if [ "$epub" -eq 1 ]; then
    # Kavita's reader only indexes content declared as application/xhtml+xml; an
    # EPUB that declares its pages as text/html has them dropped from the reading
    # order, so the spine looks up files that are "missing" and the book parses to
    # zero pages. The page files are already XHTML (XML prologue), so normalise the
    # declared media type in the manifest.
    find "$tmp" -name '*.opf' -exec sed -i \
      's#media-type="text/html"#media-type="application/xhtml+xml"#g' {} +

    # The EPUB spec requires a 'mimetype' entry that is first in the archive,
    # stored uncompressed, and exactly 'application/epub+zip'. A single recursive
    # zip cannot pin an entry's position and method, so write it canonically, add
    # it alone with -0 first, then append the reader content. Without this the
    # repacked EPUB fails EPUBCheck PKG-006 and readers (incl. Kavita) skip it.
    printf 'application/epub+zip' > "$tmp/mimetype"
    (cd "$tmp" && rm -f out.zip \
      && zip -q -X -0 out.zip mimetype \
      && zip -q -X -r out.zip . -x mimetype out.zip)
  else
    # Downloaded archives carry no metadata, and their filenames (esp. Webtoons
    # '[Season 1] Ep. 1 - Title') make Kavita parse a separate series per file.
    # Write a ComicInfo.xml whose Series is the containing folder so the reader
    # groups correctly and orders by the parsed chapter number.
    series_name=$(basename "$(dirname "$src")")
    ch_no=$(parse_chapter_number "$(basename "$src")")
    {
      printf '<?xml version="1.0" encoding="utf-8"?>\n'
      printf '<ComicInfo xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">\n'
      printf '  <Series>%s</Series>\n' "$(xml_escape "$series_name")"
      if [ -n "$ch_no" ]; then printf '  <Number>%s</Number>\n' "$ch_no"; fi
      printf '</ComicInfo>\n'
    } > "$tmp/ComicInfo.xml"
    (cd "$tmp" && rm -f out.zip && zip -q -r out.zip .)
  fi

  mv "$tmp/out.zip" "$src"
  rm -rf "$tmp"
  echo "repacked: $src"
}

rewrite_pdf() {
  src="$1"
  tmp=$(mktemp)
  if gs -dBATCH -dNOPAUSE -dQUIET -sDEVICE=pdfwrite -dCompatibilityLevel=1.5 \
       -o "$tmp" "$src"; then
    mv "$tmp" "$src"
    echo "pdf rewritten: $src"
  else
    rm -f "$tmp"
    echo "ghostscript failed on: $src" >&2
  fi
}

find "$DATA" -path "$QUARANTINE" -prune -o -type f -newer "$STAMP" -print \
  | while read -r f; do
      skip_path "$f" && continue
      case "$(lower "$f")" in
        *.cbz|*.zip|*.cbr|*.rar|*.7z|*.epub) repack "$f" ;;
        *.pdf)                               rewrite_pdf "$f" ;;
      esac
    done

touch "$STAMP"