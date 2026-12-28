# Use the same gateway model map on DSH install and scheduled sync.
def dsh_models:
  to_entries | map(
    {id: .key, contextWindow: .value.limit.context, maxTokens: .value.limit.output,
     input: (.value.modalities.input // ["text"])}
    # Go requires a real conversation ID, exposed by DSH as prompt_cache_key.
    + (if (.key | startswith("opencode-go/")) then
         {compat: {maxTokensField: "max_tokens", promptCacheKeyMode: "enabled"}}
       else {} end));
