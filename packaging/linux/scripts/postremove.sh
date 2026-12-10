#!/bin/sh
set -eu

# Only remove user desktop shortcuts on full uninstall:
#   DEB: $1 is "remove" or "purge" (skip "upgrade")
#   RPM: $1 is "0" (skip "1" during upgrade)
should_cleanup=0
case "${1:-}" in
    0|remove|purge)
        should_cleanup=1
        ;;
esac

resolve_desktop_dir() {
    user="$1"
    home_dir="$2"

    if [ -f "$home_dir/.config/user-dirs.dirs" ]; then
        raw_dir="$(grep -E '^[[:space:]]*XDG_DESKTOP_DIR=' "$home_dir/.config/user-dirs.dirs" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '"' | tr -d "'" || true)"
        case "$raw_dir" in
            \$HOME/*)
                candidate="$home_dir/${raw_dir#\$HOME/}"
                [ -d "$candidate" ] && { printf '%s\n' "$candidate"; return 0; }
                ;;
            /*)
                [ -d "$raw_dir" ] && { printf '%s\n' "$raw_dir"; return 0; }
                ;;
        esac
    fi

    if command -v xdg-user-dir >/dev/null 2>&1 && command -v su >/dev/null 2>&1; then
        candidate="$(su -s /bin/sh "$user" -c 'HOME="'"$home_dir"'" xdg-user-dir DESKTOP' 2>/dev/null || true)"
        if [ -n "$candidate" ] && [ "$candidate" != "$home_dir" ] && [ -d "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi

    for fallback in "$home_dir/桌面" "$home_dir/Desktop"; do
        if [ -d "$fallback" ]; then
            printf '%s\n' "$fallback"
            return 0
        fi
    done

    return 1
}

if [ "$should_cleanup" -eq 1 ] && [ -r /etc/passwd ]; then
    while IFS=: read -r u _ uid _ _ home_dir _; do
        case "$uid" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$uid" -ge 1000 ] && [ "$uid" -lt 65534 ] && [ -d "$home_dir" ]; then
            desktop_dir="$(resolve_desktop_dir "$u" "$home_dir" || true)"
            if [ -n "$desktop_dir" ] && [ -f "$desktop_dir/QLink.desktop" ]; then
                rm -f "$desktop_dir/QLink.desktop" || true
            fi
        fi
    done < /etc/passwd
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database -q /usr/share/applications >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi

exit 0
