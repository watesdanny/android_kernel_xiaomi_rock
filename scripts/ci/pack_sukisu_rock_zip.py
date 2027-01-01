#!/usr/bin/env python3
import argparse
import gzip
import hashlib
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path, PurePosixPath
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


def fail(message):
    raise SystemExit(f"error: {message}")


def run(*args, quiet=False):
    result = subprocess.run(args, text=True, capture_output=True)
    if result.stdout and not quiet:
        print(result.stdout, end="")
    if result.stderr:
        print(result.stderr, end="", file=sys.stderr)
    if result.returncode:
        fail(f"command failed ({result.returncode}): {' '.join(map(str, args))}")
    return result.stdout


def normalized_module_name(name):
    return name.removesuffix(".ko").replace("-", "_")


def load_list(path):
    return [line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def extract_module_archive(archive_path, destination):
    modules = {}
    destination.mkdir(parents=True)
    with tarfile.open(archive_path, "r:gz") as archive:
        for member in archive:
            path = PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts:
                fail(f"unsafe path in kernel distribution: {member.name}")
            if not member.isfile() or not member.name.endswith(".ko"):
                continue
            name = path.name
            key = normalized_module_name(name)
            if key in modules:
                fail(f"ambiguous module name in kernel distribution: {name}")
            source = archive.extractfile(member)
            if source is None:
                fail(f"could not read module from kernel distribution: {member.name}")
            module = destination / name
            module.write_bytes(source.read())
            module.chmod(0o644)
            modules[key] = module
    if not modules:
        fail("kernel distribution contains no .ko files")
    return modules


def copy_build_module(index, module_name, destination):
    entry = index.get(normalized_module_name(module_name))
    if entry is None:
        fail(f"build output does not contain required module: {module_name}")
    data = entry.read_bytes()
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(data)
    if destination.name != entry.name:
        fail(f"module filename mismatch for {module_name}: expected {destination.name}, got {entry.name}")
    return hashlib.sha256(data).hexdigest()


def run_depmod(partition_name, module_dir, module_files, build_root, release, work_dir):
    root = work_dir / f"depmod-{partition_name}"
    version_dir = root / "lib/modules" / release
    version_dir.mkdir(parents=True)
    for module in module_files:
        shutil.copy2(module, version_dir / module.name)
    for filename in ("modules.builtin", "modules.builtin.modinfo"):
        source = build_root / filename
        if source.is_file():
            shutil.copy2(source, version_dir / filename)
    (version_dir / "modules.order").write_text(
        "".join(f"{module.name}\n" for module in sorted(module_files, key=lambda path: path.name)),
        encoding="utf-8",
    )
    system_map = build_root / "System.map"
    if not system_map.is_file():
        fail(f"build distribution is missing {system_map.name}")
    run("depmod", "-b", str(root), "-F", str(system_map), release)

    filenames = (
        "modules.alias",
        "modules.dep",
        "modules.devname",
        "modules.softdep",
        "modules.symbols",
    )
    for filename in filenames:
        source = version_dir / filename
        if not source.is_file():
            fail(f"depmod did not generate {partition_name}/{filename}")
        shutil.copy2(source, module_dir / filename)

    present = {module.name for module in module_files}
    lines = (module_dir / "modules.dep").read_text(encoding="utf-8").splitlines()
    if len(lines) != len(present):
        fail(f"depmod generated {len(lines)} dependency entries for {len(present)} {partition_name} modules")
    for line in lines:
        module, dependencies = line.split(":", 1)
        if Path(module).name not in present:
            fail(f"unexpected module in {partition_name}/modules.dep: {module}")
        missing = [Path(item).name for item in dependencies.split() if Path(item).name not in present]
        if missing:
            fail(f"{partition_name}/modules.dep has dependencies outside its module set: "
                 f"{module}: {', '.join(missing)}")


def order_modules_load(partition_name, module_dir, module_files, load_entries, other_load, builtin_names):
    module_index = {}
    for module in module_files:
        key = normalized_module_name(module.name)
        if key in module_index:
            fail(f"ambiguous {partition_name} module name: {module.name}")
        module_index[key] = module
    requested = []
    for name in load_entries:
        if not (module_dir / name).is_file():
            fail(f"{partition_name} modules.load references missing file: {name}")
        requested.append(name)

    ordered = []
    loaded = set()
    visiting = set()
    requested_names = {normalized_module_name(name) for name in requested}

    def append_with_dependencies(filename):
        name = normalized_module_name(filename)
        if name in loaded or name in other_load or name in builtin_names:
            return
        if name in visiting:
            fail(f"dependency cycle in {partition_name} modules.load at {filename}")
        module = module_index.get(name)
        if module is None:
            fail(f"{partition_name} dependency is missing from module files: {filename}")
        visiting.add(name)
        dependencies = subprocess.check_output(
            ["modinfo", "-F", "depends", str(module)],
            text=True,
        ).strip()
        for dependency in filter(None, dependencies.split(",")):
            dependency_name = normalized_module_name(dependency)
            if dependency_name in other_load or dependency_name in builtin_names:
                continue
            dependency_module = module_index.get(dependency_name)
            if dependency_module is not None:
                append_with_dependencies(dependency_module.name)
            elif dependency_name in requested_names:
                fail(f"{partition_name} dependency {dependency} has no module payload")
        visiting.remove(name)
        loaded.add(name)
        ordered.append(module.name)

    for filename in requested:
        append_with_dependencies(filename)

    added = [name for name in ordered if normalized_module_name(name) not in requested_names]
    (module_dir / "modules.load").write_text("".join(f"{name}\n" for name in ordered), encoding="utf-8")
    if added:
        print(f"Added dependencies to {partition_name}/modules.load in load order: " + ", ".join(added))
    return ordered


def rebuild_vendor_dlkm(build_out, package_dir, work_dir):
    package_modules = package_dir / "vendor_boot_modules"
    image_path = package_dir / "vendor_dlkm.img"
    dist_archive = build_out / "rock-sukisu-dist.tar.gz"
    image_gz = build_out / "Image.gz"
    if not image_path.is_file() or not dist_archive.is_file() or not image_gz.is_file():
        fail("required build output or flash-package input is missing")

    for command in ("depmod", "dump.erofs", "fsck.erofs", "mkfs.erofs", "modinfo"):
        if shutil.which(command) is None:
            fail(f"required command not found: {command}")

    with gzip.open(image_gz, "rb") as image:
        match = re.search(rb"Linux version ([^\s\x00]+)", image.read())
    if match is None:
        fail("could not determine kernel release from Image.gz")
    release = match.group(1).decode("ascii")

    build_root = work_dir / "build-dist"
    build_root.mkdir()
    with tarfile.open(dist_archive, "r:gz") as archive:
        for filename in ("System.map", "modules.builtin", "modules.builtin.modinfo"):
            members = [member for member in archive.getmembers()
                       if PurePosixPath(member.name).name == filename]
            if len(members) != 1 or not members[0].isfile():
                fail(f"expected one regular {filename} in rock-sukisu-dist.tar.gz")
            source = archive.extractfile(members[0])
            if source is None:
                fail(f"could not read {filename} from rock-sukisu-dist.tar.gz")
            (build_root / filename).write_bytes(source.read())
    dist_modules = extract_module_archive(dist_archive, work_dir / "build-modules")

    dlkm_root = work_dir / "vendor-dlkm-root"
    dlkm_root.mkdir()
    run(
        "fsck.erofs",
        f"--extract={dlkm_root}",
        "--preserve-perms",
        "--no-preserve-owner",
        str(image_path),
        quiet=True,
    )
    dlkm_module_dir = dlkm_root / "lib/modules"
    if not dlkm_module_dir.is_dir():
        fail("vendor_dlkm image has no lib/modules directory")
    vendor_boot_files = sorted(package_modules.glob("*.ko"))
    dlkm_files = sorted(dlkm_module_dir.glob("*.ko"))
    if not vendor_boot_files or not dlkm_files:
        fail("flash package has an empty vendor_boot or vendor_dlkm module set")

    updated_modules = set()
    added_dependency_modules = set()
    for module in dlkm_files:
        copy_build_module(dist_modules, module.name, module)
        updated_modules.add(module.name)

    boot_names = {normalized_module_name(module.name) for module in vendor_boot_files}
    dlkm_names = {normalized_module_name(module.name) for module in dlkm_files}
    builtin_names = {
        normalized_module_name(Path(line.strip()).name)
        for line in (build_root / "modules.builtin").read_text(encoding="utf-8").splitlines()
        if line.strip().endswith(".ko")
    }

    while True:
        missing_dependencies = set()
        for module in vendor_boot_files + dlkm_files:
            result = subprocess.run(
                ["modinfo", "-F", "depends", str(module)],
                text=True,
                capture_output=True,
            )
            if result.returncode:
                fail(f"modinfo failed for {module.name}: {result.stderr.strip()}")
            for dependency in filter(None, result.stdout.strip().split(",")):
                name = normalized_module_name(dependency)
                if name not in boot_names | dlkm_names | builtin_names:
                    missing_dependencies.add(name)
        if not missing_dependencies:
            break
        added = []
        for name in sorted(missing_dependencies):
            entry = dist_modules.get(name)
            if entry is None:
                fail(f"module dependency is absent from both package and build output: {name}")
            destination = dlkm_module_dir / entry.name
            if destination.exists():
                fail(f"module dependency has a conflicting package filename: {entry.name}")
            copy_build_module(dist_modules, entry.name, destination)
            updated_modules.add(entry.name)
            added_dependency_modules.add(entry.name)
            dlkm_files.append(destination)
            dlkm_names.add(name)
            added.append(entry.name)
        print("Added build modules required by dependencies to vendor_dlkm: " + ", ".join(added))

    boot_load = load_list(package_modules / "modules.load")
    dlkm_load = load_list(dlkm_module_dir / "modules.load")
    boot_load_names = {normalized_module_name(name) for name in boot_load}
    overlap = boot_load_names & {normalized_module_name(name) for name in dlkm_load}
    if overlap:
        dlkm_load = [name for name in dlkm_load if normalized_module_name(name) not in overlap]
        (dlkm_module_dir / "modules.load").write_text(
            "".join(f"{name}\n" for name in dlkm_load),
            encoding="utf-8",
        )
        print("Keeping overlapping modules in vendor_boot load order: " + ", ".join(sorted(overlap)))
    dlkm_load_names = {normalized_module_name(name) for name in dlkm_load}
    for name in sorted(added_dependency_modules):
        module_name = normalized_module_name(name)
        if module_name not in boot_load_names and module_name not in dlkm_load_names:
            dlkm_load.append(name)
            dlkm_load_names.add(module_name)
    boot_load = order_modules_load(
        "vendor_boot",
        package_modules,
        vendor_boot_files,
        boot_load,
        dlkm_load_names,
        builtin_names,
    )
    boot_load_names = {normalized_module_name(name) for name in boot_load}
    dlkm_load = order_modules_load(
        "vendor_dlkm",
        dlkm_module_dir,
        dlkm_files,
        dlkm_load,
        boot_load_names,
        builtin_names,
    )
    dlkm_load_names = {normalized_module_name(name) for name in dlkm_load}

    for module in vendor_boot_files + dlkm_files:
        vermagic = subprocess.check_output(
            ["modinfo", "-F", "vermagic", str(module)],
            text=True,
        ).split()
        if not vermagic or vermagic[0] != release:
            fail(f"{module.name} vermagic does not match Image.gz release {release}")

    partitions = (
        *((module, "vendor_boot", vendor_boot_files, dlkm_files, dlkm_load_names)
          for module in vendor_boot_files),
        *((module, "vendor_dlkm", dlkm_files, vendor_boot_files, boot_load_names)
          for module in dlkm_files),
    )
    for module, partition, local_files, other_files, other_load in partitions:
        local_names = {normalized_module_name(item.name) for item in local_files}
        other_names = {normalized_module_name(item.name) for item in other_files}
        dependencies = subprocess.check_output(
            ["modinfo", "-F", "depends", str(module)],
            text=True,
        ).strip()
        for dependency in filter(None, dependencies.split(",")):
            name = normalized_module_name(dependency)
            if name in other_names and name not in local_names and name not in other_load and name not in builtin_names:
                fail(f"{partition} module {module.name} depends on an unloaded module in the other partition: "
                     f"{dependency}")
            if (partition == "vendor_boot" and name in other_names and name not in local_names
                    and name in other_load and name not in builtin_names):
                fail(f"vendor_boot module {module.name} depends on later-loaded vendor_dlkm module: "
                     f"{dependency}")

    run_depmod("vendor_boot", package_modules, vendor_boot_files, build_root, release, work_dir)
    run_depmod("vendor_dlkm", dlkm_module_dir, dlkm_files, build_root, release, work_dir)

    superblock = run("dump.erofs", "-s", str(image_path))
    uuid_match = re.search(r"Filesystem UUID:\s+([0-9a-fA-F-]+)", superblock)
    if uuid_match is None:
        fail("could not read UUID from base vendor_dlkm image")
    uuid = uuid_match.group(1)
    if "lz4" not in superblock:
        fail("base vendor_dlkm image does not use lz4 compression")

    contexts = work_dir / "vendor_dlkm.file_contexts"
    contexts.write_text("/vendor_dlkm(/.*)? u:object_r:vendor_file:s0\n", encoding="utf-8")
    rebuilt_image = work_dir / "vendor_dlkm.rebuilt.img"
    run(
        "mkfs.erofs",
        "-z", "lz4",
        "-C", "262144",
        "-T", "0",
        "-U", uuid,
        "--mount-point=/vendor_dlkm",
        f"--file-contexts={contexts}",
        "--all-root",
        str(rebuilt_image),
        str(dlkm_root),
    )
    shutil.move(rebuilt_image, image_path)
    run("fsck.erofs", str(image_path))
    rebuilt_superblock = run("dump.erofs", "-s", str(image_path))
    if uuid not in rebuilt_superblock or "lz4" not in rebuilt_superblock or "big_pcluster" not in rebuilt_superblock:
        fail("rebuilt vendor_dlkm image did not preserve UUID, lz4, or big_pcluster")
    if b"u:object_r:vendor_file:s0" not in image_path.read_bytes():
        fail("rebuilt vendor_dlkm image is missing the vendor_file SELinux context")

    verify_root = work_dir / "verify-vendor-dlkm"
    verify_root.mkdir()
    run(
        "fsck.erofs",
        f"--extract={verify_root}",
        "--preserve-perms",
        "--no-preserve-owner",
        str(image_path),
        quiet=True,
    )
    verify_modules = verify_root / "lib/modules"
    if len(list(verify_modules.glob("*.ko"))) != len(dlkm_files):
        fail("rebuilt vendor_dlkm image has an unexpected .ko file count")
    for module in dlkm_files:
        rebuilt_module = verify_modules / module.name
        if not rebuilt_module.is_file():
            fail(f"rebuilt vendor_dlkm is missing {module.name}")
        if hashlib.sha256(rebuilt_module.read_bytes()).digest() != hashlib.sha256(module.read_bytes()).digest():
            fail(f"rebuilt vendor_dlkm changed module payload: {module.name}")
    paths = ["/"] + ["/" + path.relative_to(dlkm_root).as_posix() for path in dlkm_root.rglob("*")]
    for path in paths:
        details = run("dump.erofs", f"--path={path}", str(image_path), quiet=True)
        xattr_match = re.search(r"Xattr size:\s*(\d+)", details)
        if xattr_match is None or int(xattr_match.group(1)) == 0:
            fail(f"vendor_dlkm SELinux xattrs are missing: {path}")
    print(
        f"Rebuilt vendor_dlkm: {len(dlkm_files)} modules "
        f"({len(updated_modules)} refreshed/added), release {release}, UUID {uuid}"
    )


def extract_base_zip(base_zip, package_dir):
    required = {
        "anykernel.sh",
        "Image.gz",
        "vendor_boot_dtb",
        "vendor_dlkm.img",
        "vendor_boot_modules/modules.load",
    }
    with ZipFile(base_zip) as archive:
        files = {}
        directories = []
        for info in archive.infolist():
            name = info.filename
            path = PurePosixPath(name)
            if "\\" in name or path.is_absolute() or ".." in path.parts:
                fail(f"unsafe path in fixed flash ZIP: {name}")
            if name in files or name in directories:
                fail(f"duplicate path in fixed flash ZIP: {name}")
            mode = info.external_attr >> 16
            if stat.S_ISLNK(mode):
                fail(f"symlinks are not supported in fixed flash ZIP: {name}")
            if info.is_dir():
                directories.append(name)
            else:
                files[name] = info
        missing = sorted(required - files.keys())
        if missing:
            fail("fixed flash ZIP is missing required files: " + ", ".join(missing))

        if "SHA256SUMS.txt" in files:
            try:
                manifest = archive.read("SHA256SUMS.txt").decode("utf-8")
            except UnicodeDecodeError as error:
                fail(f"invalid checksum manifest in fixed flash ZIP: {error}")
            checksums = {}
            for line in manifest.splitlines():
                match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
                if not match:
                    fail(f"invalid checksum line in fixed flash ZIP: {line}")
                expected, name = match.groups()
                name = name.removeprefix("./")
                if name in checksums:
                    fail(f"duplicate checksum entry in fixed flash ZIP: {name}")
                checksums[name] = expected
            unlisted = sorted(set(files) - {"SHA256SUMS.txt"} - checksums.keys())
            if unlisted:
                fail("files are not checksummed in fixed flash ZIP: " + ", ".join(unlisted))
            for name, expected in checksums.items():
                if name not in files:
                    fail(f"checksum entry references missing file: {name}")
                actual = hashlib.sha256(archive.read(files[name])).hexdigest()
                if actual != expected:
                    fail(f"checksum mismatch in fixed flash ZIP: {name}")

        for name in directories:
            (package_dir / PurePosixPath(name)).mkdir(parents=True, exist_ok=True)
        for name, info in files.items():
            target = package_dir / PurePosixPath(name)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.read(info))
            target.chmod((info.external_attr >> 16) & 0o777 or 0o644)

    if not any((package_dir / "vendor_boot_modules").glob("*.ko")):
        fail("fixed flash ZIP has no vendor_boot module payloads")


