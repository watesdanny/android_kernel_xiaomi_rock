#!/usr/bin/env bash
set -euo pipefail

WORK="${WORK:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sukisu-manager}"
OUT="${OUT:-$PWD/out}"
SUKISU_REPO="${SUKISU_REPO:-https://git.nya.shirkneko.top:20003/shirkneko/SukiSU.git}"
MANAGER_CI_API="${MANAGER_CI_API:-https://git.nya.shirkneko.top:20003/api/v1/repos/shirkneko/SukiSU/releases/tags/manager-ci}"
MANAGER_CI_FALLBACK_API="${MANAGER_CI_FALLBACK_API:-https://codeberg.org/api/v1/repos/zako_nya/SukiSU/releases/tags/manager-ci}"
CUSTOM_MANAGER_PACKAGE_NAME="${CUSTOM_MANAGER_PACKAGE_NAME:-}"
CUSTOM_MANAGER_NAME="${CUSTOM_MANAGER_NAME:-SukiSU Nova}"
OFFICIAL_MANAGER_PACKAGE_NAME="com.sukisu.nova"
OFFICIAL_MANAGER_CERT_SIZE=860
OFFICIAL_MANAGER_CERT_HASH="947ae944f3de4ed4c21a7e4f7953ecf351bfa2b36239da37a34111ad29993eef"

fail() {
  echo "error: $*" >&2
  exit 1
}

for command in curl git java keytool openssl python3 sha256sum; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command not found: $command"
done

JAVA_VERSION="$(java -version 2>&1 | sed -n '1s/.*version "\([0-9]*\).*/\1/p')"
[[ "$JAVA_VERSION" == 17 ]] || fail "Java 17 is required (found ${JAVA_VERSION:-unknown})"

if [[ -z "$CUSTOM_MANAGER_PACKAGE_NAME" ]]; then
  CUSTOM_MANAGER_PACKAGE_NAME="$(python3 - <<'PY'
import secrets
import string

letters = string.ascii_lowercase
print("com." + "".join(secrets.choice(letters) for _ in range(6))
      + "." + "".join(secrets.choice(letters) for _ in range(8)))
PY
)"
fi
[[ "$CUSTOM_MANAGER_PACKAGE_NAME" =~ ^([a-z][a-z0-9]*\.){2,}[a-z][a-z0-9]*$ ]] \
  || fail "Invalid Android package name: $CUSTOM_MANAGER_PACKAGE_NAME"
[[ "$CUSTOM_MANAGER_PACKAGE_NAME" != "$OFFICIAL_MANAGER_PACKAGE_NAME" ]] \
  || fail "Custom and official Manager package names must be different"
