#!/usr/bin/env bash
set -euo pipefail
# LiteLLM gateway: venv under /opt/lavasec, config + systemd unit installed,
# service enabled, loopback-only bind verified, /v1/models smoke-tested.
# Requires /etc/lavasec/lavasec.env (root:root 600) — see env/example.env.
# Optional: LITELLM_VERSION=x.y.z to pin a different litellm release, or
# LITELLM_VERSION= (empty) to take whatever is latest.
# Optional: GATEWAY_REFRESH_ONLY=1 is the scheduled (6h timer) path — no
# package installs, no unit rewrite, and the gateway restarts ONLY when
# the rendered catalog differs from the live one, with a snapshot and
# automatic rollback if the new catalog fails its health check.

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE=/etc/lavasec/lavasec.env
# A custom base is reused in a systemd Environment= directive and an
# authenticated catalog request. Accept a plain HTTP(S) base URL only.
OLLAMA_BASE="${OLLAMA_BASE:-https://ollama.com/v1}"
if [[ ! "$OLLAMA_BASE" =~ ^https?://([A-Za-z0-9_.-]+|\[[a-fA-F0-9:]+\])(:[0-9]{1,5})?(/[A-Za-z0-9_.~/-]*)?$ ]]; then
  echo '30-gateway: OLLAMA_BASE must be an HTTP(S) base URL without credentials, query or fragment' >&2
  exit 1
fi

# Key rotation re-runs this installer. Pin the tested proxy so rotating a
# key cannot also change how gateway routes handle reasoning and images.
LITELLM_VERSION="${LITELLM_VERSION-1.115.1}"

# Refresh-only mode is the 6h timer's path. It must never install (so it
# cannot crash-loop the live gateway on a bad pip run) and must never restart
# unless the catalog truly changed (so it cannot interrupt in-flight requests
# for nothing).
REFRESH_ONLY="${GATEWAY_REFRESH_ONLY:-}"
if [[ -z "$REFRESH_ONLY" && $EUID == 0 ]]; then
  echo '30-gateway: run the installer as the regular service owner without sudo' >&2
  exit 1
fi

# --- preflight: env file present, locked down, master key real ---
if [ ! -f "${ENV_FILE}" ]; then
  echo "missing ${ENV_FILE} — see README quickstart" >&2
  exit 1
fi
perms="$(stat -c '%a %U' "${ENV_FILE}")"
if [ "${perms}" != "600 root" ]; then
  echo "${ENV_FILE} must be root-owned mode 600 (got: ${perms})" >&2
  exit 1
fi
if ! sudo grep -q '^LITELLM_MASTER_KEY=sk-' "${ENV_FILE}" || sudo grep -q 'CHANGE-ME' "${ENV_FILE}"; then
  echo "LITELLM_MASTER_KEY in ${ENV_FILE} is not a real sk- value" >&2
  exit 1
fi

# refresh-only never installs, so a missing venv is a hard error rather than
# a half-bootstrap that leaves the gateway without a working interpreter
if [ -n "${REFRESH_ONLY}" ] && [ ! -x /opt/lavasec/venv/bin/litellm ]; then
  echo "30-gateway: GATEWAY_REFRESH_ONLY set but /opt/lavasec/venv has no litellm — run a full (non-refresh) bootstrap" >&2
  exit 1
fi

# Serialize manual installs and timer runs from discovery through rollback
# and client sync. The directory inode survives replacement of the catalog.
if [[ -z "$REFRESH_ONLY" ]]; then
  sudo install -d -m 755 /opt/lavasec
fi
exec 9</opt/lavasec
if ! flock -w 300 9; then
  echo '30-gateway: could not acquire the gateway update lock' >&2
  exit 1
fi
# shellcheck source=scripts/catalog-cache.sh
source "${REPO_DIR}/scripts/catalog-cache.sh"

install_refresh_unit() {
  local target=/opt/lavasec/catalog-refresh file refresh_unit
  # Install only the timer's runtime dependencies. Neither its code nor
  # its working directory may refer back to the checkout after bootstrap.
  sudo install -o root -g root -d -m 755 "$target" "$target/scripts" "$target/config" "$target/config/clients"
  for file in scripts/{30-gateway,catalog-cache,sync-gateway-clients}.sh \
              config/{litellm.yaml,lava_session.py,catalog.jq,clients/models.jq,clients/dsh.jq}; do
    sudo install -o root -g root -m 644 "$REPO_DIR/$file" "$target/$file"
  done
  refresh_unit="$(mktemp)"
  cat > "${refresh_unit}" <<EOF
[Unit]
Description=Refresh LiteLLM model catalog (lavasec-base)
Wants=network-online.target
After=network-online.target litellm.service

[Service]
Type=oneshot
# Leave enough time for sequential provider retries, verification and rollback.
TimeoutStartSec=30min
WorkingDirectory=${target}
Environment=GATEWAY_REFRESH_ONLY=1
Environment=LAVA_CLIENT_USER=$(id -un)
Environment=OLLAMA_BASE=${OLLAMA_BASE}
ExecStart=/usr/bin/bash ${target}/scripts/30-gateway.sh
EOF
  sudo install -m 644 "${refresh_unit}" /etc/systemd/system/litellm-catalog-refresh.service
  rm -f "${refresh_unit}"
  sudo install -m 644 "${REPO_DIR}/systemd/litellm-catalog-refresh.timer" /etc/systemd/system/litellm-catalog-refresh.timer
  sudo systemctl daemon-reload
  if [ "${LITELLM_REFRESH_TIMER:-on}" = "off" ]; then
    sudo systemctl disable --now litellm-catalog-refresh.timer >/dev/null 2>&1 || true
    echo "30-gateway: catalog-refresh timer disabled (LITELLM_REFRESH_TIMER=off)"
  else
    sudo systemctl enable --now litellm-catalog-refresh.timer >/dev/null
    echo "30-gateway: catalog-refresh timer enabled (every 6h)"
  fi
}

# Update an existing timer's root-owned snapshot without reinstalling
# packages, restarting the live gateway or replacing the model catalog.
if [[ "${1:-}" == --install-refresh ]]; then
  [[ -x /opt/lavasec/venv/bin/litellm && -f /opt/lavasec/litellm.yaml ]] ||
    { echo 'Run the initial gateway setup first' >&2; exit 1; }
  install_refresh_unit
  exit 0
fi

# --- service user + venv ---
# Skipped in refresh-only mode: the venv is verified above, and the pip
# install is the one step whose failure could take the live gateway down.
if [ -z "${REFRESH_ONLY}" ]; then
  if ! id -u lavasec >/dev/null 2>&1; then
    sudo useradd --system --user-group --home-dir /var/lib/lavasec --shell /usr/sbin/nologin lavasec
  fi
  if [ ! -x /opt/lavasec/venv/bin/pip ]; then
    sudo python3 -m venv /opt/lavasec/venv
  fi
  sudo /opt/lavasec/venv/bin/pip install -q --upgrade pip "litellm[proxy]${LITELLM_VERSION:+==${LITELLM_VERSION}}"
fi

# langfuse SDK only when tracing is configured — keeps the venv lean
# otherwise (the callback in litellm.yaml renders under the same key)
# Tracing is all-or-nothing: a rendered callback without the SDK (or
# without every var) makes litellm 500 on EVERY request. This single
# condition drives both the SDK install and the config render below.
# shellcheck disable=SC2016  # intentionally unexpanded: evaluated inside
# the sudo subshell after the env file is sourced
LANGFUSE_TEST='[ -n "${LANGFUSE_PUBLIC_KEY:-}" ] && [ -n "${LANGFUSE_SECRET_KEY:-}" ] && [ -n "${LANGFUSE_HOST:-}" ]'
tracing=""
if sudo sh -c ". ${ENV_FILE} && ${LANGFUSE_TEST}"; then
  if [[ -n "$REFRESH_ONLY" ]] && ! /opt/lavasec/venv/bin/python -I -c 'import langfuse.version' 2>/dev/null; then
    echo "30-gateway: missing tracing SDK, keeping live config. Run full gateway setup after enabling tracing." >&2
    exit 1
  fi
  # Credentials are REGION-SCOPED: the wrong Langfuse host authenticates
  # nowhere, yet litellm logs "callbacks initialized" and returns 200 while
  # every trace export 401s in the background. Verify here so the failure
  # is loud at bootstrap instead of silent at runtime.
  # same non-argv rule as the catalog fetches: `-u pk:sk` would expose the
  # Langfuse secret in world-readable /proc/<pid>/cmdline
  lf_code="$(sudo sh -c "umask 077; . ${ENV_FILE}; cfg=\$(mktemp); \
    cat > \"\$cfg\" <<EOF
user = \"\${LANGFUSE_PUBLIC_KEY}:\${LANGFUSE_SECRET_KEY}\"
EOF
    curl -s -o /dev/null -w '%{http_code}' --max-time 20 -K \"\$cfg\" \"\${LANGFUSE_HOST%/}/api/public/projects\"; rc=\$?; rm -f \"\$cfg\"; exit \$rc")"
  if [ "${lf_code}" != "200" ]; then
    {
      echo "30-gateway: langfuse credentials rejected by $(sudo sh -c ". ${ENV_FILE} && printf %s \"\${LANGFUSE_HOST}\"") (HTTP ${lf_code})"
      echo "  Langfuse keys are region-scoped — set LANGFUSE_HOST to the region"
      echo "  your project lives in (US: https://us.cloud.langfuse.com,"
      echo "  EU: https://cloud.langfuse.com) and re-run."
    } >&2
    exit 1
  fi
  # pin <3: litellm's integration reads langfuse.version.__version__,
  # which the v3+ SDK moved (AttributeError on EVERY traced request).
  # Override with LANGFUSE_PIN when litellm gains v3 support.
  if [[ -z "$REFRESH_ONLY" ]]; then
    sudo /opt/lavasec/venv/bin/pip install -q "${LANGFUSE_PIN:-langfuse<3}"
  fi
  tracing=1
  echo "30-gateway: langfuse tracing enabled ($(/opt/lavasec/venv/bin/pip show langfuse 2>/dev/null | awk '/^Version:/{print $2}'), credentials verified)"
