#!/usr/bin/env bash
# Checks the OpenTofu code under TOFU_CHECK_PATH without credentials: `tofu fmt -check -recursive`,
# then in every root `init -backend=false -lockfile=readonly` (three attempts: provider downloads
# flap), `validate`, and `test` when the root has tests/. A failure does not stop the other
# checks: the script fails at the end, listing every unformatted file and every failed root.
#
# Env in:
#   TOFU_CHECK_PATH      directory to check; "." when empty
#   TOFU_CHECK_ROOTS     root directories relative to TOFU_CHECK_PATH, one per line; empty finds
#                        every directory under it holding a backend.tf
#   TF_PLUGIN_CACHE_DIR  provider plugin cache the roots share; created when missing
#   GITHUB_OUTPUT        receives `failed`: one unformatted file or failed root per line
set -uo pipefail

path=${TOFU_CHECK_PATH:-.}
path=${path%/}
roots_input=${TOFU_CHECK_ROOTS:-}
failed=()

[ -d "$path" ] || { echo "::error::tofu-check: $path is not a directory"; exit 1; }
command -v tofu >/dev/null || { echo "::error::tofu-check: tofu is not on PATH"; exit 1; }
[ -z "${TF_PLUGIN_CACHE_DIR:-}" ] || mkdir -p "$TF_PLUGIN_CACHE_DIR"

echo "::group::tofu fmt -check -recursive $path"
if ! unformatted=$(tofu fmt -check -recursive -no-color "$path"); then
    if [ -n "$unformatted" ]; then
        while IFS= read -r file; do
            echo "::error file=$file::$file is not formatted: run tofu fmt"
            failed+=("$file")
        done <<<"$unformatted"
    else
        echo "::error::tofu fmt could not check $path"
        failed+=("$path")
    fi
fi
echo "::endgroup::"

roots=()
if [ -n "${roots_input//[[:space:]]/}" ]; then
    while read -r root; do
        [ -n "$root" ] && roots+=("$path/${root%/}")
    done <<<"$roots_input"
else
    while IFS= read -r backend; do
        roots+=("$(dirname "$backend")")
    done < <(find "$path" -name backend.tf -not -path '*/.terraform/*' | sort)
fi
if [ "${#roots[@]}" -eq 0 ]; then
    echo "::error::tofu-check: no root under $path (no directory holds a backend.tf); pass roots"
    exit 1
fi

for dir in "${roots[@]}"; do
    dir=${dir#./}
    echo "::group::$dir"
    problem=""
    if [ ! -d "$dir" ]; then
        problem="not a directory"
    else
        initialised=""
        for attempt in 1 2 3; do
            if tofu -chdir="$dir" init -backend=false -lockfile=readonly -input=false -no-color; then
                initialised=yes
                break
            fi
            if [ "$attempt" -lt 3 ]; then
                sleep "$((attempt * 20))"
            fi
        done
        if [ -z "$initialised" ]; then
            problem="tofu init failed three times"
        elif ! tofu -chdir="$dir" validate -no-color; then
            problem="tofu validate failed"
        elif [ -d "$dir/tests" ] && ! tofu -chdir="$dir" test -no-color; then
            problem="tofu test failed"
        fi
    fi
    echo "::endgroup::"
    if [ -n "$problem" ]; then
        echo "::error::$dir: $problem"
        failed+=("$dir")
    fi
done

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "failed<<TOFU_CHECK_EOF"; [ "${#failed[@]}" -eq 0 ] || printf '%s\n' "${failed[@]}"; echo "TOFU_CHECK_EOF"; } >>"$GITHUB_OUTPUT"
fi
if [ "${#failed[@]}" -gt 0 ]; then
    echo "::error::tofu-check failed: ${failed[*]}"
    exit 1
fi
echo "tofu-check: formatting and ${#roots[@]} roots passed"
