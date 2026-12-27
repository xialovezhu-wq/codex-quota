#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
swift run -j 2 CodexQuotaTests
zsh Scripts/test-app-lifecycle.sh --with-external-fake
zsh Scripts/test-fan-helper.sh
