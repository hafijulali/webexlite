#!/usr/bin/env python3
"""Wrap an already-built Flutter desktop bundle with the opt-in installer."""

import argparse
import os
from pathlib import Path
import shutil
import tempfile

from desktop_install import ALERT_UNITS, _copy_bundle, _validate_bundle


def package(bundle, platform, output):
    windows = platform == "windows"
    _validate_bundle(bundle, "win32" if windows else "linux")
    suffix, archive_format = (".zip", "zip") if windows else (".tar.gz", "gztar")
    if not output.name.endswith(suffix):
        raise ValueError(f"Output must end in {suffix}")
    if output.parent.resolve().is_relative_to(bundle.resolve()):
        raise ValueError("Output must be outside the input bundle")
    with tempfile.TemporaryDirectory(dir=output.parent) as work:
        work = Path(work)
        stage = work / "payload"
        stage.mkdir()
        _copy_bundle(bundle, stage / "bundle")
        source = Path(__file__).parent
        shutil.copyfile(source / "desktop_install.py", stage / "desktop_install.py")
        shutil.copyfile(source / "desktop_install.md", stage / "README.md")
        if not windows:
            activation = stage / "activation"
            activation.mkdir()
            templates = source.parent / "linux" / "packaging"
            for item in templates.glob(
                "dev.hafijul.webexlite.*.in"
            ):
                shutil.copyfile(item, activation / item.name)
            for name in ALERT_UNITS:
                shutil.copyfile(templates / name, activation / name)
        archive = shutil.make_archive(str(work / "installer"), archive_format, stage)
        os.link(archive, output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("platform", choices=("windows", "linux"))
    parser.add_argument("bundle", type=Path)
    parser.add_argument("output", type=Path)
    options = parser.parse_args()
    try:
        package(options.bundle, options.platform, options.output)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
