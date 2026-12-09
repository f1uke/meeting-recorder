#!/usr/bin/env bash
# Builds and runs the live-typing check against the app's own Dictation sources. See main.swift.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"; root="$here/../../.."
out="${TMPDIR:-/tmp}/poopey-typing-check"
swiftc -O -swift-version 5 -o "$out" "$here/main.swift" "$here/Stubs.swift" \
    "$root/Meeting/Dictation/TextInjector.swift" "$root/Meeting/Dictation/PoopeyProtocol.swift" \
    "$root/Meeting/Dictation/PoopeySidecar.swift" "$root/Meeting/Dictation/MonoResampler.swift"
exec "$out" "$@"
