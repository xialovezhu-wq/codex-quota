#!/bin/zsh
set -euo pipefail

project_dir="${0:A:h:h}"
if (( $# > 1 )); then
  print -u2 'Usage: test-app-lifecycle.sh [filter | --with-external-fake | --external-fake-only]'
  exit 2
fi
temporary_dir="$(mktemp -d)"
trap 'rm -rf "$temporary_dir"' EXIT

# Compile the actual controller/provider without AppDelegate or any GUI startup.
# This needs only the installed Swift toolchain, not XCTest/Swift Testing.
swiftc -swift-version 6 -emit-module -emit-library -module-name CodexQuotaCore \
  "$project_dir"/Sources/CodexQuotaCore/*.swift \
  -emit-module-path "$temporary_dir/CodexQuotaCore.swiftmodule" \
  -o "$temporary_dir/libCodexQuotaCore.dylib"
swiftc -swift-version 6 -emit-module -emit-library -module-name CodexQuotaFans \
  "$project_dir"/Sources/CodexQuotaFans/*.swift \
  -emit-module-path "$temporary_dir/CodexQuotaFans.swiftmodule" \
  -o "$temporary_dir/libCodexQuotaFans.dylib"
swiftc -swift-version 6 -D DEBUG -parse-as-library \
  -I "$temporary_dir" -L "$temporary_dir" -lCodexQuotaCore -lCodexQuotaFans \
  -Xlinker -rpath -Xlinker "$temporary_dir" \
  "$project_dir/Sources/CodexQuotaApp/EyeRestController.swift" \
  "$project_dir/Sources/CodexQuotaApp/CodexAppServerProvider.swift" \
  "$project_dir/Sources/CodexQuotaApp/QuotaAppState.swift" \
  "$project_dir/Sources/CodexQuotaApp/QuotaPadService.swift" \
  "$project_dir/Sources/CodexQuotaApp/QuotaPadWire.swift" \
  "$project_dir/Sources/CodexQuotaApp/KeyboardBlocker.swift" \
  "$project_dir/Sources/CodexQuotaApp/KeyboardCleaningController.swift" \
  "$project_dir/Sources/CodexQuotaApp/OverlayPanelController.swift" \
  "$project_dir/Sources/CodexQuotaApp/WindowStateStore.swift" \
  "$project_dir/Sources/CodexQuotaApp/QuotaView.swift" \
  "$project_dir/Sources/CodexQuotaApp/OverlayStyle.swift" \
  "$project_dir/Sources/CodexQuotaApp/UsagePrice.swift" \
  "$project_dir/Sources/CodexQuotaApp/StudyTimerStrip.swift" \
  "$project_dir/Sources/CodexQuotaApp/UsageBreakdownTable.swift" \
  "$project_dir/Sources/CodexQuotaApp/QuotaMenu.swift" \
  "$project_dir/Sources/CodexQuotaApp/FanViewModel.swift" \
  "$project_dir/Sources/CodexQuotaApp/FanControlView.swift" \
  "$project_dir/Sources/CodexQuotaApp/FanPanelTheme.swift" \
  "$project_dir/Sources/CodexQuotaApp/FanHeatBar.swift" \
  "$project_dir/Sources/CodexQuotaApp/FanTemperatureCurveView.swift" \
  "$project_dir/Sources/CodexQuotaApp/FanRotorView.swift" \
  "$project_dir/Sources/CodexQuotaApp/TokenUsageMonitor.swift" \
  "$project_dir/Sources/CodexQuotaApp/OfficialPriceSync.swift" \
  "$project_dir/Sources/CodexQuotaApp/PriceIncident.swift" \
  "$project_dir/Sources/CodexQuotaApp/LaunchAtLoginController.swift" \
  "$project_dir/Sources/CodexQuotaApp/EyeRestReminderPresenter.swift" \
  "$project_dir/Tests/CodexQuotaAppTests/LifecycleTests.swift" \
  -o "$temporary_dir/lifecycle-tests"
export CODEX_QUOTA_DISABLE_FANS=1
case "${1:-}" in
  --with-external-fake|--external-fake-only)
    if [[ "$1" == --with-external-fake ]]; then
      # Keep the regular suite and the external server in separate processes.
      unset CODEX_QUOTA_EXTERNAL_FAKE CODEX_QUOTA_FAKE_AUDIT
      "$temporary_dir/lifecycle-tests"
    fi
    CODEX_QUOTA_EXTERNAL_FAKE="$project_dir/Tests/FakeAppServer/fake_app_server.py" \
    CODEX_QUOTA_FAKE_AUDIT="$temporary_dir/methods.txt" \
      "$temporary_dir/lifecycle-tests" "external fake"
    ;;
  *) "$temporary_dir/lifecycle-tests" "$@" ;;
esac
