# Produce a deployment-owned provider, leaving web settings and sessions alone.
# JSON is a YAML subset. Never copy litellm_params (may include credentials).
def limit_or($fallback): if type == "number" and . > 0 then floor else $fallback end;
[.data[]
 | select((.model_info.mode // "chat") == "chat")
 | select(.model_name | type == "string" and length > 0 and (contains("*") | not))
 | {id: .model_name,
    contextWindow: (.model_info.max_input_tokens | limit_or(128000)),
    maxTokens: (.model_info.max_output_tokens | limit_or(8192)),
    input: (if .model_info.supports_vision == true then ["text","image"] else ["text"] end)}
] | unique_by(.id)
| if length == 0 then error("no routable chat models in LiteLLM") else . end
| [{insert: [{
    id: "llm-pi-ai-lava-gateway",
    name: "@deepseek-ai/dsh-llm-pi-ai/provider",
    config: {
      provider: "lava-gateway",
      displayName: "Lava gateway",
      apiKeyEnv: "LITELLM_MASTER_KEY",
      api: "openai-completions",
      baseURL: "http://127.0.0.1:4000/v1",
      compat: {maxTokensField: "max_tokens"},
      models: .
    }
  }]}, {id:"session-log-deepseek", config:{enabled:false}}]
