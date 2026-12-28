# jq -r --arg provider "$prefix" -f config/catalog.jq
# Emit fixed-width records separated by U+001F for 30-gateway.sh. The caller
# provides the trusted API base and credential. Never copy either from /models.

def chat:
  ((.type // .mode // "chat") == "chat")
  and (if ($provider == "opencode-go" or $provider == "opencode-zen") or has("api")
       # OpenCode can return id-only records during a metadata outage. Don't
       # guess a protocol for those records, even if the name looks familiar.
       then (.api["chat-completions"] | type == "object") else true end)
  and (if .endpoints != null
       then any(.endpoints[]; type == "string" and endswith("/chat/completions"))
       else true end)
  and (if .input != null then (.input | index("text") != null) else true end)
  and (if .output != null then (.output | index("text") != null) else true end);

# Prices are USD/token for OpenRouter and Synthetic (sometimes "$0.00..."),
# USD/million for Neuralwatt and OpenCode. Use base rates only. OpenRouter
# sends negative sentinel prices for some dynamically priced routes.
def usd:
  if type == "string" then ltrimstr("$") else . end
  | tonumber? | select(isfinite and . >= 0) | . + 0;
def price(per_token; per_million):
  # PyYAML reads 1e-07 as a string, but 1.0e-07 as a floating point value.
  (first((per_token | usd), (per_million | usd / 1000000))
   | tostring | sub("^(?<n>[0-9]+)e"; "\(.n).0e")) // "";
def limit_value(values):
  first(values | tonumber? | select(. > 0 and . <= 2147483647 and . == floor) | floor) // "";

# Keep the provider's actual choices. Accepted aliases and a reasoning
# capability alone do not identify distinct levels. Emit in stable order.
def effort_levels:
  if .capabilities.reasoning.supported == false or .metadata.capabilities.reasoning == false then []
  else
    (.effort.supported_levels // .capabilities.reasoning.effort //
     .reasoning.supported_efforts? // .metadata.reasoning.supported_efforts? //
     .reasoning_parameters.efforts // []) as $levels
    | if ($levels | type) == "array" then
        ["none","minimal","low","medium","high","xhigh","max"]
        | map(select(. as $level | $levels | index($level) != null))
      else [] end
  end;

def row:
  (.supported_parameters // .supported_features) as $features
  | effort_levels as $levels
  | [
      .id,
      price(.pricing.prompt; .metadata.pricing.input_per_million, .cost.text.input.price),
      price(.pricing.completion; .metadata.pricing.output_per_million, .cost.text.output.price),
      limit_value(.limit.input, .limit.context, .context_window, .context_length,
                  .top_provider.context_length, .metadata.limits.max_context_length, .max_model_len),
      limit_value(.limit.output, .max_output_tokens, .max_output_length,
                  .top_provider.max_completion_tokens, .metadata.limits.max_output_tokens),
      price((.pricing.input_cache_read, .pricing.input_cache_reads, .pricing.input_cache_read_tokens);
            .metadata.pricing.cached_input_per_million, .cost.text.input.cache.read),
      price((.pricing.input_cache_write, .pricing.input_cache_writes); .cost.text.input.cache.write),
      (.metadata.capabilities.vision == true or
       any(.input[]?; . == "image" or startswith("image/"))),
      (.metadata.capabilities.reasoning == true or .capabilities.reasoning.supported == true or
       ($levels | length > 0) or
       any($features[]?; . == "reasoning" or . == "reasoning_effort")),
      (if (.capabilities.tools.supported | type) == "boolean" then .capabilities.tools.supported
       elif (.metadata.capabilities.tools | type) == "boolean" then .metadata.capabilities.tools
       elif ($features | type) == "array" then ($features | index("tools") != null)
       else "" end),
      (if ($levels | length) > 0 then ($levels | tojson) else "" end)
    ] | join("\u001f");

.data | select(type == "array")
| map(.input = (.modalities.input // .architecture.input_modalities // .input_modalities)
      | .output = (.modalities.output // .architecture.output_modalities // .output_modalities)
      | select(chat))
| group_by(.id)[]
| if length > 1 then error("duplicate provider model id") else .[0] end
# The id is interpolated into a quoted YAML string and read with bash IFS.
| if (.id | type != "string" or length == 0 or test("[^a-zA-Z0-9._~:/@+-]"))
  then error("invalid provider model id") else row end
