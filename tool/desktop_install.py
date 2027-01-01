#!/usr/bin/env python3
"""Per-user foreground bundle installer for the optional desktop distribution."""

import argparse
import contextlib
import os
import plistlib
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import uuid

MARKER = "webexlite-managed-foreground-v1\n"
ALERT_ENROLLMENT = "linux-message-alerts-v1\n"
ALERT_UNITS = ("webexlite-message-alert.timer", "webexlite-message-alert.service")
GENERATION = re.compile(r"[0-9a-f]{32}")


def _is_link(path):
    info = path.lstat()
    return stat.S_ISLNK(info.st_mode) or bool(
        getattr(info, "st_file_attributes", 0)
        & getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)
    )


def _require_kind(path, directory=False):
    if _is_link(path) or not (path.is_dir() if directory else path.is_file()):
        raise ValueError(f"Unexpected path type: {path}")


def _open_install(root, create=False):
    if create:
        root.parent.mkdir(parents=True, exist_ok=True)
        try:
            root.mkdir(mode=0o700)
        except FileExistsError:
            pass
        else:
            (root / ".owner").write_text(MARKER, encoding="ascii")
            (root / "bundles").mkdir(mode=0o700)
            (root / ".lock").write_bytes(b"0")
    _require_kind(root, directory=True)
    for name in (".owner", ".lock"):
        _require_kind(root / name)
    if (root / ".owner").read_text(encoding="ascii") != MARKER:
        raise ValueError("Install directory is owned by another program or version")
    _require_kind(root / "bundles", directory=True)


@contextlib.contextmanager
def _locked(root):
    with (root / ".lock").open("r+b") as lock:
        if os.name == "nt":
            import msvcrt

            msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl

            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def _program(platform):
    return "webexlite.exe" if platform == "win32" else "webexlite"


def _copy_bundle(source, target):
    _require_kind(source, directory=True)
    target.mkdir(mode=0o700)
    for entry in source.iterdir():
        destination = target / entry.name
        if entry.is_dir():
            _copy_bundle(entry, destination)
        else:
            _require_kind(entry)
            shutil.copyfile(entry, destination)
            if os.name != "nt":
                mode = 0o700 if entry.stat().st_mode & 0o111 else 0o600
                destination.chmod(mode)


def _validate_bundle(bundle, platform):
    _require_kind(bundle, directory=True)
    if platform == "darwin":
        app = bundle if bundle.suffix == ".app" else bundle / "WebexLite.app"
        _require_kind(app, directory=True)
        contents = app / "Contents"
        _require_kind(contents, directory=True)
        _require_kind(contents / "MacOS", directory=True)
        info = contents / "Info.plist"
        _require_kind(info)
        with info.open("rb") as raw:
            metadata = plistlib.load(raw)
        if (
            metadata.get("CFBundleIdentifier") != "dev.hafijul.webexlite"
            or metadata.get("CFBundleExecutable") != "webexlite"
        ):
            raise ValueError("The bundle is not WebexLite for macOS")
        executable = contents / "MacOS" / "webexlite"
        _require_kind(executable)
        if not os.access(executable, os.X_OK):
            raise ValueError("The macOS bundle executable is missing execute permission")
        for directory, children, files in os.walk(app):
            for name in children + files:
                entry = Path(directory) / name
                if _is_link(entry) and not entry.resolve(strict=True).is_relative_to(
                    app.resolve()
                ):
                    raise ValueError("The macOS bundle links outside itself")
        subprocess.run(
            ["/usr/bin/codesign", "--verify", "--strict", "--deep",
             "--all-architectures", str(app)],
            check=True,
        )
        return executable
    program = bundle / _program(platform)
    _require_kind(program)
    _require_kind(bundle / "data" / "flutter_assets", directory=True)
    if platform != "win32" and not os.access(program, os.X_OK):
        raise ValueError("The Linux bundle executable is missing execute permission")
    return program


def install(root, bundle, platform):
    executable = _validate_bundle(bundle, platform)
    if bundle.resolve().is_relative_to(root.resolve()) or root.resolve().is_relative_to(
        bundle.resolve()
    ):
        raise ValueError("The input bundle and install directory must be separate")
    _open_install(root, create=True)
    with _locked(root):
        if (root / "alerts").exists():
            raise ValueError("Remove the existing Linux background enrollment before upgrading")
        previous, _ = _selection(root)
        generation = uuid.uuid4().hex
        staged = root / "bundles" / generation
        try:
            if platform == "darwin":
                staged.mkdir(mode=0o700)
                subprocess.run(
                    ["/usr/bin/ditto", str(executable.parents[2]),
                     str(staged / "WebexLite.app")],
                    check=True,
                )
            else:
                _copy_bundle(bundle, staged)
            _validate_bundle(staged, platform)
            _publish_selection(root, generation, previous=previous)
        finally:
            if staged.exists() and _selected(root) != generation:
                shutil.rmtree(staged)