def replace_vendor_boot_modules(build_out, package_dir, work_dir):
    module_archive = build_out / "modules_staging_dir.tar.gz"
    vendor_boot = package_dir / "vendor_boot_modules"
    wanted = sorted(path.name for path in vendor_boot.glob("*.ko"))
    if not wanted:
        fail("flash template vendor_boot_modules contains no .ko files")
    matches = {name: [] for name in wanted}
    with tarfile.open(module_archive, "r:gz") as archive:
        for member in archive:
            path = PurePosixPath(member.name)
            if path.is_absolute() or ".." in path.parts:
                fail(f"unsafe path in module archive: {member.name}")
            if path.name in matches and member.isfile():
                matches[path.name].append(member)
    missing = [name for name, entries in matches.items() if not entries]
    ambiguous = [name for name, entries in matches.items() if len(entries) > 1]
    if missing or ambiguous:
        if missing:
            print("Build output is missing vendor_boot modules: " + ", ".join(missing), file=sys.stderr)
        if ambiguous:
            print("Build output has ambiguous module names: " + ", ".join(ambiguous), file=sys.stderr)
        fail("vendor_boot module archive does not have a one-to-one name match")
    with tarfile.open(module_archive, "r:gz") as archive:
        for name, entries in matches.items():
            source = archive.extractfile(entries[0])
            if source is None:
                fail(f"could not read build module: {name}")
            data = source.read()
            (work_dir / name).write_bytes(data)
            (vendor_boot / name).write_bytes(data)


