#!/usr/bin/env bash
# Run as the client owner. With no arguments only update installed Lava
# model lists. stdout contains one service name per changed configuration.
set -euo pipefail
umask 077
repo="$(cd "$(dirname "$0")/.." && pwd)"
key="$HOME/.config/lavasec/gateway-key"
oc="$HOME/.config/opencode/opencode.json"
dsh="$HOME/.local/share/lavasec/dsh/home/cordis.patch.yml"
base=http://127.0.0.1:4000/v1
bootstrap=false
case "${1:-}" in
  --bootstrap-opencode) bootstrap=true ;;
  "") [[ -f "$oc" || -f "$dsh" ]] || exit 0 ;;
  *) echo "usage: $0 [--bootstrap-opencode]" >&2; exit 2 ;;
esac
[[ -s "$key" ]] || { echo "missing $key" >&2; exit 1; }

# One authenticated snapshot for both clients. Keep headers and bulk data
# out of argv. Only the safe model projection gets written to disk.
models="$(mktemp)"
oc_tmp=""
dsh_tmp=""
trap 'rm -f "$models" "$oc_tmp" "$dsh_tmp"' EXIT
cache="$HOME/.cache/opencode/models.json"
if ! jq -e 'type == "object"' "$cache" >/dev/null 2>&1; then
  cache=/dev/null
fi
curl -q --noproxy '*' -fsS --max-time 30 -K - http://127.0.0.1:4000/model/info <<EOF |
header = "Authorization: Bearer $(cat "$key")"
EOF
  jq -e --slurpfile md "$cache" -f "$repo/config/clients/models.jq" > "$models"

# Stage and validate both patches before replacing either file. Temporary
# files live beside their targets for atomic rename, even on a separate /home.
if [[ "$bootstrap" == true || -f "$oc" ]]; then
  oc_tmp="$(mktemp "$oc.XXXXXXXX")"
  src="$oc"
  [[ -e "$oc" ]] || src=/dev/null
  jq -s --argjson bootstrap "$bootstrap" --arg base "$base" --slurpfile models "$models" '
    if length == 0 and $bootstrap then {}
    elif length == 1 and (.[0] | type) == "object" then .[0]
    else error("invalid OpenCode configuration") end
    | . as $old
    | if $bootstrap then
        .["$schema"] //= "https://opencode.ai/config.json"
        | .provider["lava-gateway"] |= ((. // {}) * {
            npm: "@ai-sdk/openai-compatible", name: "Lava Gateway",
            options: {baseURL: $base, apiKey: "{env:LITELLM_MASTER_KEY}"}})
      else select(.provider["lava-gateway"].options.baseURL == $base) end
    | .provider["lava-gateway"].models = $models[0]
    | select(. != $old)' "$src" > "$oc_tmp"
fi

# DSH's deployment-owned home overlay is JSON (a YAML subset). Leave user
# profile overlays, selected model, session history and other inserts alone.
if [[ "$bootstrap" == false && -f "$dsh" ]]; then
  dsh_tmp="$(mktemp "$dsh.XXXXXXXX")"
  jq -s --arg base "$base" --slurpfile models "$models" '
    if length == 1 and (.[0] | type) == "array" then .[0]
    else error("invalid DSH overlay") end
    | . as $old
    | (.[] | .insert[]?
       | select(.id == "llm-pi-ai-lava-gateway" and .config.provider == "lava-gateway"
                and .config.baseURL == $base)
       | .config.models) = ($models[0] | to_entries | map(
          {id: .key, contextWindow: .value.limit.context, maxTokens: .value.limit.output,
           input: (.value.modalities.input // ["text"])}
          # DSH exposes the conversation ID as prompt_cache_key on these models.
          + (if (.key | startswith("opencode-go/")) then
               {compat: {maxTokensField: "max_tokens", promptCacheKeyMode: "enabled"}}
             else {} end)))
    | select(. != $old)' "$dsh" > "$dsh_tmp"
fi
if [[ -s "$oc_tmp" ]]; then
  mv "$oc_tmp" "$oc"
  echo opencode-web
fi
if [[ -s "$dsh_tmp" ]]; then
  mv "$dsh_tmp" "$dsh"
  echo dsh-web
fi
