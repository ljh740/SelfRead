#!/bin/sh
set -eu

root=$(CDPATH='' cd "$(dirname "$0")/.." && pwd)
if [ "$#" -eq 0 ]; then
    cd "$root"
    set -- SelfRead SelfReadTests
fi
exec swift format lint --configuration "$root/.swift-format" --strict --recursive -- "$@"