def write_package_info(build_out, package_dir, base_zip):
    build_info = build_out / "build-info.txt"
    metadata = {}
    if build_info.is_file():
        for line in build_info.read_text(encoding="utf-8").splitlines():
            key, separator, value = line.partition(": ")
            if separator:
                metadata[key] = value
    implementation = metadata.get("Root implementation", "sukisu")
    if implementation not in ("sukisu", "finasu"):
        fail(f"unsupported root implementation in build-info.txt: {implementation}")
    display_name = "FinaSU" if implementation == "finasu" else "SukiSU"
    extra = (
        "The KPatch-Next module is included and is installed by the AnyKernel script "
        "when KSUD is available.\n"
        if implementation == "finasu" and metadata.get("KPM enabled") == "true"
        else ""
    )
    install = f"""Rock {display_name} KPM SUSFS kernel package
Kernel: 6.12.123-UndergroundKernel
Target: POCO M5 / Redmi 11 Prime 4G, device codename rock, MT6789.

The installer checks for the exact device codename rock. It flashes boot,
vendor_boot, and vendor_dlkm by default. Flash all three together; skipping a
vendor partition can leave incompatible modules installed. Back up these
partitions and keep matching recovery/firmware available before installation.
Do not use this package on stone or any other device.

{extra}
Image.gz and vendor_boot modules come from the current build artifact.
vendor_dlkm modules are refreshed from the complete kernel distribution;
required dependency modules are included and depmod metadata is regenerated.
The EROFS image is rebuilt with vendor_file SELinux labels.

This generated package has not been boot-tested. The earlier tested ZIP kept
reference vendor_dlkm payloads; its device test does not validate this package.
See BUILD-INFO.txt for the exact build and packaging provenance.
"""
    (package_dir / "INSTALL.txt").write_text(install, encoding="utf-8")
    if build_info.is_file():
        lines = [
            f"Base flash ZIP: {base_zip.name}",
            f"Base flash ZIP SHA256: {hashlib.sha256(base_zip.read_bytes()).hexdigest()}",
            "Current kernel build:",
            build_info.read_text(encoding="utf-8").rstrip(),
            "",
            "Flash package inputs:",
            "- Installer, vendor_boot DTB, and the tested module partition split are from the fixed base ZIP.",
            "- Image.gz, matching vendor_boot modules, and matching vendor_dlkm modules are replaced with outputs from this build.",
            "- Duplicate load entries stay in vendor_boot; required dependencies are ordered before dependents.",
            "- depmod metadata is regenerated for both module partitions.",
            "- vendor_dlkm is rebuilt with vendor_file SELinux labels, the original UUID, lz4, and big_pcluster.",
            "- New kernel and module payloads require device testing; this package has not been boot-verified.",
        ]
        (package_dir / "BUILD-INFO.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")


