"""Generate and check the credential-free configuration in public packages."""

import argparse
import os
from pathlib import Path, PurePosixPath
import re
import tarfile
import zipfile


def public_config():
    client_id = os.environ.get("WEBEXLITE_PUBLIC_CLIENT_ID", "")
    if not re.fullmatch(r"[A-Za-z0-9_-]*", client_id):
        raise ValueError("Invalid public client ID")
    return f"CLIENT_ID={client_id}\nCLIENT_SECRET=\n".encode("ascii")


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


def audit(path, expected):
    configs = []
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
    if configs != [expected]:
        raise ValueError("Expected exactly one approved public configuration")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("require-signin")
    commands.add_parser("write").add_argument("path", type=Path)
    commands.add_parser("audit").add_argument("paths", type=Path, nargs="+")
    args = parser.parse_args()
    try:
        expected = public_config()
        if args.command == "require-signin":
            raise ValueError("Public publication is blocked pending credential-free sign-in and refresh.")
        if args.command == "write":
            args.path.write_bytes(expected)
        else:
            for path in args.paths:
                audit(path, expected)
    except ValueError as error:
        parser.exit(1, f"{error}\n")
    except (OSError, tarfile.TarError, zipfile.BadZipFile):
        parser.exit(1, "Cannot read or write public build configuration\n")


if __name__ == "__main__":
    main()