elif [[ -z "$REFRESH_ONLY" ]] && sudo sh -c ". ${ENV_FILE} && [ -n \"\${LANGFUSE_PUBLIC_KEY:-}\${LANGFUSE_SECRET_KEY:-}\${LANGFUSE_HOST:-}\" ]"; then
  echo "30-gateway: langfuse partially configured — tracing OFF (needs LANGFUSE_PUBLIC_KEY, LANGFUSE_SECRET_KEY and LANGFUSE_HOST)" >&2
fi

# --- config + unit ---
# Render the catalog template: each "requires <KEY>" section is included
# only when that key is set non-empty in the env file, so this box's live
# catalog contains exactly its keyed providers.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
rendered="$work/config"
rendered_content="$(sudo sh -c "set -a && . ${ENV_FILE} && LANGFUSE_ENABLED=${tracing} &&
  if [ -n \"\${OPENCODE_API_KEY:-}\${GENERIC_LOGGER_ENDPOINT:-}\" ]; then LAVA_CALLBACKS=1; fi &&
  set +a && awk '
  /^  # >>> requires / { skip = (ENVIRON[\$4] == \"\"); next }
  /^  # <<< requires / { skip = 0; next }
  !skip { print }
' \"${REPO_DIR}/config/litellm.yaml\"")"
printf '%s\n' "${rendered_content}" > "${rendered}"
# --- sync real catalogs from each provider's own /models endpoint ---
# Wildcards route anything but LIST only what litellm's bundled price DB
# happens to know (stale: e.g. OpenCode Zen's 60 models showed up as 1,
# kimi-k3 missing entirely). Providers publish the truth at /models, so
# enumerate that and emit explicit entries. Wildcards stay in the template
# for ad-hoc slugs; these entries make the LISTING complete and accurate.
# prefix|base_url|key_var|routing[|vision_ids]
#   native -> litellm has a first-class provider: route as "<prefix>/<id>"
#     with NO api_base so provider-specific behaviour survives (OpenRouter's
#     HTTP-Referer/X-Title attribution — routing these through the generic
#     openai client made OpenRouter report the caller as "unknown").
#   custom -> OpenAI-compatible endpoint litellm has no provider for:
#     route as "openai/<id>" + api_base.
#   vision_ids (optional 5th column) -> comma-separated model ids that must
#     route through the generic openai client even under a native provider,
#     because the native client flattens list content to a string and drops
#     image parts (litellm's DeepSeek client: "DeepSeek does not support
#     content in list format"). Those entries also get supports_vision.
PROVIDER_CATALOGS="opencode-go|https://opencode.ai/inference/go/openai/v1|OPENCODE_API_KEY|custom
opencode-zen|https://opencode.ai/inference/openai/v1|OPENCODE_API_KEY|custom
neuralwatt|https://api.neuralwatt.com/v1|NEURALWATT_API_KEY|custom
synthetic|https://api.synthetic.new/v1|SYNTHETIC_API_KEY|custom
openrouter|https://openrouter.ai/api/v1|OPENROUTER_API_KEY|native
deepseek|https://api.deepseek.com/v1|DEEPSEEK_API_KEY|native|deepseek-flash
ollama|${OLLAMA_BASE%/}|OLLAMA_API_KEY|custom"

# Last line of defence before a price reaches the config. jq already
# normalises the shapes we know about; this refuses anything that still
# isn't a plain number, because the failure mode is silent-then-total:
# litellm accepts the config, lists the model, and then rejects every
# request to it. Loud on stderr — a dropped price is worth seeing.
emit_cost() {  # field value
  case "${2}" in
    ''|null) return ;;
    *[!0-9.eE+-]*)
      echo "30-gateway: dropping non-numeric ${1} '${2}' for ${prefix}/${id}" >&2
      return ;;
  esac
  echo "      ${1}: ${2}"
}

