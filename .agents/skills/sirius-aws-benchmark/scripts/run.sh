#!/usr/bin/env bash
# Run through the distributed gateway on a single EC2 instance.
set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
Usage: CHECKOUT=/path/to/sirius bash run.sh OUTPUT_DIR [query numbers ...]
Run this script under the CHECKOUT's Pixi environment. TPC-H defaults to Q1–Q22.
Options in the environment:
  WORK_DIR             Shared staging directory (required)
  DATA_REGION          Region of the instance and dataset (required)
  DATA_URI             Regional S3 Parquet prefix (required)
  SCALE_FACTOR         TPC-H scale factor (required for the built-in workload)
  GPU_IDS              Comma-separated NVIDIA GPU indices or all (default all)
  TABLES               Space-separated dataset view names (default the eight TPC-H tables)
  LOCAL_TABLES         Space-separated subset to stage locally (default empty)
  QUERY_DIR            Directory of custom q<N>.sql files (default the checkout's TPC-H SQL)
  QUERY_COUNT          Number of numbered files in QUERY_DIR (required with QUERY_DIR)
  CONFIG_FILE          Worker YAML (default: assets/worker-defaults.yaml in the skill)
  SESSION_SQL          Optional SQL settings file. Its contents appear in the result archive.
  STATEMENT_TIMEOUT    Override the gateway's statement timeout in seconds
  CONTINUE_ON_QUERY_ERROR  Run the remaining queries after a failure (set to 1)
EOF
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  usage
  exit
fi

: "${CHECKOUT:?set CHECKOUT to a built Sirius checkout}"
: "${DATA_REGION:?set DATA_REGION to the S3 bucket and instance region}"
: "${DATA_URI:?resolve DATA_URI with dataset.py}"
: "${WORK_DIR:?set WORK_DIR to a staging directory on the instance}"
[[ $# -gt 0 ]] || { usage >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
checkout=$(realpath "$CHECKOUT")
out=$(realpath -m "$1")
shift
scale=${SCALE_FACTOR:-}
if [[ -n ${QUERY_DIR:-} ]]; then
  query_dir=$(realpath "$QUERY_DIR")
  query_count=${QUERY_COUNT:-}
else
  [[ $scale =~ ^[1-9][0-9]*$ ]] || { echo 'TPC-H requires a positive integer SCALE_FACTOR.' >&2; exit 2; }
  query_dir=$checkout/test/tpch_performance/tpch_queries/orig
  query_count=22
fi
[[ $query_count =~ ^[1-9][0-9]{0,2}$ ]] || { echo 'QUERY_COUNT must be between 1 and 999.' >&2; exit 2; }
queries=("$@")
if [[ ${#queries[@]} == 0 ]]; then
  mapfile -t queries < <(seq 1 "$query_count")
fi
for query in "${queries[@]}"; do
  [[ $query =~ ^[1-9][0-9]{0,2}$ && $query -le $query_count && -s $query_dir/q$query.sql ]] || {
    echo "Invalid query or missing SQL file: $query" >&2; exit 2;
  }
done
if [[ $(printf '%s\n' "${queries[@]}" | sort -u | wc -l) -ne ${#queries[@]} ]]; then
  echo 'Specify each query at most once per run.' >&2
  exit 2
fi

read -ra tables <<< "${TABLES-customer lineitem orders part partsupp supplier nation region}"
read -ra local_tables <<< "${LOCAL_TABLES:-}"
declare -A table_set=() local_set=()
for table in "${tables[@]}"; do
  [[ $table =~ ^[a-z_][a-z0-9_]*$ && ! ${table_set[$table]+set} ]] || {
    echo "Invalid or duplicate table: $table" >&2; exit 2;
  }
  table_set[$table]=1
done
[[ ${#tables[@]} -gt 0 ]] || { echo 'TABLES must list at least one table.' >&2; exit 2; }
for table in "${local_tables[@]}"; do
  [[ $table =~ ^[a-z_][a-z0-9_]*$ && ${table_set[$table]+set} && ! ${local_set[$table]+set} ]] || {
    echo "LOCAL_TABLES must be a subset of TABLES without duplicates: $table" >&2; exit 2;
  }
  local_set[$table]=1
done

gpu_ids=${GPU_IDS:-${SIRIUS_NODE_GPUS:-all}}
detected=$(nvidia-smi --query-gpu=index --format=csv,noheader,nounits)
if [[ $gpu_ids == all ]]; then gpu_ids=$(paste -sd, <<< "$detected"); fi
[[ $gpu_ids =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo 'GPU_IDS must contain NVIDIA GPU indices or all.' >&2; exit 2; }
IFS=, read -ra gpus <<< "$gpu_ids"
declare -A seen_gpus=()
for gpu in "${gpus[@]}"; do
  if ! grep -Fxq "$gpu" <<< "$detected" || [[ ${seen_gpus[$gpu]+set} ]]; then
    echo "GPU $gpu is unavailable or listed twice." >&2
    exit 2
  fi
  seen_gpus[$gpu]=1
done

work_dir=$(realpath -m "$WORK_DIR")
data_uri=${DATA_URI%/}
s3_path=${data_uri#s3://}
[[ $data_uri =~ ^s3://[a-z0-9][a-z0-9.-]*/[a-zA-Z0-9/_.-]+$ &&
  /$s3_path/ != */../* && /$s3_path/ != */./* && $s3_path != *//* ]] || {
  echo 'DATA_URI must be an S3 dataset prefix without path traversal.' >&2; exit 2;
}
stage=$work_dir/data/$s3_path

mkdir -p "$(dirname "$out")" "$stage"
mkdir "$out"
mkdir "$out/spill" "$out/private"
raw=$out/private
aws_region=(--region "$DATA_REGION" --no-cli-pager)
for table in "${local_tables[@]}"; do
  aws "${aws_region[@]}" s3 sync --only-show-errors --exclude '*' --include '*.parquet' "$data_uri/$table/" "$stage/$table/"
  compgen -G "$stage/$table/*.parquet" >/dev/null
done

export SIRIUS_CONFIG_FILE=$out/config.yaml
python3 "$here/configure.py" "${CONFIG_FILE:-$here/../assets/worker-defaults.yaml}" "$SIRIUS_CONFIG_FILE" \
  --gpu-ids "$gpu_ids" --spill-dir "$out/spill"

python3 - "$query_dir" "$out/run.sql" "$data_uri" "$stage" "$scale" "${tables[*]}" "${local_tables[*]}" "${queries[@]}" <<'PY'
from decimal import Decimal
from pathlib import Path
import os
import re
import sys

query_dir, output, s3, stage, scale, tables, local_tables, *queries = sys.argv[1:]
query_dir = Path(query_dir)
local_tables = set(local_tables.split())
with open(output, "w") as file:
    print(".mode csv\n.timer on", file=file)
    if setup := os.environ.get("SESSION_SQL"):
        print(Path(setup).read_text(), file=file)
    for table in tables.split():
        root = stage if table in local_tables else s3
        pattern = f"{root}/{table}/*.parquet".replace("'", "''")
        print(f'''CREATE VIEW "{table}" AS FROM read_parquet('{pattern}');''', file=file)
    if os.environ.get("CONTINUE_ON_QUERY_ERROR") == "1":
        print(".bail off", file=file)
    for number in queries:
        sql = (query_dir / f"q{number}.sql").read_text().strip()
        if number == "11" and not os.environ.get("QUERY_DIR"):
            fraction = f"{Decimal('0.0001') / Decimal(scale):.10f}"
            sql, replacements = re.subn(r"\*\s*0\.00001\b", f"* {fraction}", sql)
            if replacements != 1:
                raise ValueError("Could not locate the original Q11 scale fraction.")
        print(f".shell date -u +'TS Q{number} begin %s.%N'", file=file)
        print(f"SELECT 'Q{number} run 1' AS marker;", file=file)
        print(sql.rstrip(";") + ";", file=file)
        print(f".shell date -u +'TS Q{number} end %s.%N'", file=file)
    print(".bail on", file=file)
    print("FROM sirius_gateway_status();", file=file)
PY

cd "$checkout"
export TZ=UTC
export SIRIUS_CLUSTER=benchmark-$(date -u +%Y%m%d%H%M%S)-$$
export SIRIUS_NODE_GPUS=$gpu_ids SIRIUS_GATEWAY_MIN_RANKS=${#gpus[@]}
# Older distributed revisions use the worker names for these launcher settings.
export SIRIUS_GATEWAY_MIN_WORKERS=$SIRIUS_GATEWAY_MIN_RANKS
export SIRIUS_GATEWAY_JOIN_WAIT=${SIRIUS_GATEWAY_JOIN_WAIT:-180}
export SIRIUS_RANK_LOG_ROOT=$raw/worker-logs SIRIUS_WORKER_LOG_ROOT=$raw/worker-logs
export SIRIUS_LOG_LEVEL=${SIRIUS_LOG_LEVEL:-info}
if [[ ${STATEMENT_TIMEOUT+x} ]]; then export SIRIUS_GATEWAY_STATEMENT_TIMEOUT=$STATEMENT_TIMEOUT; fi
state=$HOME/.sirius/gateways/$SIRIUS_CLUSTER
node_state=/tmp/sirius_node_${USER:-$(id -un)}_$SIRIUS_CLUSTER
secret=''
gateway_pid=''
node_pid=''
client_pid=''
sampler_pid=''

cleanup() {
  for pid in "$client_pid" "$node_pid" "$gateway_pid" "$sampler_pid"; do
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; fi
  done
  for pid in "$client_pid" "$node_pid" "$gateway_pid" "$sampler_pid"; do
    if [[ -n $pid ]]; then wait "$pid" 2>/dev/null || true; fi
  done
  for rank_log in "$node_state"/{rank_*/rank.log,worker_*/worker.log}; do
    if [[ -f $rank_log ]]; then
      rank_dir=${rank_log%/*}
      cp -- "$rank_log" "$raw/${rank_dir##*/}.bootstrap.log" || true
    fi
  done
  if [[ -n $secret ]]; then rm -f -- "$secret"; fi
  rm -rf -- "$state" "$node_state"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

{
  date -u
  git log -1 --format='%H %s'
  git status --short --untracked-files=no
  printf 'dataset %s\nregion %s\nscale %s\ngpus %s\n' "$data_uri" "$DATA_REGION" "$scale" "$gpu_ids"
  nvidia-smi --query-gpu=index,name,memory.total,driver_version --format=csv
  nvidia-smi topo -m
  lscpu
  free -h
  df -h "$out"
  ip route show default
} > "$out/environment.txt"
iface=$(ip route show default | awk 'NR == 1 {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); break}}')
if [[ -z $iface || ! -r /sys/class/net/$iface/statistics/rx_bytes ]]; then
  echo 'Could not identify the default-route interface for S3 diagnostics.' >&2
  exit 1
fi

snapshot() {
  {
    date -u
    uname -r
    ss -s
    nstat -az
    ethtool -i "$iface" || true
    ethtool -S "$iface" || true
  } > "$out/network-$1.txt" 2>&1
}
snapshot before

# Credentials come from the AWS CLI credential chain. Keep the SQL in a private
# tmpfs file, and supply it separately from the captured benchmark SQL.
secret=$(mktemp /dev/shm/sirius-benchmark.XXXXXXXX)
aws "${aws_region[@]}" configure export-credentials --format process |
  python3 -c '
import json
import sys

creds = json.load(sys.stdin)
region, scope = sys.argv[1:]
settings = [("KEY_ID", creds["AccessKeyId"]), ("SECRET", creds["SecretAccessKey"]),
            ("REGION", region), ("SCOPE", scope)]
if creds.get("SessionToken"):
    settings.append(("SESSION_TOKEN", creds["SessionToken"]))
def literal(value):
    return chr(39) + value.replace(chr(39), chr(39) * 2) + chr(39)

print("CREATE SECRET benchmark_s3 (TYPE S3, PROVIDER CONFIG, " +
      ", ".join(f"{key} {literal(value)}" for key, value in settings) + ");")
' "$DATA_REGION" "$data_uri/" > "$secret"

ulimit -n 1048576 2>/dev/null || true
ulimit -l unlimited 2>/dev/null || true
scripts/sirius_gateway.sh --serve 0 "${SIRIUS_GATEWAY_PORT:-9494}" "$raw/gateway" > "$raw/gateway.out" 2>&1 &
gateway_pid=$!
deadline=$((SECONDS + 90))
until [[ -s $state/gateway.conf ]] && (
    source "$state/gateway.conf"
    exec 3<> "/dev/tcp/${gateway%:*}/${gateway##*:}"
) 2>/dev/null; do
  (( SECONDS < deadline )) || { echo "Gateway did not listen within 90 seconds." >&2; exit 1; }
  kill -0 "$gateway_pid" 2>/dev/null || { echo "Gateway exited; see $raw/gateway.out" >&2; exit 1; }
  sleep 1
done
scripts/sirius_node.sh --check --data "$stage" > "$raw/node-check.out" 2>&1
scripts/sirius_node.sh > "$raw/node.out" 2>&1 &
node_pid=$!

bash "$here/sample.sh" "$iface" "$gpu_ids" > "$out/samples.csv" &
sampler_pid=$!
scripts/sirius_client.sh -bail < <(cat "$secret" "$out/run.sql") > "$raw/client.txt" 2>&1 &
client_pid=$!
rc=0
wait "$client_pid" || rc=$?
client_pid=''
ready=$(awk '/,up,ready,/ {count++} END {print count + 0}' "$raw/client.txt")
printf '%s\n' "$ready" > "$out/workers-ready.txt"
if [[ $rc == 0 && $ready != ${#gpus[@]} ]]; then
  echo "Expected ${#gpus[@]} ready workers, found $ready." >&2
  rc=1
fi
snapshot after
cleanup
trap - EXIT

printf 'Client exit status %s\n' "$rc" > "$out/status.txt"
if ! python3 "$here/summarize.py" "$out"; then
  rc=1
fi
printf 'Run exit status %s\n' "$rc" >> "$out/status.txt"
printf 'Run directory %s\n' "$out"
exit "$rc"
