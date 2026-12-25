export TOOL=shell TOOL_ARGS='{"command":"echo step {k}"}' HOME=/tmp/gptme-home OPENAI_API_KEY=sk-fake
mkdir -p "$HOME"
CMD=(gptme -y --non-interactive --model local/gpt-4o-mini --tool-format tool "Run the commands you are given.")
export DUMP_DIR=/tmp/dump-gptme
