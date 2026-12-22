#!/bin/bash
# Prints what the running Debug app says about its own feed (feedmine/RuntimeV2/FeedHealth.swift).
# Usage: scripts/feed-health.sh [simulator name or UDID, default: booted]. Exits 1 when a check failed.
set -euo pipefail
container=$(xcrun simctl get_app_container "${1:-booted}" com.feedmine.app data)
/usr/bin/python3 -I - "$container/Library/Caches/feed-health.json" <<'PY'
import json, sys
checks = json.load(open(sys.argv[1]))
marks = {"ok": "ok     ", "failed": "FAILED ", "noData": "no data"}
for check in checks:
    print(f"{marks[check['verdict']]}  {check['name']:<24} {check['detail']}")
sys.exit(any(check["verdict"] == "failed" for check in checks))
PY
