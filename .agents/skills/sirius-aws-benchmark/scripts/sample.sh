#!/usr/bin/env bash
set -euo pipefail
iface=$1
ids=$2
stats=/sys/class/net/$iface/statistics
printf 'epoch,nic_rx_bytes,nic_tx_bytes,tcp_retrans_segs,host_available_kib,cpu_busy_pct,cpu_softirq_pct'
IFS=, read -ra gpus <<< "$ids"
for gpu in "${gpus[@]}"; do printf ',gpu%s_util_pct,gpu%s_memory_mib' "$gpu" "$gpu"; done
printf '\n'
previous_total=0
previous_idle=0
previous_softirq=0
while :; do
  timestamp=$(date +%s.%N)
  retrans=$(awk '$1 == "Tcp:" {if (++n == 2) {print $13; exit}}' /proc/net/snmp)
  available=$(awk '$1 == "MemAvailable:" {print $2}' /proc/meminfo)
  read -r _ user nice system idle iowait irq softirq steal _ < /proc/stat
  idle=$((idle + iowait))
  total=$((user + nice + system + idle + irq + softirq + steal))
  busy_pct=''
  softirq_pct=''
  if ((previous_total > 0 && total > previous_total)); then
    interval=$((total - previous_total))
    busy_pct=$((100 * (interval - idle + previous_idle) / interval))
    softirq_pct=$((100 * (softirq - previous_softirq) / interval))
  fi
  previous_total=$total
  previous_idle=$idle
  previous_softirq=$softirq
  gpu=$(nvidia-smi --query-gpu=index,utilization.gpu,memory.used --format=csv,noheader,nounits --id="$ids" |
    tr -d ' ' | awk -F, -v ids="$ids" '
      { util[$1]=$2; memory[$1]=$3 }
      END {
        length_ids=split(ids, selected, ",")
        for (i=1; i<=length_ids; i++) {
          index_id=selected[i]
          printf "%s%s,%s", (i==1 ? "" : ","), util[index_id], memory[index_id]
        }
      }')
  printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$timestamp" "$(<"$stats/rx_bytes")" "$(<"$stats/tx_bytes")" \
    "$retrans" "$available" "$busy_pct" "$softirq_pct" "$gpu"
  sleep 2
done
