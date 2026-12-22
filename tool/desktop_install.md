# WebexLite optional per-user desktop install

Requires Python 3.10 or later, a standard user and a WebexLite bundle built for your system. Extract the optional installer archive into a directory you can keep. Run these commands from that directory (use `py -3` in place of `python3` if needed on Windows).

```sh
python3 desktop_install.py install bundle
python3 desktop_install.py launch
python3 desktop_install.py uninstall
```

Close the app before installing another version or uninstalling. Install switches to the new bundle only after it is copied and validated. Uninstall removes all installed versions, leaving the empty managed directory and installer lock. Existing app profile data is separate. Use a normal user terminal.

The ZIP and tarball from the normal release workflow are separate. Normal release bundles and optional installs are foreground-only.

## Linux qualification builds

Use a disposable standard-user GNOME session with an explicitly qualified Linux bundle. Sign in to the graphical session and run:

```sh
python3 desktop_install.py install bundle
python3 desktop_install.py enroll-background
```

In GNOME Settings, open Notifications and turn on WebexLite notifications. If the switch already appears on for a new registration, turn it off and then on to record the explicit permission. Then launch WebexLite and enable the existing in-app notification setting. The timer starts only after the app publishes a valid access-only lease. The timer is scoped to the current graphical session. Open the app after signing in again to publish a fresh lease. Sleep or an expired lease can delay delivery.

To update an enrolled Linux bundle, close WebexLite and run:

```sh
python3 desktop_install.py disable-background
python3 desktop_install.py install bundle
python3 desktop_install.py enroll-background
```

For removal, run `python3 desktop_install.py uninstall`. A failure preserves the fenced enrollment and required files so removal can be retried. The installed units are user-owned and no lingering or privileged services are created. The qualification command refuses ordinary builds.

Build an optional archive from the existing Flutter release output:

```sh
python3 tool/package_desktop_installer.py linux build/linux/x64/release/bundle webexlite-linux-install.tar.gz
python3 tool/package_desktop_installer.py windows build/windows/x64/runner/Release webexlite-windows-install.zip
```
