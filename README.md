# lavasec-base

[![ci](https://github.com/lavasecurity/lavasec-base/actions/workflows/ci.yml/badge.svg)](https://github.com/lavasecurity/lavasec-base/actions/workflows/ci.yml)
[![e2e](https://github.com/lavasecurity/lavasec-base/actions/workflows/e2e.yml/badge.svg)](https://github.com/lavasecurity/lavasec-base/actions/workflows/e2e.yml)
[![security](https://github.com/lavasecurity/lavasec-base/actions/workflows/security.yml/badge.svg)](https://github.com/lavasecurity/lavasec-base/actions/workflows/security.yml)
![platform](https://img.shields.io/badge/platform-Ubuntu%2024.04%20·%20arm64%20%7C%20x86__64-E95420)
![free tier](https://img.shields.io/badge/runs%20on-Oracle%20Always%20Free-2f6db3)
[![license](https://img.shields.io/badge/license-MIT-green)](LICENSE)

Stages LLM-provider access on a fresh VM — nothing more, nothing less:
**[pi](https://pi.dev)** as the coding agent, **git** keeping your repos in
sync, and a **[LiteLLM](https://docs.litellm.ai)** gateway on loopback that
holds every provider credential. One idempotent bootstrap.

```
pi ──▶ http://127.0.0.1:4000/v1 (LiteLLM gateway) ──▶ Anthropic · OpenAI · DeepSeek · OpenRouter · …
```

Provider keys live in one root-owned file on the VM. pi — and any other local
tool — only ever talks to the loopback gateway.

## What you get

- **pi wired to the gateway** — one local endpoint; `config/litellm.yaml` is the curated model catalog and pi mirrors it automatically
- **repos that keep themselves fresh** — cloned into `~/src/` with a read-only fine-grained PAT
- **one place for every key** — add or rotate a provider credential by editing one line and restarting one service
- **loopback-only by construction** — the gateway binds `127.0.0.1` and bootstrap verifies it; pair with an SSH-only cloud security list and nothing else is reachable
- **idempotent bootstrap** — re-run it any time; it repairs instead of breaking, and fails loudly with instructions when something needs you

## From zero

Any Ubuntu 24.04 VM works (Oracle free tier A1.Flex is the tested
reference). At creation time you need exactly three things: your SSH
public key, a public IP, and a security list that allows **SSH only** —
everything else stays closed forever.

## Quickstart (on the VM)

Guided — the wizard walks keys → sync token → tailnet → bootstrap, keeps
anything that already exists, and never echoes a secret:

```bash
sudo apt-get update -q && sudo apt-get install -y git   # minimal images lack git
git clone https://github.com/lavasecurity/lavasec-base.git
cd lavasec-base
./setup.sh
```

Manual, if you prefer doing the same by hand:

```bash
sudo install -m 600 -D env/example.env /etc/lavasec/lavasec.env
sudoedit /etc/lavasec/lavasec.env   # fill in real keys
./bootstrap.sh
```

The last step of bootstrap proves the whole chain with a real completion:
`pi → gateway → provider → "LAVA-GATEWAY-OK"`. After that, a bare `pi` in any
new shell defaults to the gateway and the verified model — your own
`--provider`/`--model` flags override.

## Layout

| path | what |
|---|---|
| `setup.sh` | interactive first-run wizard (keys → token → tailnet → bootstrap) |
| `bootstrap.sh` | runs `scripts/` in order; idempotent |
| `scripts/10-system.sh` | base packages (git, python3+venv, node 22) |
| `scripts/20-git.sh` | git identity, auth, sync repos from `config/repos.txt` |
| `scripts/30-gateway.sh` | LiteLLM install + hardened systemd service |
| `scripts/40-pi.sh` | pi install + gateway provider extension + live round-trip check |
| `scripts/50-tailscale.sh` | tailnet access, zero new cloud ingress (one-time device approval) |
| `scripts/55-opencode.sh` | OpenCode harness wired to the gateway (T3 Code's agent backend) |
| `scripts/60-t3code.sh` | T3 Code (`t3 serve`) web/mobile UI on the tailnet |
| `scripts/65-opencode-web.sh` | OpenCode's own web UI on the tailnet (second surface) |
| `scripts/67-dsh-web.sh` | DeepSeek Harness web UI on the tailnet and headless CLI via LiteLLM |
| `scripts/70-verify-tracing.sh` | reconciles what Langfuse recorded against `/model/info` (skips when tracing is off) |
| `ci/mock-provider.py` | mock OpenAI-compatible provider so CI runs the real chain with no real keys |
| `config/litellm.yaml` | gateway model routes (keys via env, never inline) |
| `config/pi/` | pi extension registering the local gateway |
| `config/repos.txt` | repos to sync |
| `systemd/litellm.service` | unit template |
| `env/example.env` | secret template — real values live only on the VM |

## DeepSeek Harness (DSH)

Run `bash scripts/67-dsh-web.sh` as the VM user to add
[DSH](https://github.com/deepseek-ai/deepseek-harness) to an existing box
after the gateway, pi and Tailscale steps. The regular bootstrap also runs
it. DSH uses a private Node.js runtime under `~/.local/share/lavasec/dsh`
and installs its launcher at `~/.local/bin/dsh`. The script pins both
versions and verifies the Node archive. It leaves the system Node alone.

1. Connect to Tailscale. On the VM, run
   `grep '^dsh web:' /run/lavasec-dsh/web.log` and open the printed URL.
   This is a private login link. Keep it out of tickets, CI logs and chat.
2. Select **Choose workspace** and pick a repo under `~/src`. The model
   picker lists **Lava gateway** routes from LiteLLM. Pick a different
   model there to change the default for new sessions.
3. After a service restart, retrieve the current link with the same command.
   Check service health with `systemctl is-active dsh-web`.

The service binds the VM's Tailscale IPv4 on port 3080. It also trusts
the VM's full MagicDNS name. It uses HTTP inside Tailscale's encrypted
connection. For SSH forwarding only, set `DSH_LOOPBACK_ONLY=1` on each
bootstrap and forward local port 3080 to `127.0.0.1:3080` on the VM.
No public listener or Tailscale Serve configuration is needed.

DSH is preview software with the VM user's file and command access.
Only give access to people you trust with that account. The launcher reads
the existing gateway key at startup. DSH product telemetry and extra
DeepSeek session-log uploads are disabled. Requests and auxiliary tasks
still send their inputs to the chosen gateway models.

The gateway automatically syncs the installed DSH catalog.
After rotating `LITELLM_MASTER_KEY`, rerun the full bootstrap
or run `bash scripts/30-gateway.sh`, `bash scripts/40-pi.sh`, then
`bash scripts/67-dsh-web.sh` in order. The middle step refreshes the local
gateway key that DSH reads at startup.

Bootstrap manages the home patch under `~/.local/share/lavasec/dsh/home`
and only seeds new web and headless profiles. The initial model prefers
DeepSeek Flash when available. Existing profile choices survive a rerun.
To stop DSH, run `sudo systemctl disable --now dsh-web`. The next full
bootstrap enables it again.

## Versions

`main` is the moving edge. Tags mark states verified end-to-end **on a real
box**, which is a stronger claim than CI-green — CI cannot reach the tailnet
slices or the Langfuse path. For a known-good starting point:

```bash
git tag -l                          # list verified states
git switch -c pinned-v0.1.0 v0.1.0  # pin to one
```

A local branch rather than a bare `git checkout v0.1.0`: this repo is itself in
`config/repos.txt`, so `20-git.sh` syncs it, and a branch with no upstream is
left alone by design. (A detached HEAD is left alone too — `pull --ff-only`
cannot fast-forward one — but a named branch says *why* the checkout is pinned.)

`bootstrap.sh` prints the checkout it is running from as its first line
(`git describe`, with `-dirty` when locally edited), so pasted output always
says which version produced it. See [CHANGELOG.md](CHANGELOG.md).

## What CI checks

`ci` is static: `bash -n`, shellcheck, config sanity, and two structural guards
(no credential-bearing `curl` options, no secret-shaped strings).

`e2e` runs the chain for real on a throwaway Ubuntu 24.04 runner — because
static analysis cannot see runtime behaviour, and shellcheck does not flag the
`printf | grep -q` + `pipefail` false negative that once reached `main` green.
A mock provider (`ci/mock-provider.py`) plugs into the `OLLAMA_BASE` override,
so no real credentials are involved and fork PRs work unchanged. It also
starts DSH on loopback and checks browser authentication, a repeat install
and a headless request through the gateway. It verifies that the
gateway is loopback-only, the catalog round-trips a sentinel, and no credential
ever appeared in a process command line.

Not covered: `50-tailscale`, `60-t3code` and `65-opencode-web` need a live
tailnet, which a hosted runner has no way to join. Those stay owner-verified on
the box. The run list is derived, so a newly added slice is included
automatically rather than silently skipped.

## Adding a repo to sync

1. Add `org/name` to `config/repos.txt` — or, for private/box-specific
   entries, to `config/repos.local.txt` (gitignored, same format; the sync
   PAT covers all org repos either way).
2. Run `./bootstrap.sh` — it clones into `~/src/`. A missing or invalid
   token fails loudly with setup instructions.

## Adding or rotating a provider key

```bash
sudoedit /etc/lavasec/lavasec.env
bash scripts/30-gateway.sh
```

`30-gateway.sh` re-renders the catalog for the keys you now have,
restarts the service, and re-verifies it — required when *adding* a
provider's first key, and harmless for a plain rotation. Clients never
notice — they only hold the local gateway key.

## Catalog refresh and client configuration

The gateway keeps `http://127.0.0.1:4000/v1` as the shared OpenAI-compatible
endpoint. Model entries refer to named credentials that resolve environment
variables at startup. Go and Zen share `OPENCODE_API_KEY` with separate route
and credential names. Secret values stay out of generated files.

The timer runs from a root-owned snapshot in `/opt/lavasec/catalog-refresh`.
After updating the checkout, run `bash scripts/30-gateway.sh --install-refresh`
as the service owner to update that snapshot. Supply the same `OLLAMA_BASE`
override if using a custom endpoint. A full gateway setup also updates it.

The systemd timer refreshes provider catalogs every six hours with up to
15 minutes of jitter. A failed discovery retains that provider's previous
routes when available. A failed gateway health check restores the last
working configuration. Set `LITELLM_REFRESH_TIMER=off` during setup to opt out.

After a successful refresh, the service runs the client sync as the user who
installed the gateway. It updates the Lava provider in OpenCode and any
existing DeepSeek Harness (DSH) home overlay. T3 Code and Dagu use OpenCode.
Only changed client services that are already running restart. Reopening
DSH may require its new login link after a restart. User profiles and
selected models are preserved. An unchanged refresh repairs stale client lists.

The refresh copies provider-declared effort levels into LiteLLM's
`model_info.reasoning_effort_levels`. DSH shows these under **Effort** in
the model picker. Leaving the choice unset preserves the provider default.
DSH omits Off because its adapter would send `none` even on requests
without a selection. A reasoning flag alone does not create a DSH selector.
OpenCode prefers the same declared levels and keeps its existing fallback
when a provider publishes no list.

```bash
sudo systemctl start litellm-catalog-refresh.service
systemctl list-timers litellm-catalog-refresh.timer
journalctl -u litellm-catalog-refresh.service -n 25
```

### OpenCode Go native API

The optional Go endpoints below accept a LiteLLM key on loopback. Virtual
keys need the specific passthrough routes in their allowed routes. Use bare
upstream model IDs on these endpoints. Supply the conversation's stable
ID as `x-pass-x-opencode-session` for inference. The gateway sets the upstream
credential. Native usage and cost reporting depend on the protocol.

| Method | Path |
| --- | --- |
| GET | `/opencode-go/v1/models` |
| POST | `/opencode-go/v1/chat/completions` |
| POST | `/opencode-go/v1/responses` |
| POST | `/opencode-go/v1/messages` |

Normal gateway calls keep the provider prefix, for example
`opencode-go/deepseek-v4.1-flash`. OpenCode supplies the conversation ID in
`x-session-id`. Other clients can send `x-opencode-session` or
`x-litellm-session-id` to the shared chat endpoint. The gateway forwards
the session only for Go and Zen. Avoid sharing a fixed ID across conversations.

## Tracing (optional)

Add `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, and `LANGFUSE_HOST` to
`/etc/lavasec/lavasec.env` and re-run `bash scripts/30-gateway.sh`. Because
every client reaches providers through the gateway, instrumenting it once
traces them all — pi, opencode, and the web UIs — with no client-side SDK.
Leave the keys empty and nothing is installed or sent.

Reading the traces: Langfuse's **model** field is the routing string, not the
name you called. Providers LiteLLM supports natively show their own prefix
(`openrouter/…`), but an OpenAI-compatible endpoint it has no provider for is
dispatched as `openai/<id>` — so a Neuralwatt call appears as
`openai/glm-5.2`. That is the protocol adapter, not the vendor; the request
went to Neuralwatt. Every trace is tagged `model_group:<the name you called>`,
so filter or group by that tag for true per-vendor attribution — necessary
once a real `OPENAI_API_KEY` exists, since native OpenAI routes would
otherwise share the same `openai/` namespace.

`scripts/70-verify-tracing.sh` keeps the two sides honest: it sends one
minimal probe per configured provider, fetches that exact trace back by id,
and fails if the trace is missing, if its `model_group` tag disagrees with the
model you called, or if its cost contradicts the price in `/model/info`. A
provider that publishes no pricing is expected to report zero, so that case
passes rather than crying wolf. It runs as part of `bootstrap.sh` and skips
silently when tracing is off.

## Adding a model

The gateway discovers model IDs and metadata from configured providers.
The coding clients use explicit chat routes selected by `config/catalog.jq`.
For Go and Zen the default list requires advertised Chat Completions support.
The Go native endpoints cover additional protocols. Token rates are base
rates and can differ from a provider's final bill.

DeepSeek and OpenRouter retain wildcard routing for ad hoc IDs. LiteLLM's
own model list may also include wildcard expansions. The coding clients
filter these against discovery so batch and non-chat models stay out of
their pickers. OpenAI and Anthropic have only wildcard routes and use
LiteLLM's built-in listings.

---

See [PLAN.md](PLAN.md) for the slice-by-slice build history and design decisions.
