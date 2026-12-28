#!/usr/bin/env bash
set -euo pipefail
# OpenCode harness wired to the loopback gateway — the T3 Code-supported
# agent whose provider config accepts a custom OpenAI-compatible endpoint.
# Provider credentials stay in the gateway; opencode's config carries only
# an {env:LITELLM_MASTER_KEY} reference, resolved at runtime from the
# gateway-key file (never a literal secret on disk here).
#
# Use the same catalog projection on bootstrap and scheduled refresh.

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
KEY_FILE="${HOME}/.config/lavasec/gateway-key"
OC_CONFIG_DIR="${HOME}/.config/opencode"

# opencode is installed into a USER-WRITABLE npm prefix (~/.local), never
# the root-owned global (/usr/lib/node_modules). This is load-bearing:
# T3 Code (60-t3code.sh, NoNewPrivileges=true) cannot elevate, and its
# "update opencode" runs `opencode upgrade`, which uses the npm method —
# `npm install -g opencode-ai`. Against the root-owned global that dies
# EACCES → npm exit 243 → "Provider update failed". Against the user prefix
# the same command writes to ~/.local and succeeds unprivileged. The prefix
# is recorded in the user's ~/.npmrc so opencode's bare `npm install -g`
# lands here, and ~/.local/bin is already on PATH for login/interactive
# shells via the stock ~/.profile.
OC_PREFIX="${HOME}/.local"
OC_BIN_DIR="${OC_PREFIX}/bin"
export PATH="${OC_BIN_DIR}:${PATH}"

if [ ! -s "${KEY_FILE}" ]; then
  echo "55-opencode: missing ${KEY_FILE} — run the gateway client setup first" >&2
  exit 1
fi

# Install + postinstall run AS THIS USER, not root. opencode-ai's
# postinstall calls verifyBinary(), which EXECUTES the binary, which then
# materialises its config dir from HOME/XDG — owner = whoever ran it. As
# this user that is ~/.config/opencode owned by this user, so the
# unprivileged config write below just works. The old root install instead
# left root-owned config dirs under this user's home: `sudo -H` preserves
# HOME and XDG_* survives sudo, so a fresh box could never finish this
# slice. Running as the user sidesteps the whole class — the root-owned-dir
# reclaim block below stays only to mend boxes already broken by the
# previous install.
#
# The prefix above is persisted to ~/.npmrc, so `npm install -g` lands in
# OC_PREFIX and `npm root -g` returns OC_PREFIX/lib/node_modules.
#
# Gate on the USER-prefix binary actually WORKING (`--version`), invoking it
# by absolute path: `command -v opencode` / a PATH search would fall back to
# the stale root-owned /usr/bin/opencode left by the old install and pass. A
# bare `-x` is not enough either: `npm install --ignore-scripts` creates the
# bin symlink BEFORE the separate postinstall.mjs fetches the platform
# binary, so if postinstall fails or bootstrap is interrupted, `-x` is
# satisfied by a broken symlink and the required postinstall is skipped
# forever. `--version` on the absolute path fails for either a missing OR
# broken install, so a re-run of bootstrap repairs it instead of selecting
# an unusable copy (postinstall failure still aborts loudly under `set -e`).
#
# opencode-ai NEEDS its own postinstall (fetches the platform binary). Keep
# --ignore-scripts so no transitive package runs code, then run THIS
# package's postinstall deliberately.
npm config set prefix "${OC_PREFIX}"
if ! "${OC_BIN_DIR}/opencode" --version >/dev/null 2>&1; then
  npm install -g --ignore-scripts opencode-ai >/dev/null
  (cd "$(npm root -g)/opencode-ai" && node postinstall.mjs >/dev/null)
fi
echo "55-opencode: opencode $(opencode --version 2>/dev/null | head -1)"

mkdir -p "${OC_CONFIG_DIR}"
# Repair a box already broken by the OLD root postinstall (pre-user-prefix
# installs ran verifyBinary() as root, creating root-owned dirs here):
# mkdir -p succeeds on an existing unwritable directory, so without this the
# write below fails with a bare "Permission denied" forever. Scoped to the
# one directory this script declares it owns. Fresh boxes never hit it.
if [ ! -w "${OC_CONFIG_DIR}" ]; then
  echo "55-opencode: ${OC_CONFIG_DIR} not writable ($(stat -c '%U:%G %a' "${OC_CONFIG_DIR}")) — reclaiming"
  sudo chown -R "$(id -u):$(id -g)" "${OC_CONFIG_DIR}"
fi

bash "$REPO_DIR/scripts/sync-gateway-clients.sh" --bootstrap-opencode >/dev/null

# Pick only models that the current catalog actually advertises. Zen and
# Go share a key but are independently entitled. Try the other plan if the
# first fails unless the operator requested a specific smoke-test model.
CHECK_MODEL="${OC_CHECK_MODEL:-}"
CHECK_FALLBACK_MODEL=""
if [[ -z "$CHECK_MODEL" ]]; then
  candidates="$(jq -er '
    .provider["lava-gateway"].models | keys as $ids
    | def plan($name): first($ids[] | select(startswith($name + "/"))) // "";
    (["deepseek/deepseek-flash", "deepseek/deepseek-chat", "openrouter/openai/gpt-4o-mini",
      "neuralwatt/qwen3.6-35b", "synthetic/syn:small:text", "anthropic/claude-haiku-4-5",
      "openai/gpt-4o-mini", "opencode-zen/claude-haiku-4-5", "opencode-go/deepseek-v4.1-flash"]
     | map(select(. as $id | $ids | index($id))) | .[0] // $ids[0]) as $model
    | [$model, (if ($model | startswith("opencode-zen/")) then plan("opencode-go")
                elif ($model | startswith("opencode-go/")) then plan("opencode-zen")
                else "" end)] | @tsv' "$OC_CONFIG_DIR/opencode.json")"
  IFS=$'\t' read -r CHECK_MODEL CHECK_FALLBACK_MODEL <<< "$candidates"
fi

# round-trip: a real completion opencode → gateway → provider.
# success = exit 0 AND sentinel (the prompt contains the sentinel, so
# output alone could false-pass on an echoed error). One retry: the very
# first run after a config change can hang on opencode's server spawn
# (observed once — 120s of silence, then killed), and heals immediately.
ok=""
reply=""
for m in "${CHECK_MODEL}" ${CHECK_FALLBACK_MODEL:+${CHECK_FALLBACK_MODEL}}; do
  [ -n "${m}" ] || continue
  for attempt in 1 2; do
    if reply=$(LITELLM_MASTER_KEY="$(cat "${KEY_FILE}")" timeout 120 opencode run \
          --model "lava-gateway/${m}" \
          "Reply with exactly: OC-GATEWAY-OK" 2>&1 < /dev/null) && grep -q "OC-GATEWAY-OK" <<< "${reply}"; then
      CHECK_MODEL="${m}"
      ok=1
      break
    fi
    if [ "${attempt}" = 1 ]; then
      echo "55-opencode: round-trip via ${m} failed — retrying once" >&2
      sleep 5
    fi
  done
  [ -n "${ok}" ] && break
done
if [ -z "${ok}" ]; then
  echo "55-opencode: round-trip FAILED after retry:" >&2
  printf '%s\n' "${reply}" | tail -5 >&2
  exit 1
fi
echo "55-opencode: OK (${CHECK_MODEL} round-trip via gateway verified)"
