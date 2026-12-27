#!/bin/zsh
set -euo pipefail
project_dir="${0:A:h:h}"
temporary_dir="$(mktemp -d)"
trap 'rm -rf "$temporary_dir"' EXIT
print '#define CLIENT_REQUIREMENT "identifier \\"com.xiazhibin.codexquota.offline-test\\""' > "$temporary_dir/FanHelperIdentity.h"
xcrun clang -Wall -Wextra -Wno-unused-function -O2 -fblocks -mmacosx-version-min=13.0 \
  -I "$temporary_dir" "$project_dir/Tests/FanHelperTests/SMCModeTransitionRegression.c" \
  -framework IOKit -framework CoreFoundation -o "$temporary_dir/test"
"$temporary_dir/test"
