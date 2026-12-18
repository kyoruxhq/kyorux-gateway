#!/usr/bin/env bash
# Check the OpenResty patch set against an OpenResty source tree.
# See docs/maintenance/openresty.md.
#
# Usage (from the repository root):
#   kyorux/dev/openresty-patches.sh check <openresty-src-dir> [patch-dir]
#     Classifies every patch, applied cumulatively in Bazel's order to a
#     copy of the tree (the source tree is not modified):
#       INCLUDED   the change is already in the tree (applies in reverse)
#       APPLIES    applies forward with no offset or fuzz
#       DRIFT      applies forward but with offset/fuzz: regenerate it
#       CONFLICT   does not apply: port it by hand
#     Version directories in the patches (nginx-X/, ngx_lua-X/, ...) are
#     rewritten to the ones found in <openresty-src-dir>/bundle.
#   kyorux/dev/openresty-patches.sh apply <openresty-src-dir> [patch-dir]
#     Applies the whole set in Bazel's order (sorted names) to a copy of the
#     tree and fails on any offset, fuzz or failure. Use it before a PR.
set -euo pipefail

CMD=${1:-}; SRC=${2:-}; PATCHES=${3:-build/openresty/patches}
[ -n "$CMD" ] && [ -d "$SRC/bundle" ] || { sed -n '2,17p' "$0"; exit 2; }
SRC=$(cd "$SRC" && pwd); PATCHES=$(cd "$PATCHES" && pwd)

# component name -> versioned directory in this tree (e.g. ngx_lua -> ngx_lua-0.10.32rc7)
declare -A DIR
for d in "$SRC"/bundle/*/; do
  d=$(basename "$d")
  case $d in
    nginx-1.*)          DIR[nginx]=$d ;;
    ngx_lua-*)          DIR[ngx_lua]=$d ;;
    ngx_stream_lua-*)   DIR[ngx_stream_lua]=$d ;;
    LuaJIT-*)           DIR[LuaJIT]=$d ;;
    lua-cjson-*)        DIR[lua-cjson]=$d ;;
    lua-resty-core-*)   DIR[lua-resty-core]=$d ;;
  esac
done

rewrite() {
  sed -e "s#bundle/nginx-1\.[0-9.]*/#bundle/${DIR[nginx]}/#g" \
      -e "s#bundle/ngx_lua-[0-9.rc]*/#bundle/${DIR[ngx_lua]}/#g" \
      -e "s#bundle/ngx_stream_lua-[0-9.rc]*/#bundle/${DIR[ngx_stream_lua]}/#g" \
      -e "s#bundle/LuaJIT-2\.1-[0-9.]*/#bundle/${DIR[LuaJIT]}/#g" \
      -e "s#bundle/lua-cjson-[0-9.]*/#bundle/${DIR[lua-cjson]}/#g" \
      -e "s#bundle/lua-resty-core-[0-9.rc]*/#bundle/${DIR[lua-resty-core]}/#g" "$1"
}

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mapfile -t LIST < <(cd "$PATCHES" && ls | LC_ALL=C sort)

case $CMD in
  check)
    # cumulative, in Bazel's order: patches that apply are kept in the tree,
    # so later patches that build on them are judged correctly
    cp -r "$SRC" "$TMP/tree"
    for p in "${LIST[@]}"; do
      rewrite "$PATCHES/$p" > "$TMP/p"
      if (cd "$TMP/tree" && patch -p1 -R --dry-run -s -f < "$TMP/p" >/dev/null 2>&1); then
        st=INCLUDED
      elif out=$(cd "$TMP/tree" && patch -p1 --forward --dry-run -f < "$TMP/p" 2>&1); then
        if grep -qE 'offset|fuzz' <<<"$out"; then st=DRIFT; else st=APPLIES; fi
        (cd "$TMP/tree" && patch -p1 --forward -s -f < "$TMP/p" >/dev/null)
      else
        st=CONFLICT
      fi
      printf '%-9s %s\n' "$st" "$p"
    done ;;
  apply)
    cp -r "$SRC" "$TMP/tree"; bad=0
    for p in "${LIST[@]}"; do
      if ! out=$(cd "$TMP/tree" && patch -p1 -f < "$PATCHES/$p" 2>&1); then
        echo "FAILED  $p"; bad=1
      elif grep -qE 'offset|fuzz' <<<"$out"; then
        echo "DRIFT   $p"; bad=1
      fi
    done
    [ $bad = 0 ] && echo "all ${#LIST[@]} patches apply cleanly" || exit 1 ;;
  *) sed -n '2,17p' "$0"; exit 2 ;;
esac
