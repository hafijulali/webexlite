import importlib.util
from pathlib import Path
import os
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import zipfile

SPEC = importlib.util.spec_from_file_location(
    "desktop_install", Path(__file__).with_name("desktop_install.py")
)
installer = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(installer)


class DesktopInstallerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name).resolve()
        self.root = self.work / "user data" / "managed"

    def bundle(self, name, platform, content):
        bundle = self.work / name
        (bundle / "data" / "flutter_assets").mkdir(parents=True)
        program = bundle / installer._program(platform)
        program.write_text(content, encoding="ascii")
        program.chmod(0o700)
        return bundle

    def selected(self, platform):
        item = installer._selected(self.root)
        return self.root / "bundles" / item / installer._program(platform)

    def test_linux_install_launch_upgrade_and_remove(self):
        first = self.bundle("first", "linux", "#!/bin/sh\nexit 17\n")
        second = self.bundle("second", "linux", "#!/bin/sh\nexit 29\n")
        unrelated = self.root.parent / "neighbor"
        installer.install(self.root, first, "linux")
        unrelated.write_text("keep")
        self.assertEqual(installer.launch(self.root, "linux"), 17)
        first_program = self.selected("linux")
        installer.install(self.root, second, "linux")
        self.assertEqual(installer.launch(self.root, "linux"), 29)
        self.assertTrue(first_program.exists())
        installer.uninstall(self.root)
        installer.uninstall(self.root)
        self.assertEqual(list((self.root / "bundles").iterdir()), [])
        self.assertFalse((self.root / "current").exists())
        self.assertEqual(unrelated.read_text(), "keep")

    def test_windows_bundle_layout_and_selector_on_test_host(self):
        first = self.bundle("extracted first", "win32", "fixture-one")
        second = self.bundle("extracted second", "win32", "fixture-two")
        installer.install(self.root, first, "win32")
        self.assertEqual(self.selected("win32").read_text(), "fixture-one")
        installer.install(self.root, second, "win32")
        self.assertEqual(self.selected("win32").read_text(), "fixture-two")
        installer.uninstall(self.root)
        self.assertFalse((self.root / "current").exists())

    def test_copy_rejects_links_and_preserves_current(self):
        first = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        second = self.bundle("second", "linux", "#!/bin/sh\nexit 1\n")
        installer.install(self.root, first, "linux")
        original = self.selected("linux")
        (second / "link").symlink_to(first, target_is_directory=True)
        with self.assertRaises(ValueError):
            installer.install(self.root, second, "linux")
        self.assertEqual(self.selected("linux"), original)
        self.assertEqual(list((self.root / "bundles").iterdir()), [original.parent])

    def test_uninstall_refuses_unknown_path_and_tampered_selector(self):
        first = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        installer.install(self.root, first, "linux")
        unowned = self.root / "private"
        unowned.write_text("keep")
        with self.assertRaises(ValueError):
            installer.uninstall(self.root)
        self.assertEqual(unowned.read_text(), "keep")
        unowned.unlink()
        (self.root / "current").write_text("../private")
        with self.assertRaises(ValueError):
            installer.uninstall(self.root)

    def test_launch_lock_excludes_installer(self):
        first = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        installer.install(self.root, first, "linux")
        with installer._locked(self.root):
            with self.assertRaises(OSError):
                installer.uninstall(self.root)

    def test_background_request_refused_before_install(self):
        bundle = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        with patch.object(installer.sys, "platform", "linux"), patch.object(
            installer.sys, "argv", ["desktop_install.py", "install", str(bundle),
                                    "--enable-background"]
        ), patch.dict(os.environ, {"XDG_DATA_HOME": str(self.root.parent)}):
            with self.assertRaises(SystemExit) as result:
                installer.main()
        self.assertEqual(result.exception.code, 2)
        self.assertFalse(self.root.parent.exists())

    def test_optional_zip_can_install_from_extraction(self):
        bundle = self.bundle("first", "win32", "fixture")
        archive = self.work / "managed-install.zip"
        self.package("windows", bundle, archive)
        unpacked = self.work / "unpacked"
        with zipfile.ZipFile(archive) as source:
            self.assertIsNone(source.testzip())
            source.extractall(unpacked)
        subprocess.run([installer.sys.executable, str(unpacked / "desktop_install.py"),
                        "--help"], check=True, capture_output=True)
        installer.install(self.root, unpacked / "bundle", "win32")
        self.assertEqual(self.selected("win32").read_text(), "fixture")

    def test_optional_linux_archive_preserves_execute_mode(self):
        bundle = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        archive = self.work / "managed-install.tar.gz"
        self.package("linux", bundle, archive)
        with tarfile.open(archive) as source:
            member = source.getmember("./bundle/webexlite")
            self.assertEqual(member.mode & 0o700, 0o700)

    def test_linux_enrollment_revokes_before_scheduler_and_file_removal(self):
        bundle = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        installer.install(self.root, bundle, "linux")
        alerts = self.root / "alerts"
        alerts.mkdir()
        (alerts / "enrollment").write_text("linux-message-alerts-v1\n")
        executable = self.selected("linux")
        calls = []

        def run(command, **kwargs):
            self.assertFalse((alerts / "enrollment").exists())
            self.assertTrue((alerts / "revoking").exists())
            self.assertTrue(executable.exists())
            calls.append(command)
            return subprocess.CompletedProcess(command, 1 if len(calls) == 1 else 0)

        with patch.object(installer.subprocess, "run", side_effect=run):
            installer.uninstall(self.root, "linux")
        self.assertEqual(calls, [
            [str(executable), "--message-alert-revoke"],
            [str(executable), "--message-alert-revoke"],
        ])
        self.assertFalse(alerts.exists())
        self.assertFalse(executable.exists())

    def test_linux_failed_protected_cleanup_preserves_fenced_install(self):
        bundle = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        installer.install(self.root, bundle, "linux")
        alerts = self.root / "alerts"
        alerts.mkdir()
        (alerts / "enrollment").write_text("linux-message-alerts-v1\n")
        executable = self.selected("linux")
        with patch.object(
            installer.subprocess, "run",
            side_effect=lambda command, **_: subprocess.CompletedProcess(
                command, int(command[0] == str(executable))
            ),
        ):
            with self.assertRaisesRegex(ValueError, "Linux alerts are fenced"):
                installer.uninstall(self.root, "linux")
        self.assertFalse((alerts / "enrollment").exists())
        self.assertTrue((alerts / "revoking").is_file())
        self.assertTrue(executable.is_file())

    def test_linux_managed_activation_is_guarded_idempotent_and_removed(self):
        bundle = self.bundle("first", "linux", "#!/bin/sh\nexit 0\n")
        installer.install(self.root, bundle, "linux")
        with self.assertRaises(FileNotFoundError):
            installer._stage_linux_activation(self.root)
        alerts = self.root / "alerts"
        alerts.mkdir()
        (alerts / "enrollment").write_text("linux-message-alerts-v1\n")
        installer._stage_linux_activation(self.root)
        installer._stage_linux_activation(self.root)
        desktop = self.root.parent / "applications/dev.hafijul.webexlite.desktop"
        service = self.root.parent / "dbus-1/services/dev.hafijul.webexlite.service"
        self.assertIn("DBusActivatable=true", desktop.read_text())
        self.assertIn("desktop_install.py\" activate", service.read_text())
        self.assertTrue((self.root / "desktop_install.py").is_file())
        with patch.object(installer.subprocess, "run", side_effect=lambda command, **_:
                          subprocess.CompletedProcess(command, 0)):
            installer.uninstall(self.root, "linux")
        self.assertFalse(desktop.exists())
        self.assertFalse(service.exists())
        self.assertFalse((self.root / "desktop_install.py").exists())

    def linux_candidate(self):
        self.root = self.work / "data" / "webexlite-managed"
        config = self.work / "config"
        environment = patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config)})
        environment.start()
        self.addCleanup(environment.stop)
        bundle = self.bundle("candidate", "linux", """#!/bin/sh
if [ "$1" = "--message-alert-enrollment-check" ]; then
    printf '%s\n' linux-message-alerts-v1
fi
""")
        installer.install(self.root, bundle, "linux")
        return bundle, config / "systemd" / "user"

    def managed_systemctl(self, units, log, failed=()):
        def simulate(*args, capture_output=False):
            self.assertEqual(capture_output, args[0] == "show")
            log.append(args)
            if args[0] == "show":
                fragment = units / args[-1]
                values = f"FragmentPath={fragment if fragment.is_file() else ''}\nDropInPaths=\n"
                return subprocess.CompletedProcess(args, 0, values.encode())
            return subprocess.CompletedProcess(args, int(args in failed))
        return simulate

    def test_managed_linux_enrollment_disable_update_reenable_uninstall(self):
        bundle, units = self.linux_candidate()
        calls = []
        with patch.object(installer, "_systemctl", self.managed_systemctl(units, calls)):
            installer.enroll_linux_background(self.root)
            self.assertEqual({path.name for path in units.iterdir()}, set(installer.ALERT_UNITS))
            self.assertEqual(
                (self.root / "alerts/enrollment").stat().st_mode & 0o777, 0o600)
            self.assertIn(str(self.root / "desktop_install.py"), (units / installer.ALERT_UNITS[1]).read_text())
            with self.assertRaisesRegex(ValueError, "before upgrading"):
                installer.install(self.root, bundle, "linux")
            installer.disable_linux_background(self.root)
            self.assertEqual(list(units.iterdir()), [])
            self.assertTrue(self.selected("linux").is_file())
            installer.install(self.root, bundle, "linux")
            installer.enroll_linux_background(self.root)
            installer.uninstall(self.root, "linux")
        self.assertEqual(list(units.iterdir()), [])
        self.assertFalse((self.root / "current").exists())
        self.assertFalse((self.root / "activation").exists())
        self.assertEqual(sum(call == ("daemon-reload",) for call in calls), 4)

    def test_managed_linux_reload_failure_rolls_back_owned_resources(self):
        _, units = self.linux_candidate()
        with patch.object(installer, "_systemctl",
                          self.managed_systemctl(units, [], {("daemon-reload",)})):
            with self.assertRaisesRegex(ValueError, "Could not load"):
                installer.enroll_linux_background(self.root)
        self.assertTrue(self.selected("linux").is_file())
        self.assertFalse((self.root / "alerts").exists())
        self.assertFalse((self.root / "activation").exists())
        self.assertFalse((self.root / "desktop_install.py").exists())
        self.assertEqual(list(units.iterdir()), [])

    def test_managed_linux_preserves_foreign_units_and_retries_cleanup(self):
        _, units = self.linux_candidate()
        units.mkdir(parents=True)
        timer = units / installer.ALERT_UNITS[0]
        timer.write_text("foreign")
        calls = []
        with patch.object(installer, "_systemctl", self.managed_systemctl(units, calls)):
            with self.assertRaisesRegex(ValueError, "another owner"):
                installer.enroll_linux_background(self.root)
            self.assertEqual(timer.read_text(), "foreign")
            self.assertEqual(calls, [])
            timer.unlink()
            installer.enroll_linux_background(self.root)
            contents = timer.read_bytes()
            timer.write_text("foreign replacement")
            with self.assertRaisesRegex(ValueError, "preserving it"):
                installer.disable_linux_background(self.root)
            self.assertFalse((self.root / "alerts/enrollment").exists())
            self.assertTrue((self.root / "alerts/revoking").exists())
            self.assertEqual(timer.read_text(), "foreign replacement")
            timer.write_bytes(contents)
            installer.disable_linux_background(self.root)
        self.assertEqual(list(units.iterdir()), [])

    def test_managed_linux_failed_stop_preserves_fence_for_retry(self):
        _, units = self.linux_candidate()
        timer, service = installer.ALERT_UNITS
        commands = self.managed_systemctl(units, [], {("stop", service)})
        with patch.object(installer, "_systemctl", commands):
            installer.enroll_linux_background(self.root)
            with self.assertRaisesRegex(ValueError, "Linux alerts are fenced"):
                installer.uninstall(self.root, "linux")
        self.assertFalse((self.root / "alerts/enrollment").exists())
        self.assertTrue((self.root / "alerts/revoking").exists())
        self.assertTrue(self.selected("linux").exists())
        self.assertTrue((units / timer).exists())
        with patch.object(installer, "_systemctl", self.managed_systemctl(units, [])):
            installer.uninstall(self.root, "linux")
        self.assertEqual(list(units.iterdir()), [])
        self.assertFalse((self.root / "current").exists())

    def test_managed_linux_refuses_foreground_build_without_mutation(self):
        bundle = self.bundle("ordinary", "linux", "#!/bin/sh\nexit 1\n")
        installer.install(self.root, bundle, "linux")
        with patch.object(installer, "_systemctl") as manager:
            with self.assertRaisesRegex(ValueError, "qualified build"):
                installer.enroll_linux_background(self.root)
            manager.assert_not_called()
        self.assertFalse((self.root / "alerts").exists())
        self.assertFalse((self.root / "desktop_install.py").exists())

    def package(self, platform, bundle, archive):
        packager = Path(SPEC.origin).with_name("package_desktop_installer.py")
        subprocess.run([installer.sys.executable, str(packager), platform,
                        str(bundle), str(archive)], check=True)


if __name__ == "__main__":
    unittest.main()
