"""Generate and check the approved configuration in public packages."""

import argparse
import hashlib
import os
from pathlib import Path, PurePosixPath
import re
import stat
import tarfile
import zipfile


# SHA-256 of the two canonical dotenv assignments from the published v0.2.9
# Android ARM64 APK. Only that intentionally public pair is approved for native apps.
ANDROID_CONFIG_SHA256 = "a81f2c402b843177d88c313a6ac6ce863bd05016cd5c0a92911f88e7639ef8a9"
ANDROID_CONFIG_PATH = "assets/flutter_assets/.env"


def public_config():
    client_id = os.environ.get("WEBEXLITE_PUBLIC_CLIENT_ID", "")
    if not re.fullmatch(r"[A-Za-z0-9_-]*", client_id):
        raise ValueError("Invalid public client ID")
    return f"CLIENT_ID={client_id}\nCLIENT_SECRET=\n".encode("ascii")


def require_approved_android_config(contents):
    if hashlib.sha256(contents).hexdigest() != ANDROID_CONFIG_SHA256:
        raise ValueError("Android OAuth pair does not match the approved release")


def android_config(source):
    values = {}
    for line in source.splitlines():
        name, separator, value = line.partition("=")
        name = name.strip()
        if not separator or name not in ("CLIENT_ID", "CLIENT_SECRET"):
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] in ("'", '"') and value[-1] == value[0]:
            value = value[1:-1]
        if name in values or not re.fullmatch(r"[A-Za-z0-9_-]+", value):
            raise ValueError("Invalid Android OAuth input")
        values[name] = value
    if len(values) != 2:
        raise ValueError("Missing Android OAuth input")
    contents = (
        f"CLIENT_ID={values['CLIENT_ID']}\nCLIENT_SECRET={values['CLIENT_SECRET']}\n"
    ).encode("ascii")
    require_approved_android_config(contents)
    return contents


def is_config(name):
    path = PurePosixPath(name)
    filename = path.name.lower()
    if filename == ".env" and path.parent.name in ("assets", "flutter_assets"):
        return True
    if (filename == ".env" or filename.startswith(".env.") or
            filename == "key.properties" or
            filename.endswith((".keystore", ".jks", ".p12", ".pfx", ".key", ".pem"))):
        raise ValueError("Unexpected configuration or key material in package")
    return False


def audit(path, expected, *, android=False, native=False):
    configs = []
    if android and (path.suffix.lower() != ".apk" or not path.is_file()):
        raise ValueError("Expected an Android APK")
    if native and (not path.is_file() or
                   not (path.suffix.lower() == ".zip" or path.name.endswith(".tar.gz"))):
        raise ValueError("Expected a native desktop archive")
    if path.is_dir():
        for entry in path.rglob("*"):
            if is_config(entry.relative_to(path).as_posix()):
                if entry.is_symlink() or not entry.is_file():
                    raise ValueError("Packaged configuration is not a regular file")
                configs.append(entry.read_bytes())
    elif path.suffix.lower() in (".apk", ".zip"):
        with zipfile.ZipFile(path) as archive:
            for entry in archive.infolist():
                if is_config(entry.filename):
                    mode = stat.S_IFMT(entry.external_attr >> 16)
                    if entry.is_dir() or mode not in (0, stat.S_IFREG):
                        raise ValueError("Packaged configuration is not a regular file")
                    if android and entry.filename != ANDROID_CONFIG_PATH:
                        raise ValueError("Unexpected Android configuration path")
                    configs.append(archive.read(entry))
    elif path.name.endswith(".tar.gz"):
        with tarfile.open(path, "r:gz") as archive:
            for entry in archive:
                if is_config(entry.name):
                    if not entry.isfile():
                        raise ValueError("Packaged configuration is not a regular file")
                    with archive.extractfile(entry) as stream:
                        configs.append(stream.read())
    else:
        raise ValueError("Unsupported public package format")
    if android or native:
        if len(configs) != 1:
            raise ValueError("Expected exactly one approved public configuration")
        require_approved_android_config(configs[0])
    elif configs != [expected]:
        raise ValueError("Expected exactly one approved public configuration")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("require-signin")
    commands.add_parser("write").add_argument("path", type=Path)
    commands.add_parser("audit").add_argument("paths", type=Path, nargs="+")
    commands.add_parser("write-pinned-web").add_argument("path", type=Path)
    commands.add_parser("write-android").add_argument("path", type=Path)
    commands.add_parser("audit-android").add_argument("paths", type=Path, nargs="+")
    commands.add_parser("audit-native").add_argument("paths", type=Path, nargs="+")
    args = parser.parse_args()
    try:
        if args.command == "require-signin":
            raise ValueError("Public publication is blocked pending credential-free sign-in and refresh.")
        if args.command == "write-android":
            args.path.write_bytes(android_config(os.environ.get("APP_ENV", "")))
        elif args.command == "write-pinned-web":
            native_config = android_config(os.environ.get("APP_ENV", ""))
            client_id = native_config.splitlines()[0]
            args.path.write_bytes(client_id + b"\nCLIENT_SECRET=\n")
        elif args.command == "write":
            args.path.write_bytes(public_config())
        else:
            android = args.command == "audit-android"
            native = args.command == "audit-native"
            expected = None if android or native else public_config()
            for path in args.paths:
                audit(path, expected, android=android, native=native)
    except ValueError as error:
        parser.exit(1, f"{error}\n")
    except (OSError, tarfile.TarError, zipfile.BadZipFile):
        parser.exit(1, "Cannot read or write public build configuration\n")


if __name__ == "__main__":
    main()
