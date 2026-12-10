#!/bin/sh
set -eu

DESKTOP_SRC="/usr/share/applications/dev.qlink.qlink_ui.desktop"

refresh_desktop_caches() {
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database -q /usr/share/applications >/dev/null 2>&1 || true
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
        gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor >/dev/null 2>&1 || true
    fi
}

resolve_desktop_dir() {
    user="$1"
    home_dir="$2"

    # 1. Check user-dirs.dirs directly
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

    # 2. Ask xdg-user-dir as target user
    if command -v xdg-user-dir >/dev/null 2>&1 && command -v su >/dev/null 2>&1; then
        candidate="$(su -s /bin/sh "$user" -c 'HOME="'"$home_dir"'" xdg-user-dir DESKTOP' 2>/dev/null || true)"
        if [ -n "$candidate" ] && [ "$candidate" != "$home_dir" ] && [ -d "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi

    # 3. Common Chinese / English fallback directories
    for fallback in "$home_dir/桌面" "$home_dir/Desktop"; do
        if [ -d "$fallback" ]; then
            printf '%s\n' "$fallback"
            return 0
        fi
    done

    return 1
}

install_user_shortcut() {
    user="$1"
    uid="$2"
    gid="$3"
    home_dir="$4"

    desktop_dir="$(resolve_desktop_dir "$user" "$home_dir" || true)"
    [ -n "$desktop_dir" ] || return 0
    [ -d "$desktop_dir" ] || return 0

    target="$desktop_dir/QLink.desktop"
    cp -f "$DESKTOP_SRC" "$target" || return 0
    chmod 0755 "$target" || true
    chown "$uid:$gid" "$target" || true

    # Mark trusted for GNOME/gvfs if an active user dbus session exists
    if command -v gio >/dev/null 2>&1 && [ -S "/run/user/$uid/bus" ] && command -v su >/dev/null 2>&1; then
        su -s /bin/sh "$user" -c "DBUS_SESSION_BUS_ADDRESS='unix:path=/run/user/$uid/bus' gio set '$target' metadata::trusted true" >/dev/null 2>&1 || true
    fi
}

refresh_desktop_caches

if [ -f "$DESKTOP_SRC" ] && [ -r /etc/passwd ]; then
    seen_users=" "
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        line="$(awk -F: -v u="$SUDO_USER" '$1 == u { print $1 ":" $3 ":" $4 ":" $6; exit }' /etc/passwd || true)"
        if [ -n "$line" ]; then
            IFS=: read -r u uid gid home_dir <<EOF
$line
EOF
            if [ -d "$home_dir" ]; then
                install_user_shortcut "$u" "$uid" "$gid" "$home_dir" || true
                seen_users="${seen_users}${u} "
            fi
        fi
    fi

    while IFS=: read -r u _ uid gid _ home_dir _; do
        case "$uid" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$uid" -ge 1000 ] && [ "$uid" -lt 65534 ] && [ -d "$home_dir" ]; then
            case "$seen_users" in
                *" $u "*) continue ;;
            esac
            install_user_shortcut "$u" "$uid" "$gid" "$home_dir" || true
            seen_users="${seen_users}${u} "
        fi
    done < /etc/passwd
fi

exit 0
