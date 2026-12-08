#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "Usage: $0 MATRIX_RESULTS_DIR > results.tar.gz" >&2
  exit 2
fi
cd "$1"
test -s matrix.csv
{
  printf 'matrix.csv\0'
  find . -mindepth 2 -maxdepth 2 -type f \( \
    -name config.yaml -o -name environment.txt -o -name network-before.txt -o -name network-after.txt \
    -o -name queries.csv -o -name run.sql -o -name s3-retries.csv -o -name samples.csv \
    -o -name status.txt -o -name validation.md -o -name workers-ready.txt \
  \) -print0
} | tar --null --no-recursion -czf - -T -
