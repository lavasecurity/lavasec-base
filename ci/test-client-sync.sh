#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
home="$(mktemp -d)"
trap 'rm -rf "$home"' EXIT
export HOME="$home" PATH="$home/bin:$PATH"
oc="$home/.config/opencode/opencode.json"
dsh="$home/.local/share/lavasec/dsh/home/cordis.patch.yml"
mkdir -p "$home/bin" "$home/.config/lavasec" "$(dirname "$dsh")"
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
  {"model_name":"openrouter/vendor/a","model_info":{"mode":"chat","lava_discovered":true,"max_input_tokens":250000,"max_output_tokens":16384,"supports_vision":true,"supports_reasoning":true,"supports_function_calling":true,
    "lava_effort_source":"another/vendor/a","reasoning_effort_levels":["xhigh"]}},
  {"model_name":"openrouter/batch","model_info":{}},
  {"model_name":"openrouter/*","model_info":{}},
  {"model_name":"opencode-go/flash","litellm_params":{"api_key":"sentinel"},"model_info":{"lava_discovered":true,"mode":"chat","supports_reasoning":true,
    "lava_effort_source":"opencode-go/flash","reasoning_effort_levels":["none","high","max","unknown",{}]}},
  {"model_name":"openai/image","model_info":{"mode":"image_generation"}}
]}
JSON
sync_clients() { bash scripts/sync-gateway-clients.sh "$@"; }
[[ -z "$(sync_clients)" && ! -f "$oc" && ! -f "$dsh" ]]
[[ ! -d "$(dirname "$oc")" ]]
[[ "$(sync_clients --bootstrap-opencode)" == opencode-web ]]
[[ -f "$oc" ]]
echo '{"theme":"user","provider":{"other":{"name":"other"}}}' > "$oc"
[[ "$(sync_clients --bootstrap-opencode)" == opencode-web ]]
jq -e '.theme == "user" and .provider.other.name == "other" and
  (.provider["lava-gateway"].models | length == 2 and
    all(.[]; has("effortLevels") | not) and
    (.["opencode-go/flash"].variants | keys) == ["high","max","none"] and
    (.["openrouter/vendor/a"] | .limit.context == 250000 and .limit.output == 16384 and
     .attachment and .tool_call and .variants.high.reasoningEffort == "high"))' "$oc" >/dev/null
cat > "$dsh" <<'JSON'
[{"insert":[{"id":"llm-pi-ai-lava-gateway","config":{"provider":"lava-gateway","baseURL":"http://127.0.0.1:4000/v1","models":[]}}]},{"id":"user"}]
JSON
[[ "$(sync_clients)" == dsh-web ]]
jq -e '.[1].id == "user" and (.[0].insert[0].config.models | length == 2 and
  .[0].compat.promptCacheKeyMode == "enabled" and .[1].input == ["text","image"] and
  .[0].reasoningEfforts == {"high":"high","max":"max"} and
  (.[1] | has("reasoningEfforts") | not) and .[1].contextWindow == 250000)' "$dsh" >/dev/null
# Fresh DSH installs and scheduled refreshes must agree, including Go settings.
jq -e --slurpfile md /dev/null -f config/clients/models.jq "$home/reply" |
  jq -L config/clients -e -f config/dsh/gateway.jq > "$home/bootstrap"
diff <(jq '.[0].insert[0].config.models' "$home/bootstrap") <(jq '.[0].insert[0].config.models' "$dsh")
if grep -q sentinel "$oc" "$dsh"; then exit 1; fi
[[ -z "$(sync_clients)" ]]
# Keep links into a dotfiles tree and the target permissions when both
# client projections change. Exercise a relative link and an absolute link.
mkdir -p "$home/dot files" "$home/.cache/opencode"
mv "$oc" "$home/dot files/open.json"
mv "$dsh" "$home/dot files/dsh.yml"
ln -s "../../dot files/open.json" "$oc"
ln -s "$home/dot files/dsh.yml" "$dsh"
chmod 640 "$oc"
chmod 644 "$dsh"
# Only a different provider has the exact full gateway ID in models.dev.
echo '{"other":{"models":{"openrouter/vendor/a":{"reasoning_options":[{"type":"effort","values":["minimal","max"]}]}}}}' > "$home/.cache/opencode/models.json"
sed 's/250000/255000/' "$home/reply" > "$home/updated"
mv "$home/updated" "$home/reply"
[[ "$(sync_clients)" == $'opencode-web\ndsh-web' ]]
[[ -L "$oc" ]]
[[ -L "$dsh" ]]
python3 - "$oc" "$dsh" <<'PYTHON'
from pathlib import Path
from sys import argv
assert [Path(path).stat().st_mode & 0o777 for path in argv[1:]] == [0o640, 0o644]
PYTHON
jq -e '.provider["lava-gateway"].models["openrouter/vendor/a"] |
  .limit.context == 255000 and (.variants | keys) == ["max", "minimal"]' "$oc" >/dev/null
jq -e '.[0].insert[0].config.models[1] |
  .contextWindow == 255000 and (has("reasoningEfforts") | not)' "$dsh" >/dev/null
[[ -z "$(sync_clients)" ]]
# A provider can narrow its list to a single level or withdraw it entirely.
for levels in '["max"]' '["none"]'; do
  jq --argjson levels "$levels" '(.data[] | select(.model_name=="opencode-go/flash")
     | .model_info.reasoning_effort_levels) = $levels' "$home/reply" > "$home/updated"
  mv "$home/updated" "$home/reply"
  [[ "$(sync_clients)" == $'opencode-web\ndsh-web' ]]
  jq -e --argjson levels "$levels" '.[0].insert[0].config.models[0] |
    if $levels == ["max"] then .reasoningEfforts == {"max":"max"}
    else has("reasoningEfforts") | not end' "$dsh" >/dev/null
done
# The gateway can disable reasoning even if another provider offers levels.
jq '(.data[] | select(.model_name == "openrouter/vendor/a" and .model_info.lava_discovered == true)
     | .model_info.supports_reasoning) = false' "$home/reply" > "$home/updated"
mv "$home/updated" "$home/reply"
[[ "$(sync_clients)" == opencode-web ]]
jq -e '.provider["lava-gateway"].models["openrouter/vendor/a"] |
  has("variants") | not' "$oc" >/dev/null
cp "$oc" "$home/before"
echo '{"data":[]}' > "$home/reply"
if sync_clients 2>/dev/null; then exit 1; fi
cmp "$oc" "$home/before"
echo '{"data":[{"model_name":"ollama/new","model_info":{"mode":"chat"}}]}' > "$home/reply"
echo 'invalid' > "$dsh"
if sync_clients 2>/dev/null; then exit 1; fi
cmp "$oc" "$home/before"
# Bootstrap must not silently turn a dangling link into a regular file.
rm "$home/dot files/open.json"
if sync_clients --bootstrap-opencode 2>/dev/null; then exit 1; fi
[[ -L "$oc" ]]
echo "Client catalog checks passed"