(( ${#CUSTOM_MANAGER_PACKAGE_NAME} <= 120 )) \
  || fail "CUSTOM_MANAGER_PACKAGE_NAME cannot exceed 120 characters"
[[ "$CUSTOM_MANAGER_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]{0,39}$ ]] \
  || fail "CUSTOM_MANAGER_NAME must be 1-40 safe ASCII characters"

mkdir -p -- "$WORK" "$OUT"
BUILD_WORK="$(mktemp -d "$WORK/build.XXXXXX")"
cleanup() {
  rm -rf -- "$BUILD_WORK"
}
trap cleanup EXIT

SOURCE="$BUILD_WORK/SukiSU"
mkdir -p "$BUILD_WORK/ksud"
if ! curl --retry 3 --retry-delay 2 -fsSL "$MANAGER_CI_API" \
  -o "$BUILD_WORK/manager-ci-release.json"; then
  [[ -n "$MANAGER_CI_FALLBACK_API" ]] \
    || fail "Could not read the manager-ci release API"
  echo "Primary manager-ci API unavailable; using configured fallback." >&2
  curl --retry 3 --retry-delay 2 -fsSL "$MANAGER_CI_FALLBACK_API" \
    -o "$BUILD_WORK/manager-ci-release.json"
fi
python3 - "$BUILD_WORK/manager-ci-release.json" "$BUILD_WORK/ksud" \
  "$BUILD_WORK/manager-release-info.txt" <<'PY'
import json
import pathlib
import re
import sys
import urllib.request
import zipfile

release_path, output_path, info_path = map(pathlib.Path, sys.argv[1:])
release = json.loads(release_path.read_text(encoding="utf-8"))
if release.get("tag_name") != "manager-ci":
    raise SystemExit("release API did not return the manager-ci release")

body = release.get("body", "")
commit_match = re.search(r"(?m)^-\s+Commit:\s+`([0-9a-f]{40})`\s*$", body)
branch_match = re.search(r"(?m)^-\s+Branch:\s+`([A-Za-z0-9._/-]+)`\s*$", body)
if commit_match is None or branch_match is None:
    raise SystemExit("manager-ci release notes are missing the source commit or branch")
source_commit = commit_match.group(1)
source_branch = branch_match.group(1)
if source_branch != "main":
    raise SystemExit(f"manager-ci release points to unexpected branch: {source_branch}")

abi = "arm64-v8a"
suffix = f"-{abi}-release.apk"
assets = [asset for asset in release.get("assets", [])
          if asset.get("name", "").endswith(suffix)]
if len(assets) != 1:
    raise SystemExit(f"manager-ci release must contain one APK for {abi}")
asset = assets[0]
name_match = re.fullmatch(
    rf"SukiSU_Nova_(.+)_([0-9]+)-{re.escape(abi)}-release\.apk",
    asset.get("name", ""),
)
if name_match is None:
    raise SystemExit(f"unexpected manager-ci APK asset name: {asset.get('name')}")
version_name, version_code = name_match.groups()
if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", version_name):
    raise SystemExit(f"unsafe Manager version name in release asset: {version_name}")

output_path.mkdir(parents=True, exist_ok=True)
apk_path = output_path / f"{abi}.apk"
urllib.request.urlretrieve(asset["browser_download_url"], apk_path)
with zipfile.ZipFile(apk_path) as apk:
    candidates = [
        item for item in apk.infolist()
        if item.filename.startswith(f"lib/{abi}/")
        and item.filename.endswith(".so")
        and item.file_size >= 1_000_000
    ]
    if not candidates:
        raise SystemExit(f"{asset['name']} has no ksud binary for {abi}")
    source = max(candidates, key=lambda item: item.file_size)
    destination = output_path / abi / "libksud.so"
    destination.parent.mkdir(parents=True, exist_ok=True)
    with apk.open(source) as src, destination.open("wb") as dst:
        dst.write(src.read())
    print(f"Extracted ksud for {abi}: {source.filename}")

info_path.write_text(
    f"{source_commit}\n{version_name}\n{version_code}\n{asset['name']}\n",
    encoding="utf-8",
)
PY

mapfile -t RELEASE_INFO < "$BUILD_WORK/manager-release-info.txt"
[[ "${#RELEASE_INFO[@]}" == 4 ]] || fail "Invalid manager-ci release metadata"
MANAGER_SOURCE_COMMIT="${RELEASE_INFO[0]}"
MANAGER_VERSION_NAME="${RELEASE_INFO[1]}"
MANAGER_VERSION_CODE="${RELEASE_INFO[2]}"
MANAGER_RELEASE_ASSET="${RELEASE_INFO[3]}"
echo "Manager release source: main@$MANAGER_SOURCE_COMMIT ($MANAGER_VERSION_NAME, $MANAGER_VERSION_CODE)"

git clone --no-checkout --single-branch --branch main \
  -- "$SUKISU_REPO" "$SOURCE"
git -C "$SOURCE" checkout --quiet --detach "$MANAGER_SOURCE_COMMIT"
[[ "$(git -C "$SOURCE" rev-parse HEAD)" == "$MANAGER_SOURCE_COMMIT" ]] \
  || fail "Checked-out Manager commit does not match the manager-ci release"
MANAGER="$SOURCE/manager"
[[ -x "$MANAGER/gradlew" && -d "$MANAGER/app" ]] \
  || fail "The manager-ci source commit does not contain a Gradle manager project"

for abi in arm64-v8a; do
  destination="$MANAGER/app/src/main/jniLibs/$abi"
  mkdir -p "$destination"
  cp "$BUILD_WORK/ksud/$abi/libksud.so" "$destination/"
done

python3 - "$MANAGER/app/build.gradle.kts" <<'PY'
import sys
from pathlib import Path

gradle_file = Path(sys.argv[1])
text = gradle_file.read_text(encoding="utf-8")
all_abis = 'abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64", "riscv64")'
arm64_only = 'abiFilters += listOf("arm64-v8a")'
if text.count(all_abis) != 1:
    raise SystemExit(f"Could not uniquely find the supported ABI filter in {gradle_file}")
gradle_file.write_text(text.replace(all_abis, arm64_only), encoding="utf-8")
PY

KEYSTORE="$BUILD_WORK/custom-manager.keystore"
KEYSTORE_PASSWORD="$(openssl rand -hex 24)"
keytool -genkeypair -noprompt \
  -keystore "$KEYSTORE" \
  -storepass "$KEYSTORE_PASSWORD" \
  -keypass "$KEYSTORE_PASSWORD" \
  -alias custom-manager \
  -dname "CN=SukiSU Custom Manager" \
  -keyalg RSA -keysize 2048 -validity 10000
CERT_FILE="$BUILD_WORK/custom-manager-cert.der"
keytool -exportcert \
  -keystore "$KEYSTORE" \
  -storepass "$KEYSTORE_PASSWORD" \
  -alias custom-manager \
  -file "$CERT_FILE"
CUSTOM_MANAGER_CERT_SIZE="$(wc -c < "$CERT_FILE" | tr -d '[:space:]')"
CUSTOM_MANAGER_CERT_HASH="$(sha256sum "$CERT_FILE" | awk '{print $1}')"

(
  cd "$MANAGER"
  chmod +x ./gradlew
  export ORG_GRADLE_PROJECT_KEYSTORE_PASSWORD="$KEYSTORE_PASSWORD"
  export ORG_GRADLE_PROJECT_KEY_PASSWORD="$KEYSTORE_PASSWORD"
  ./gradlew --no-daemon --stacktrace assembleRelease \
    "-PKSU_PACKAGE_NAME=$CUSTOM_MANAGER_PACKAGE_NAME" \
    "-PKSU_NAME=$CUSTOM_MANAGER_NAME" \
    "-PKEYSTORE_FILE=$KEYSTORE" \
    -PKEY_ALIAS=custom-manager
)

mapfile -t APK_CANDIDATES < <(find "$MANAGER/app/build/outputs/apk" \
  -type f -name '*-release.apk' -print | sort)
[[ "${#APK_CANDIDATES[@]}" == 1 && -s "${APK_CANDIDATES[0]}" ]] \
  || fail "Expected exactly one release APK, found ${#APK_CANDIDATES[@]}"

OUTPUT="$OUT/3-MANAGER-CUSTOM_${CUSTOM_MANAGER_PACKAGE_NAME}_release.apk"
cp -- "${APK_CANDIDATES[0]}" "$OUTPUT"

SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[[ -n "$SDK_ROOT" ]] || fail "ANDROID_HOME or ANDROID_SDK_ROOT must point to an installed SDK"
mapfile -t BUILD_TOOLS < <(find "$SDK_ROOT/build-tools" -mindepth 2 -maxdepth 2 -type f \
  -name apksigner -print 2>/dev/null | sort -V)
[[ "${#BUILD_TOOLS[@]}" -gt 0 ]] || fail "Android SDK build-tools apksigner was not found"
APKSIGNER="${APKSIGNER:-${BUILD_TOOLS[-1]}}"
[[ -x "$APKSIGNER" ]] || fail "apksigner is not executable: $APKSIGNER"
mapfile -t AAPT_TOOLS < <(find "$SDK_ROOT/build-tools" -mindepth 2 -maxdepth 2 -type f \
  -name aapt -print 2>/dev/null | sort -V)
[[ "${#AAPT_TOOLS[@]}" -gt 0 ]] || fail "Android SDK build-tools aapt was not found"
AAPT="${AAPT_TOOLS[-1]}"

OFFICIAL_APK="$BUILD_WORK/ksud/arm64-v8a.apk"
[[ -s "$OFFICIAL_APK" ]] || fail "The official ARM64 Manager APK is missing"
OFFICIAL_SIGNATURE_INFO="$("$APKSIGNER" verify --print-certs "$OFFICIAL_APK")" \
  || fail "Official Manager APK signature verification failed"
OFFICIAL_CERT_HASH="$(sed -n '/certificate SHA-256 digest:/s/.*certificate SHA-256 digest: //p' \
  <<< "$OFFICIAL_SIGNATURE_INFO" | tr -d ':' | tr '[:upper:]' '[:lower:]')"
[[ "$OFFICIAL_CERT_HASH" == "$OFFICIAL_MANAGER_CERT_HASH" ]] \
  || fail "Official Manager certificate differs from the kernel's trusted SukiSU certificate"
OFFICIAL_BADGING="$("$AAPT" dump badging "$OFFICIAL_APK")"
OFFICIAL_APK_PACKAGE="$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<< "$OFFICIAL_BADGING" | head -n 1)"
[[ "$OFFICIAL_APK_PACKAGE" == "$OFFICIAL_MANAGER_PACKAGE_NAME" ]] \
  || fail "Official Manager package mismatch: expected $OFFICIAL_MANAGER_PACKAGE_NAME, got ${OFFICIAL_APK_PACKAGE:-unknown}"
OFFICIAL_APK_VERSION_NAME="$(sed -n "s/^package: .* versionName='\([^']*\)'.*/\1/p" <<< "$OFFICIAL_BADGING" | head -n 1)"
OFFICIAL_APK_VERSION_CODE="$(sed -n "s/^package: .* versionCode='\([^']*\)'.*/\1/p" <<< "$OFFICIAL_BADGING" | head -n 1)"
[[ "$OFFICIAL_APK_VERSION_NAME" == "$MANAGER_VERSION_NAME" \
  && "$OFFICIAL_APK_VERSION_CODE" == "$MANAGER_VERSION_CODE" ]] \
  || fail "Official Manager version does not match $MANAGER_RELEASE_ASSET"
python3 - "$OFFICIAL_APK" <<'PY'
import sys
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as apk:
    native_abis = sorted({
        name.split("/")[1]
        for name in apk.namelist()
        if name.startswith("lib/") and name.endswith(".so")
    })
if native_abis != ["arm64-v8a"]:
    raise SystemExit(f"Official APK native ABI set mismatch: expected ['arm64-v8a'], got {native_abis}")
PY
OFFICIAL_OUTPUT="$OUT/3-MANAGER-OFFICIAL_${OFFICIAL_MANAGER_PACKAGE_NAME}_${MANAGER_VERSION_NAME}_${MANAGER_VERSION_CODE}-arm64-v8a.apk"
cp -- "$OFFICIAL_APK" "$OFFICIAL_OUTPUT"

SIGNATURE_INFO="$("$APKSIGNER" verify --print-certs "$OUTPUT")" \
  || fail "Custom Manager APK signature verification failed"
ACTUAL_CERT_HASH="$(sed -n '/certificate SHA-256 digest:/s/.*certificate SHA-256 digest: //p' <<< "$SIGNATURE_INFO" \
  | tr -d ':' | tr '[:upper:]' '[:lower:]')"
[[ "$ACTUAL_CERT_HASH" =~ ^[0-9a-f]{64}$ ]] \
  || fail "Could not read the APK signing certificate SHA-256 digest"
[[ "$ACTUAL_CERT_HASH" == "$CUSTOM_MANAGER_CERT_HASH" ]] \
  || fail "APK signer certificate does not match the kernel certificate metadata"

APK_BADGING="$("$AAPT" dump badging "$OUTPUT")"
APK_PACKAGE_NAME="$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<< "$APK_BADGING" | head -n 1)"
[[ "$APK_PACKAGE_NAME" == "$CUSTOM_MANAGER_PACKAGE_NAME" ]] \
  || fail "APK package name mismatch: expected $CUSTOM_MANAGER_PACKAGE_NAME, got ${APK_PACKAGE_NAME:-unknown}"
APK_VERSION_NAME="$(sed -n "s/^package: .* versionName='\([^']*\)'.*/\1/p" <<< "$APK_BADGING" | head -n 1)"
APK_VERSION_CODE="$(sed -n "s/^package: .* versionCode='\([^']*\)'.*/\1/p" <<< "$APK_BADGING" | head -n 1)"
[[ "$APK_VERSION_NAME" == "$MANAGER_VERSION_NAME" ]] \
  || fail "APK versionName mismatch: expected $MANAGER_VERSION_NAME from $MANAGER_RELEASE_ASSET, got ${APK_VERSION_NAME:-unknown}"
