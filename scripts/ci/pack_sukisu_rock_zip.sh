#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 BUILD_OUT FIXED_FLASH_ZIP OUTPUT_ZIP" >&2
  echo "  BUILD_OUT: build_sukisu_rock.sh output directory" >&2
  echo "  FIXED_FLASH_ZIP: known-good flashable ZIP used as the packaging base" >&2
}

fail() {
  echo "error: $*" >&2
  exit 1
}

[[ $# == 3 ]] || { usage; exit 2; }

BUILD_OUT="$(cd -- "$1" && pwd -P)" || fail "Build output directory not found: $1"
BASE_ZIP_ARG="$2"
BASE_ZIP_PARENT="$(dirname -- "$BASE_ZIP_ARG")"
BASE_ZIP_NAME="$(basename -- "$BASE_ZIP_ARG")"
BASE_ZIP_DIR="$(cd -- "$BASE_ZIP_PARENT" && pwd -P)" \
  || fail "Base ZIP directory not found: $BASE_ZIP_PARENT"
BASE_ZIP="$BASE_ZIP_DIR/$BASE_ZIP_NAME"
[[ -s "$BASE_ZIP" ]] || fail "Fixed flash ZIP not found or empty: $BASE_ZIP"
OUTPUT_ARG="$3"
OUTPUT_PARENT="$(dirname -- "$OUTPUT_ARG")"
OUTPUT_NAME="$(basename -- "$OUTPUT_ARG")"
[[ "$OUTPUT_NAME" != "." && "$OUTPUT_NAME" != "/" ]] || fail "Invalid output ZIP path"
mkdir -p -- "$OUTPUT_PARENT"
OUTPUT_DIR="$(cd -- "$OUTPUT_PARENT" && pwd -P)"
OUTPUT_ZIP="$OUTPUT_DIR/$OUTPUT_NAME"

case "$OUTPUT_ZIP" in
  "$BUILD_OUT"/*) fail "Output ZIP must be outside BUILD_OUT" ;;
esac
[[ "$OUTPUT_ZIP" != "$BASE_ZIP" ]] || fail "Output ZIP must not overwrite the fixed flash ZIP"
[[ ! -e "$OUTPUT_ZIP" ]] || fail "Refusing to overwrite: $OUTPUT_ZIP"

for command in cp find mktemp mv python3 sha256sum zip; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command not found: $command"
done

for file in Image.gz modules_staging_dir.tar.gz; do
  [[ -s "$BUILD_OUT/$file" ]] || fail "Required build output is missing or empty: $file"
done

WORK_DIR="$(mktemp -d "$OUTPUT_DIR/.rock-flash-package.XXXXXX")"
ZIP_TMP="$OUTPUT_DIR/.$OUTPUT_NAME.tmp.$$"
cleanup() {
  rm -rf -- "$WORK_DIR"
  rm -f -- "$ZIP_TMP"
}
trap cleanup EXIT

PACKAGE_DIR="$WORK_DIR/package"
MODULES_DIR="$WORK_DIR/modules"
mkdir -p "$MODULES_DIR" "$PACKAGE_DIR"
python3 - "$BASE_ZIP" "$PACKAGE_DIR" <<'PY'
import hashlib
import re
import stat
import sys
from pathlib import Path, PurePosixPath
from zipfile import ZipFile

archive_path = Path(sys.argv[1])
destination = Path(sys.argv[2])

with ZipFile(archive_path) as archive:
    files = {}
    directories = []
    for info in archive.infolist():
        name = info.filename
        path = PurePosixPath(name)
        if "\\" in name or path.is_absolute() or ".." in path.parts:
            raise SystemExit(f"Unsafe path in fixed flash ZIP: {name}")
        if name in files or name in directories:
            raise SystemExit(f"Duplicate path in fixed flash ZIP: {name}")
        mode = info.external_attr >> 16
        if stat.S_ISLNK(mode):
            raise SystemExit(f"Symlinks are not supported in fixed flash ZIP: {name}")
        if info.is_dir():
            directories.append(name)
        else:
            files[name] = info

    required = {
        "anykernel.sh",
        "Image.gz",
        "vendor_boot_dtb",
        "vendor_dlkm.img",
        "vendor_boot_modules/modules.load",
        "SHA256SUMS.txt",
    }
    missing = sorted(required - files.keys())
    if missing:
        raise SystemExit("Fixed flash ZIP is missing required files: " + ", ".join(missing))

    try:
        manifest = archive.read("SHA256SUMS.txt").decode("utf-8")
    except (KeyError, UnicodeDecodeError) as error:
        raise SystemExit(f"Invalid checksum manifest in fixed flash ZIP: {error}") from error

    checksums = {}
    for line in manifest.splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        if not match:
            raise SystemExit(f"Invalid checksum line in fixed flash ZIP: {line}")
        expected, name = match.groups()
        name = name.removeprefix("./")
        if name in checksums:
            raise SystemExit(f"Duplicate checksum entry in fixed flash ZIP: {name}")
        checksums[name] = expected

    unlisted = sorted(set(files) - {"SHA256SUMS.txt"} - checksums.keys())
    if unlisted:
        raise SystemExit("Files are not checksummed in fixed flash ZIP: " + ", ".join(unlisted))
    for name, expected in checksums.items():
        if name not in files:
            raise SystemExit(f"Checksum entry references missing file: {name}")
        actual = hashlib.sha256(archive.read(files[name])).hexdigest()
        if actual != expected:
            raise SystemExit(f"Checksum mismatch in fixed flash ZIP: {name}")

    for name in directories:
        (destination / PurePosixPath(name)).mkdir(parents=True, exist_ok=True)
    for name, info in files.items():
        target = destination / PurePosixPath(name)
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(archive.read(info))
        mode = (info.external_attr >> 16) & 0o777
        target.chmod(mode or 0o644)

for name in required - {"SHA256SUMS.txt"}:
    if not (destination / name).is_file():
        raise SystemExit(f"Fixed flash ZIP extraction is missing: {name}")
if not any((destination / "vendor_boot_modules").glob("*.ko")):
    raise SystemExit("Fixed flash ZIP has no vendor_boot module payloads")
PY
cp -f -- "$BUILD_OUT/Image.gz" "$PACKAGE_DIR/Image.gz"

# Keep the fixed package's module split and load metadata, replacing each
# vendor_boot module payload with the matching output from the current build.
python3 - "$BUILD_OUT/modules_staging_dir.tar.gz" \
  "$PACKAGE_DIR/vendor_boot_modules" "$MODULES_DIR" <<'PY'
import sys
import tarfile
from pathlib import Path, PurePosixPath

archive_path = Path(sys.argv[1])
vendor_boot = Path(sys.argv[2])
output_dir = Path(sys.argv[3])
wanted = sorted(path.name for path in vendor_boot.glob("*.ko"))
if not wanted:
    raise SystemExit("Flash template vendor_boot_modules contains no .ko files")

matches = {name: [] for name in wanted}
with tarfile.open(archive_path, "r:gz") as archive:
    for member in archive:
        path = PurePosixPath(member.name)
        if path.is_absolute() or ".." in path.parts:
            raise SystemExit(f"Unsafe path in module archive: {member.name}")
        if path.name in matches and member.isfile():
            matches[path.name].append(member)

missing = [name for name, entries in matches.items() if not entries]
ambiguous = [name for name, entries in matches.items() if len(entries) > 1]
if missing or ambiguous:
    if missing:
        print("Build output is missing vendor_boot modules: " + ", ".join(missing), file=sys.stderr)
    if ambiguous:
        print("Build output has ambiguous module names: " + ", ".join(ambiguous), file=sys.stderr)
    raise SystemExit(1)

with tarfile.open(archive_path, "r:gz") as archive:
    for name, entries in matches.items():
        source = archive.extractfile(entries[0])
        if source is None:
            raise SystemExit(f"Could not read build module: {name}")
        destination = output_dir / name
        with source, destination.open("wb") as target:
            target.write(source.read())
        (vendor_boot / name).write_bytes(destination.read_bytes())
PY

if [[ -s "$BUILD_OUT/build-info.txt" ]]; then
  {
    printf 'Base flash ZIP: %s\n' "$(basename -- "$BASE_ZIP")"
    printf 'Base flash ZIP SHA256: %s\n' "$(sha256sum "$BASE_ZIP" | awk '{print $1}')"
    printf 'Current kernel build:\n'
    cat "$BUILD_OUT/build-info.txt"
    printf '\nFlash package inputs:\n'
    printf '%s\n' \
      '- Installer, vendor_boot DTB, vendor_boot module split/load metadata, and vendor_dlkm.img are from the fixed base ZIP.' \
      '- Image.gz and vendor_boot .ko payloads are replaced with outputs from this build.' \
      '- New kernel and module payloads require device testing; this package has not been boot-verified.'
  } > "$PACKAGE_DIR/BUILD-INFO.txt"
fi

CHECKSUMS_TMP="$WORK_DIR/SHA256SUMS.txt"
(
  cd "$PACKAGE_DIR"
  find . -type f ! -name SHA256SUMS.txt -print0 \
    | sort -z \
    | xargs -0 sha256sum > "$CHECKSUMS_TMP"
)
mv -- "$CHECKSUMS_TMP" "$PACKAGE_DIR/SHA256SUMS.txt"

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

with ZipFile(sys.argv[1]) as archive:
    manifest = archive.read("SHA256SUMS.txt").decode("utf-8")
    for line in manifest.splitlines():
        expected, name = line.split("  ", 1)
        name = name.removeprefix("./")
        try:
            actual = hashlib.sha256(archive.read(name)).hexdigest()
        except KeyError as error:
            raise SystemExit(f"Archive is missing checksummed file: {name}") from error
        if actual != expected:
            raise SystemExit(f"Checksum mismatch in archive: {name}")
PY

mv -- "$ZIP_TMP" "$OUTPUT_ZIP"
trap - EXIT
rm -rf -- "$WORK_DIR"
echo "Created flashable ZIP: $OUTPUT_ZIP"
echo "Base: $BASE_ZIP"
sha256sum "$OUTPUT_ZIP"
