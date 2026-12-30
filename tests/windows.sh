#!/usr/bin/env bash
# Compile the production CLI and service against in-process fakes. No host
# adapters, graphics drivers, service manager, or restart commands are used.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "$PWD/tests/.windows.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp"/{wrl,gpu_performance_api}
touch "$tmp"/{windows.h,d3d12.h,dxgi1_2.h,reason.h,winsvc.h,wrl/client.h,gpu_performance_api/gpu_perf_api.h}
TMPDIR="$tmp" "${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -I"$tmp" tests/windows.cpp -o "$tmp/test"
"$tmp/test"