catalog_fragment="$work/fragment"
while IFS='|' read -r prefix base keyvar routing vision_ids; do
  [ -n "${prefix}" ] || continue
  # Discovery and inference have different URLs for OpenCode.
  case "$prefix" in
    opencode-go)  list_url=https://opencode.ai/inference/go/v1/models ;;
    opencode-zen) list_url=https://opencode.ai/inference/v1/models ;;
    *)            list_url="${base}/models" ;;
  esac
  if [ -n "${keyvar}" ]; then
    # presence check AND request both run inside the privileged shell:
    # interpolating the key into curl's -H here would expose the secret in
    # this user's process argv, visible to any local process listing
    if ! sudo sh -c ". ${ENV_FILE} && [ -n \"\${${keyvar}:-}\" ]"; then
      continue   # provider not configured on this box
    fi
    # curl -K <file>: the header (and thus the key) never appears in ANY
    # process argv — /proc/<pid>/cmdline is world-readable even for root
    # processes, so `-H "Authorization: Bearer ..."` would leak it to any
    # local user running ps
    # here-doc, not printf args: the key never reaches any argv, whatever
    # /bin/sh happens to be (printf is a builtin in dash/bash, but the
    # guarantee shouldn't rest on that). Config file is 077 and removed
    # immediately; curl -K keeps the header out of the command line.
    raw="$(sudo sh -c "umask 077; . ${ENV_FILE}; cfg=\$(mktemp); \
      cat > \"\$cfg\" <<EOF
