#!/usr/bin/env bash
# Publishes an OpenTofu root's inventory: every non-sensitive output's name mapped to its value as
# `tofu output -json` gives it, as one flat JSON object uploaded to s3://$INVENTORY_BUCKET/$INVENTORY_KEY
# with the job's AWS credentials (the caller's apply role). setup's reader reads this format
# (README, "The inventory"; test/fixtures/inventory/inventory.json is the shared fixture).
#
# The raw `tofu output -json` holds the sensitive outputs' values: it goes straight into jq and is
# never printed or written to a file, nor set as a step output (the unwrapped binary runs). Only
# the filtered map is written, under RUNNER_TEMP, and removed on exit. The only check is the shape
# of each line of a known_hosts output (an output named known_hosts or ending in _known_hosts);
# errors name the output and the line, never a value.
#
# Env in:
#   INVENTORY_ROOT    the root's directory, initialised (after its apply)
#   INVENTORY_BUCKET  the inventory bucket
#   INVENTORY_KEY     the object's key
#   RUNNER_TEMP       the runner's temporary directory
set -euo pipefail

fail() {
    echo "::error::inventory-publish: $*"
    exit 1
}

for name in INVENTORY_ROOT INVENTORY_BUCKET INVENTORY_KEY; do
    [ -n "${!name:-}" ] || fail "$name is empty: pass the root, bucket and key inputs"
done
[ -n "${RUNNER_TEMP:-}" ] && [ -d "$RUNNER_TEMP" ] || fail "RUNNER_TEMP is not a directory"
[ -d "$INVENTORY_ROOT" ] || fail "$INVENTORY_ROOT is not a directory"
# opentofu/setup-opentofu's default wrapper renames the binary to tofu-bin and sets each call's
# stdout as a step output, which a debug re-run logs: the raw outputs go to the binary itself,
# the tofu-bin beside the tofu on PATH.
tofu_bin=$(command -v tofu) || fail "tofu is not on PATH"
if [ -x "${tofu_bin%/*}/tofu-bin" ]; then tofu_bin=${tofu_bin%/*}/tofu-bin; fi
for tool in jq aws; do
    command -v "$tool" >/dev/null || fail "$tool is not on PATH"
done

work=$(mktemp -d "$RUNNER_TEMP/inventory-publish.XXXXXX")
trap 'rm -rf "$work"' EXIT
inventory="$work/inventory.json"

# jq's own messages can quote the input, so they are dropped; tofu's errors name no value.
if ! "$tofu_bin" -chdir="$INVENTORY_ROOT" output -json -no-color |
    jq -S 'with_entries(select(.value.sensitive != true) | .value |= .value)' >"$inventory" 2>/dev/null; then
    fail "could not read the outputs of $INVENTORY_ROOT with tofu output -json; nothing was published"
fi
# An empty map (a root not yet applied, or the wrong root) would overwrite a good inventory.
jq -e 'length > 0' "$inventory" >/dev/null ||
    fail "$INVENTORY_ROOT has no non-sensitive output (not applied, or not the right root); nothing was published"

malformed=$(jq -r '
  to_entries[]
  | select(.key | test("(^|_)known_hosts$"))
  | .key as $name
  | .value
  | (if type == "string" then split("\n")
     elif type == "array" and all(.[]; type == "string") then map(split("\n")[])
     else null end) as $lines
  | if $lines == null then "\($name): neither a string nor a list of strings"
    else $lines | to_entries[]
      | (.value | gsub("^\\s+|\\s+$"; "")) as $line
      | select($line != "" and ($line | startswith("#") | not))
      | select($line | test("^[^\\s@#]\\S*\\s+[A-Za-z0-9@.-]+\\s+[A-Za-z0-9+/]+={0,3}(\\s.*)?$") | not)
      | "\($name) line \(.key + 1): not a known_hosts line (hosts keytype base64-key)"
    end' "$inventory")
if [ -n "$malformed" ]; then
    while IFS= read -r problem; do
        echo "::error::inventory-publish: $problem"
    done <<<"$malformed"
    fail "refused: a known_hosts output is malformed; nothing was published"
fi

location="s3://$INVENTORY_BUCKET/$INVENTORY_KEY"
aws s3 cp "$inventory" "$location" --content-type application/json --only-show-errors --no-progress
echo "Published $(jq length "$inventory") outputs of $INVENTORY_ROOT to $location: $(jq -r 'keys | join(", ")' "$inventory")"
