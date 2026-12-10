#!/bin/sh
set -eu

if [ "${QLINK_ALLOW_HEADLESS:-0}" = "1" ]; then
    exit 0
fi

has_desktop_files() {
    dir="$1"
    [ -d "$dir" ] || return 1
    for f in "$dir"/*.desktop; do
        if [ -f "$f" ]; then
            return 0
        fi
    done
    return 1
}

has_display_manager_unit() {
    for base in /lib/systemd/system /usr/lib/systemd/system /etc/systemd/system; do
        for unit in \
            display-manager.service \
            gdm.service \
            gdm3.service \
            sddm.service \
            lightdm.service \
            lxdm.service \
            mdm.service \
            ly.service \
            greetd.service
        do
            if [ -e "$base/$unit" ]; then
                return 0
            fi
        done
    done
    return 1
}

is_desktop_linux() {
    # 1. Active X11 or Wayland graphical session
    if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
        return 0
    fi

    # 2. Installed X11 / Wayland desktop session entries (works over SSH as well)
    xsessions_dir="${QLINK_XSESSIONS_DIR:-/usr/share/xsessions}"
    wayland_sessions_dir="${QLINK_WAYLAND_SESSIONS_DIR:-/usr/share/wayland-sessions}"
    if has_desktop_files "$xsessions_dir" || has_desktop_files "$wayland_sessions_dir"; then
        return 0
    fi

    # 3. Default target is graphical.target and a display manager unit exists
    if [ "${QLINK_TEST_NO_SYSTEMD:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
        default_target="$(systemctl get-default 2>/dev/null || true)"
        if [ "$default_target" = "graphical.target" ] && has_display_manager_unit; then
            return 0
        fi
    fi

    return 1
}

if is_desktop_linux; then
    exit 0
fi

cat >&2 <<'EOF'
错误：未检测到 Linux 图形桌面环境（X11 / Wayland）。
QLink 桌面版（qlink-desktop）仅允许安装在桌面版 Linux 上，禁止在无桌面服务器版上安装。
如确需在特殊环境中强制安装，请设置环境变量 QLINK_ALLOW_HEADLESS=1 后重试。

Error: No Linux desktop environment (X11 / Wayland) detected.
qlink-desktop can only be installed on Desktop Linux distributions and is blocked on headless server installations.
To override in special environments, set QLINK_ALLOW_HEADLESS=1.
EOF
exit 1
