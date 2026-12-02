#!/usr/bin/env bash
set -Eeuo pipefail

report_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
evidence_dir="$report_dir/evidence/hosting"
transcript="$evidence_dir/validation.log"
chrome=${CHROME_PATH:-$(command -v google-chrome-stable || command -v chromium || true)}
if [[ -z "$chrome" ]]; then
    echo 'Install Chrome or Chromium, or set CHROME_PATH.' >&2
    exit 1
fi
if ! grep -qx 'All hosting configuration checks passed.' "$transcript"; then
    echo 'Run the local hosting validation and save its successful output first.' >&2
    exit 1
fi
revision=$(awk '/^OliveConnect hosting validation/{getline; print; exit}' "$transcript")
if [[ ! "$revision" =~ ^[[:xdigit:]]{40}$ ]]; then
    echo 'The validation transcript is missing the tested commit SHA.' >&2
    exit 1
fi

scratch=$(mktemp -d "$evidence_dir/.build.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
browser=("$chrome" --headless --no-sandbox --disable-dev-shm-usage --disable-crash-reporter
    --no-first-run --user-data-dir="$scratch/chrome")
python3 - "$transcript" "$scratch/transcript.html" <<'PY'
from html import escape
from pathlib import Path
import sys

transcript = Path(sys.argv[1]).read_text()
Path(sys.argv[2]).write_text(
    '<!doctype html><meta charset="utf-8"><style>'
    'body{margin:0;padding:20px;background:#14231a;color:#f1f8f3}'
    'pre{margin:0;font:15px/20px monospace;white-space:pre-wrap;overflow-wrap:anywhere}'
    '</style><pre>' + escape(transcript) + '</pre>'
)
PY
sed -e "s/@REVISION@/$revision/g" -e "s/@SHORT_REVISION@/${revision:0:12}/g" \
    "$report_dir/hosting.html" > "$scratch/hosting.html"

screenshot_height=$(( $(wc -l < "$transcript") * 20 + 80 ))
if ! "${browser[@]}" --hide-scrollbars --window-size="1000,$screenshot_height" \
    --screenshot="$scratch/validation.png" "file://$scratch/transcript.html" > "$scratch/chrome.log" 2>&1 ||
    ! "${browser[@]}" --no-pdf-header-footer --print-to-pdf="$scratch/OliveConnect-hosting.pdf" \
    "file://$scratch/hosting.html" >> "$scratch/chrome.log" 2>&1 ||
    [[ ! -s "$scratch/validation.png" || ! -s "$scratch/OliveConnect-hosting.pdf" ]]; then
    cat "$scratch/chrome.log" >&2
    exit 1
fi
cp "$scratch/validation.png" "$scratch/OliveConnect-hosting.pdf" "$evidence_dir/"
printf 'Hosting report built at %s/OliveConnect-hosting.pdf\n' "$evidence_dir"
