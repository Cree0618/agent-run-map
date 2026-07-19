#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${CONFIGURATION:-Debug}"
temp_root="${TMPDIR:-/tmp}"
derived_data="${temp_root%/}/AgentRunMap-DerivedData"

# Pin destination so xcodebuild does not warn about arm64 vs x86_64 "My Mac".
# Override with DESTINATION='platform=macOS,arch=x86_64' if needed.
host_arch="$(uname -m)"
destination="${DESTINATION:-platform=macOS,arch=${host_arch}}"

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "Agent Run Map requires Xcode 16 or newer." >&2
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Agent Run Map requires Python 3.10 or newer on PATH." >&2
  exit 1
fi

if ! python3 -c 'import sys; raise SystemExit(sys.version_info < (3, 10))'; then
  echo "Agent Run Map requires Python 3.10 or newer." >&2
  exit 1
fi

echo "Building Agent Run Map ($configuration, $destination)…"

if ! xcodebuild \
  -project "$repo_root/macos/AgentRunMap/AgentRunMap.xcodeproj" \
  -scheme AgentRunMap \
  -configuration "$configuration" \
  -destination "$destination" \
  -derivedDataPath "$derived_data" \
  CODE_SIGNING_ALLOWED=NO \
  build
then
  echo "Build failed. Re-run without quiet mode for full logs, or open the Xcode project:" >&2
  echo "  open \"$repo_root/macos/AgentRunMap/AgentRunMap.xcodeproj\"" >&2
  exit 1
fi

app_path="$derived_data/Build/Products/$configuration/AgentRunMap.app"
if [[ ! -d "$app_path" ]]; then
  echo "Build finished but app not found at: $app_path" >&2
  exit 1
fi

if [[ "${OPEN_APP:-1}" == "0" ]]; then
  echo "Built Agent Run Map at $app_path"
else
  echo "Opening $app_path"
  open "$app_path"
fi
