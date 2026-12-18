#!/usr/bin/env bash
set -eo pipefail

luacheck=$1
printf 'Lint commit: %s\n' "$(git rev-parse HEAD)"
"$luacheck" --version

# Use the worktree's Lua sources, including new files. Git's ignore rules
# keep generated Bazel trees out, and explicit file arguments avoid traversal.
git ls-files --cached --others --exclude-standard -z -- '*.lua' | (
  lua_files=()
  while IFS= read -r -d '' path; do
    if [[ -f "$path" && ! -L "$path" ]]; then
      lua_files+=("./$path")
    fi
  done
  "$luacheck" -q -- "${lua_files[@]}"
)

check_focus() {
  local message=$1
  shift
  local status=0
  git grep --untracked -n -I -E "$@" >&2 || status=$?
  case "$status" in
    0) printf '%s\n' "$message" >&2; return 1 ;;
    1) return 0 ;;
    *) return "$status" ;;
  esac
}

check_focus '#only or #o tag detected' -w -e '#only|#o' -- spec
check_focus '--- ONLY block detected' -e '---[[:space:]]+ONLY' -- t
