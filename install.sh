#!/usr/bin/env bash
set -Eeuo pipefail

readonly project_name="max98388-devboard-wine"
readonly script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly setup_name="MAX98388EVSwSetupV1_0_2_0.exe"
readonly setup_sha256="03c00427ecb1131b11fbfbce49aa8948ee72d90ea6df33cfb36984200542a1bc"
readonly setup_dir="$script_dir/put-the-setup-exe-here"
readonly setup_exe="$setup_dir/$setup_name"
readonly udev_rule_source="$script_dir/udev/99-maxim-audint.rules"
readonly udev_rule_target="/etc/udev/rules.d/99-maxim-audint.rules"
readonly default_prefix="$HOME/.local/share/max98388-wine"

prefix="$default_prefix"
install_packages=1
install_udev=1
install_launcher=1
verify_device=1
launch_app=1
group_membership_changed=0

log() {
    printf '\n==> %s\n' "$*"
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: ./install.sh [options]

Options:
  --prefix PATH              Use a Wine prefix other than the default.
  --skip-system-packages     Do not install Debian/Ubuntu packages.
  --skip-udev                Do not install or reload the udev rule.
  --skip-launcher            Do not install the application launcher.
  --no-verify                Do not run report-level USB verification.
  --no-launch                Do not launch the application after installation.
  -h, --help                 Show this help.

Environment:
  MAX98388_ALLOW_UNVERIFIED=1  Allow an installer with an unknown SHA-256.
  MAX98388_SKIP_WINE_DEVICE_CACHE_CLEANUP=1
                              Keep cached Wine AUDINT device entries.
EOF
}

while (($#)); do
    case "$1" in
        --prefix)
            (($# >= 2)) || die "--prefix requires a path"
            prefix="$2"
            shift 2
            ;;
        --skip-system-packages)
            install_packages=0
            shift
            ;;
        --skip-udev)
            install_udev=0
            shift
            ;;
        --skip-launcher)
            install_launcher=0
            shift
            ;;
        --no-verify)
            verify_device=0
            shift
            ;;
        --no-launch)
            launch_app=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

[[ $EUID -ne 0 ]] || die "run this script as your normal desktop user, not as root"
[[ $(uname -m) == "x86_64" ]] || die "this installer currently supports x86_64 Linux only"

prefix="$(realpath -m -- "$prefix")"
readonly app_exe="$prefix/drive_c/Program Files/Maxim Integrated/MAX98388/Evaluation Software/MAX98388 Evaluation Software.exe"
readonly helper_exe="$prefix/drive_c/Program Files/Maxim Integrated/MAX98388/Evaluation Software/AUDINT3Interface.exe"

verify_setup() {
    local actual_sha256

    [[ -f "$setup_exe" ]] || die "place $setup_name in $setup_dir"
    actual_sha256="$(sha256sum -- "$setup_exe" | awk '{print $1}')"

    if [[ "$actual_sha256" != "$setup_sha256" ]]; then
        if [[ ${MAX98388_ALLOW_UNVERIFIED:-0} == 1 ]]; then
            warn "installer SHA-256 is unrecognized; continuing because MAX98388_ALLOW_UNVERIFIED=1"
        else
            die "installer SHA-256 does not match the tested v1.0.2.0 build (got $actual_sha256)"
        fi
    fi
}

package_is_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q '^install ok installed$'
}

install_system_packages() {
    local package
    local needs_install=0
    local -a packages=(
        wine
        wine32:i386
        wine64
        winetricks
        cabextract
        libudev1:i386
        usbutils
        desktop-file-utils
    )

    command -v apt-get >/dev/null || die "automatic package installation requires Debian or Ubuntu"
    command -v dpkg-query >/dev/null || die "dpkg-query is required"
    command -v sudo >/dev/null || die "sudo is required for system package and udev setup"

    if ! dpkg --print-foreign-architectures | grep -qx i386; then
        needs_install=1
    fi

    for package in "${packages[@]}"; do
        if ! package_is_installed "$package"; then
            needs_install=1
            break
        fi
    done

    if ((needs_install == 0)); then
        log "Required system packages are already installed"
        return
    fi

    log "Installing Debian/Ubuntu Wine dependencies"
    sudo dpkg --add-architecture i386
    sudo apt-get update
    sudo apt-get install -y "${packages[@]}"
}

check_commands() {
    local command_name
    local -a commands=(wine wineboot wineserver winetricks timeout sha256sum awk grep install)

    for command_name in "${commands[@]}"; do
        command -v "$command_name" >/dev/null || die "required command is missing: $command_name"
    done
}