def add_finasu_kpn_payload(build_out, package_dir):
    build_info = build_out / "build-info.txt"
    if not build_info.is_file():
        return
    metadata = {}
    for line in build_info.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition(": ")
        if separator:
            metadata[key] = value
    if metadata.get("Root implementation") != "finasu" or metadata.get("KPM enabled") != "true":
        return

    source = build_out / "kpn.zip"
    if not source.is_file() or source.stat().st_size == 0:
        fail("FinaSU KPM build is missing kpn.zip")
    expected = metadata.get("KPM module SHA256", "")
    actual = hashlib.sha256(source.read_bytes()).hexdigest()
    if not re.fullmatch(r"[0-9a-f]{64}", expected) or actual != expected:
        fail("FinaSU KPM module checksum does not match build-info.txt")
    shutil.copy2(source, package_dir / "kpn.zip")

    installer = package_dir / "anykernel.sh"
    if not installer.is_file():
        fail("fixed flash ZIP is missing anykernel.sh required for KPN installation")
    text = installer.read_text(encoding="utf-8")
    marker = 'ui_print "- Done!";'
    if text.count(marker) != 1 or "KPatch-Next module" in text:
        fail("cannot safely add the FinaSU KPN installation step to anykernel.sh")
    snippet = """if [ -f "$AKHOME/kpn.zip" ]; then
  if [ -f /data/adb/ksud ]; then
    ui_print "- Installing KPatch-Next module...";
    if /data/adb/ksud module install "$AKHOME/kpn.zip"; then
      ui_print "- KPatch-Next module installed.";
    else
      ui_print "! KPatch-Next module installation failed; install kpn.zip manually.";
    fi
  else
    ui_print "! KSUD not found; install kpn.zip manually.";
  fi
fi

"""
    installer.write_text(text.replace(marker, snippet + marker), encoding="utf-8")


