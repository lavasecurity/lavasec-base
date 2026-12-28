#!/usr/bin/env bash
# A failed discovery must not retain old callbacks, wildcards or other providers.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/catalog-cache.sh
source scripts/catalog-cache.sh
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cat > "$work/catalog" <<'EOF'
model_list:
  - model_name: "provider/*"
    litellm_params:
      model: "provider/*"
  - model_name: "provider/a"
    litellm_params:
      model: "provider/a"
  - model_name: "provider-two/b"
    litellm_params:
      model: "provider-two/b"
  - model_name: "provider/c"
    litellm_params:
      model: "provider/c"
    model_info:
      supports_vision: true
general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
litellm_settings:
  callbacks: ["unused"]
EOF
cached_routes provider "$work/catalog" > "$work/result"
sed -n '5,7p;11,15p' "$work/catalog" | diff -u - "$work/result"
if cached_routes missing "$work/catalog" || cached_routes provider "$work/missing"; then
  echo "Empty cache should fail" >&2
  exit 1
fi
echo "Catalog fallback checks passed"
