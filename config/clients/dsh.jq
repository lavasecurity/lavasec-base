# Use the same gateway model map on DSH install and scheduled sync.
def dsh_models:
  to_entries | map(
    # DSH sends off:"none" even on unselected requests. Leave the default
    # to the provider and expose only explicitly advertised positive levels.
    (reduce (.value.effortLevels[] | select(. != "none")) as $level
      ({}; .[$level] = $level)) as $efforts
    | {id: .key, contextWindow: .value.limit.context, maxTokens: .value.limit.output,
       input: (.value.modalities.input // ["text"])}
    + (if ($efforts | length) > 0 then {reasoningEfforts: $efforts} else {} end)
    # Go requires a real conversation ID, exposed by DSH as prompt_cache_key.
    + (if (.key | startswith("opencode-go/")) then
         {compat: {maxTokensField: "max_tokens", promptCacheKeyMode: "enabled"}}
       else {} end));