def _publish_selection(root, generation, previous=None):
    pending = root / (".current-" + uuid.uuid4().hex)
    try:
        with pending.open("x", encoding="ascii") as selector:
            selector.write(generation + "\n")
            if previous is not None:
                selector.write(previous + "\n")
            selector.flush()
            os.fsync(selector.fileno())
        os.replace(pending, root / "current")
    finally:
        pending.unlink(missing_ok=True)


def _selection(root):
    current = root / "current"
    try:
        _require_kind(current)
    except FileNotFoundError:
        return None, None
    entries = current.read_text(encoding="ascii").splitlines()
    if not 1 <= len(entries) <= 2 or not all(
        GENERATION.fullmatch(item) for item in entries
    ):
        raise ValueError("Invalid installed bundle selection")
    if len(entries) == 2 and entries[0] == entries[1]:
        raise ValueError("Invalid installed bundle selection")
    return entries[0], entries[1] if len(entries) == 2 else None


def _selected(root):
    return _selection(root)[0]


def rollback(root, platform):
    _open_install(root)
    with _locked(root):
        if (root / "alerts").exists():
            raise ValueError("Remove the existing Linux background enrollment before rolling back")
        _, previous = _selection(root)
        if previous is None:
            raise ValueError("No previous bundle is available")
        _validate_bundle(root / "bundles" / previous, platform)
        _publish_selection(root, previous)


def launch(root, platform):
    _open_install(root)
    with _locked(root):
        generation, previous = _selection(root)
        if generation is None:
            raise ValueError("No installed bundle is selected")
        executable = _validate_bundle(root / "bundles" / generation, platform)
        # Launch the actual binary on macOS as well so a crash is visible
        # to the launcher instead of being masked by Launch Services.
        process = subprocess.Popen([str(executable)], cwd=executable.parent)
    status = process.wait()
    if status != 0 and previous is not None:
        with _locked(root):
            # A concurrent update or rollback owns the selector now.
            if _selection(root) == (generation, previous) and not (
                root / "alerts"
            ).exists():
                _validate_bundle(root / "bundles" / previous, platform)
                _publish_selection(root, previous)
    return status


def _launch_linux_candidate(root, worker):
    _open_install(root)
    generation = _selected(root)
    if generation is None or not (root / "alerts" / "enrollment").is_file():
        return 0
    executable = _validate_bundle(root / "bundles" / generation, "linux")
    args = [str(executable)]
    if worker:
        args.append("--message-alert-worker")
    else:
        args.append("--message-alert-activation")
    os.execv(executable, args)


def _activation_files(root, desktop_launch=False):
    source = Path(__file__).resolve()
    templates = source.parent / "activation"
    if not templates.is_dir():
        templates = source.parent.parent / "linux" / "packaging"
    launcher = root / "desktop_install.py"
    if not re.fullmatch(r"[/\w. -]+", str(launcher)):
        raise ValueError("The managed launcher path contains unsupported desktop-entry characters")
    files = {launcher: source.read_bytes()}
    for extension, directory in (
        ("desktop", root.parent / "applications"),
        ("service", root.parent / "dbus-1" / "services"),
    ):
        name = f"dev.hafijul.webexlite.{extension}"
        template = templates / f"{name}.in"
        content = template.read_text(encoding="utf-8")
        mode = "launch" if desktop_launch and extension == "desktop" else "activate"
        command = f'/usr/bin/python3 "{launcher}" {mode}'
        files[root / "activation" / template.name] = template.read_bytes()
        files[directory / name] = content.replace(
            "@WEBEXLITE_MANAGED_ACTIVATION_COMMAND@", command
        ).encode("utf-8")
    return files


def _scheduler_files(root, config):
    templates = Path(__file__).resolve().parent / "activation"
    if not templates.is_dir():
        templates = Path(__file__).resolve().parent.parent / "linux" / "packaging"
    launcher = root / "desktop_install.py"
    # Systemd unit substitutions and escaping are avoided by accepting only
    # literal absolute paths in these unit templates.
    if not re.fullmatch(r"[A-Za-z0-9_./-]+", str(launcher)):
        raise ValueError("The Linux unit launcher needs a path without spaces or escapes")
    files = {}
    for name in ALERT_UNITS:
        content = (templates / name).read_text(encoding="utf-8")
        content = content.replace(
            "%h/.local/share/webexlite-managed/alerts/enrollment",
            str(root / "alerts" / "enrollment"),
        ).replace("%h/.local/share/webexlite-managed/desktop_install.py",
                  str(launcher))
        files[config / "systemd" / "user" / name] = content.encode("utf-8")
    return files


