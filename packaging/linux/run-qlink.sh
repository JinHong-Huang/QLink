#!/usr/bin/env bash
set -euo pipefail
export QLINK_BIN_DIR="/opt/qlink"
exec /opt/qlink/qlink_ui "$@"