def create_checksums(package_dir):
    manifest = package_dir / "SHA256SUMS.txt"
    files = sorted(path for path in package_dir.rglob("*") if path.is_file() and path != manifest)
    manifest.write_text(
        "".join(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.relative_to(package_dir).as_posix()}\n"
                for path in files),
        encoding="utf-8",
    )


def create_zip(package_dir, output_zip):
    with ZipFile(output_zip, "w", compression=ZIP_DEFLATED, compresslevel=9) as archive:
        for path in sorted(package_dir.rglob("*")):
            if not path.is_file():
                continue
            relative = path.relative_to(package_dir).as_posix()
            info = ZipInfo(relative)
            info.compress_type = ZIP_DEFLATED
            info.external_attr = (stat.S_IFREG | stat.S_IMODE(path.stat().st_mode)) << 16
            info.create_system = 3
            archive.writestr(info, path.read_bytes(), compress_type=ZIP_DEFLATED, compresslevel=9)
    with ZipFile(output_zip) as archive:
        bad = archive.testzip()
        if bad:
            fail(f"ZIP CRC validation failed for {bad}")
        manifest = archive.read("SHA256SUMS.txt").decode("utf-8")
        for line in manifest.splitlines():
            expected, name = line.split("  ", 1)
            name = name.removeprefix("./")
            try:
                actual = hashlib.sha256(archive.read(name)).hexdigest()
            except KeyError as error:
                fail(f"archive is missing checksummed file: {name}")
            if actual != expected:
                fail(f"checksum mismatch in archive: {name}")


