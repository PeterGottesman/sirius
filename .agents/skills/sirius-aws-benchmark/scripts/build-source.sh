#!/usr/bin/env bash
set -euo pipefail

usage() { echo "Usage: $0 SOURCE_BUNDLE_DIR NEW_CHECKOUT"; }
if [[ ${1:-} == --help ]]; then usage; exit; fi
if [[ $# != 2 ]]; then
  usage >&2
  exit 2
fi
source_dir=$(realpath "$1")
checkout=$(realpath -m "$2")
[[ ! -e $checkout ]] || { echo "Checkout already exists: $checkout" >&2; exit 2; }
expected=$(< "$source_dir/expected-revision")
git init --quiet "$checkout"
cd "$checkout"
git bundle verify "$source_dir/source.bundle"
git fetch "$source_dir/source.bundle" HEAD
git checkout --detach FETCH_HEAD
test "$(git rev-parse HEAD)" = "$expected"
git submodule update --init --depth=1 --jobs "${SUBMODULE_JOBS:-6}" \
  cucascade duckdb substrait sirius-duckdb/duckdb sirius-duckdb/extension-ci-tools sirius-duckdb/vcpkg
git submodule status
pixi run build-distributed
