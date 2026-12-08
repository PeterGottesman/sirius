#!/usr/bin/env bash
set -euo pipefail
umask 077

usage() {
  echo "Usage: $0 NEW_RESULTS_DIR --arm NAME CHECKOUT CONFIG [--arm NAME CHECKOUT CONFIG ...] [-- QUERY ...]"
  echo 'Set DATA_REGION, DATA_URI, WORK_DIR, GPU_IDS, SCALE_FACTOR and optionally REFERENCE_DIR in the environment.'
}

if [[ ${1:-} == --help ]]; then usage; exit; fi
if [[ $# -lt 5 ]]; then usage >&2; exit 2; fi
: "${DATA_REGION:?set the benchmark region}"
: "${DATA_URI:?resolve the dataset using dataset.py first}"
: "${WORK_DIR:?set a scratch directory on the benchmark instance}"
work=$(realpath -m "$WORK_DIR")
result=$(realpath -m "$1")
here=$(cd "$(dirname "$0")" && pwd)
shift
labels=() checkouts=() configs=()
declare -A seen=()
while [[ ${1:-} == --arm ]]; do
  if [[ $# -lt 4 || ! $2 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ || ${seen[$2]+set} ]]; then
    usage >&2
    exit 2
  fi
  seen[$2]=1
  labels+=("$2")
  checkout=$(realpath "$3")
  config=$(realpath "$4")
  if [[ ! -x $checkout/scripts/sirius_client.sh || ! -s $config ]]; then
    echo "Arm $2 needs a Distributed Sirius checkout and a worker YAML file." >&2
    exit 2
  fi
  checkouts+=("$checkout")
  configs+=("$config")
  shift 4
done
[[ ${#labels[@]} -gt 0 && ( $# == 0 || $1 == -- ) ]] || { usage >&2; exit 2; }
if (( $# > 0 )); then shift; fi
queries=("$@")
references=''
validation_options=()
if [[ -n ${REFERENCE_DIR:-} ]]; then references=$(realpath "$REFERENCE_DIR"); fi
if [[ -n ${QUERY_DIR:-} ]]; then validation_options+=(--custom); fi

mkdir -p -- "$work"
exec 9>"$work/benchmark.lock"
flock -n 9 || { echo "Another benchmark holds $work/benchmark.lock" >&2; exit 1; }
mkdir -- "$result"
printf 'arm,run_exit,validation\n' > "$result/matrix.csv"
status=0
for i in "${!labels[@]}"; do
  label=${labels[i]}
  checkout=${checkouts[i]}
  out=$result/$label
  rc=0
  validation=skipped
  (
    exec 9>&-
    cd "$checkout"
    export CHECKOUT=$checkout CONFIG_FILE=${configs[i]} WORK_DIR=$work
    export CONTINUE_ON_QUERY_ERROR=${CONTINUE_ON_QUERY_ERROR:-1}
    pixi run bash "$here/run.sh" "$out" "${queries[@]}"
  ) > "$result/$label.runner.log" 2>&1 || rc=$?
  if [[ -n $references && -s $out/queries.csv ]]; then
    validation=passed
    (
      cd "$checkout"
      pixi run python "$here/validate.py" "$checkout" "$out" "$references" "${validation_options[@]}"
    ) > "$out/validation.md" 2> "$result/$label.validation.log" || validation=failed
  fi
  printf '%s,%d,%s\n' "$label" "$rc" "$validation" >> "$result/matrix.csv"
  if [[ $rc != 0 || $validation == failed ]]; then status=1; fi
done
exit "$status"