[[ "$APK_VERSION_CODE" == "$MANAGER_VERSION_CODE" ]] \
  || fail "APK versionCode mismatch: expected $MANAGER_VERSION_CODE from $MANAGER_RELEASE_ASSET, got ${APK_VERSION_CODE:-unknown}"
python3 - "$OUTPUT" <<'PY'
import sys
from zipfile import ZipFile

with ZipFile(sys.argv[1]) as apk:
    native_abis = sorted({
        name.split("/")[1]
        for name in apk.namelist()
        if name.startswith("lib/") and name.endswith(".so")
    })
if native_abis != ["arm64-v8a"]:
    raise SystemExit(f"APK native ABI set mismatch: expected ['arm64-v8a'], got {native_abis}")
PY

MANAGER_INFO="$OUT/custom-manager.env"
{
  printf 'OFFICIAL_MANAGER_PACKAGE_NAME=%q\n' "$OFFICIAL_MANAGER_PACKAGE_NAME"
  printf 'OFFICIAL_MANAGER_VERSION_NAME=%q\n' "$OFFICIAL_APK_VERSION_NAME"
  printf 'OFFICIAL_MANAGER_VERSION_CODE=%q\n' "$OFFICIAL_APK_VERSION_CODE"
  printf 'OFFICIAL_MANAGER_CERT_SIZE=%q\n' "$OFFICIAL_MANAGER_CERT_SIZE"
  printf 'OFFICIAL_MANAGER_CERT_HASH=%q\n' "$OFFICIAL_MANAGER_CERT_HASH"
  printf 'CUSTOM_MANAGER_PACKAGE_NAME=%q\n' "$CUSTOM_MANAGER_PACKAGE_NAME"
  printf 'CUSTOM_MANAGER_NAME=%q\n' "$CUSTOM_MANAGER_NAME"
  printf 'CUSTOM_MANAGER_VERSION_NAME=%q\n' "$APK_VERSION_NAME"
  printf 'CUSTOM_MANAGER_VERSION_CODE=%q\n' "$APK_VERSION_CODE"
  printf 'CUSTOM_MANAGER_SOURCE_COMMIT=%q\n' "$MANAGER_SOURCE_COMMIT"
  printf 'CUSTOM_MANAGER_CERT_SIZE=%q\n' "$CUSTOM_MANAGER_CERT_SIZE"
  printf 'CUSTOM_MANAGER_CERT_HASH=%q\n' "$CUSTOM_MANAGER_CERT_HASH"
} > "$MANAGER_INFO"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    printf 'official_package_name=%s\n' "$OFFICIAL_MANAGER_PACKAGE_NAME"
    printf 'official_version_name=%s\n' "$OFFICIAL_APK_VERSION_NAME"
    printf 'official_version_code=%s\n' "$OFFICIAL_APK_VERSION_CODE"
    printf 'official_cert_size=%s\n' "$OFFICIAL_MANAGER_CERT_SIZE"
    printf 'official_cert_hash=%s\n' "$OFFICIAL_MANAGER_CERT_HASH"
    printf 'package_name=%s\n' "$CUSTOM_MANAGER_PACKAGE_NAME"
    printf 'version_name=%s\n' "$APK_VERSION_NAME"
    printf 'version_code=%s\n' "$APK_VERSION_CODE"
    printf 'source_commit=%s\n' "$MANAGER_SOURCE_COMMIT"
    printf 'cert_size=%s\n' "$CUSTOM_MANAGER_CERT_SIZE"
    printf 'cert_hash=%s\n' "$CUSTOM_MANAGER_CERT_HASH"
    printf 'apk_path=%s\n' "$OUTPUT"
  } >> "$GITHUB_OUTPUT"
fi

echo "Built custom Manager APK: $OUTPUT"
echo "Verified official Manager APK: $OFFICIAL_OUTPUT"
echo "Package: $CUSTOM_MANAGER_PACKAGE_NAME"
echo "Signing certificate: size=$CUSTOM_MANAGER_CERT_SIZE SHA256=$CUSTOM_MANAGER_CERT_HASH"
