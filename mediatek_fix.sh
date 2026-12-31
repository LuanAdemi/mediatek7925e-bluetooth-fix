#!/bin/bash
# Fix for MediaTek WiFi/Bluetooth combo card misidentification
# This script prevents GVFS/GIO from mounting the device as a media player
# which causes Bluetooth functionality to crash

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Check if running as root
if [ "$EUID" -ne 0 ]; then 
    echo -e "${RED}Error: This script must be run as root${NC}"
    echo "Please run: sudo $0"
    exit 1
fi

# Check arguments
ACTION=""
DISABLE_MONITORS=0
for arg in "$@"; do
    case "$arg" in
        --apply|--undo)
            # --apply and --undo are mutually exclusive; reject both
            # instead of silently letting the last one win.
            new_action="${arg#--}"
            if [[ -n "$ACTION" && "$ACTION" != "$new_action" ]]; then
                echo -e "${RED}Error: --apply and --undo cannot be combined${NC}"
                exit 1
            fi
            ACTION="$new_action"
            ;;
        --disable-gvfs-monitors) DISABLE_MONITORS=1 ;;
        *)
            echo -e "${YELLOW}Usage:${NC} $0 --apply [--disable-gvfs-monitors]   # Apply fix"
            echo "       $0 --undo [--disable-gvfs-monitors]    # Undo fix"
            exit 1
            ;;
    esac
done
if [[ -z "$ACTION" ]]; then
    echo -e "${YELLOW}Usage:${NC} $0 --apply [--disable-gvfs-monitors]   # Apply fix"
    echo "       $0 --undo [--disable-gvfs-monitors]    # Undo fix"
    exit 1
fi

echo -e "${GREEN}MediaTek WiFi/Bluetooth Fix Script${NC}"
echo "===================================="
echo

# Vendor and Device IDs
SEARCH_STRING="0489pE111"
# Override env vars exist for testing with mock fixtures; defaults are the
# real paths on every distro we know of.
SEARCH_PATH="${HWDB_DIR:-/usr/lib/udev/hwdb.d}"
MONITOR_DIRS="${MONITOR_DIRS:-/usr/libexec /usr/lib}"
SYSFS_USB_DIR="${SYSFS_USB_DIR:-/sys/bus/usb/devices}"

# Find files
mapfile -t MATCHED_FILES < <(grep --exclude='*.bak' -Rl "$SEARCH_STRING" "$SEARCH_PATH")