header = \"Authorization: Bearer \${${keyvar}}\"
EOF
      curl -fsS --retry 1 --max-time 25 -K \"\$cfg\" \"${list_url}\"; rc=\$?; rm -f \"\$cfg\"; exit \$rc" 2>/dev/null || true)"
  else
    # keyless endpoint: skip silently when unreachable
    raw="$(curl -fsS --max-time 10 "${list_url}" 2>/dev/null || true)"
  fi
  # Only expose compatible chat routes. Keep capability flags, validated
  # numeric limits and per-token costs. An empty projection is a failure.
  if ! ids="$(printf '%s' "$raw" | jq -r --arg provider "$prefix" -f "$REPO_DIR/config/catalog.jq")" || [[ -z "$ids" ]]; then
    # Never erase working routes on a network failure, invalid response or
    # expired key. Only reuse a configured provider in scheduled refreshes.
    if [[ -n "$REFRESH_ONLY" ]] &&
        cached_routes "$prefix" /opt/lavasec/litellm.yaml >> "$catalog_fragment"; then
      echo "30-gateway: WARNING: $prefix discovery failed, retaining its previous routes. Check provider credentials and service status." >&2
      continue
    fi
    echo "30-gateway: catalog fetch FAILED for $prefix. No usable fallback, keeping live config." >&2
    rm -f "$catalog_fragment" "$rendered"
    exit 1
  fi
  count=0
  matched_vision_ids=","
  # \x1f (unit separator), NOT tab: tab is IFS *whitespace*, so bash
  # collapses runs of it and empty fields shift every later value into the
  # wrong variable (observed: cache price landing in max_output_tokens)
  while IFS=$'\x1f' read -r id in_cost out_cost ctx max_out cache_r cache_w vision reasoning tools efforts; do
    [ -n "${id}" ] || continue
    case "${id}" in *'"'*|*'*'*) continue ;; esac   # skip ids we can't quote safely
    # A native provider whose client flattens list content (DeepSeek) drops
    # image parts, so its named vision models route through the generic openai
    # client + the provider's own base URL, which forwards image_url. Others
    # keep native routing (provider-specific behaviour survives).
    model_routing="${routing}"
    model_vision="${vision}"
    case ",${vision_ids}," in
      *",${id},"*)
        matched_vision_ids+="${id},"
        model_vision=true
        [ "${routing}" = "native" ] && model_routing="custom" ;;
    esac
    {
      echo "  - model_name: \"${prefix}/${id}\""
      echo "    litellm_params:"
      if [ "${model_routing}" = "native" ]; then
        echo "      model: \"${prefix}/${id}\""
      else
        echo "      model: \"openai/${id}\""
        echo "      api_base: \"${base}\""
      fi
      if [ -n "${keyvar}" ]; then
        # LiteLLM takes the key from this credential, while model
        # and api_base select the protocol even for DeepSeek vision.
        echo "      litellm_credential_name: ${prefix}"
      else
        echo "      api_key: \"none\""
      fi
      echo "    model_info:"
      echo "      mode: chat"
      echo "      lava_discovered: true"
      emit_cost input_cost_per_token "${in_cost}"
      emit_cost output_cost_per_token "${out_cost}"
      case "${ctx}" in ''|null|0) ;; *) echo "      max_input_tokens: ${ctx}" ;; esac
      # sizes: 0 is meaningless, unlike a published price of 0
      case "${max_out}" in ''|null|0) ;; *) echo "      max_output_tokens: ${max_out}" ;; esac
      emit_cost cache_read_input_token_cost "${cache_r}"
      emit_cost cache_creation_input_token_cost "${cache_w}"
      case "${model_vision}" in true) echo "      supports_vision: true" ;; esac
      case "${reasoning}" in true) echo "      supports_reasoning: true" ;; esac
      # catalog.jq emits only a JSON array of allowlisted LiteLLM levels.
      if [[ -n "$efforts" ]]; then
        echo "      reasoning_effort_levels: $efforts"
        # /model/info may fill an undeclared list from another deployment
        # of openai/<id>. Let clients verify which route supplied the list.
        echo "      lava_effort_source: \"${prefix}/${id}\""
      fi
      case "${tools}" in true|false) echo "      supports_function_calling: ${tools}" ;; esac
    } >> "${catalog_fragment}"
    count=$((count + 1))
  done <<< "${ids}"
  # Keep the other routes usable if a provider retires or renames a model.
  if [[ -n "$vision_ids" ]]; then
    IFS=, read -r -a expected_vision_ids <<< "$vision_ids"
    for expected in "${expected_vision_ids[@]}"; do
      if [[ -n "$expected" && "$matched_vision_ids" != *",$expected,"* ]]; then
        echo "30-gateway: WARNING: $prefix/$expected missing from catalog, vision override was not applied" >&2
      fi
    done
  fi
  echo "30-gateway: synced ${count} models from ${prefix}"
