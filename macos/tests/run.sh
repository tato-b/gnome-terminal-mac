#!/bin/bash
# Runs the tests on the built app: macos/tests/run.sh [NAME...]
# GT_TEST_APP is another app to test, like the installed one.
source "$(dirname "${BASH_SOURCE[0]}")/env.sh" || exit
export APP T
trap unregister_build EXIT
python3 "$here/tests/test_app.py" "$@"
