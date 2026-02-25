#!/usr/bin/env bash
set -euo pipefail

# Single-file repro for comparing:
#   mov x2, x1
#   add x2, x1, #0
#
# This script:
# 1) generates a tiny benchmark C file
# 2) compiles it
# 3) runs perf for mov/add0 modes
# 4) reports cycles/op
#
# Usage:
#   ./mov_vs_add0_onefile.sh [iters] [reps] [runs]
# Example:
#   ./mov_vs_add0_onefile.sh 3000000 30 3

ITERS="${1:-3000000}"
REPS="${2:-30}"
RUNS="${3:-3}"
OPS_TOTAL=$((ITERS * 64 * REPS))

if ! command -v perf >/dev/null 2>&1; then
  echo "ERROR: perf not found." >&2
  exit 1
fi
if ! command -v gcc >/dev/null 2>&1; then
  echo "ERROR: gcc not found." >&2
  exit 1
fi

PARANOID="$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo "unknown")"
if [[ "$PARANOID" != "unknown" ]] && (( PARANOID > 1 )); then
  cat >&2 <<EOF
ERROR: perf_event_paranoid=$PARANOID blocks hardware cycle counters.
Run:
  sudo sysctl -w kernel.perf_event_paranoid=-1
EOF
  exit 1
fi

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

cat > "$TMPDIR/mov_add0_hw_bench.c" <<'EOF'
#define _GNU_SOURCE
#include <inttypes.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t run_mov_chain(uint64_t iters) {
  uint64_t out;
  __asm__ volatile(
      "mov x1, #1\n\t"
      "mov x2, #0\n\t"
      "1:\n\t"
      ".rept 32\n\t"
      "mov x2, x1\n\t"
      "mov x1, x2\n\t"
      ".endr\n\t"
      "subs %x[it], %x[it], #1\n\t"
      "b.ne 1b\n\t"
      "mov %x[out], x1\n\t"
      : [it] "+r"(iters), [out] "=r"(out)
      :
      : "x1", "x2", "cc");
  return out;
}

static uint64_t run_add0_chain(uint64_t iters) {
  uint64_t out;
  __asm__ volatile(
      "mov x1, #1\n\t"
      "mov x2, #0\n\t"
      "1:\n\t"
      ".rept 32\n\t"
      "add x2, x1, #0\n\t"
      "add x1, x2, #0\n\t"
      ".endr\n\t"
      "subs %x[it], %x[it], #1\n\t"
      "b.ne 1b\n\t"
      "mov %x[out], x1\n\t"
      : [it] "+r"(iters), [out] "=r"(out)
      :
      : "x1", "x2", "cc");
  return out;
}

static void pin_cpu0(void) {
  cpu_set_t set;
  CPU_ZERO(&set);
  CPU_SET(0, &set);
  (void)sched_setaffinity(0, sizeof(set), &set);
}

int main(int argc, char** argv) {
  uint64_t iters = (argc > 1) ? strtoull(argv[1], NULL, 10) : 10000000ull;
  int reps = (argc > 2) ? atoi(argv[2]) : 10;
  const char* mode = (argc > 3) ? argv[3] : "mov";
  const uint64_t ops_total = iters * 64ull * (uint64_t)reps;
  volatile uint64_t sink = 0;

  pin_cpu0();
  sink ^= run_mov_chain(1000);
  sink ^= run_add0_chain(1000);

  if (strcmp(mode, "mov") == 0) {
    for (int r = 0; r < reps; ++r) sink ^= run_mov_chain(iters);
  } else if (strcmp(mode, "add0") == 0) {
    for (int r = 0; r < reps; ++r) sink ^= run_add0_chain(iters);
  } else {
    fprintf(stderr, "Unknown mode '%s' (expected mov/add0)\n", mode);
    return 2;
  }

  printf("mode=%s iters=%" PRIu64 " reps=%d ops_total=%" PRIu64 " sink=%" PRIu64 "\n",
         mode, iters, reps, ops_total, (uint64_t)sink);
  return 0;
}
EOF

gcc -O3 -march=native -o "$TMPDIR/mov_add0_hw_bench" "$TMPDIR/mov_add0_hw_bench.c"

echo "iters=$ITERS reps=$REPS runs=$RUNS ops_total=$OPS_TOTAL"
echo

run_mode() {
  local mode="$1"
  local sum="0"
  echo "=== $mode ==="
  for r in $(seq 1 "$RUNS"); do
    perf stat -x, -e cycles,instructions \
      "$TMPDIR/mov_add0_hw_bench" "$ITERS" "$REPS" "$mode" \
      >"$TMPDIR/${mode}_${r}.out" 2>"$TMPDIR/${mode}_${r}.perf"

    local cycles instr cpo ipo
    cycles="$(awk -F, '$3=="cycles" {gsub(/ /,"",$1); print $1}' "$TMPDIR/${mode}_${r}.perf")"
    instr="$(awk -F, '$3=="instructions" {gsub(/ /,"",$1); print $1}' "$TMPDIR/${mode}_${r}.perf")"
    cpo="$(awk -v c="$cycles" -v o="$OPS_TOTAL" 'BEGIN{printf("%.9f", c/o)}')"
    ipo="$(awk -v i="$instr" -v o="$OPS_TOTAL" 'BEGIN{printf("%.9f", i/o)}')"
    echo "run$r cycles=$cycles instructions=$instr cycles/op=$cpo instr/op=$ipo"
    sum="$(awk -v s="$sum" -v x="$cpo" 'BEGIN{printf("%.12f", s+x)}')"
  done
  local avg
  avg="$(awk -v s="$sum" -v n="$RUNS" 'BEGIN{printf("%.9f", s/n)}')"
  echo "avg cycles/op=$avg"
  echo
}

run_mode mov
run_mode add0
