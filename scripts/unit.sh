#!/bin/bash
# Build and run one unit-test configuration of a module.
#   unit.sh <name> <top module> <testbench.cpp> "<rtl files>" [NAME=VALUE ...]
# Every NAME=VALUE overrides a module parameter (-GNAME=VALUE) and is also given to the testbench (-DNAME=VALUE).
if [ $# -lt 4 ]; then
  echo 'usage: unit.sh <name> <top module> <testbench.cpp> "<rtl files>" [NAME=VALUE ...]'
  exit 2
fi
name=$1; top=$2; tb=$3; rtl=$4
shift 4

dir=build/unit_${name}$(printf '_%s' "$@" | tr -c 'A-Za-z0-9_' '_')
gflags=()
dflags=""
for p in "$@"; do
  gflags+=("-G$p")
  dflags="$dflags -D$p"
done
cflags=()
[ -n "$dflags" ] && cflags=(-CFLAGS "$dflags")

mkdir -p "$dir" "build/$name"      # some testbenches write files into build/<name>/
echo "== $name${*:+ $*} =="
if ! verilator --cc --exe --build -Wall --top-module "$top" "${gflags[@]}" --Mdir "$dir" -o unit_tb \
     "${cflags[@]}" $rtl "$tb" > "$dir/build.log" 2>&1; then
  cat "$dir/build.log"
  exit 1
fi
grep '%Warning' "$dir/build.log"
"./$dir/unit_tb"