done <<< "${PROVIDER_CATALOGS}"

# splice the generated entries into model_list (before general_settings)
if [ -s "${catalog_fragment}" ]; then
  spliced="$work/spliced"
  awk -v frag="${catalog_fragment}" '
    /^general_settings:/ && !done {
      while ((getline line < frag) > 0) print line
      close(frag); done = 1
    }
    { print }
  ' "${rendered}" > "${spliced}"
  mv "${spliced}" "${rendered}"
fi
rm -f "${catalog_fragment}"

if ! grep -q "model_name" "${rendered}"; then
  echo "30-gateway: rendered catalog has no models — no provider key in ${ENV_FILE} matches any template section" >&2
  rm -f "${rendered}"
  exit 1
fi
# Sync from the running server even on a no-op tick so interrupted syncs
# self-heal. A root timer explicitly drops to the bootstrap user's HOME.
sync_clients() {
  local changes unit
  if [[ -n "${LAVA_CLIENT_USER:-}" && $EUID == 0 ]]; then
    changes="$(runuser -u "$LAVA_CLIENT_USER" -- bash "$REPO_DIR/scripts/sync-gateway-clients.sh")"
  else
    changes="$(bash "$REPO_DIR/scripts/sync-gateway-clients.sh")"
  fi
  while read -r unit; do
    case "$unit" in
      opencode-web|dsh-web)
        echo "30-gateway: updated $unit model list"
        if systemctl is-active --quiet "$unit"; then
          sudo systemctl try-restart "$unit"
        fi ;;
    esac
  done <<< "$changes"
}

