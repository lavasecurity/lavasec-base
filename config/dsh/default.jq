# Only seed new profiles. A later model selection belongs to the user.
.[0].insert[0].config.models | map(.id) as $ids
| (["deepseek/deepseek-flash", "deepseek/deepseek-v4-flash", "deepseek/deepseek-chat",
    "opencode-go/deepseek-v4.1-flash", "opencode-go/deepseek-v4-flash", "openrouter/deepseek/deepseek-v4-flash",
    "openrouter/openai/gpt-4o-mini", "openai/gpt-4o-mini", "anthropic/claude-haiku-4-5"]
   | map(select(. as $id | $ids | index($id))) | .[0] // $ids[0]) as $model
| {provider:"lava-gateway", model:$model} as $route
| [{id:"agent-default-model", config:$route}, {id:"auxiliary-model", config:{model:$route}}]
