#!/usr/bin/env bash
# Sourced by run.sh. Uses what the runner already has and installs the rest
# into a cacheable folder. Works on Linux and macOS (including bash 3.2).

MCI_CACHE="${MOBILE_CI_CACHE:-$PWD/.mobile-ci-cache}"
mkdir -p "$MCI_CACHE"
case "$(uname -s)" in Darwin) MCI_OS=darwin ;; *) MCI_OS=linux ;; esac
case "$(uname -m)" in arm64|aarch64) MCI_ARCH=arm64 ;; *) MCI_ARCH=x64 ;; esac

mci_sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

mci_node() {
  # An exact version (24.24.0) or a major (24).
  local have="" folder="v$1"
  if command -v node >/dev/null; then have="$(node -p process.versions.node)"; fi
  case "$1" in *.*.*) ;; *) folder="latest-v$1.x"; have="${have%%.*}" ;; esac
  if [ "$have" = "$1" ]; then return; fi
  local dir="$MCI_CACHE/node-$1" base="https://nodejs.org/dist/$folder" line sum file
  if [ ! -x "$dir/bin/node" ]; then
    line="$(curl -fsSL --retry 3 "$base/SHASUMS256.txt" | grep -- "-$MCI_OS-$MCI_ARCH.tar.gz$")"
    sum="${line%% *}"; file="${line##* }"
    curl -fsSL --retry 3 "$base/$file" -o "$MCI_CACHE/node.tgz"
    [ "$(mci_sha256 "$MCI_CACHE/node.tgz")" = "$sum" ] || { echo "ERROR: Node checksum mismatch" >&2; exit 1; }
    # Unpack aside then move, so a cancelled job can't leave half a Node in the cache.
    rm -rf "$dir" "$dir.tmp"; mkdir -p "$dir.tmp"
    tar -xzf "$MCI_CACHE/node.tgz" -C "$dir.tmp" --strip-components=1
    mv "$dir.tmp" "$dir"; rm "$MCI_CACHE/node.tgz"
  fi
  export PATH="$dir/bin:$PATH"
}

mci_flutter() {
  local dir="$MCI_CACHE/flutter-$1"
  # Full history without file contents: Flutter reads its version from git tags.
  if [ ! -x "$dir/bin/flutter" ]; then
    rm -rf "$dir" "$dir.tmp"
    git clone --quiet --filter=blob:none --branch "$1" https://github.com/flutter/flutter.git "$dir.tmp"
    mv "$dir.tmp" "$dir"
  else
    # A cached channel would never move forward by itself. Exact versions stay put.
    case "$1" in stable|beta|main|master) git -C "$dir" pull --quiet --ff-only || echo "WARNING: using the cached Flutter $1" ;; esac
  fi
  # The default version's commit is known, so a moved tag is caught.
  if [ "$1" = 3.50.4 ] && [ "$(git -C "$dir" rev-parse HEAD)" != fd84ba6db81a704a5cc59ea539c3ecc244c930b3 ]; then
    echo "ERROR: Flutter 3.50.4 is not the commit it should be" >&2; exit 1
  fi
  export PATH="$dir/bin:$PATH"
  export PUB_CACHE="$MCI_CACHE/pub"
  flutter --disable-analytics >/dev/null 2>&1 || true
  flutter --version
}

mci_java() {
  local home="" candidate var
  for var in "JAVA_HOME_$1_X64" "JAVA_HOME_$1_arm64" "JAVA_HOME_$1_ARM64"; do
    [ -n "$home" ] || home="${!var:-}"
  done
  if [ -z "$home" ] && [ "$MCI_OS" = darwin ]; then
    home="$(/usr/libexec/java_home -v "$1" 2>/dev/null || true)"
  fi
  if [ -z "$home" ]; then
    for candidate in /usr/lib/jvm/java-"$1"-openjdk-* /usr/lib/jvm/temurin-"$1"-*; do
      if [ -x "$candidate/bin/java" ]; then home="$candidate"; break; fi
    done
  fi
  if [ -n "$home" ]; then
    export JAVA_HOME="$home" PATH="$home/bin:$PATH"
  elif command -v java >/dev/null; then
    echo "WARNING: Java $1 not found, using the runner's default"
  else
    echo "ERROR: Java $1 is not installed on this runner" >&2; exit 1
  fi
}

mci_android() {
  export ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  # Google publishes no checksum for a direct download, so use only an SDK the runner already has.
  if [ -z "$ANDROID_HOME" ] || [ ! -d "$ANDROID_HOME" ]; then
    echo "ERROR: The Android SDK is not installed on this runner. Install it and set ANDROID_HOME" >&2; exit 1
  fi
  export ANDROID_SDK_ROOT="$ANDROID_HOME"
  # Accepts Google's SDK licences so Gradle can fetch the versions your app asks for.
  if [ -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]; then
    (yes 2>/dev/null || true) | "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null 2>&1 || true
  fi
}

mci_xcode() {
  local app
  for app in "/Applications/Xcode_$1.app" "/Applications/Xcode-$1.app" "/Applications/Xcode_$1.0.app"; do
    if [ -d "$app" ]; then export DEVELOPER_DIR="$app/Contents/Developer"; return; fi
  done
  echo "ERROR: Xcode $1 is not installed on this runner" >&2; exit 1
}

mci_js_package_manager() {
  if [ -n "${1:-}" ]; then
    command -v bun >/dev/null || npm install --global bun@1.5.0
  else
    command -v corepack >/dev/null || npm install --global corepack@0.37.0
    export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
    mkdir -p "$MCI_CACHE/bin"
    corepack enable --install-directory "$MCI_CACHE/bin"
    export PATH="$MCI_CACHE/bin:$PATH"
  fi
}

mci_gems() {
  export BUNDLE_GEMFILE="$MCI_DIR/Gemfile"
  export BUNDLE_PATH="${BUNDLE_PATH:-$MCI_CACHE/gems}"
  if ! command -v bundle >/dev/null; then
    gem install --user-install --no-document bundler -v 4.0.18
    PATH="$(ruby -e 'print Gem.user_dir')/bin:$PATH"; export PATH
  fi
  # With a committed lockfile, install exactly that or fail.
  if [ -f "$MCI_DIR/Gemfile.lock" ]; then export BUNDLE_FROZEN=true; fi
  bundle check >/dev/null 2>&1 || bundle install --jobs 4 --retry 3
}

mci_setup() {
  local FLUTTER="" NODE="" BUN="" JAVA="" ANDROID="" XCODE="" GEMS="" needs line
  needs="$(ruby "$MCI_DIR/mobile_ci.rb" tools "$1")"
  while IFS= read -r line; do
    case "$line" in
      FLUTTER=*) FLUTTER="${line#*=}" ;; NODE=*) NODE="${line#*=}" ;; BUN=*) BUN=1 ;;
      JAVA=*) JAVA="${line#*=}" ;; ANDROID=*) ANDROID=1 ;; XCODE=*) XCODE="${line#*=}" ;; GEMS=*) GEMS=1 ;;
    esac
  done <<< "$needs"
  if [ -n "$JAVA" ]; then mci_java "$JAVA"; fi
  if [ -n "$ANDROID" ]; then mci_android; fi
  if [ -n "$NODE" ]; then mci_node "$NODE"; mci_js_package_manager "$BUN"; fi
  if [ -n "$FLUTTER" ]; then mci_flutter "$FLUTTER"; fi
  if [ -n "$XCODE" ]; then mci_xcode "$XCODE"; fi
  if [ -n "$GEMS" ]; then mci_gems; fi
}

mci_setup "$1"