# --- verify: up within 180s, loopback-only, models listed with master key ---
# A function (not an inline exit) so the refresh path can roll back when a
# new catalog installs but fails to serve.
verify_gateway() {
  local up="" models model_count deadline=$((SECONDS + 180))
  while (( SECONDS < deadline )); do
    if curl -fsS --max-time 2 http://127.0.0.1:4000/health/liveliness >/dev/null 2>&1; then
      up=1
      break
    fi
    sleep 1
  done
  if [ -z "${up}" ]; then
    echo "gateway did not come up — check: journalctl -u litellm -n 50" >&2
    return 1
  fi

  if ! ss -tln | grep '127\.0\.0\.1:4000' >/dev/null; then
    echo "gateway not bound to 127.0.0.1:4000" >&2
    return 1
  fi
  if ss -tln | grep -E '(0\.0\.0\.0|\[::\]):4000' >/dev/null; then
    echo "gateway exposed beyond loopback — refusing" >&2
    return 1
  fi

  # same non-argv rule as every other credential path in this repo
  if ! models="$(sudo sh -c "umask 077; . ${ENV_FILE}; cfg=\$(mktemp); \
    cat > \"\$cfg\" <<EOF
header = \"Authorization: Bearer \${LITELLM_MASTER_KEY}\"
EOF
    curl -fsS --max-time 20 -K \"\$cfg\" http://127.0.0.1:4000/v1/models; rc=\$?; rm -f \"\$cfg\"; exit \$rc")"; then
    echo "gateway did not answer /v1/models — check: journalctl -u litellm -n 50" >&2
    return 1
  fi
  model_count="$(printf '%s' "${models}" | jq '.data | length' 2>/dev/null || echo 0)"
  if [ -z "${model_count}" ] || [ "${model_count}" -eq 0 ]; then
    echo "gateway is up but lists zero models — check /opt/lavasec/litellm.yaml" >&2
    return 1
  fi
  printf '%s' "${models}" | jq -r '.data[0:5][].id' | sed 's/^/  model: /'
  echo "30-gateway: OK (${model_count} models, $(/opt/lavasec/venv/bin/litellm --version 2>/dev/null || true))"
}

