#!/bin/sh
# Mock stand-in for the `claude` / `cursor-agent` CLI, used by Mila's
# end-to-end tests so CI exercises the LLM seam with NO API key, no network,
# and no real model. Mila invokes it exactly like the real CLI — a one-shot
# `-p <prompt>` print that streams an answer to stdout and exits.
#
# Behaviour:
#   * If MILA_FAKE_LLM_LOG is set, append this invocation (the full argv,
#     NUL-separated, terminated by an ASCII record separator) so a test can
#     assert the app issued the right call.
#   * Mila asks for two kinds of answer after a recording, so the stub looks
#     at the prompt it was handed (it is in argv):
#       - Naming and filing (RecordingOrganizer) wants one JSON object with
#         "name", "folder" and "new_folder".
#       - The summary (RecordingSummarizer) wants plain text. That's the
#         default reply.
#   * Override the replies with MILA_FAKE_LLM_REPLY (plain) /
#     MILA_FAKE_LLM_REPLY_JSON (name and folder) if a test needs specific
#     content.
#
# The authoritative call-shape assertion lives in the unit suite
# (RecordingSummarizerTests.test_summarize_invokes_cli_with_transcript_in_one_shot_prompt);
# this stub lets the macOS UI e2e drive the same seam without a key.
set -eu

# Capture the full argv as a single string so we can sniff which prompt
# Mila handed us (the prompt is one of the arguments — e.g. `-p <prompt>`).
ARGS="$*"

if [ -n "${MILA_FAKE_LLM_LOG:-}" ]; then
  { printf '%s\0' "$@"; printf '\036'; } >> "$MILA_FAKE_LLM_LOG"
fi

# In a plain variable, not inline in `${VAR:-default}`: an unescaped `}` in
# the default would end the expansion early and break the JSON.
DEFAULT_JSON='{"name": "Quarterly Planning Sync", "folder": "", "new_folder": ""}'
DEFAULT_SUMMARY='The team reviewed the roadmap: auth rewrite, search index migration and billing dashboard.'

case "$ARGS" in
  *'"new_folder"'*)
    printf '%s' "${MILA_FAKE_LLM_REPLY_JSON:-$DEFAULT_JSON}"
    ;;
  *)
    printf '%s' "${MILA_FAKE_LLM_REPLY:-$DEFAULT_SUMMARY}"
    ;;
esac
