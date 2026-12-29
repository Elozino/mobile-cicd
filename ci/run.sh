#!/usr/bin/env bash
# Entry point for every CI: installs what the job needs, then runs it.
#   bash ci/run.sh checks | android-build | android-release | ios-build | ios-release
# `android` and `ios` do build then release on one machine. That is weaker: use separate jobs if the CI can.
set -euo pipefail
# The toolkit may live inside the app repo or be checked out beside it.
MCI_DIR="$(cd "$(dirname "$0")" && pwd)"
export MOBILE_CI_WORKSPACE="${MOBILE_CI_WORKSPACE:-${GITHUB_WORKSPACE:-$(dirname "$MCI_DIR")}}"
cd "$MOBILE_CI_WORKSPACE"
# fastlane and CocoaPods need a UTF-8 locale.
if [ "$(uname -s)" = Darwin ]; then export LC_ALL=en_US.UTF-8; else export LC_ALL=C.UTF-8; fi

if ! ruby -e 'exit(RUBY_VERSION.to_i >= 3)' 2>/dev/null; then
  echo "ERROR: Ruby 3.0 or newer is required (macOS's built-in Ruby is too old)" >&2; exit 1
fi

# Decide once, so every target in this run shares one version and build number.
# Only GitHub and GitLab hand over a decision from an earlier job.
if [ -z "${GITHUB_ACTIONS:-}${GITLAB_CI:-}" ]; then unset MOBILE_CI_RESOLVED; fi
if [ -z "${MOBILE_CI_RESOLVED:-}" ]; then
  MOBILE_CI_RESOLVED="$(MOBILE_CI_PRINT=full ruby "$MCI_DIR/mobile_ci.rb" resolve)"
  export MOBILE_CI_RESOLVED
  # CIs that can't switch their cache off per run: a protected build ignores it.
  if ruby -rjson -e 'exit(JSON.parse(ENV["MOBILE_CI_RESOLVED"])["protected"] ? 0 : 1)'; then
    MOBILE_CI_CACHE="$(mktemp -d)"; export MOBILE_CI_CACHE
    export GRADLE_USER_HOME="$MOBILE_CI_CACHE/gradle"
  fi
fi

mci_run() {
  local code=0
  ruby "$MCI_DIR/mobile_ci.rb" should-run "$1" || code=$?
  if [ "$code" -eq 3 ]; then echo "Nothing to do for $1"; return 0; fi
  [ "$code" -eq 0 ] || exit "$code"
  # shellcheck source=ci/setup.sh
  source "$MCI_DIR/setup.sh" "$1"
  case "$1" in
    checks) ruby "$MCI_DIR/mobile_ci.rb" checks ;;
    *-build) ruby "$MCI_DIR/mobile_ci.rb" build "${1%-build}" ;;
    *-release) ruby "$MCI_DIR/mobile_ci.rb" release "${1%-release}" ;;
    *) echo "ERROR: unknown target $1" >&2; exit 1 ;;
  esac
}

for target in "$@"; do
  case "$target" in
    android|ios) mci_run "$target-build"; mci_run "$target-release" ;;
    *) mci_run "$target" ;;
  esac
done