# refresh-only with an identical catalog: the live gateway is already serving
# it, so restarting would interrupt in-flight requests for nothing. Confirm it
# is healthy, then stop; if it is NOT healthy, fall through and restart.
config_changed=1
hook="$REPO_DIR/config/lava_session.py"
if sudo cmp -s "$rendered" /opt/lavasec/litellm.yaml && sudo cmp -s "$hook" /opt/lavasec/lava_session.py; then
  config_changed=0
fi
if [ -n "${REFRESH_ONLY}" ] && [ "${config_changed}" -eq 0 ] && verify_gateway; then
  rm -f "${rendered}"
  echo "30-gateway: catalog unchanged — no restart"
  sync_clients
  exit 0
elif [ -n "${REFRESH_ONLY}" ] && [ "${config_changed}" -eq 0 ]; then
  echo "30-gateway: catalog unchanged but gateway unhealthy — restarting" >&2
fi

# snapshot the live catalog so a bad render can be rolled back (refresh-only)
backup=""
if [ -n "${REFRESH_ONLY}" ] && sudo test -f /opt/lavasec/litellm.yaml; then
  backup="$work/previous"
  sudo cp /opt/lavasec/litellm.yaml "${backup}"
  if [[ -f /opt/lavasec/lava_session.py ]]; then
    cp /opt/lavasec/lava_session.py "$work/previous_hook"
  fi
fi

sudo install -m 644 "$hook" /opt/lavasec/lava_session.py
sudo install -m 644 "${rendered}" /opt/lavasec/litellm.yaml
rm -f "${rendered}"
if [ -z "${REFRESH_ONLY}" ]; then
  sudo install -m 644 "${REPO_DIR}/systemd/litellm.service" /etc/systemd/system/litellm.service
  install_refresh_unit
  sudo systemctl enable litellm >/dev/null
fi
# On a refresh failure, restore the snapshot even if systemd rejects the restart.
if ! sudo systemctl restart litellm || ! verify_gateway; then
  if [ -n "${backup}" ] && [ -s "${backup}" ]; then
    echo "30-gateway: refresh failed — rolling back to the previous catalog" >&2
    sudo install -m 644 "${backup}" /opt/lavasec/litellm.yaml
    if [[ -f "$work/previous_hook" ]]; then
      sudo install -m 644 "$work/previous_hook" /opt/lavasec/lava_session.py
    fi
    if sudo systemctl restart litellm && verify_gateway; then
      echo "30-gateway: rollback OK — previous catalog restored" >&2
    else
      echo "30-gateway: rollback ALSO failed — manual attention: journalctl -u litellm -n 50" >&2
    fi
  fi
  rm -f "${backup}"
  exit 1
fi
rm -f "${backup}"

# Initial bootstrap writes the client key in the next slice. A normal
# provider add/rotation can sync immediately if the client key still matches.
if [[ -n "$REFRESH_ONLY" ]] || {
    [[ -s "$HOME/.config/lavasec/gateway-key" ]] &&
    sudo sh -c '. /etc/lavasec/lavasec.env && printf "%s" "$LITELLM_MASTER_KEY"' |
      cmp -s - <(tr -d '\n' < "$HOME/.config/lavasec/gateway-key")
}; then
  sync_clients
fi
