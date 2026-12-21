#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

case $(uname -s) in
MINGW* | MSYS*) system=windows stages=(app) not_here="" ;;
*) echo "voz is a Windows app; check it on Windows" >&2; exit 1 ;;
esac

app() {
    odin run tools/build -- test
}

common=$(git rev-parse --path-format=absolute --git-common-dir)
main=$(dirname "$common")
passes=$common/passed
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$passes"

files_now() {
    cp "$(git rev-parse --path-format=absolute --git-path index)" "$tmp/index" &&
        GIT_INDEX_FILE=$tmp/index git add -A &&
        GIT_INDEX_FILE=$tmp/index git write-tree
}

pass_for() {
    local files
    files=$(git ls-tree -r "$1") || return
    echo "$passes/$system-$(grep -v '\.md$' <<<"$files" | git hash-object --stdin)"
}

if [ "${1-}" = passed ]; then
    pass=$(pass_for "${2:-HEAD}")
    [ -e "$pass" ] && exit
    echo "$(git rev-parse --short "${2:-HEAD}") has not passed on this computer. Run: just check" >&2
    exit 1
fi

git config core.hooksPath hooks

lock=${TMPDIR:-/tmp}/just-check.lock
until mkdir "$lock" 2>/dev/null; do
    holder=$(cat "$lock/pid" 2>/dev/null || { sleep 2; cat "$lock/pid" 2>/dev/null; } || echo gone)
    if ! kill -0 "$holder" 2>/dev/null; then
        rm -rf "$lock"
    else
        echo "waiting for another check on this computer"
        sleep 5
    fi
done
echo $$ >"$lock/pid"
trap 'rm -rf "$tmp" "$lock"' EXIT

skipped=${not_here:+. Not checked here: $not_here}
tree=$(files_now)
pass=$(pass_for "$tree")
if [ -e "$pass" ]; then
    echo "ready: these files already passed on this computer$skipped"
    exit
fi

logs=$passes/logs
mkdir -p "$logs"
failed=0
for stage in "${stages[@]}"; do
    running=()
    for part in $stage; do
        (
            started=$SECONDS
            "$part" >"$logs/$part.log" 2>&1 &
            if wait $!; then
                echo "pass $part $((SECONDS - started))s"
            else
                tail -n 30 "$logs/$part.log"
                echo "FAIL $part $((SECONDS - started))s, full log: $logs/$part.log"
                exit 1
            fi
        ) &
        running+=($!)
    done
    for job in "${running[@]}"; do wait "$job" || failed=1; done
done
[ $failed = 0 ] || exit 1

tree=$(files_now)
after=$(pass_for "$tree")
[ "$after" = "$pass" ] || { echo "FAIL: files changed during the check, run it again"; exit 1; }
date >"$pass"
echo "ready in ${SECONDS}s$skipped"
