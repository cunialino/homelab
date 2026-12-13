#!/bin/sh
# Sanitizes a manga/novel library in place:
#   1. freshclam refreshes the virus definitions.
#   2. clamscan moves infected files into .quarantine/.
#   3. Files touched since the last run are sanitized:
#      - cbz/zip/cbr/rar/7z/epub: unpacked, stripped to reader content
#        (images; plus web assets for EPUBs), repacked as zip.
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

  web=0
  case "$low" in
    *.epub) web=1 ;;
  esac

  find "$tmp" -depth -type f | while read -r x; do
    xlow=$(lower "$x")
    keep=0
    is_image "$xlow" && keep=1
    if [ "$web" -eq 1 ]; then
      case "$xlow" in
        *.html|*.htm|*.xhtml|*.xml|*.css|*.opf|*.ncx|*.svg) keep=1 ;;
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

  (cd "$tmp" && zip -q -r out.zip .)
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