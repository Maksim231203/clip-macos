#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/checks
swiftc -swift-version 5 -parse-as-library Sources/Clip/History.swift Sources/Clip/DragPayload.swift Tests/ClipTests/HistoryTests.swift -o .build/checks/history-tests
.build/checks/history-tests