def _config_root():
    config = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    if not config.is_absolute():
        raise ValueError("The per-user configuration directory must be absolute")
    return config


def _systemctl(*args, capture_output=False):
    return subprocess.run(
        ["systemctl", "--user", *args], timeout=12, capture_output=capture_output)


def _check_linux_units(units, installed=False):
    # Detect layered user/global units and drop-ins before changing a named
    # unit. A same-named service from another installation is left untouched.
    for path in units:
        lookup = _systemctl("show", "--all", "-p", "FragmentPath", "-p", "DropInPaths",
                            path.name, capture_output=True)
        if lookup.returncode:
            raise ValueError(f"Could not query the Linux user unit {path.name}")
        fields = dict(line.split("=", 1) for line in lookup.stdout.decode().splitlines()
                      if "=" in line)
        fragment = fields.get("FragmentPath", "")
        if "DropInPaths" not in fields or fields["DropInPaths"] or (
            installed and fragment != str(path)
        ) or (not installed and fragment):
            raise ValueError(f"Linux user unit has another owner or override: {path.name}")


def _write_new(path, content, created):
    if path.parent.resolve() != path.parent:
        raise ValueError(f"Resource directory resolves through a link: {path.parent}")
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.parent.resolve() != path.parent:
        raise ValueError(f"Resource directory resolves through a link: {path.parent}")
    with path.open("xb") as file:
        created.append(path)
        file.write(content)
        file.flush()
        os.fsync(file.fileno())


def enroll_linux_background(root):
    """Stage authorized resources for the selected qualification build."""
    _open_install(root)
    with _locked(root):
        generation = _selected(root)
        if generation is None:
            raise ValueError("Install a managed Linux bundle before enrolling")
        executable = _validate_bundle(root / "bundles" / generation, "linux")
        checked = subprocess.run(
            [str(executable), "--message-alert-enrollment-check"], timeout=12,
            capture_output=True)
        if checked.returncode or checked.stdout != ALERT_ENROLLMENT.encode("ascii"):
            raise ValueError("Enrollment needs a qualified build and active graphical session")
        config = _config_root()
        units = _scheduler_files(root, config)
        copies = {root / "activation" / path.name: content
                  for path, content in units.items()}
        activation = _activation_files(root, desktop_launch=True)
        archived_launcher = root / "activation" / "launcher.py"
        files = activation | copies | units
        files[archived_launcher] = activation[root / "desktop_install.py"]
        directory = root / "alerts"
        ownership = root / "activation" / "scheduler-config"
        files[ownership] = str(config).encode("utf-8")
        for path in (*files, directory):
            if os.path.lexists(path):
                raise ValueError(f"Existing resource has another owner: {path}")
        _check_linux_units(units)
        if _systemctl("is-active", "--quiet", "graphical-session.target").returncode:
            raise ValueError("The graphical user target is inactive")
        created = []
        directory.mkdir(mode=0o700)
        try:
            for path, content in files.items():
                _write_new(path, content, created)
            # A missing authority marker prevents any queued desktop or timer
            # invocation from gaining authority until all resources are ready.
            if _systemctl("daemon-reload").returncode:
                raise ValueError("Could not load the Linux user units")
            _check_linux_units(units, installed=True)
            marker = directory / "enrollment"
            descriptor = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(descriptor, "wb") as file:
                created.append(marker)
                file.write(ALERT_ENROLLMENT.encode("ascii"))
                file.flush()
                os.fsync(file.fileno())
        except (OSError, ValueError, subprocess.SubprocessError):
            for path in reversed(created):
                path.unlink(missing_ok=True)
            directory.rmdir()
            activation = root / "activation"
            if activation.is_dir() and not any(activation.iterdir()):
                activation.rmdir()
            try:
                _systemctl("daemon-reload")
            except (OSError, subprocess.SubprocessError):
                pass  # No enrollment was published.
            raise


def disable_linux_background(root):
    _open_install(root)
    with _locked(root):
        if os.path.lexists(root / "alerts"):
            _revoke_linux(root)