install_udev_access() {
    local current_user
    current_user="$(id -un)"

    command -v sudo >/dev/null || die "sudo is required to install the udev rule"
    command -v udevadm >/dev/null || die "udevadm is required to configure USB permissions"

    log "Installing persistent USB and hidraw permissions"
    sudo -v

    if ! getent group plugdev >/dev/null; then
        sudo groupadd --system plugdev
    fi

    if ! id -nG "$current_user" | tr ' ' '\n' | grep -qx plugdev; then
        sudo usermod -aG plugdev "$current_user"
        group_membership_changed=1
    fi

    sudo install -o root -g root -m 0644 "$udev_rule_source" "$udev_rule_target"
    sudo udevadm control --reload-rules

    if ! sudo udevadm trigger --action=change --subsystem-match=usb --attr-match=idVendor=0b6a --attr-match=idProduct=0047; then
        warn "could not retrigger the USB device; unplug and reconnect it after installation"
    fi
    if ! sudo udevadm trigger --action=change --subsystem-match=hidraw; then
        warn "could not retrigger hidraw devices; unplug and reconnect the board"
    fi
    sudo udevadm settle
}

wine_command() {
    env WINEARCH=win32 WINEPREFIX="$prefix" WINEDEBUG=-all "$@"
}

cleanup_cached_audint_devices() {
    local pid
    local mi
    local key
    local lower_key
    local reg_file
    local -a enum_bases=(
        'HKEY_LOCAL_MACHINE\System\CurrentControlSet\Enum\HID'
        'HKEY_LOCAL_MACHINE\System\CurrentControlSet\Enum\USB'
        'HKEY_LOCAL_MACHINE\System\CurrentControlSet\Enum\WINEBUS'
    )
    local device_interface_class='HKLM\System\CurrentControlSet\Control\DeviceClasses\{4D1E55B2-F16F-11CF-88CB-001111000030}'

    if [[ ${MAX98388_SKIP_WINE_DEVICE_CACHE_CLEANUP:-0} == 1 ]]; then
        return
    fi

    log "Clearing cached Maxim AUDINT Wine device entries"
    wine_command wineserver -k >/dev/null 2>&1 || true
    reg_file="$(mktemp -t max98388-wine-device-cache.XXXXXX.reg)"

    {
        printf 'Windows Registry Editor Version 5.00\n\n'
        for pid in 0046 0047 0048; do
            for key in "${enum_bases[@]}"; do
                printf '[-%s\\VID_0B6A&PID_%s]\n\n' "$key" "$pid"
            done

            for mi in 00 01 02 03 04 05; do
                for key in "${enum_bases[@]}"; do
                    printf '[-%s\\VID_0B6A&PID_%s&MI_%s]\n\n' "$key" "$pid" "$mi"
                done
            done
        done

        while IFS= read -r key; do
            [[ $key == HKEY_LOCAL_MACHINE\\* ]] || continue

            lower_key="${key,,}"
            case "$lower_key" in
                *vid_0b6a\&pid_0046*|*vid_0b6a\&pid_0047*|*vid_0b6a\&pid_0048*)
                    printf '[-%s]\n\n' "$key"
                    ;;
            esac
        done < <(wine_command wine reg query "$device_interface_class" /s 2>/dev/null || true)
    } > "$reg_file"

    wine_command wine regedit /S "$reg_file" >/dev/null 2>&1 || true
    rm -f -- "$reg_file"
    wine_command wineserver -k >/dev/null 2>&1 || true
}

prepare_prefix() {
    if [[ -f "$prefix/system.reg" ]] && ! grep -qx '#arch=win32' "$prefix/system.reg"; then
        die "existing prefix is not 32-bit: $prefix"
    fi
    if [[ -d "$prefix" && ! -f "$prefix/system.reg" ]] &&
        find "$prefix" -mindepth 1 -print -quit | grep -q .; then
        die "refusing to initialize a nonempty directory that is not a Wine prefix: $prefix"
    fi

    log "Creating or updating the 32-bit Wine prefix at $prefix"
    mkdir -p -- "$(dirname -- "$prefix")"
    wine_command wineboot -u

    log "Installing native .NET 4.0 and Windows common controls"
    wine_command winetricks -q dotnet40 comctl32

    log "Installing native .NET Framework 4.8"
    wine_command winetricks -q dotnet48

    # dotnet40 switches to XP during a fresh install. Restore the tested mode
    # explicitly, including when Winetricks skips already-installed runtimes.
    wine_command winecfg -v win7
}

install_max98388() {
    local install_log
    local saved_log
    install_log="$(mktemp -t max98388-install.XXXXXX.log)"

    log "Installing MAX98388 Evaluation Software v1.0.2.0"
    wine_command wineserver -k >/dev/null 2>&1 || true

    if ! wine_command wine "$setup_exe" \
        /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- "/LOG=$install_log"; then
        saved_log="$HOME/.cache/$project_name/install.log"
        install -Dm0600 "$install_log" "$saved_log"
        die "vendor setup failed; see $saved_log"
    fi

    wine_command wineserver -w
    [[ -f "$app_exe" ]] || die "setup completed without creating $app_exe"
    [[ -f "$helper_exe" ]] || die "setup did not install AUDINT3Interface.exe"
    rm -f -- "$install_log"

    log "Forcing Wine to expose udev hidraw devices instead of SDL HID devices"
    wine_command wine reg add 'HKLM\System\CurrentControlSet\Services\winebus' \
        /v 'Enable SDL' /t REG_DWORD /d 0 /f
    wine_command wineserver -k >/dev/null 2>&1 || true
}

