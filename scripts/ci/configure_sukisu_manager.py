#!/usr/bin/env python3
import re
import sys
from pathlib import Path


OFFICIAL_PACKAGE = "com.sukisu.nova"
OFFICIAL_CERT_SIZE = 860
OFFICIAL_CERT_HASH = "947ae944f3de4ed4c21a7e4f7953ecf351bfa2b36239da37a34111ad29993eef"


def fail(message: str) -> None:
    raise SystemExit(message)


def main() -> None:
    if len(sys.argv) != 8:
        fail(
            "usage: configure_sukisu_manager.py KERNEL_DIR "
            "OFFICIAL_PACKAGE OFFICIAL_CERT_SIZE OFFICIAL_CERT_HASH "
            "CUSTOM_PACKAGE CUSTOM_CERT_SIZE CUSTOM_CERT_HASH"
        )

    kernel_dir = Path(sys.argv[1])
    official_package, official_size, official_hash, custom_package, custom_size, custom_hash = sys.argv[2:]
    if (official_package, official_size, official_hash) != (
        OFFICIAL_PACKAGE,
        str(OFFICIAL_CERT_SIZE),
        OFFICIAL_CERT_HASH,
    ):
        fail("Official Manager identity does not match the pinned SukiSU signer")
    if not re.fullmatch(r"(?:[a-z][a-z0-9]*\.){2,}[a-z][a-z0-9]*", custom_package):
        fail(f"Invalid custom Manager package name: {custom_package}")
    if custom_package == official_package:
        fail("Custom and official Manager package names must be different")
    if not custom_size.isdecimal() or not 0 < int(custom_size) <= 8192:
        fail("Invalid custom Manager certificate size")
    if not re.fullmatch(r"[0-9a-f]{64}", custom_hash):
        fail("Invalid custom Manager certificate SHA256")

    manager_config = kernel_dir / "kbuild-config/manager.mk"
    if not manager_config.is_file():
        fail(f"Custom Manager is unsupported by this SukiSU ref: {manager_config} is missing")
    config_text = manager_config.read_text(encoding="utf-8")
    for key, value in {
        "KSU_PACKAGE_NAME": official_package,
        "KSU_EXPECTED_SIZE": f"0x{int(official_size):x}",
        "KSU_EXPECTED_HASH": official_hash,
    }.items():
        config_text, count = re.subn(
            rf"^{key}\s*:=.*$",
            f"{key} := {value}",
            config_text,
            count=1,
            flags=re.MULTILINE,
        )
        if count != 1:
            fail(f"Cannot set {key} in {manager_config}")

    custom_config = f"""
KSU_CUSTOM_MANAGER_PACKAGE_NAME := {custom_package}
KSU_CUSTOM_MANAGER_EXPECTED_SIZE := 0x{int(custom_size):x}
KSU_CUSTOM_MANAGER_EXPECTED_HASH := {custom_hash}

CFLAGS_core/init.o += -DKSU_CUSTOM_MANAGER_PACKAGE_NAME=\\"$(KSU_CUSTOM_MANAGER_PACKAGE_NAME)\\"
CFLAGS_core/init.o += -DKSU_CUSTOM_MANAGER_EXPECTED_SIZE=$(KSU_CUSTOM_MANAGER_EXPECTED_SIZE)
CFLAGS_core/init.o += -DKSU_CUSTOM_MANAGER_EXPECTED_HASH=\\"$(KSU_CUSTOM_MANAGER_EXPECTED_HASH)\\"
"""
    if "KSU_CUSTOM_MANAGER_PACKAGE_NAME :=" in config_text:
        fail(f"Unexpected existing custom Manager identity in {manager_config}")
    config_text = config_text.rstrip() + "\n" + custom_config

    signature_source = kernel_dir / "manager/apk_sign.c"
    if not signature_source.is_file():
        fail(f"Custom Manager is unsupported by this SukiSU ref: {signature_source} is missing")
    source = signature_source.read_text(encoding="utf-8")
    function = re.compile(r"(bool is_manager_apk\(char \*path\)\s*\{)(.*?)(\n\})", re.DOTALL)
    match = function.search(source)
    if match is None or source.count("bool is_manager_apk(char *path)") != 1:
        fail(f"Cannot uniquely patch Manager signature validation in {signature_source}")
    body = match.group(2)
    if body.count("return false;") != 1:
        fail(f"Unexpected Manager signature validation in {signature_source}")

    custom_check = """
#ifdef KSU_CUSTOM_MANAGER_PACKAGE_NAME
    {
        const char *apk_separator = strrchr(path, '/');
        const char *package_start;
        const char *package_end;
        const char *suffix;
        size_t package_length;

        if (apk_separator && !strcmp(apk_separator + 1, "base.apk")) {
            package_end = apk_separator;
            package_start = package_end;
            while (package_start > path && package_start[-1] != '/')
                --package_start;
            suffix = memchr(package_start, '-', package_end - package_start);
            if (suffix) {
                package_length = suffix - package_start;
                if (package_length == sizeof(KSU_CUSTOM_MANAGER_PACKAGE_NAME) - 1 &&
                    !strncmp(package_start, KSU_CUSTOM_MANAGER_PACKAGE_NAME, package_length) &&
                    check_v2_signature(path, KSU_CUSTOM_MANAGER_EXPECTED_SIZE,
                                       KSU_CUSTOM_MANAGER_EXPECTED_HASH))
                    return true;
            }
        }
    }
#endif
"""
    body = body.replace("return false;", custom_check + "\n    return false;", 1)
    source = source[:match.start(2)] + body + source[match.end(2):]

    fallback_source = kernel_dir / "extension/dynamic_sig_fallback.c"
    tracker_source = kernel_dir / "manager/throne_tracker.c"
    if not fallback_source.is_file() or not tracker_source.is_file():
        fail("Custom package discovery requires SukiSU signature fallback support")
    tracker = tracker_source.read_text(encoding="utf-8")
    if "ksu_sig_fallback_run(&uid_list)" not in tracker:
        fail("This SukiSU ref cannot discover the custom package by its signing identity")

    manager_config.write_text(config_text, encoding="utf-8")
    signature_source.write_text(source, encoding="utf-8")
    print(
        f"Manager identities configured: official={official_package} "
        f"(SHA256={official_hash}), custom={custom_package} (SHA256={custom_hash})"
    )


if __name__ == "__main__":
    main()