def _stage_linux_activation(root):
    _open_install(root)
    with _locked(root):
        marker = root / "alerts" / "enrollment"
        _require_kind(marker)
        if marker.read_text(encoding="ascii") != "linux-message-alerts-v1\n":
            raise ValueError("Stage activation only for a qualification enrollment")
        files = _activation_files(root)
        created = []
        try:
            for path, content in files.items():
                if os.path.lexists(path):
                    _require_kind(path)
                    if path.read_bytes() != content:
                        raise ValueError(f"Existing activation file has another owner: {path}")
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("xb") as file:
                    created.append(path)
                    file.write(content)
        except (OSError, ValueError):
            for path in created:
                path.unlink(missing_ok=True)
            directory = root / "activation"
            if directory.is_dir() and not any(directory.iterdir()):
                directory.rmdir()
            raise


def _owned_linux_files(root):
    launcher = root / "desktop_install.py"
    archive = root / "activation"
    if not os.path.lexists(archive) and not os.path.lexists(launcher):
        return {}, {}
    _require_kind(archive, directory=True)
    known = {"dev.hafijul.webexlite.desktop.in", "dev.hafijul.webexlite.service.in",
             *ALERT_UNITS, "scheduler-config", "launcher.py"}
    if any(path.name not in known for path in archive.iterdir()):
        raise ValueError(f"Unrecognized activation metadata: {archive}")
    launcher_copy = archive / "launcher.py"
    if os.path.lexists(launcher_copy):
        _require_kind(launcher_copy)
        expected = {launcher: launcher_copy.read_bytes()}
    else:
        _require_kind(launcher)
        expected = {launcher: launcher.read_bytes()}
    for extension, base in (
        ("desktop", root.parent / "applications"),
        ("service", root.parent / "dbus-1" / "services"),
    ):
        name = f"dev.hafijul.webexlite.{extension}"
        template = archive / f"{name}.in"
        _require_kind(template)
        mode = "launch" if extension == "desktop" and launcher_copy.is_file() else "activate"
        expected[base / name] = template.read_bytes().replace(
            b"@WEBEXLITE_MANAGED_ACTIVATION_COMMAND@",
            f'/usr/bin/python3 "{launcher}" {mode}'.encode("utf-8"),
        )
    units = {}
    ownership = archive / "scheduler-config"
    if os.path.lexists(ownership):
        _require_kind(ownership)
        config = Path(ownership.read_text(encoding="utf-8"))
        if not config.is_absolute():
            raise ValueError("Invalid managed systemd unit directory")
        for name in ALERT_UNITS:
            saved = archive / name
            _require_kind(saved)
            units[config / "systemd" / "user" / name] = saved.read_bytes()
    return expected, units


def _check_linux_files(files):
    for path, content in files.items():
        if os.path.lexists(path):
            _require_kind(path)
            if path.parent.resolve() != path.parent or path.read_bytes() != content:
                raise ValueError(f"Managed resource changed; preserving it: {path}")


def _remove_linux_activation(root, files):
    launcher = root / "desktop_install.py"
    for path in files:
        if path != launcher:
            path.unlink(missing_ok=True)
    launcher.unlink(missing_ok=True)
    archive = root / "activation"
    if archive.is_dir():
        for name in ("dev.hafijul.webexlite.desktop.in",
                     "dev.hafijul.webexlite.service.in", *ALERT_UNITS, "scheduler-config",
                     "launcher.py"):
            (archive / name).unlink(missing_ok=True)
        archive.rmdir()


def _revoke_linux(root):
    directory = root / "alerts"
    _require_kind(directory, directory=True)
    marker = directory / "enrollment"
    revoked = directory / "revoking"
    if marker.exists():
        _require_kind(marker)
        if marker.read_text(encoding="ascii") != "linux-message-alerts-v1\n":
            raise ValueError("Unrecognized Linux background enrollment")
        os.replace(marker, revoked)
    _require_kind(revoked)
    if revoked.read_text(encoding="ascii") != "linux-message-alerts-v1\n":
        raise ValueError("Unrecognized Linux background revocation")
    generation = _selected(root)
    if generation is None:
        raise ValueError("Missing installed executable required to revoke Linux alerts")
    executable = _validate_bundle(root / "bundles" / generation, "linux")
    try:
        result = subprocess.run(
            [str(executable), "--message-alert-revoke"], timeout=15, check=False
        )
    finally:
        # Revoke protected data even if the scheduler files were replaced.
        # Stop only fragments whose contents and manager ownership still match.
        files, units = _owned_linux_files(root)
        _check_linux_files(files | units)
        present = [path for path in units if path.is_file()]
        _check_linux_units(present, installed=True)
        failed = [path.name for path in present if _systemctl("stop", path.name).returncode]
        if failed:
            raise ValueError(f"Linux alerts are fenced. Could not stop {', '.join(failed)}.")
    if result.returncode != 0:
        result = subprocess.run(
            [str(executable), "--message-alert-revoke"], timeout=15, check=False
        )
        if result.returncode != 0:
            raise ValueError(
                "Linux alerts are fenced. Retry removal to clear protected data."
            )
    _check_linux_files(files | units)
    for path in units:
        path.unlink(missing_ok=True)
    if units and _systemctl("daemon-reload").returncode:
        raise ValueError("Linux alerts are fenced. Retry reloading the user manager.")
    _remove_linux_activation(root, files)
    shutil.rmtree(directory)


