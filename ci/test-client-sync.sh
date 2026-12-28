#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
home="$(mktemp -d)"
trap 'rm -rf "$home"' EXIT
export HOME="$home" PATH="$home/bin:$PATH"
oc="$home/.config/opencode/opencode.json"
dsh="$home/.local/share/lavasec/dsh/home/cordis.patch.yml"
mkdir -p "$home/bin" "$home/.config/lavasec" "$(dirname "$oc")" "$(dirname "$dsh")"
printf sentinel > "$home/.config/lavasec/gateway-key"
cat > "$home/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -eu
[[ "$*" != *sentinel* ]]
grep -q 'Bearer sentinel' || exit 1
cat "$HOME/reply"
MOCK
chmod +x "$home/bin/curl"
cat > "$home/reply" <<'JSON'
{"data":[
  {"model_name":"openrouter/vendor/a","model_info":{"max_input_tokens":42}},
  {"model_name":"openrouter/vendor/a","model_info":{"mode":"chat","lava_discovered":true,"max_input_tokens":250000,"max_output_tokens":16384,"supports_vision":true,"supports_reasoning":true,"supports_function_calling":true}},
  {"model_name":"openrouter/batch","model_info":{}},
  {"model_name":"openrouter/*","model_info":{}},
  {"model_name":"opencode-go/flash","litellm_params":{"api_key":"sentinel"},"model_info":{"lava_discovered":true,"mode":"chat"}},
  {"model_name":"openai/image","model_info":{"mode":"image_generation"}}
]}
JSON
sync_clients() { bash scripts/sync-gateway-clients.sh "$@"; }
[[ -z "$(sync_clients)" && ! -f "$oc" && ! -f "$dsh" ]]
echo '{"theme":"user","provider":{"other":{"name":"other"}}}' > "$oc"
[[ "$(sync_clients --bootstrap-opencode)" == opencode-web ]]
jq -e '.theme == "user" and .provider.other.name == "other" and
  (.provider["lava-gateway"].models | length == 2 and
    (.["openrouter/vendor/a"] | .limit.context == 250000 and .limit.output == 16384 and
     .attachment and .tool_call and .variants.high.reasoningEffort == "high"))' "$oc" >/dev/null
cat > "$dsh" <<'JSON'
[{"insert":[{"id":"llm-pi-ai-lava-gateway","config":{"provider":"lava-gateway","baseURL":"http://127.0.0.1:4000/v1","models":[]}}]},{"id":"user"}]
JSON
[[ "$(sync_clients)" == dsh-web ]]
jq -e '.[1].id == "user" and (.[0].insert[0].config.models | length == 2 and
  .[0].compat.promptCacheKeyMode == "enabled" and .[1].input == ["text","image"] and
  .[1].contextWindow == 250000)' "$dsh" >/dev/null
if grep -q sentinel "$oc" "$dsh"; then exit 1; fi
[[ -z "$(sync_clients)" ]]
cp "$oc" "$home/before"
echo '{"data":[]}' > "$home/reply"
if sync_clients 2>/dev/null; then exit 1; fi
cmp "$oc" "$home/before"
echo '{"data":[{"model_name":"ollama/new","model_info":{"mode":"chat"}}]}' > "$home/reply"
echo 'invalid' > "$dsh"
if sync_clients 2>/dev/null; then exit 1; fi
cmp "$oc" "$home/before"
echo "Client catalog checks passed"
