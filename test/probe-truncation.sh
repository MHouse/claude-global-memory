#!/usr/bin/env bash
# probe-truncation.sh: re-measure the harness's injected-context truncation
# threshold. The harness silently truncates oversized hook injections to a
# ~2KB preview past a bound that is documented now (10,000 characters per hook
# string) but has no setting and can move with a CLI update -- the bound the
# memory-loader's max_entry_bytes warning is calibrated against. Run this when
# a session reports the index block lost its INDEX-END sentinel (the rule's
# truncation alarm), or out of curiosity after a CLI update.
#
# Measured history (all agree, so the bound looks stable across CLI minors):
#   CLI 2.1.336, 2026-12-04 -- intact at 9,971 injected chars, preview-only at
#   10,054. The cap is on the additionalContext string, not the raw stdout
#   JSON (10,085 bytes of stdout still arrived intact).
#   CLI 2.1.204, 2026-07-08 -- ~10k chars.
#   CLI 2.1.220, 2026-07-31 -- intact at 9,971 context bytes, preview-only at
#   10,469. Preview keeps the HEAD (block's first line survived, ~18 entry
#   lines / ~1.9KB), which is what makes "imperative lines at the top" work.
#
# Method: temporarily swap ~/.claude/memory/MEMORY.md for synthetic indexes
# of known '## Entries' sizes, start one headless session per size (the real
# installed loader injects them), and ask the model to classify what reached
# it. The live index is restored on exit via trap; if the store is a git repo
# (see BOOTSTRAP.md maintenance notes), history is a second net.
#
# Ask the model to ECHO one line; classify in shell. Never ask it to judge
# ("is there an INDEX-END line?", "how many entries can you see?") -- both
# misfires were found live on 2026-07-31:
#   - "print the final line, else ABSENT" -> a truncated block has no final
#     line, so the model called it absent, which reads as a dead loader.
#   - "say SENTINEL / PARTIAL <n> / NOBLOCK" -> the model miscounted a
#     complete 115-line index as PARTIAL, reporting truncation that never
#     happened.
# Echoing a line is reliable; auditing a 100+ line block is not. The prompt
# must also say outright that a cut-off block is normal, or the model
# reclassifies a fragment as "no block".
#
# Deliberately MANUAL -- not part of verify.sh/CI:
#   - needs a logged-in `claude` CLI on PATH and spends a few cents of tokens
#     (one short session per size)
#   - sessions you start while it runs will see the synthetic index
#   - the threshold applies to the whole injected payload, which is the
#     entries plus ~100-500 bytes of header/warning/sentinel -- this brackets,
#     it doesn't measure to the byte
#
# Usage: bash test/probe-truncation.sh [sizes...]   (default: 8000 10000 12000)

set -u

sizes=${*:-"8000 10000 12000"}
home_dir="${HOME:-${USERPROFILE:-}}"
index="${home_dir}/.claude/memory/MEMORY.md"
hook="${home_dir}/.claude/hooks/memory-loader.sh"

command -v claude >/dev/null 2>&1 || { echo "claude CLI not on PATH" >&2; exit 2; }
[ -f "$hook" ] || { echo "memory-loader not installed at $hook -- nothing to probe" >&2; exit 2; }
[ -f "$index" ] || { echo "no index at $index" >&2; exit 2; }

backup=$(mktemp) || exit 2
cp "$index" "$backup" || exit 2
restore() {
    cp "$backup" "$index" && rm -f "$backup" && echo "live index restored"
}
trap restore EXIT INT TERM
echo "live index backed up to $backup (auto-restored on exit)"

line='- [probe entry](probe.md) -- synthetic filler for the truncation probe xxxxxxxxxxx'
for target in $sizes; do
    {
        printf '# Cross-Project Memory Index (truncation probe)\n\n## Entries\n\n'
        n=$(( target / ( ${#line} + 1 ) ))
        i=0
        while [ "$i" -lt "$n" ]; do printf '%s\n' "$line"; i=$((i+1)); done
    } > "$index"
    actual=$(awk '/^## Entries[[:space:]]*$/ { f=1; next } f' "$index" | wc -c | tr -d '[:space:]')
    out=$(claude -p "Your context may contain a block titled 'Cross-project memory index'. It may be complete, or it may have been cut off part-way through -- either is normal, do not treat a cut-off block as missing. Print VERBATIM the last line of that block that you can actually see, and nothing else. If there is no trace of the block at all, print exactly NOBLOCK." 2>/dev/null)
    # Classify in shell on what the model ECHOED -- never ask it to judge
    # ("is there a sentinel?", "how many lines?"). Echoing one line is
    # reliable; auditing a 100+ line block is not, and a model that miscounts
    # reports a truncation that never happened.
    case "$out" in
        *INDEX-END*)    verdict="intact";;
        *"probe entry"*) verdict="PREVIEW only -- cut off mid-list, sentinel lost";;
        *NOBLOCK*)      verdict="NO BLOCK AT ALL -- loader not firing? check settings.json registration";;
        *)              verdict="UNCLEAR, classify by hand: ${out}";;
    esac
    printf '%7s entry bytes -> %s\n' "$actual" "$verdict"
done

echo
echo "The threshold sits between the largest 'intact' and the smallest"
echo "'PREVIEW' size (rerun with custom sizes to tighten the bracket)."
echo "A 'NO BLOCK AT ALL' verdict is NOT truncation -- that is a dead loader."
echo "If it moved: re-calibrate max_entry_bytes in hooks/memory-loader.sh and"
echo "the ~9KB doc mentions -- the lockstep greps in test/verify.sh list them."
