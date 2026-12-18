#!/usr/bin/env bash
# render.sh <svg> <png> <bg: transparent|white|dark> [scale]
set -euo pipefail
svg="$1"; png="$2"; bg="$3"; scale="${4:-1}"
read -r w h < <(python3 -c "import re,sys;s=open(sys.argv[1]).read();v=re.search(r'viewBox=\"0 0 ([\d.]+) ([\d.]+)\"',s);print(int(float(v[1])),int(float(v[2])))" "$svg")
case "$bg" in transparent) col=00000000; css="transparent";; white) col=ffffffff; css="#ffffff";; dark) col=111a22ff; css="#111a22";; esac
html="$(mktemp -d)/p.html"
printf '<html><body style="margin:0;background:%s"><img src="file://%s" style="display:block;width:%spx;height:%spx"></body></html>' "$css" "$(cd "$(dirname "$svg")" && pwd)/$(basename "$svg")" "$w" "$h" > "$html"
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --hide-scrollbars \
  --allow-file-access-from-files --default-background-color=$col --force-device-scale-factor="$scale" \
  --window-size="$w,$h" --screenshot="$png" "file://$html" >/dev/null 2>&1
