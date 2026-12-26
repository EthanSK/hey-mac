#!/bin/zsh
# The shared playback service over a real local socket and separate processes, with synthetic
# audio. No tap, output, permission prompt or running app is used. — Claude Opus 5.6
set -euo pipefail
cd "${0:A:h:h}"
build_dir="${HELLOCHAT_BUILD_DIR:-$PWD/.build.noindex}"
mkdir -p "$build_dir"
detector=Sources/CodexVoiceChangeDetector
swift build --package-path "$detector" --scratch-path "$build_dir/detector" --product CodexVoiceChangeDetector
detector_bin="$(swift build --package-path "$detector" --scratch-path "$build_dir/detector" --show-bin-path)"
swiftc -swift-version 5 -parse-as-library -warnings-as-errors -module-name PlaybackServiceTests \
    Sources/ReplyPlayback/*.swift Tests/PlaybackServiceTests.swift -o "$build_dir/PlaybackServiceTests" \
    -I "$detector_bin" -I "$detector_bin/Modules" "$detector_bin/libCodexVoiceChangeDetector.a" -lsqlite3
# Another app needs this one file and nothing else from here.
swiftc -swift-version 5 -parse-as-library -warnings-as-errors \
    Sources/ReplyPlayback/PlaybackClient.swift Tests/PlaybackClientTool.swift -o "$build_dir/PlaybackClientTool"
# A Unix socket path has 104 bytes. Keep this tiny fixture inside the checkout, not in deep scratch.
mkdir -p "$PWD/work/ps.noindex"
fixture=$(mktemp -d "${PWD:A}/work/ps.noindex/XXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
"$build_dir/PlaybackServiceTests" "$build_dir/PlaybackClientTool" "$fixture"
