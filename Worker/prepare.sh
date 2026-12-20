#!/bin/bash
# No user-site Python packages or repository-local modules during verification.
set -euo pipefail
cd "$(dirname "$0")"
exec python3 -I -B -S prepare.py "$@"