def uninstall(root, platform=sys.platform):
    _open_install(root)
    with _locked(root):
        unexpected = set(entry.name for entry in root.iterdir()) - {
            ".lock", ".owner", "bundles", "current"
        }
        if platform.startswith("linux") and "alerts" in unexpected:
            _revoke_linux(root)
            unexpected.remove("alerts")
            unexpected.discard("desktop_install.py")
            if not (root / "activation").exists():
                unexpected.discard("activation")
        for entry in root.iterdir():
            if entry.name in unexpected:
                if not entry.name.startswith(".current-") or not GENERATION.fullmatch(
                    entry.name.removeprefix(".current-")
                ):
                    raise ValueError(f"Unexpected install entry: {entry.name}")
                _require_kind(entry)
        for bundle in (root / "bundles").iterdir():
            if not GENERATION.fullmatch(bundle.name):
                raise ValueError(f"Unexpected bundle entry: {bundle.name}")
            _require_kind(bundle, directory=True)
        # Foreground-only v1 installations never hold worker authority or
        # scheduler registrations. Reject any future/different owner marker.
        if _selected(root) is not None:
            (root / "current").unlink()
        for name in unexpected:
            (root / name).unlink()
        for bundle in (root / "bundles").iterdir():
            shutil.rmtree(bundle)
    # Keep the stable empty install directory and its lock to prevent a race
    # with another invocation. No app data outside this root is touched.


def default_root(platform):
    if platform == "win32":
        base = Path(os.environ["LOCALAPPDATA"])
    elif platform == "darwin":
        base = Path.home() / "Library" / "Application Support"
    else:
        base = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
    if not base.is_absolute():
        raise ValueError("The per-user data directory must be absolute")
    return base / "webexlite-managed"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    installer = commands.add_parser("install")
    installer.add_argument("bundle", type=Path)
    installer.add_argument("--enable-background", action="store_true")
    commands.add_parser("rollback", help="Restore the previous verified bundle")
    commands.add_parser("launch")
    commands.add_parser("uninstall")
    commands.add_parser("enroll-background", help="Opt in for a qualified Linux bundle")
    commands.add_parser("disable-background", help="Revoke Linux enrollment and remove its units")
    commands.add_parser("worker", help=argparse.SUPPRESS)
    commands.add_parser("activate", help=argparse.SUPPRESS)
    commands.add_parser("stage-linux-activation", help=argparse.SUPPRESS)
    options = parser.parse_args()
    platform = sys.platform
    if platform not in {"win32", "darwin"} and not platform.startswith("linux"):
        parser.error("Supported install targets are macOS, Windows and Linux")
    if options.command == "install" and options.enable_background:
        parser.error("Background polling is unavailable in this build")
    if platform == "win32":
        import ctypes

        elevated = ctypes.windll.shell32.IsUserAnAdmin()
    else:
        elevated = os.geteuid() == 0
    if elevated:
        parser.error("Run the installer as a standard user")
    try:
        root = default_root(platform)
        if options.command == "install":
            install(root, options.bundle.absolute(), platform)
        elif options.command == "rollback":
            rollback(root, platform)
        elif options.command == "launch":
            return launch(root, platform)
        elif options.command in {"worker", "activate"}:
            return (
                _launch_linux_candidate(root, options.command == "worker")
                if platform.startswith("linux") else 0
            )
        elif options.command in {"enroll-background", "disable-background"}:
            if not platform.startswith("linux"):
                parser.error("Managed background enrollment is available only on Linux")
            if options.command == "enroll-background":
                enroll_linux_background(root)
            else:
                disable_linux_background(root)
        elif options.command == "stage-linux-activation":
            if not platform.startswith("linux"):
                parser.error("Activation staging is only available on Linux")
            _stage_linux_activation(root)
        else:
            uninstall(root, platform)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f"{error}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
