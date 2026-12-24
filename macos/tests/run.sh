#!/bin/bash
# Runs the tests on the built app: macos/tests/run.sh [NAME...]
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit
export APP T
exec python3 "$here/tests/test_app.py" "$@"
