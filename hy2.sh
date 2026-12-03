#!/usr/bin/env bash
set -euo pipefail
exec /usr/bin/python3 /opt/proxy-manager/hy2ctl.py "$@"
