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

python_candidates=()
if [[ -n "${PYTHON3:-}" ]]; then
  python_candidates+=("$PYTHON3")
fi

path_dirs=()
IFS=: read -r -a path_dirs <<< "${PATH:-}"
for path_dir in "${path_dirs[@]}"; do
  if [[ -n "$path_dir" ]]; then
    python_candidates+=("$path_dir/python3")
  fi
done

python_candidates+=(
  "/opt/homebrew/bin/python3"
  "/usr/local/bin/python3"
  "${HOME:-}/.pyenv/shims/python3"
  "/opt/anaconda3/bin/python3"
)

python3_path=""
for candidate in "${python_candidates[@]}"; do
  if [[ "$candidate" != */* ]]; then
    candidate="$(command -v "$candidate" 2>/dev/null || true)"
  fi
  if [[ -x "$candidate" ]] \
    && "$candidate" -c 'import sys; raise SystemExit(sys.version_info < (3, 10))' 2>/dev/null
  then
    python3_path="$candidate"
    break
  fi
done

if [[ -z "$python3_path" ]]; then
  echo "Agent Run Map requires Python 3.10 or newer. Set PYTHON3 to its path." >&2
  exit 1
fi

echo "Using $("$python3_path" --version 2>&1)"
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
  echo "Build failed. Review the logs above, or open the Xcode project:" >&2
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
