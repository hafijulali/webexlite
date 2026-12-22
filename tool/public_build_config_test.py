"""Synthetic release configuration and artifact safety checks."""

import io
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from public_build_config import android_config, audit, main


class PublicBuildConfigTest(unittest.TestCase):
    public = b"CLIENT_ID=fixture-public-id\nCLIENT_SECRET=\n"
    private = b"CLIENT_ID=fixture-public-id\nCLIENT_SECRET=synthetic-private-marker\n"

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def run_command(self, *args, **variables):
        script = Path(__file__).with_name("public_build_config.py")
        return subprocess.run(
            [sys.executable, str(script), *args],
            env={**os.environ, "WEBEXLITE_PUBLIC_CLIENT_ID": "fixture-public-id",
                 **variables},
            capture_output=True,
        )

    def test_publication_gate_blocks_release(self):
        denied = self.run_command("require-signin", ENV=self.private.decode())
        self.assertNotEqual(denied.returncode, 0)
        self.assertFalse((self.root / ".env").exists())

    def test_writer_ignores_private_environment(self):
        allowed = self.run_command("write", str(self.root / ".env"),
                                   ENV=self.private.decode())
        self.assertEqual(allowed.returncode, 0, allowed.stderr)
        self.assertEqual((self.root / ".env").read_bytes(), self.public)
        self.assertNotIn(b"synthetic-private-marker", allowed.stdout + allowed.stderr)

    def test_public_id_cannot_inject_a_second_setting(self):
        result = self.run_command(
            "write", str(self.root / ".env"),
            WEBEXLITE_PUBLIC_CLIENT_ID="fixture\nCLIENT_SECRET=synthetic-private-marker",
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(b"synthetic-private-marker", result.stdout + result.stderr)
        self.assertFalse((self.root / ".env").exists())

    def test_web_directory_allows_only_exact_configuration(self):
        assets = self.root / "assets"
        assets.mkdir()
        config = assets / ".env"
        config.write_bytes(self.public)
        audit(self.root, self.public)
        config.write_bytes(self.private)
        with self.assertRaises(ValueError):
            audit(self.root, self.public)

    def test_apk_and_zip_reject_missing_duplicate_and_private_inputs(self):
        config = "assets/flutter_assets/.env"
        for suffix in (".apk", ".zip"):
            package = self.root / f"fixture{suffix}"
            for entries, valid in (
                ([(config, self.public)], True),
                ([], False),
                ([(config, self.private)], False),
                ([(config, self.public), ("other/flutter_assets/.env", self.public)], False),
                ([(config, self.public), ("assets/key.properties", self.private)], False),
            ):
                with self.subTest(suffix=suffix, entries=len(entries), valid=valid):
                    with zipfile.ZipFile(package, "w") as archive:
                        for name, data in entries:
                            archive.writestr(name, data)
                    if valid:
                        audit(package, self.public)
                    else:
                        with self.assertRaises(ValueError):
                            audit(package, self.public)

    def test_linux_archive_checks_config_without_extracting(self):
        package = self.root / "fixture.tar.gz"
        for data in (self.public, self.private):
            with tarfile.open(package, "w:gz") as archive:
                member = tarfile.TarInfo("./data/flutter_assets/.env")
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
            if data == self.public:
                audit(package, self.public)
            else:
                with self.assertRaises(ValueError):
                    audit(package, self.public)

    def test_android_writer_pins_pair_and_excludes_unrelated_input(self):
        fingerprint = hashlib.sha256(self.private).hexdigest()
        with patch("public_build_config.ANDROID_CONFIG_SHA256", fingerprint):
            source = self.private.decode()
            self.assertEqual(android_config(source + "ACCESS_TOKEN=extra\n"), self.private)
            for invalid in (
                "",
                source.replace("fixture-public-id", "different-id"),
                source.replace("synthetic-private-marker", "replacement"),
                source + "CLIENT_SECRET=duplicate\n",
            ):
                with self.assertRaises(ValueError):
                    android_config(invalid)

    def test_android_audit_requires_exact_config_path_and_approved_bytes(self):
        package = self.root / "fixture.apk"
        config = "assets/flutter_assets/.env"
        fingerprint = hashlib.sha256(self.private).hexdigest()
        with patch("public_build_config.ANDROID_CONFIG_SHA256", fingerprint):
            for entries, valid in (
                ([(config, self.private)], True),
                ([(config, self.public)], False),
                ([(config, self.private + b"TOKEN=extra\n")], False),
                ([("other/flutter_assets/.env", self.private)], False),
                ([(config, self.private), ("other/assets/.env", self.private)], False),
                ([(config, self.private), ("assets/signing.jks", b"fixture")], False),
            ):
                with self.subTest(valid=valid, entries=len(entries)):
                    with zipfile.ZipFile(package, "w") as archive:
                        for name, contents in entries:
                            archive.writestr(name, contents)
                    if valid:
                        audit(package, None, android=True)
                    else:
                        with self.assertRaises(ValueError):
                            audit(package, None, android=True)

    def test_web_preview_copies_only_client_id_from_approved_pair(self):
        target = self.root / ".env"
        with patch.dict(os.environ, {
            "APP_ENV": self.private.decode() + "PRIVATE_TOKEN=extra\n",
        }), patch("public_build_config.ANDROID_CONFIG_SHA256",
                  hashlib.sha256(self.private).hexdigest()), patch(
                      "sys.argv", ["public_build_config", "write-pinned-web", str(target)]):
            main()
        self.assertEqual(target.read_bytes(), self.public)

    def test_native_archive_pins_config_and_rejects_android_package(self):
        archive_path = self.root / "desktop.zip"
        config = "data/flutter_assets/.env"
        with patch("public_build_config.ANDROID_CONFIG_SHA256",
                   hashlib.sha256(self.private).hexdigest()):
            for contents, valid in ((self.private, True), (self.public, False)):
                with zipfile.ZipFile(archive_path, "w") as archive:
                    archive.writestr(config, contents)
                if valid:
                    audit(archive_path, None, native=True)
                else:
                    with self.assertRaises(ValueError):
                        audit(archive_path, None, native=True)
            apk = archive_path.rename(self.root / "android.apk")
            with self.assertRaises(ValueError):
                audit(apk, None, native=True)


if __name__ == "__main__":
    unittest.main()
