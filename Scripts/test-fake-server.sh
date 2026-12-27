#!/bin/zsh
set -euo pipefail
exec zsh "${0:A:h}/test-app-lifecycle.sh" --external-fake-only "$@"
