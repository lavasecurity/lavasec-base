#!/usr/bin/env bash
# Copy one provider's generated entries from a previously validated catalog.
# The template handles wildcards separately. Never copy settings or callbacks.
cached_routes() {
  local prefix="$1" catalog="$2"
  [[ -r "$catalog" ]] || return 1
  awk -v provider="$prefix/" '
    /^  - model_name: / {
      take = index($3, "\"" provider) == 1 && !index($3, "*")
      if (take) found = 1
    }
    /^[^ ]/ { take = 0 }
    take && /^  / && !/^  #/ { print }
    END { if (!found) exit 1 }
  ' "$catalog"
}