def main():
    parser = argparse.ArgumentParser(
        description="Build a flashable Rock kernel ZIP from a kernel build and a fixed AnyKernel ZIP."
    )
    parser.add_argument("build_out", type=Path, help="directory with Image.gz and build archives")
    parser.add_argument("fixed_flash_zip", type=Path, help="known-good flashable ZIP used as the base")
    parser.add_argument("output_zip", type=Path, help="new output ZIP path (must not already exist)")
    args = parser.parse_args()

    build_out = args.build_out.resolve(strict=True)
    base_zip = args.fixed_flash_zip.resolve(strict=True)
    if not build_out.is_dir() or not base_zip.is_file():
        fail("build output must be a directory and fixed flash package must be a file")
    output_parent = args.output_zip.parent.resolve(strict=True) if args.output_zip.parent.exists() else args.output_zip.parent.resolve()
    output_zip = output_parent / args.output_zip.name
    if output_zip.exists():
        fail(f"refusing to overwrite: {output_zip}")
    if output_zip == base_zip:
        fail("output ZIP must not overwrite the fixed flash ZIP")
    if output_zip.is_relative_to(build_out):
        fail("output ZIP must be outside BUILD_OUT")
    for name in ("Image.gz", "modules_staging_dir.tar.gz", "rock-sukisu-dist.tar.gz"):
        if not (build_out / name).is_file() or (build_out / name).stat().st_size == 0:
            fail(f"required build output is missing or empty: {build_out / name}")

    required_commands = ("depmod", "dump.erofs", "fsck.erofs", "mkfs.erofs", "modinfo")
    for command in required_commands:
        if shutil.which(command) is None:
            fail(f"required command not found: {command}")
    output_parent.mkdir(parents=True, exist_ok=True)
    work_dir = Path(tempfile.mkdtemp(prefix=".rock-flash-package.", dir=output_parent))
    temp_zip = output_parent / f".{output_zip.name}.tmp.{os.getpid()}"
    try:
        package_dir = work_dir / "package"
        package_dir.mkdir()
        extract_base_zip(base_zip, package_dir)
        shutil.copy2(build_out / "Image.gz", package_dir / "Image.gz")
        add_finasu_kpn_payload(build_out, package_dir)
        replace_vendor_boot_modules(build_out, package_dir, work_dir)
        rebuild_vendor_dlkm(build_out, package_dir, work_dir)
        write_package_info(build_out, package_dir, base_zip)
        create_checksums(package_dir)
        create_zip(package_dir, temp_zip)
        os.replace(temp_zip, output_zip)
    finally:
        if temp_zip.exists():
            temp_zip.unlink()
        shutil.rmtree(work_dir)

    digest = hashlib.sha256(output_zip.read_bytes()).hexdigest()
    print(f"Created flashable ZIP: {output_zip}")
    print(f"Base: {base_zip}")
    print(f"SHA256: {digest}")


if __name__ == "__main__":
    main()