install_user_launcher() {
    local escaped_home
    local desktop_tmp
    local config_dir="$HOME/.config/$project_name"
    local desktop_target="$HOME/.local/share/applications/max98388-evaluation-software.desktop"

    log "Installing the desktop application launcher"
    install -Dm0755 "$script_dir/bin/max98388-evaluation-software" \
        "$HOME/.local/bin/max98388-evaluation-software"
    mkdir -p -- "$config_dir"
    printf '%s\n' "$prefix" > "$config_dir/prefix"
    chmod 0600 "$config_dir/prefix"

    escaped_home="${HOME//&/\\&}"
    desktop_tmp="$(mktemp -t max98388-desktop.XXXXXX)"
    sed "s|@HOME@|$escaped_home|g" \
        "$script_dir/desktop/max98388-evaluation-software.desktop.in" > "$desktop_tmp"
    install -Dm0644 "$desktop_tmp" "$desktop_target"
    rm -f -- "$desktop_tmp"

    if command -v desktop-file-validate >/dev/null; then
        desktop-file-validate "$desktop_target"
    fi
    if command -v update-desktop-database >/dev/null; then
        update-desktop-database "$HOME/.local/share/applications"
    fi
}

find_maxim_hidraw() {
    local node

    for node in /sys/class/hidraw/hidraw*; do
        [[ -e "$node/device/uevent" ]] || continue
        if grep -Eiq '^HID_ID=.*:0*0B6A:0*0047$' "$node/device/uevent"; then
            printf '/dev/%s\n' "${node##*/}"
            return 0
        fi
    done
    return 1
}

verify_usb_communication() {
    local hidraw
    local trace_log
    local saved_log
    local timeout_status=0

    if ! command -v lsusb >/dev/null || ! lsusb -d 0b6a:0047 >/dev/null; then
        warn "0b6a:0047 is not connected; report-level USB verification was skipped"
        return 0
    fi

    hidraw="$(find_maxim_hidraw || true)"
    [[ -n "$hidraw" ]] || die "the board is connected but its hidraw interface was not found"
    [[ -r "$hidraw" && -w "$hidraw" ]] ||
        die "$hidraw is not readable and writable; reconnect the board or log out and back in"

    log "Verifying bidirectional communication with 0b6a:0047 through $hidraw"
    trace_log="$(mktemp -t max98388-verify.XXXXXX.log)"
    wine_command wineserver -k >/dev/null 2>&1 || true

    env WINEARCH=win32 WINEPREFIX="$prefix" WINEDEBUG=+hid \
        timeout --signal=TERM --kill-after=3s 15s wine "$helper_exe" \
        > "$trace_log" 2>&1 || timeout_status=$?
    wine_command wineserver -k >/dev/null 2>&1 || true

    if grep -Fq 'desc {vid 0b6a, pid 0047' "$trace_log" &&
        grep -Fq 'write output report' "$trace_log" &&
        grep -Fq 'deliver_next_report' "$trace_log"; then
        rm -f -- "$trace_log"
        log "USB verification passed: Wine sent and received HID reports"
        return 0
    fi

    saved_log="$HOME/.cache/$project_name/verify.log"
    install -Dm0600 "$trace_log" "$saved_log"
    rm -f -- "$trace_log"
    die "USB verification failed (timeout status $timeout_status); see $saved_log"
}

launch_application() {
    if [[ -z ${DISPLAY:-} && -z ${WAYLAND_DISPLAY:-} ]]; then
        warn "no graphical session detected; start the application from the desktop menu later"
        return
    fi

    log "Launching MAX98388 Evaluation Software"
    wine_command wine start /unix "$app_exe"
}

verify_setup

if ((install_packages)); then
    install_system_packages
fi
check_commands

if ((install_udev)); then
    install_udev_access
fi

prepare_prefix
install_max98388
cleanup_cached_audint_devices

if ((install_launcher)); then
    install_user_launcher
fi
if ((verify_device)); then
    verify_usb_communication
fi
if ((launch_app)); then
    launch_application
fi

log "Installation complete"
printf 'Wine prefix: %s\n' "$prefix"
if ((install_launcher)); then
    printf 'Launcher: MAX98388 Evaluation Software\n'
fi
if ((group_membership_changed)); then
    warn "plugdev membership was added; log out and back in before the next USB session"
fi
