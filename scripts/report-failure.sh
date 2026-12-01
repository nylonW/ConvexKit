#!/usr/bin/env bash
# Turns the errors in a build log into GitHub Actions annotations, which show
# on the page of the workflow run.
#
#   scripts/report-failure.sh <log>
set -euo pipefail

log="$1"
[ -f "$log" ] || { echo "::error::The build failed before it logged anything."; exit 0; }

# The lines that say what went wrong, or the end of the log if none do.
errors="$(grep -E "error[:\[]|Error:|\*\* BUILD FAILED|✘|panicked|No such file|not found" "$log" | sort -u | head -n 60 || true)"
[ -n "$errors" ] || errors="$(tail -n 40 "$log")"

# An annotation holds a few thousand characters, and a step shows ten.
echo "$errors" | cut -c 1-600 | awk '
  { chunk = chunk (chunk == "" ? "" : "%0A") $0; lines += 1 }
  lines == 6 { print "::error::" chunk; chunk = ""; lines = 0 }
  END { if (chunk != "") print "::error::" chunk }
' | head -n 10
