#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
OUT=../../docs/brand; rm -rf "$OUT/png" && mkdir -p "$OUT/png"
for f in "$OUT"/svg/*.svg; do
  n=$(basename "$f" .svg)
  w=$(python3 -c "import re,sys;print(float(re.search(r'viewBox=\"0 0 ([\d.]+)',open(sys.argv[1]).read())[1]))" "$f")
  case $n in
    kyorux-favicon-16-32) sizes="16 32 48";;
    kyorux-favicon) sizes="64 180 192 512";;
    kyorux-symbol*) sizes="256 512 1024";;
    *) sizes="512 1024 2048";;
  esac
  for z in $sizes; do
    if [ "$z" -lt 256 ]; then
      # Chrome will not go below a ~256 px window: render large and downscale
      ./render.sh "$f" "$OUT/png/$n-$z.png" transparent 1
      sips -z "$z" "$z" "$OUT/png/$n-$z.png" >/dev/null
    else
      sc=$(python3 -c "print($z/$w)")
      ./render.sh "$f" "$OUT/png/$n-$z.png" transparent "$sc"
    fi
  done
done
