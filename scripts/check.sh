#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"

check_repo() {
  git diff --check
  bash -n build_macos_app.sh build_android_apk.sh scripts/check.sh scripts/common_relay_swift.sh scripts/lib/build_common.sh scripts/test_build_config.sh scripts/test_macos_core.sh
  bash scripts/test_build_config.sh
  python3 -B scripts/check_repository.py
  python3 -B scripts/test_repository_privacy.py
  python3 -B scripts/check_icons.py
  python3 -B scripts/check_localization.py
  python3 -B scripts/check_architecture.py
  if [[ "$(uname -s)" == "Darwin" ]] && command -v swiftc >/dev/null 2>&1; then
    (
      proto_bin="$(mktemp "${TMPDIR:-/tmp}/clipy-proto-v3.XXXXXX")"
      trap 'rm -f "${proto_bin}"' EXIT
      swiftc clipy_macos/Sources/Sync/SyncProtocol.swift clipy_macos/Tests/ProtocolV3ContractRegression.swift -o "${proto_bin}"
      "${proto_bin}" scripts/fixtures/protocol_v3_fixtures.json
    )
  fi
}

check_flutter() {
  (
    cd clipy_flutter
    # Resolve dependencies first with flutter pub get --enforce-lockfile.
    dart format --output=none --set-exit-if-changed lib test tool
    flutter analyze --no-pub
    flutter test --no-pub
  )
}

case "${1:-all}" in
  repo) check_repo ;;
  flutter) check_flutter ;;
  macos) INSTALL_APP=0 LAUNCH_APP=0 bash build_macos_app.sh ;;
  all) check_repo; check_flutter ;;
  *) printf 'Usage: bash scripts/check.sh [all|repo|flutter|macos]\n' >&2; exit 64 ;;
esac
