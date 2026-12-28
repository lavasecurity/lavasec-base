# Produce a deployment-owned provider, leaving web settings and sessions alone.
# JSON is a YAML subset. Never copy litellm_params (may include credentials).
include "dsh";
dsh_models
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
