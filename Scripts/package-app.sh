#!/bin/zsh
set -euo pipefail

project_dir="${0:A:h:h}"
output_dir="${1:-${project_dir}/dist}"
app_path="${output_dir}/Codex 余量.app"
helper_id="com.xiazhibin.codexquota.fan-helper"

cd "$project_dir"
mkdir -p "$output_dir"
swift build -c release --product CodexQuotaApp
binary_dir="$(swift build -c release --product CodexQuotaApp --show-bin-path)"

# Build in a staging bundle. Never delete the last runnable package on a build/signing failure.
stage_dir="$(mktemp -d "${output_dir:A}/.quota-package.XXXXXX")"
trap 'rm -rf "$stage_dir"' EXIT
staged_app="$stage_dir/Codex 余量.app"
mkdir -p "$staged_app/Contents/MacOS" "$staged_app/Contents/Resources" \
  "$staged_app/Contents/Library/HelperTools" "$staged_app/Contents/Library/LaunchDaemons"
cp "$binary_dir/CodexQuotaApp" "$staged_app/Contents/MacOS/CodexQuotaApp"
cp "Resources/Info.plist" "$staged_app/Contents/Info.plist"
cp "Resources/AppIcon.icns" "$staged_app/Contents/Resources/AppIcon.icns"
cp "Tools/CodexQuotaFanHelper/$helper_id.plist" "$staged_app/Contents/Library/LaunchDaemons/"
cp "ThirdPartyLicenses/FanFan-LICENSE.txt" "$staged_app/Contents/Resources/"
cp "ThirdPartyLicenses/OpenKeyboardCleanTool-MIT.txt" "$staged_app/Contents/Resources/"

identity="${CODEX_QUOTA_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(.*\)"/\1/p' | head -n 1)}"
keychain_args=()
local_signing_config="$HOME/Library/Application Support/CodexQuota/Signing/identity.json"
if [[ -z "$identity" && -f "$local_signing_config" ]]; then
  python3 Scripts/create-local-signing-identity.py > "$stage_dir/signing-context.json"
  identity="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["identity"])' "$stage_dir/signing-context.json")"
  local_keychain="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["keychain"])' "$stage_dir/signing-context.json")"
  keychain_args=(--keychain "$local_keychain")
fi
if [[ -n "${CODEX_QUOTA_SIGN_KEYCHAIN:-}" ]]; then
  keychain_args=(--keychain "$CODEX_QUOTA_SIGN_KEYCHAIN")
fi
if [[ -n "$identity" ]]; then
  # Extract the actual signer from a signed probe; certificate pins work for both
  # Developer ID and local signing certificates without impersonating an upstream team.
  cp /usr/bin/true "$stage_dir/signing-probe"
  codesign --force --timestamp=none "${keychain_args[@]}" --sign "$identity" "$stage_dir/signing-probe"
  codesign --display --extract-certificates="$stage_dir/signer-" "$stage_dir/signing-probe"
  signer_sha1="$(shasum -a 1 "$stage_dir/signer-0" | awk '{print $1}')"
  client_requirement="identifier \"com.xiazhibin.codexquota\" and certificate leaf = H\"$signer_sha1\""
  daemon_requirement="identifier \"$helper_id\" and certificate leaf = H\"$signer_sha1\""
  control_enabled=1
else
  identity="-"
  # A read-only ad-hoc package has no trusted signer and must never accept a client.
  client_requirement='identifier "com.xiazhibin.codexquota.disabled" and cdhash H"0000000000000000000000000000000000000000"'
  daemon_requirement=""
  control_enabled=0
fi

python3 - "$stage_dir/FanHelperIdentity.h" "$staged_app/Contents/Resources/FanHelperSecurity.plist" \
  "$client_requirement" "$daemon_requirement" "$control_enabled" <<'PY'
import json,plistlib,sys
from pathlib import Path
header,resource,client,daemon,enabled=sys.argv[1:]
Path(header).write_text("#define CLIENT_REQUIREMENT " + json.dumps(client) + "\n")
Path(resource).write_bytes(plistlib.dumps({"ControlEnabled":enabled=="1","DaemonRequirement":daemon}))
PY

# These APIs are available on macOS 13 (the peer-requirement API is 12+).
# Both native architecture and the baseline OS are real compiler targets.
xcrun clang -Wall -Wextra -Werror -O2 -fblocks -mmacosx-version-min=13.0 \
  -I "$stage_dir" -o "$staged_app/Contents/Library/HelperTools/codexquota-fan-helper" \
  Tools/CodexQuotaFanHelper/codexquota-fan-helper.c -framework IOKit -framework CoreFoundation
codesign --force --options runtime --timestamp=none "${keychain_args[@]}" --sign "$identity" \
  --identifier "$helper_id" "$staged_app/Contents/Library/HelperTools/codexquota-fan-helper"
codesign --force --options runtime --timestamp=none "${keychain_args[@]}" --sign "$identity" "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"
if [[ "$control_enabled" == 1 ]]; then
  codesign --verify --strict --test-requirement="=$client_requirement" "$staged_app"
  codesign --verify --strict --test-requirement="=$daemon_requirement" "$staged_app/Contents/Library/HelperTools/codexquota-fan-helper"
  print "Signed app and helper with: $identity (mutually pinned certificate)"
else
  print "Signed ad hoc: monitoring works; privileged control requires a signing identity."
fi
if [[ -e "$app_path" ]]; then
  previous_app="${output_dir}/Codex 余量.previous.app"
  if [[ -e "$previous_app" ]]; then
    mv "$previous_app" "${output_dir}/Codex 余量.previous.$(date +%Y%m%d%H%M%S).app"
  fi
  mv "$app_path" "$previous_app"
fi
mv "$staged_app" "$app_path"
print "$app_path"
