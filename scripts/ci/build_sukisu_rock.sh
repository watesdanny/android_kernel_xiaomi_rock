#!/usr/bin/env bash
set -euo pipefail

KLEAF_WS="${KLEAF_WS:?KLEAF_WS must point to the synced Kleaf workspace}"
COMMON_DIR="$KLEAF_WS/common"
OUT="${OUT:?OUT must point to the artifact staging directory}"
WORK="${WORK:?WORK must point to a temporary work directory}"

USE_SUKISU="${USE_SUKISU:-true}"
USE_KPM="${USE_KPM:-true}"
USE_SUSFS="${USE_SUSFS:-true}"
SUKISU_REF="${SUKISU_REF:-builtin}"
SUSFS_REF="${SUSFS_REF:-14492f40993cdca3264685c8358dadfbe920626a}"
OFFICIAL_MANAGER_PACKAGE_NAME="${OFFICIAL_MANAGER_PACKAGE_NAME:-}"
OFFICIAL_MANAGER_VERSION_NAME="${OFFICIAL_MANAGER_VERSION_NAME:-}"
OFFICIAL_MANAGER_VERSION_CODE="${OFFICIAL_MANAGER_VERSION_CODE:-}"
OFFICIAL_MANAGER_CERT_SIZE="${OFFICIAL_MANAGER_CERT_SIZE:-}"
OFFICIAL_MANAGER_CERT_HASH="${OFFICIAL_MANAGER_CERT_HASH:-}"
CUSTOM_MANAGER_PACKAGE_NAME="${CUSTOM_MANAGER_PACKAGE_NAME:-}"
CUSTOM_MANAGER_NAME="${CUSTOM_MANAGER_NAME:-SukiSU Nova}"
CUSTOM_MANAGER_VERSION_NAME="${CUSTOM_MANAGER_VERSION_NAME:-}"
CUSTOM_MANAGER_VERSION_CODE="${CUSTOM_MANAGER_VERSION_CODE:-}"
CUSTOM_MANAGER_SOURCE_COMMIT="${CUSTOM_MANAGER_SOURCE_COMMIT:-}"
CUSTOM_MANAGER_CERT_SIZE="${CUSTOM_MANAGER_CERT_SIZE:-}"
CUSTOM_MANAGER_CERT_HASH="${CUSTOM_MANAGER_CERT_HASH:-}"

SUKISU_REPO="https://git.nya.shirkneko.top:20003/shirkneko/SukiSU.git"
SUSFS_REPO="https://gitlab.com/simonpunk/susfs4ksu.git"
KPM_RELEASE="https://git.nya.shirkneko.top:20003/shirkneko/SukiSU_KernelPatch_patch/releases/download/kpm-ci"
KPM_SDK_VERSION=123
KPT_TOOLS_SHA256_EXPECTED="7f74a0f63715d18b8b0cc3b3d4359afdb02dbd59b2dd240266aeaa4aaa52b9f4"
KPIMG_SHA256_EXPECTED="4faebcc9292df29c0795fef0f6ddf77baa95e13273a902b6633b90fc5a360f7e"
PATCH_LINUX_SHA256_EXPECTED="156890c08d7b4dc4cef3f3a44ba2fa446cc5250b89cc3105c4f1c737c0f5e9bd"
FRAGMENT="$COMMON_DIR/arch/arm64/configs/rock_612.fragment"

fail() {
  echo "::error::$*" >&2
  exit 1
}

for value in "$USE_SUKISU" "$USE_KPM" "$USE_SUSFS"; do
  [[ "$value" == true || "$value" == false ]] || fail "Feature toggles must be true or false"
done
[[ "$USE_KPM" != true || "$USE_SUKISU" == true ]] \
  || fail "KPM requires SukiSU to be enabled"
[[ "$USE_SUSFS" != true || "$USE_SUKISU" == true ]] \
  || fail "SUSFS requires SukiSU to be enabled"
[[ "$SUKISU_REF" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$ ]] \
  || fail "Invalid SUKISU_REF"
[[ "$SUSFS_REF" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$ ]] \
  || fail "Invalid SUSFS_REF"
