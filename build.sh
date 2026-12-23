#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --product ring-demo -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PWD/Info.plist"