if [[ ${#MATCHED_FILES[@]} -eq 0 ]]; then
    echo -e "${RED}No matching HWDB entries found.${NC}"
    exit 1
fi

printf "Found %s matching file(s):\n" "${#MATCHED_FILES[@]}"
printf '  %s\n' "${MATCHED_FILES[@]}"
echo

###########################################
# APPLY FIX (comment block)
###########################################
if [[ "$ACTION" == "apply" ]]; then
    echo -e "${YELLOW}Applying fix...${NC}"

    for file in "${MATCHED_FILES[@]}"; do
        echo "Processing $file ..."

        # Comment the block beginning with usb:v0489pE111 until blank line
        sed -i '/^usb:v0489pE111/,/^$/ s/^\([^#]\)/# \1/' "$file"
    done

fi


###########################################
# UNDO FIX (uncomment block)
###########################################
if [[ "$ACTION" == "undo" ]]; then
    echo -e "${YELLOW}Undoing changes...${NC}"

    for file in "${MATCHED_FILES[@]}"; do
        echo "Processing $file ..."
        # Uncomment previously commented block
        sed -i '/^# usb:v0489pE111/,/^$/ s/^# //' "$file"
    done

    echo -e "${GREEN}Undo complete.${NC}"
fi

###########################################
# GVFS volume monitors (opt-in, see README)
###########################################
# Newer gvfs-mtp/gphoto2 monitors no longer honour the udev hwdb tags
# cleared above and still claim the device (#1, #2). Disabling them stops
# ALL MTP/PTP mounting (phones, cameras) until re-enabled, so this is
# opt-in via --disable-gvfs-monitors. Distros differ in monitor location:
# Fedora/Debian use /usr/libexec, Arch uses /usr/lib.
find_monitors() {
    local dir name
    for name in gvfs-mtp-volume-monitor gvfs-gphoto2-volume-monitor; do
        for dir in $MONITOR_DIRS; do
            [[ -e "$dir/$name" ]] && echo "$dir/$name"
        done
    done
}

disable_monitors() {
    local found=0 mon
    while IFS= read -r mon; do
        found=1
        # Record the original mode so --undo restores it exactly instead
        # of a blanket chmod +x; the sidecar sits next to the monitor and
        # is removed again on undo.
        stat -c '%a' "$mon" > "$mon.mediatek-fix-mode" 2>/dev/null || true
        chmod -x "$mon"
        echo "Disabled $mon (re-enable with: $0 --undo --disable-gvfs-monitors)"
    done < <(find_monitors)
    if [[ "$found" -eq 0 ]]; then
        echo -e "${YELLOW}Warning: no gvfs monitors found in: $MONITOR_DIRS${NC}"
        return
    fi
    echo -e "${YELLOW}Note: mounting any MTP/PTP device (phone, camera) will not work while the monitors are disabled.${NC}"
    # Stop already-running monitors so they release the device right away
    if command -v pkill >/dev/null 2>&1; then
        pkill -f 'gvfs-(mtp|gphoto2)-volume-monitor' 2>/dev/null || true
    fi
}

enable_monitors() {
    local mon mode_file mode
    while IFS= read -r mon; do
        mode_file="$mon.mediatek-fix-mode"
        mode=""
        if [[ -f "$mode_file" ]]; then
            mode="$(cat "$mode_file" 2>/dev/null)"
        fi
        case "$mode" in
            ''|*[!0-9]*)
                # No (or corrupt) saved mode: fall back to adding execute.
                chmod +x "$mon"
                ;;
            *)
                chmod "$mode" "$mon"
                ;;
        esac
        rm -f "$mode_file"
        echo "Re-enabled $mon"
    done < <(find_monitors)
}

if [[ "$DISABLE_MONITORS" -eq 1 ]]; then
    if [[ "$ACTION" == "apply" ]]; then
        disable_monitors
    else
        enable_monitors
    fi
fi

# update hwdb
echo -e "${YELLOW}Updating hwdb...${NC}"
# `udevadm hwdb` is deprecated (systemd-hwdb is the replacement since
# systemd 246); prefer systemd-hwdb so a failing/absent deprecated verb
# cannot abort the script before the database is rebuilt (set -e).
if command -v systemd-hwdb >/dev/null 2>&1; then
    systemd-hwdb update
else
    udevadm hwdb --update
fi
if command -v udevadm >/dev/null 2>&1; then
    udevadm trigger || echo -e "${YELLOW}Warning: 'udevadm trigger' failed; replug the device or reboot to re-apply udev properties.${NC}"
fi

# Verify the media tags are actually gone from the live device (#2:
# scripts that edited hwdb but never rebuilt it left the tags in place)
if [[ "$ACTION" == "apply" ]]; then
    for dev in "$SYSFS_USB_DIR"/*; do
        [[ -f "$dev/idVendor" && -f "$dev/idProduct" ]] || continue
        [[ "$(cat "$dev/idVendor" 2>/dev/null)" == "0489" ]] || continue
        [[ "$(cat "$dev/idProduct" 2>/dev/null)" == "e111" ]] || continue
        if grep -q '^ID_MTP_DEVICE=1' "$dev/uevent" 2>/dev/null || grep -q '^ID_GPHOTO2=1' "$dev/uevent" 2>/dev/null; then
            echo -e "${YELLOW}Warning: $dev still has MTP/gPhoto2 udev tags after the hwdb update.${NC}"
            echo "Replug the device or reboot, then check again. If the tags are gone but Bluetooth still fails, newer gvfs monitors may be ignoring them: re-run with --disable-gvfs-monitors (see README)."
        else
            echo -e "${GREEN}Verified: no MTP/gPhoto2 tags on $dev.${NC}"
        fi
    done
fi