if [[ "$USE_SUKISU" == true && ( -n "$CUSTOM_MANAGER_PACKAGE_NAME" \
  || -n "$CUSTOM_MANAGER_CERT_SIZE" || -n "$CUSTOM_MANAGER_CERT_HASH" ) ]]; then
  [[ "$OFFICIAL_MANAGER_PACKAGE_NAME" == "com.sukisu.nova" \
    && "$OFFICIAL_MANAGER_CERT_SIZE" == "860" \
    && "$OFFICIAL_MANAGER_CERT_HASH" == "947ae944f3de4ed4c21a7e4f7953ecf351bfa2b36239da37a34111ad29993eef" ]] \
    || fail "Official SukiSU Manager identity is missing or does not match the pinned signer"
  [[ "$CUSTOM_MANAGER_PACKAGE_NAME" =~ ^([a-z][a-z0-9]*\.){2,}[a-z][a-z0-9]*$ ]] \
    || fail "Invalid CUSTOM_MANAGER_PACKAGE_NAME"
  (( ${#CUSTOM_MANAGER_PACKAGE_NAME} <= 120 )) \
    || fail "CUSTOM_MANAGER_PACKAGE_NAME cannot exceed 120 characters"
  [[ "$CUSTOM_MANAGER_PACKAGE_NAME" != "$OFFICIAL_MANAGER_PACKAGE_NAME" ]] \
    || fail "Custom and official Manager package names must be different"
  [[ "$CUSTOM_MANAGER_CERT_SIZE" =~ ^[0-9]+$ \
    && "$CUSTOM_MANAGER_CERT_HASH" =~ ^[0-9a-f]{64}$ ]] \
    || fail "Custom manager signing certificate metadata is missing or invalid"
  [[ "$OFFICIAL_MANAGER_VERSION_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ \
    && "$OFFICIAL_MANAGER_VERSION_CODE" =~ ^[0-9]+$ ]] \
    || fail "Official manager version metadata is invalid or incomplete"
  if [[ -n "$CUSTOM_MANAGER_VERSION_NAME" || -n "$CUSTOM_MANAGER_VERSION_CODE" \
    || -n "$CUSTOM_MANAGER_SOURCE_COMMIT" ]]; then
    [[ "$CUSTOM_MANAGER_VERSION_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ \
      && "$CUSTOM_MANAGER_VERSION_CODE" =~ ^[0-9]+$ \
      && "$CUSTOM_MANAGER_SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] \
      || fail "Custom manager version/source metadata is invalid or incomplete"
  fi
fi
[[ -d "$COMMON_DIR" && -x "$KLEAF_WS/tools/bazel" ]] \
  || fail "Kleaf workspace is incomplete: $KLEAF_WS"
[[ -f "$FRAGMENT" ]] || fail "rock_612.fragment not found"

mkdir -p "$OUT" "$WORK"

fetch_ref() {
  local repository="$1"
  local ref="$2"
  local destination="$3"

  rm -rf -- "$destination" || return
  mkdir -p "$destination" || return
  git -C "$destination" init -q || return
  git -C "$destination" remote add origin "$repository" || return
  git -C "$destination" fetch --quiet --depth=1 origin "$ref" || return
  git -C "$destination" checkout --quiet --detach FETCH_HEAD || return
  git -C "$destination" rev-parse HEAD
}

SUKISU_COMMIT="disabled"
SUSFS_COMMIT="disabled"
SUSFS_VERSION="disabled"
KSU_DIR="$COMMON_DIR/drivers/kernelsu"

if [[ "$USE_SUKISU" == true ]]; then
  echo "::group::Fetch and integrate SukiSU ($SUKISU_REF)"
  SUKISU_SRC="$WORK/SukiSU"
  SUKISU_COMMIT="$(fetch_ref "$SUKISU_REPO" "$SUKISU_REF" "$SUKISU_SRC")"
  [[ -d "$SUKISU_SRC/kernel" ]] || fail "SukiSU ref has no kernel/ directory"

  rm -rf -- "$KSU_DIR"
  cp -aL "$SUKISU_SRC/kernel" "$KSU_DIR"
  rm -rf -- "$KSU_DIR/.git" "$KSU_DIR/BUILD.bazel" "$KSU_DIR/WORKSPACE"

  if [[ -n "$CUSTOM_MANAGER_PACKAGE_NAME" ]]; then
    python3 scripts/ci/configure_sukisu_manager.py "$KSU_DIR" \
      "$OFFICIAL_MANAGER_PACKAGE_NAME" "$OFFICIAL_MANAGER_CERT_SIZE" \
      "$OFFICIAL_MANAGER_CERT_HASH" "$CUSTOM_MANAGER_PACKAGE_NAME" \
      "$CUSTOM_MANAGER_CERT_SIZE" "$CUSTOM_MANAGER_CERT_HASH"
  fi

  grep -Fqx 'obj-$(CONFIG_KSU) += kernelsu/' "$COMMON_DIR/drivers/Makefile" \
    || printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >> "$COMMON_DIR/drivers/Makefile"
  python3 - "$COMMON_DIR/drivers/Kconfig" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
entry = 'source "drivers/kernelsu/Kconfig"'
if entry not in text:
    position = text.rfind("endmenu")
    if position < 0:
        raise SystemExit("Could not find endmenu in drivers/Kconfig")
    text = text[:position] + entry + "\n" + text[position:]
    path.write_text(text, encoding="utf-8")
PY
  rm -rf -- "$SUKISU_SRC"
  echo "SukiSU commit: $SUKISU_COMMIT"
  echo "::endgroup::"
fi

if [[ "$USE_SUSFS" == true ]]; then
  echo "::group::Fetch and apply SUSFS ($SUSFS_REF)"
  SUSFS_SRC="$WORK/susfs4ksu"
  SUSFS_COMMIT="$(fetch_ref "$SUSFS_REPO" "$SUSFS_REF" "$SUSFS_SRC")"
  [[ -d "$SUSFS_SRC/kernel_patches/fs" && -d "$SUSFS_SRC/kernel_patches/include/linux" ]] \
    || fail "SUSFS source tree is incomplete"

  cp -a "$SUSFS_SRC/kernel_patches/fs/." "$COMMON_DIR/fs/"
  cp -a "$SUSFS_SRC/kernel_patches/include/linux/." "$COMMON_DIR/include/linux/"

  SUSFS_PATCH="$SUSFS_SRC/kernel_patches/50_add_susfs_in_gki-android16-6.12.patch"
  [[ -f "$SUSFS_PATCH" ]] || fail "SUSFS patch for GKI Android 16 / 6.12 was not found"
  patch -d "$COMMON_DIR" -p1 -F3 --batch --dry-run -i "$SUSFS_PATCH"
  patch -d "$COMMON_DIR" -p1 -F3 --batch --no-backup-if-mismatch -i "$SUSFS_PATCH"

  SUSFS_VERSION="$(sed -n 's/^#define[[:space:]]\+SUSFS_VERSION[[:space:]]\+"\(.*\)"/\1/p' \
    "$COMMON_DIR/include/linux/susfs.h" | head -n 1)"
  [[ -n "$SUSFS_VERSION" ]] || fail "Could not read SUSFS_VERSION from susfs.h"
  echo "SUSFS commit: $SUSFS_COMMIT ($SUSFS_VERSION)"
  rm -rf -- "$SUSFS_SRC"
  echo "::endgroup::"
fi

if [[ "$USE_SUKISU" == true ]]; then
  echo "::group::Configure SukiSU, KPM, and SUSFS"
  python3 - "$FRAGMENT" "$KSU_DIR" "$COMMON_DIR" "$USE_KPM" "$USE_SUSFS" \
    "$OUT/feature_config.expected" <<'PY'
import re
import sys
from pathlib import Path

fragment = Path(sys.argv[1])
ksu_dir = Path(sys.argv[2])
source_root = Path(sys.argv[3])
use_kpm = sys.argv[4] == "true"
use_susfs = sys.argv[5] == "true"
expected_config = Path(sys.argv[6])

defined = set()
for path in source_root.rglob("Kconfig"):
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        raise SystemExit(f"Cannot read {path}: {error}") from error
    defined.update(re.findall(r"^\s*(?:menu)?config\s+([A-Z0-9_]+)", text, re.MULTILINE))

settings = {"KSU": "y", "TMPFS_XATTR": "y", "TMPFS_POSIX_ACL": "y"}
if use_kpm:
    settings.update({"KPM": "y", "KALLSYMS": "y", "KALLSYMS_ALL": "y"})
else:
    settings["KPM"] = "n"

if use_susfs:
    settings["KSU_SUSFS"] = "y"
    susfs_options = (
        "KSU_SUSFS_SUS_PATH",
        "KSU_SUSFS_SUS_MOUNT",
        "KSU_SUSFS_SUS_KSTAT",
        "KSU_SUSFS_SPOOF_UNAME",
        "KSU_SUSFS_ENABLE_LOG",
        "KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS",
        "KSU_SUSFS_SPOOF_CMDLINE_OR_BOOTCONFIG",
        "KSU_SUSFS_OPEN_REDIRECT",
        "KSU_SUSFS_SUS_MAP",
        "KSU_SUSFS_INLINE_HOOK",
        "KSU_SUSFS_PRIORITY_UID_FILTER",
    )
    settings.update({symbol: "y" for symbol in susfs_options if symbol in defined})
else:
    settings["KSU_SUSFS"] = "n"
    if "KSU_HACK_ARM64_BRANCH_LINK" in defined:
        settings["KSU_HACK_ARM64_BRANCH_LINK"] = "y"

required = ["KSU", "TMPFS_XATTR", "TMPFS_POSIX_ACL"]
if use_kpm:
    required.extend(("KPM", "KALLSYMS", "KALLSYMS_ALL"))
if use_susfs:
    required.append("KSU_SUSFS")
missing = [symbol for symbol in required if symbol not in defined]
if missing:
    raise SystemExit("Required Kconfig symbols are missing: " + ", ".join(missing))

text = fragment.read_text(encoding="utf-8")
marker = "# CI-generated SukiSU/KPM/SUSFS configuration"
if marker in text:
    text = text.split(marker, 1)[0].rstrip() + "\n"
for symbol in settings:
    text = re.sub(
        rf"^(?:# )?CONFIG_{re.escape(symbol)}(?:=.*| is not set)\n?",
        "",
        text,
        flags=re.MULTILINE,
    )
text = text.rstrip() + "\n\n" + marker + "\n"
for symbol, value in settings.items():
    if symbol not in defined:
        continue
    if value == "n":
        text += f"# CONFIG_{symbol} is not set\n"
    else:
        text += f"CONFIG_{symbol}={value}\n"
fragment.write_text(text, encoding="utf-8")
expected_config.write_text(
    "".join(
        f"# CONFIG_{symbol} is not set\n" if value == "n" else f"CONFIG_{symbol}={value}\n"
        for symbol, value in settings.items()
        if symbol in defined
    ),
    encoding="utf-8",
)
PY

  # Avoid known 6.12 BTF warning promotion in the temporary SukiSU build tree.
  python3 - "$COMMON_DIR" <<'PY'
import sys
from pathlib import Path

for relative in ("scripts/Makefile.btf", "scripts/link-vmlinux.sh"):
    path = Path(sys.argv[1]) / relative
    if path.is_file():
        text = path.read_text(encoding="utf-8")
        if "--fatal_warnings" in text:
            path.write_text(text.replace("--fatal_warnings", ""), encoding="utf-8")
            print(f"Removed --fatal_warnings from {relative} in CI workspace")
PY
  echo "::endgroup::"
else
  : > "$OUT/feature_config.expected"
fi

echo "::group::Build Kleaf //common:rock_dist (LTO=none)"
mkdir -p "$HOME/.cache/bazel-disk" "$HOME/.cache/bazel-repo"
(
  cd "$KLEAF_WS"
  tools/bazel run \
    --disk_cache="$HOME/.cache/bazel-disk" \
    --repository_cache="$HOME/.cache/bazel-repo" \
    --config=local \
    --lto=none \
    --allow_undeclared_modules \
    //common:rock_dist
)
echo "::endgroup::"

echo "::group::Verify resolved kernel configuration"
DOTCONFIG="$(find "$KLEAF_WS/bazel-bin/common" -name .config -type f -print -quit)"
[[ -n "$DOTCONFIG" && -f "$DOTCONFIG" ]] || fail "Kleaf resolved .config was not found"

require_config() {
  local setting="$1"
  grep -Fqx "$setting" "$DOTCONFIG" || fail "Missing resolved config setting: $setting"
}

if [[ "$USE_SUKISU" == true ]]; then
  while IFS= read -r setting; do
    [[ -z "$setting" ]] && continue
    require_config "$setting"
  done < "$OUT/feature_config.expected"
fi
cp "$DOTCONFIG" "$OUT/rock_resolved.config"
echo "::endgroup::"
rm -f "$OUT/feature_config.expected"

DIST_DIR="$KLEAF_WS/out/rock/dist"
for file in Image Image.gz rock.dtb mt6789.dtb System.map; do
  [[ -s "$DIST_DIR/$file" ]] || fail "Required build output missing: $DIST_DIR/$file"
done

if [[ "$USE_SUSFS" == true ]]; then
  strings "$DIST_DIR/Image" > "$WORK/Image.strings"
  grep -q 'susfs:' "$WORK/Image.strings" || fail "SUSFS strings were not found in the built Image"
fi

KPM_STATUS="disabled"
KPT_TOOLS_SHA256="not-used"
KPIMG_SHA256="not-used"
if [[ "$USE_KPM" == true ]]; then
  echo "::group::Apply KPM post-build patch"
  KPM_TOOLS="$WORK/kpm-tools"
  mkdir -p "$KPM_TOOLS"
  curl --retry 3 --retry-delay 5 -fsSL "$KPM_RELEASE/kptools-linux" -o "$KPM_TOOLS/kptools-linux"
  curl --retry 3 --retry-delay 5 -fsSL "$KPM_RELEASE/kpimg" -o "$KPM_TOOLS/kpimg"
  printf '%s  %s\n' "$KPT_TOOLS_SHA256_EXPECTED" "$KPM_TOOLS/kptools-linux" \
    | sha256sum --check --status || fail "kptools-linux checksum mismatch"
  printf '%s  %s\n' "$KPIMG_SHA256_EXPECTED" "$KPM_TOOLS/kpimg" \
    | sha256sum --check --status || fail "kpimg checksum mismatch"
  chmod 0755 "$KPM_TOOLS/kptools-linux"

  rm -f -- "$DIST_DIR/oImage"
  PATCHED=false
  if (cd "$DIST_DIR" && "$KPM_TOOLS/kptools-linux" -p -s "$KPM_SDK_VERSION" \
    -i Image -k "$KPM_TOOLS/kpimg" -o oImage) && [[ -s "$DIST_DIR/oImage" ]]; then
    PATCHED=true
    KPM_STATUS="patched by kptools-linux (kpm-ci)"
  fi
  if [[ "$PATCHED" != true ]]; then
    rm -f -- "$DIST_DIR/oImage"
    curl --retry 3 --retry-delay 5 -fsSL "$KPM_RELEASE/patch_linux" -o "$KPM_TOOLS/patch_linux"
    printf '%s  %s\n' "$PATCH_LINUX_SHA256_EXPECTED" "$KPM_TOOLS/patch_linux" \
      | sha256sum --check --status || fail "patch_linux checksum mismatch"
    chmod 0755 "$KPM_TOOLS/patch_linux"
    (cd "$DIST_DIR" && "$KPM_TOOLS/patch_linux") || fail "KPM patching failed"
    [[ -s "$DIST_DIR/oImage" ]] || fail "KPM patcher did not produce oImage"
    KPM_STATUS="patched by patch_linux (kpm-ci)"
  fi
  mv -f "$DIST_DIR/oImage" "$DIST_DIR/Image"
  gzip -n -k -f -9 "$DIST_DIR/Image"
  KPT_TOOLS_SHA256="$(sha256sum "$KPM_TOOLS/kptools-linux" | awk '{print $1}')"
  KPIMG_SHA256="$(sha256sum "$KPM_TOOLS/kpimg" | awk '{print $1}')"
  echo "::endgroup::"
fi

gzip -t "$DIST_DIR/Image.gz" || fail "Image.gz failed gzip integrity validation"

MODULES_TAR="$KLEAF_WS/bazel-bin/common/rock/modules_staging_dir.tar.gz"
[[ -s "$MODULES_TAR" ]] || fail "Kleaf modules archive is missing"

cp "$DIST_DIR/Image" "$OUT/Image"
cp "$DIST_DIR/Image.gz" "$OUT/Image.gz"
cp "$DIST_DIR/rock.dtb" "$OUT/rock.dtb"
cp "$DIST_DIR/mt6789.dtb" "$OUT/mt6789.dtb"
cp "$MODULES_TAR" "$OUT/modules_staging_dir.tar.gz"
mkdir -p "$WORK/dist_bundle"
cp -a "$DIST_DIR/." "$WORK/dist_bundle/"
cp "$MODULES_TAR" "$WORK/dist_bundle/modules_staging_dir.tar.gz"
tar -C "$WORK/dist_bundle" -czf "$OUT/rock-sukisu-dist.tar.gz" .

KERNEL_VERSION="$(python3 - "$OUT/Image.gz" <<'PY'
import gzip
import re
import sys

with gzip.open(sys.argv[1], "rb") as image:
    data = image.read()
match = re.search(rb"Linux version ([^\s\x00]+)", data)
if not match:
    raise SystemExit("Could not determine kernel release from Image.gz")
print(match.group(1).decode("ascii"))
PY
)"

{
  printf 'Kernel version: %s\n' "$KERNEL_VERSION"
  printf 'Device: POCO M5 / Redmi 11 Prime 4G (rock / MT6789)\n'
  printf 'Source commit: %s\n' "${GITHUB_SHA:-unknown}"
  printf 'SukiSU enabled: %s\n' "$USE_SUKISU"
  printf 'SukiSU ref: %s\n' "$SUKISU_REF"
  printf 'SukiSU commit: %s\n' "$SUKISU_COMMIT"
  if [[ -n "$CUSTOM_MANAGER_PACKAGE_NAME" ]]; then
    printf 'Official manager package: %s\n' "$OFFICIAL_MANAGER_PACKAGE_NAME"
    printf 'Official manager version name: %s\n' "$OFFICIAL_MANAGER_VERSION_NAME"
    printf 'Official manager version code: %s\n' "$OFFICIAL_MANAGER_VERSION_CODE"
    printf 'Official manager certificate size: %s\n' "$OFFICIAL_MANAGER_CERT_SIZE"
    printf 'Official manager certificate SHA256: %s\n' "$OFFICIAL_MANAGER_CERT_HASH"
    printf 'Custom manager package: %s\n' "$CUSTOM_MANAGER_PACKAGE_NAME"
    printf 'Custom manager display name: %s\n' "$CUSTOM_MANAGER_NAME"
    if [[ -n "$CUSTOM_MANAGER_VERSION_NAME" ]]; then
      printf 'Custom manager version name: %s\n' "$CUSTOM_MANAGER_VERSION_NAME"
      printf 'Custom manager version code: %s\n' "$CUSTOM_MANAGER_VERSION_CODE"
      printf 'Custom manager source commit: %s\n' "$CUSTOM_MANAGER_SOURCE_COMMIT"
    fi
    printf 'Custom manager certificate size: %s\n' "$CUSTOM_MANAGER_CERT_SIZE"
    printf 'Custom manager certificate SHA256: %s\n' "$CUSTOM_MANAGER_CERT_HASH"
  fi
  printf 'KPM enabled: %s\n' "$USE_KPM"
  printf 'KPM status: %s\n' "$KPM_STATUS"
  printf 'KPM SDK: %s\n' "$KPM_SDK_VERSION"
  printf 'KPM kptools SHA256: %s\n' "$KPT_TOOLS_SHA256"
  printf 'KPM kpimg SHA256: %s\n' "$KPIMG_SHA256"
  printf 'SUSFS enabled: %s\n' "$USE_SUSFS"
  printf 'SUSFS ref: %s\n' "$SUSFS_REF"
  printf 'SUSFS commit: %s\n' "$SUSFS_COMMIT"
  printf 'SUSFS version: %s\n' "$SUSFS_VERSION"
  printf 'KPM release source: %s\n' "$KPM_RELEASE"
  printf 'Kleaf target: //common:rock_dist\n'
  printf 'LTO: none\n'
} > "$OUT/build-info.txt"

(
  cd "$OUT"
  find . -maxdepth 1 -type f ! -name sha256sums.txt -print0 \
    | sort -z \
    | xargs -0 sha256sum > sha256sums.txt
)

cat "$OUT/build-info.txt" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
