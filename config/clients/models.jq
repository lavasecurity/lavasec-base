# Project /model/info into the shared client map. Only these allowlisted
# fields can reach either client. litellm_params may contain credentials.
def positive($fallback):
  if type == "number" and . >= 1 then floor else $fallback end;

# Treat only explicit route metadata as verified. The OpenCode fallback
# below may come from another provider or just a boolean capability.
def declared_efforts($name):
  if .lava_effort_source != $name or .supports_reasoning == false or
     (.reasoning_effort_levels | type) != "array"
  then []
  else .reasoning_effort_levels
    | map(strings | select(. as $v | ["none","minimal","low","medium","high","xhigh","max"] | index($v) != null))
  end;

def opencode_fallback($name; $info):
  ($md[0] // {}) as $db
  | ($name | split("/")) as $parts
  | ($parts[1:] | join("/")) as $id
  | ($db[$parts[0]].models[$id]
     // (if $parts[0] == "ollama" then $db["ollama-cloud"].models[$id] else null end)
     // first($db[] | .models[$name] // empty)
     // {}) as $entry
  | [$entry.reasoning_options[]? | select(.type == "effort") | .values[]?
     | select(type == "string")] as $levels
  # An explicit denial on this route overrides cached effort levels, which
  # may come from another provider serving the same model.
  | if $info.supports_reasoning == false then []
    elif ($levels | length) > 0 then $levels
    elif $info.supports_reasoning == true then ["low", "medium", "high"]
    else [] end;

# Wildcard routes also expand into LiteLLM's built-in list. Prefer the
# provider's current catalog, retaining OpenAI/Anthropic (wildcard only).
if (.data | type) != "array" then error("invalid model catalog") else .data end
| any(.[]; .model_info.lava_discovered == true) as $discovered
| [.[]
   | select(.model_name | type == "string" and length > 0 and (contains("*") | not))
   | select(($discovered | not) or .model_info.lava_discovered == true
            or (.model_name | test("^(anthropic|openai)/")))
   | select((.model_info.mode // "chat") == "chat")]
| unique_by(.model_name)
| if length == 0 then error("no routable chat models") else . end
| map(.model_name as $name | .model_info as $info
      | ($info | declared_efforts($name)) as $declared
      | (if ($declared | length) > 0 then $declared
         else opencode_fallback($name; $info) end) as $levels
      | {key: $name, value: (
          {name: ($name + " (gateway)"),
           limit: {context: ($info.max_input_tokens | positive(128000)),
                   output: ($info.max_output_tokens | positive(8192))}}
          + (if ($info.supports_function_calling | type) == "boolean" then
               {tool_call: $info.supports_function_calling}
             else {} end)
          + (if $info.supports_vision == true then
               {attachment: true, modalities: {input: ["text", "image"], output: ["text"]}}
             else {} end)
          + {effortLevels: $declared}
          + (if ($levels | length) > 0 then
               {variants: (reduce $levels[] as $v ({}; .[$v] = {reasoningEffort: $v}))}
             else {} end)
        )})
| from_entries
