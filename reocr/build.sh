#!/bin/zsh
# Run once: sets up the Python environment and builds the Vision helper
set -e
cd "${0:A:h}"
[ -d .venv ] || "${PYTHON:-python3.13}" -m venv .venv
.venv/bin/pip install -q ndlocr-lite==2.0.0
swiftc -O -target arm64-apple-macosx26.0 ../Sources/Core.swift Sources/main.swift -o vision
echo OK
