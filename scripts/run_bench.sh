#!/bin/bash
# run_bench.sh - benchmark CPU, memori, disk, dan jaringan.
# Script yang SAMA dijalankan di tiga lingkungan (di dalam lingkungan itu sendiri).
#
# Pemakaian:  ./run_bench.sh <baremetal|docker|vbox> [jumlah_iterasi]
# Contoh uji: IPERF_SERVER=127.0.0.1 ./run_bench.sh baremetal 3
# Contoh penuh: IPERF_SERVER=127.0.0.1 ./run_bench.sh baremetal

set -u

ENV_NAME="${1:-}"
case "$ENV_NAME" in
  baremetal|docker|vbox) ;;
  *) echo "Pakai: $0 <baremetal|docker|vbox> [jumlah_iterasi]"; exit 1 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/config.env" ] && source "$SCRIPT_DIR/config.env"

ITERATIONS="${2:-${ITERATIONS:-30}}"
CPU_THREADS="${CPU_THREADS:-2}"
CPU_SET="${CPU_SET:-0,2}"
SYSBENCH_TIME="${SYSBENCH_TIME:-10}"
FIO_RUNTIME="${FIO_RUNTIME:-10}"
FIO_SIZE="${FIO_SIZE:-1G}"
IPERF_TIME="${IPERF_TIME:-10}"
SLEEP_BETWEEN="${SLEEP_BETWEEN:-5}"
IPERF_SERVER="${IPERF_SERVER:-}"
FIO_DIR="${FIO_DIR:-$SCRIPT_DIR/fio_test}"
OUT="${OUT_BASE:-$SCRIPT_DIR/../results}/$ENV_NAME"

# Hanya bare-metal yang dikunci ke core tertentu lewat taskset.
# Docker dikunci lewat --cpuset-cpus, VirtualBox lewat taskset pada proses VBoxHeadless.
PIN=""
if [ "$ENV_NAME" = "baremetal" ]; then
  PIN="taskset -c $CPU_SET"
fi

for tool in sysbench fio; do
  command -v "$tool" >/dev/null || { echo "$tool belum terpasang"; exit 1; }
done
if [ -n "$IPERF_SERVER" ]; then
  command -v iperf3 >/dev/null || { echo "iperf3 belum terpasang"; exit 1; }
else
  echo "PERINGATAN: IPERF_SERVER kosong, tes jaringan dilewati."
fi

mkdir -p "$OUT" "$FIO_DIR"

{
  echo "env=$ENV_NAME"
  echo "start=$(date -Is)"
  echo "iterations=$ITERATIONS cpu_threads=$CPU_THREADS cpu_set=$CPU_SET"
  echo "sysbench_time=$SYSBENCH_TIME fio_runtime=$FIO_RUNTIME fio_size=$FIO_SIZE iperf_time=$IPERF_TIME"
  echo "iperf_server=$IPERF_SERVER fio_dir=$FIO_DIR"
  echo "governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null)"
  uname -a
  sysbench --version
  fio --version
  iperf3 --version 2>/dev/null | head -1
} > "$OUT/meta.txt"

# Pencatat suhu (hanya bare-metal, karena sensor tidak tersedia di container/VM)
if [ "$ENV_NAME" = "baremetal" ] && command -v sensors >/dev/null; then
  ( while true; do
      echo "$(date +%T) $(sensors 2>/dev/null | grep -iE 'Tctl|temp1' | head -1)"
      sleep 5
    done ) > "$OUT/suhu.log" &
  TEMP_PID=$!
  trap 'kill $TEMP_PID 2>/dev/null' EXIT
fi

run_once() {
  local d="$1" s="$2"

  $PIN sysbench cpu --cpu-max-prime=20000 --threads="$CPU_THREADS" \
      --time="$SYSBENCH_TIME" run > "$d/cpu_$s.txt" 2>&1

  $PIN sysbench memory --memory-block-size=1M --memory-total-size=1000G \
      --threads="$CPU_THREADS" --time="$SYSBENCH_TIME" run > "$d/mem_$s.txt" 2>&1

  local t name rw bs qd
  for t in seqread:read:1M:1 seqwrite:write:1M:1 randread:randread:4k:32 randwrite:randwrite:4k:32; do
    IFS=: read -r name rw bs qd <<< "$t"
    $PIN fio --name="$name" --filename="$FIO_DIR/fio.dat" --rw="$rw" --bs="$bs" \
        --iodepth="$qd" --ioengine=libaio --direct=1 --size="$FIO_SIZE" \
        --runtime="$FIO_RUNTIME" --time_based --numjobs=1 --group_reporting \
        --output-format=json > "$d/fio_${name}_$s.json" 2> "$d/fio_${name}_$s.err"
  done

  if [ -n "$IPERF_SERVER" ]; then
    $PIN iperf3 -c "$IPERF_SERVER" -t "$IPERF_TIME" -J > "$d/net_$s.json" 2>&1
  fi
}

echo "[$ENV_NAME] warm-up (hasil tidak disimpan)..."
WU="$(mktemp -d)"
run_once "$WU" "warmup"
rm -rf "$WU"

for i in $(seq 1 "$ITERATIONS"); do
  s=$(printf "%02d" "$i")
  echo "[$ENV_NAME] iterasi $s/$ITERATIONS  jam $(date +%T)"
  run_once "$OUT" "$s"
  sleep "$SLEEP_BETWEEN"
done

rm -rf "$FIO_DIR"
find "$OUT" -name '*.err' -empty -delete 2>/dev/null
echo "end=$(date -Is)" >> "$OUT/meta.txt"
echo "Selesai. Hasil ada di: $OUT"
