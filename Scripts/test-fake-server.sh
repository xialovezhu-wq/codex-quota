#!/bin/zsh
set -euo pipefail
project_dir="${0:A:h:h}"
temporary_dir="$(mktemp -d)"
trap 'rm -rf "$temporary_dir"' EXIT
# Compile and exercise the actual provider without AppDelegate, windows, notifications or focus changes.
CODEX_QUOTA_EXTERNAL_FAKE="$project_dir/Tests/FakeAppServer/fake_app_server.py" \
CODEX_QUOTA_FAKE_AUDIT="$temporary_dir/methods.txt" \
  zsh "$project_dir/Scripts/test-app-lifecycle.sh" "external fake"
