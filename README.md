# MAX98388 Dev Board on Wine

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Automated Ubuntu/Debian setup for **MAX98388 Evaluation Software v1.0.2.0**
and the Maxim AUDINT003 USB interface (`0b6a:0047`). The installer creates a
dedicated 32-bit Wine environment and verifies real HID request/response
traffic when the board is connected.

The Analog Devices/Maxim installer is proprietary and is **not included** in
this repository.

## Screenshot

![MAX98388 Evaluation Software running under Wine](images/max98388-img.png)

## Tested configuration

| Component | Tested value |
| --- | --- |
| Distribution | Ubuntu 24.04 LTS, x86_64 |
| Wine | Wine 9.0, 32-bit prefix |
| Evaluation software | MAX98388 v1.0.2.0 |
| Interface | Maxim AUDINT003 ADC1.0 |
| USB ID | `0b6a:0047` |
| Runtime | Native Microsoft .NET Framework 4.8 |

## Quick start

1. Clone the repository:

   ```bash
   git clone https://github.com/ur8us/max98388-devboard-wine.git
   cd max98388-devboard-wine
   ```

2. Obtain `MAX98388EVSwSetupV1_0_2_0.exe` through Analog Devices/Maxim.
3. Put it in [`put-the-setup-exe-here`](put-the-setup-exe-here/).
4. Connect the AUDINT003 board.
5. Run:

   ```bash
   chmod +x install.sh
   ./install.sh
   ```

The script asks for `sudo` only for package installation, group membership,
and the udev rule. Wine and the vendor setup always run as the desktop user.

After installation, open **MAX98388 Evaluation Software** from the application
menu. If the script added you to `plugdev`, log out and back in before a later
USB session.

## What the installer does

1. Validates the setup filename and SHA-256.
2. Enables Debian's `i386` architecture and installs Wine, Winetricks, 32-bit
   udev support, USB utilities, and desktop integration tools when needed.
3. Installs [`udev/99-maxim-audint.rules`](udev/99-maxim-audint.rules) as
   `/etc/udev/rules.d/99-maxim-audint.rules`.
4. Creates `~/.local/share/max98388-wine` as a dedicated `win32` Wine prefix.
5. Installs native .NET 4.0, Windows common controls, and .NET Framework 4.8,
   then restores Wine's Windows 7 compatibility mode.
6. Installs MAX98388 Evaluation Software silently.
7. Sets Wine's `HKLM\System\CurrentControlSet\Services\winebus` value
   `Enable SDL=0`, forcing Wine to use its udev/hidraw backend.
8. Clears cached Wine device entries for Maxim AUDINT2/3/4 interfaces.
9. Creates a user launcher and application-menu entry.
10. If `0b6a:0047` is connected, starts the AUDINT3 helper under Wine HID
   tracing and requires both output and input reports before reporting success.

## Why the Wine setting is required

Wine 9 enables its SDL HID backend by default. In Wine 9's
[`winebus.sys` initialization](https://gitlab.winehq.org/wine/wine/-/blob/wine-9.0/dlls/winebus.sys/main.c),
the udev backend starts only when SDL is disabled or SDL initialization fails.
SDL exposes synthetic keyboard and mouse devices but does not expose this
vendor-defined AUDINT003 HID interface to the Maxim software.

Setting `Enable SDL=0` for this dedicated prefix makes Wine enumerate
`/dev/hidraw*`. With the udev rule active, Wine creates a Windows device
similar to:

```text
HID\VID_0B6A&PID_0047&MI_03
```

The MAX98388 helper can then use its normal Windows SetupAPI, `CreateFile`,
`ReadFile`, and `WriteFile` path without modifying the vendor binaries.

## Installer checksum

The tested setup file has this SHA-256:

```text
03c00427ecb1131b11fbfbce49aa8948ee72d90ea6df33cfb36984200542a1bc
```

The script refuses unknown binaries by default. To test a different build
intentionally:

```bash
MAX98388_ALLOW_UNVERIFIED=1 ./install.sh
```

## Options

```text
--prefix PATH              Use a custom Wine prefix.
--skip-system-packages     Do not run apt/dpkg setup.
--skip-udev                Do not install or reload the udev rule.
--skip-launcher            Do not install the desktop launcher.
--no-verify                Skip live USB report verification.
--no-launch                Do not launch the application at the end.
```

Re-running `./install.sh` is supported. Winetricks skips installed components,
the udev rule is replaced atomically, and the vendor application is reinstalled
into the same dedicated prefix.

## Manual diagnostics

Confirm that Linux sees the board:

```bash
lsusb -d 0b6a:0047
```

Find its hidraw node and permissions:

```bash
for node in /sys/class/hidraw/hidraw*; do
    grep -qi '0B6A.*0047' "$node/device/uevent" || continue
    stat -c '%A %U:%G %n' "/dev/${node##*/}"
done
```

Check the prefix architecture and Wine HID setting:

```bash
grep '^#arch=' ~/.local/share/max98388-wine/system.reg
WINEPREFIX="$HOME/.local/share/max98388-wine" \
    wine reg query 'HKLM\System\CurrentControlSet\Services\winebus' \
    /v 'Enable SDL'
```

Expected results are `#arch=win32` and `Enable SDL` equal to zero.

### Board is connected but verification fails

- Unplug and reconnect the board after the udev rule is installed.
- Log out and back in if `plugdev` membership was newly added.
- Confirm the matching hidraw node is readable and writable by your user.
- Close other applications that may have the AUDINT003 device open.
- Review `~/.cache/max98388-devboard-wine/verify.log` when it exists.

### Application exits immediately

The AUDINT3 communications library uses APIs newer than .NET 4.0. Running only
the vendor installer or installing just .NET 4.0 can produce a
`System.MissingMethodException` for `Marshal.SizeOf<T>()`. Re-run
`install.sh` to install the tested .NET 4.8 runtime.

If startup fails with `System.ArgumentNullException` and `Parameter name: key`
inside `AUDINT3Manager.UpdateConnectedInterfaces()`, Wine is likely exposing a
cached Maxim HID device that is no longer present. The installer and launcher
remove cached AUDINT2/3/4 Wine device entries before starting the application
so Wine can recreate them from the current USB state. Set
`MAX98388_SKIP_WINE_DEVICE_CACHE_CLEANUP=1` only when debugging that cache.

### Do not run Wine with sudo

Running Wine or the Maxim setup as root creates root-owned prefixes and does not
solve HID enumeration. The udev rule provides scoped access to `0b6a:0047`;
everything else should run as the normal user.

## Uninstall

Close the application, then remove the user-owned files:

```bash
WINEPREFIX="$HOME/.local/share/max98388-wine" wineserver -k || true
rm -rf "$HOME/.local/share/max98388-wine"
rm -f "$HOME/.local/bin/max98388-evaluation-software"
rm -f "$HOME/.local/share/applications/max98388-evaluation-software.desktop"
rm -rf "$HOME/.config/max98388-devboard-wine"
```

Remove the system rule only when no other local setup depends on it:

```bash
sudo rm -f /etc/udev/rules.d/99-maxim-audint.rules
sudo udevadm control --reload-rules
```

## Repository contents

```text
install.sh                               Automated installation and verification
bin/max98388-evaluation-software        User launcher
desktop/*.desktop.in                    Application-menu template
udev/99-maxim-audint.rules              Scoped USB/hidraw permissions
put-the-setup-exe-here/                 Local vendor-installer drop directory
```

## License

The scripts and documentation in this repository are licensed under the
[MIT License](LICENSE). Analog Devices/Maxim software is not part of this
project and remains subject to its own license terms.
