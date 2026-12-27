#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$ROOT/.build/tests" "$ROOT/.build/cache"
swiftc -module-cache-path "$ROOT/.build/cache" -parse-as-library -target arm64-apple-macos14.0 "$ROOT/Sources/Core.swift" "$ROOT/Tests/HealthTests.swift" -o "$ROOT/.build/tests/health-tests" -framework IOKit -framework CryptoKit
"$ROOT/.build/tests/health-tests" "$@"
clang -arch arm64 -mmacosx-version-min=14.0 "$ROOT/Sources/AuthorizationBridge.c" "$ROOT/Tests/AuthorizationTests.c" -o "$ROOT/.build/tests/authorization-tests" -framework Security
"$ROOT/.build/tests/authorization-tests"

clang++ -std=c++11 -arch arm64 -mmacosx-version-min=14.0 "$ROOT/Tests/PlextorTemperatureTests.cpp" -o "$ROOT/.build/tests/plextor-temperature-tests"
"$ROOT/.build/tests/plextor-temperature-tests"
