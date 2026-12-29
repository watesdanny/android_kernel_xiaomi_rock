#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 PACKAGE_DIR OUTPUT_ZIP" >&2
}

fail() {
  echo "error: $*" >&2
  exit 1
}

[[ $# == 2 ]] || { usage; exit 2; }

PACKAGE_DIR="$(cd -- "$1" && pwd -P)" || fail "Package directory not found: $1"
OUTPUT_ARG="$2"
OUTPUT_PARENT="$(dirname -- "$OUTPUT_ARG")"
OUTPUT_NAME="$(basename -- "$OUTPUT_ARG")"
[[ "$OUTPUT_NAME" != "." && "$OUTPUT_NAME" != "/" ]] || fail "Invalid output ZIP path"
mkdir -p -- "$OUTPUT_PARENT"
OUTPUT_DIR="$(cd -- "$OUTPUT_PARENT" && pwd -P)"
OUTPUT_ZIP="$OUTPUT_DIR/$OUTPUT_NAME"

case "$OUTPUT_ZIP" in
  "$PACKAGE_DIR"/*) fail "Output ZIP must be outside PACKAGE_DIR" ;;
esac
[[ ! -e "$OUTPUT_ZIP" ]] || fail "Refusing to overwrite: $OUTPUT_ZIP"

for command in zip sha256sum python3; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command not found: $command"
done

for file in anykernel.sh Image.gz vendor_boot_dtb vendor_dlkm.img \
  vendor_boot_modules/modules.load; do
  [[ -s "$PACKAGE_DIR/$file" ]] || fail "Required package file is missing or empty: $file"
done

CHECKSUMS_TMP="$(mktemp "$OUTPUT_DIR/.SHA256SUMS.txt.XXXXXX")"
ZIP_TMP="$OUTPUT_DIR/.$OUTPUT_NAME.tmp.$$"
cleanup() {
  rm -f -- "$CHECKSUMS_TMP" "$ZIP_TMP"
}
trap cleanup EXIT

(
  cd "$PACKAGE_DIR"
  find . -type f ! -name SHA256SUMS.txt -print0 \
    | sort -z \
    | xargs -0 sha256sum > "$CHECKSUMS_TMP"
)
mv -f -- "$CHECKSUMS_TMP" "$PACKAGE_DIR/SHA256SUMS.txt"

(
  cd "$PACKAGE_DIR"
  sha256sum --check --status SHA256SUMS.txt
  zip -q -9 -r "$ZIP_TMP" .
)
zip -T "$ZIP_TMP" >/dev/null || fail "ZIP CRC validation failed"

python3 - "$ZIP_TMP" <<'PY'
import hashlib
import sys
from zipfile import ZipFile

archive_path = sys.argv[1]
with ZipFile(archive_path) as archive:
    manifest = archive.read("SHA256SUMS.txt").decode("utf-8")
    for line in manifest.splitlines():
        expected, name = line.split("  ", 1)
        name = name.removeprefix("./")
        try:
            data = archive.read(name)
        except KeyError as error:
            raise SystemExit(f"Archive is missing checksummed file: {name}") from error
        actual = hashlib.sha256(data).hexdigest()
        if actual != expected:
            raise SystemExit(f"Checksum mismatch in archive: {name}")
PY

mv -- "$ZIP_TMP" "$OUTPUT_ZIP"
trap - EXIT
rm -f -- "$CHECKSUMS_TMP"
echo "Created: $OUTPUT_ZIP"
sha256sum "$OUTPUT_ZIP"
