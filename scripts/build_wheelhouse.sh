#!/usr/bin/env bash
# Download the wheels the pipeline pods install into ./wheelhouse. The step
# image already has every other package, so this is only kfp (pure Python,
# installed by KFP with --no-deps). Pipeline steps install from the in-cluster
# package cache and never reach PyPI.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p wheelhouse
.venv/bin/pip download --dest wheelhouse --no-deps --only-binary=:all: \
  --retries 10 --timeout 120 --progress-bar off -r pipeline/requirements.txt
echo "wheelhouse: $(ls wheelhouse | wc -l) files, $(du -sh wheelhouse | cut -f1)"
