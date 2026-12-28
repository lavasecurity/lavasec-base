#!/usr/bin/env bash
set -euo pipefail
# DeepSeek Harness on this machine's tailnet IPv4. Loopback mode also
# works on a standalone box with SSH forwarding, and on CI.
if (( EUID == 0 )); then
  echo "67-dsh-web: run as the regular service user without sudo" >&2
  exit 1
fi
umask 077
repo="$(cd "$(dirname "$0")/.." && pwd)"
key="$HOME/.config/lavasec/gateway-key"
base="$HOME/.local/share/lavasec/dsh"
state="$base/home"
bin="$HOME/.local/bin/dsh"
version=0.4.0-rc.1
node_version=24.24.0
release="$base/$version-node$node_version"
port=3080
log=/run/lavasec-dsh/web.log

fail() { echo "67-dsh-web: $*" >&2; exit 1; }
[[ -s "$key" ]] || fail "run scripts/40-pi.sh first"
[[ "${DSH_LOOPBACK_ONLY:-0}" =~ ^[01]$ ]] || fail "DSH_LOOPBACK_ONLY must be 0 or 1"
if [[ "${DSH_LOOPBACK_ONLY:-0}" == 1 ]]; then
  ip=127.0.0.1
  trusted=""
else
  status="$(tailscale status --json)"
  ip="$(jq -er 'select(.BackendState == "Running") | first(.Self.TailscaleIPs[]
    | select(test("^100[.][0-9]+[.][0-9]+[.][0-9]+$")))' <<<"$status")" ||
    fail "no tailnet IPv4, run scripts/50-tailscale.sh first"
  [[ -n "$ip" ]] || fail "missing Tailscale IP"
  dns="$(jq -r '.Self.DNSName // "" | rtrimstr(".")' <<<"$status")"
  trusted=""
  if [[ -n "$dns" ]]; then
    [[ "$dns" =~ ^[A-Za-z0-9.-]+$ ]] || fail "invalid MagicDNS name"
    trusted="--trusted-host $dns:$port"
  fi
fi
if [[ -e "$bin" || -L "$bin" ]]; then
  grep -qsxF '# lavasec-base DSH launcher' "$bin" || fail "refusing to overwrite $bin"
fi
overlay="$state/cordis.patch.yml"
if [[ -L "$overlay" ]]; then
  [[ -f "$overlay" ]] || fail "invalid overlay symlink"
  overlay="$(realpath "$overlay")"
elif [[ -e "$overlay" && ! -f "$overlay" ]]; then
  fail "expected a regular overlay file at $overlay"
fi

mkdir -p "$HOME/.local/bin" "$state" "$release"
tmp="$(mktemp -d "$base/.install.XXXXXXXX")"
replacement=""
trap 'rm -rf "$tmp"; rm -f -- "$replacement"' EXIT

# Only the allowlisted catalog fields pass through jq. Neither the request
# key nor LiteLLM's upstream credential fields go into argv or the patch.
printf 'header = "Authorization: Bearer %s"\n' "$(cat "$key")" > "$tmp/auth"
curl --noproxy '*' -fsS --max-time 30 -K "$tmp/auth" http://127.0.0.1:4000/model/info |
  jq -e --slurpfile md /dev/null -f "$repo/config/clients/models.jq" |
  jq -L "$repo/config/clients" -e -f "$repo/config/dsh/gateway.jq" > "$tmp/catalog"
jq -e -f "$repo/config/dsh/default.jq" "$tmp/catalog" > "$tmp/default"

# DSH requires a newer Node than pi and T3. Pin the official archive and
# keep it local so other services and their native modules are unaffected.
export PATH="$release/bin:$PATH"
if [[ "$("$release/bin/node" -v 2>/dev/null || true)" != "v$node_version" ]]; then
  case "$(uname -m)" in
    aarch64) arch=arm64; sha=b6f6681e3560e4d61ffbcd6686e25640624276f4b6b28015647bbeee0fb9a5a8 ;;
    x86_64)  arch=x64;   sha=dde10a3a9dc4b3a942ecd0aef322dd9ed3ad869eebe7988cfba8101efd6ea937 ;;
    *) fail "unsupported architecture" ;;
  esac
  curl -fsSL --retry 3 "https://nodejs.org/dist/v$node_version/node-v$node_version-linux-$arch.tar.gz" -o "$tmp/node.tar.gz"
  echo "$sha  $tmp/node.tar.gz" | sha256sum -c - >/dev/null
  tar -xzf "$tmp/node.tar.gz" --strip-components=1 -C "$release"
fi
cli="$release/node_modules/.bin/dsh"
if [[ ! -x "$cli" || ! -f "$release/.installed" ]]; then
  npm install --prefix "$release" --ignore-scripts --no-audit --no-fund --save-exact "@deepseek-ai/dsh@$version"
  [[ -x "$cli" ]] || fail "DSH executable missing"
  touch "$release/.installed"
fi

cat > "$tmp/launcher" <<EOF
#!/usr/bin/env bash
# lavasec-base DSH launcher
set -eu
umask 077
export DSH_HOME="$state" DSH_TELEMETRY_DISABLED=1
export PATH="$release/bin:\$PATH"
LITELLM_MASTER_KEY="\$(cat "$key")"
export LITELLM_MASTER_KEY
exec "$cli" "\$@"
EOF
chmod 700 "$tmp/launcher"
if ! cmp -s "$tmp/launcher" "$bin"; then
  mv "$tmp/launcher" "$bin"
fi
# Only the home overlay belongs to bootstrap. Never replace preferences
# saved in Settings or reset the user's most recently selected model.
catalog_changed=0
if ! cmp -s "$tmp/catalog" "$overlay"; then
  # Stage beside the real destination, including linked dotfiles.
  replacement="$(mktemp "$overlay.XXXXXXXX")"
  cat "$tmp/catalog" > "$replacement"
  if [[ -f "$overlay" ]]; then chmod --reference="$overlay" "$replacement"; fi
  mv -T -- "$replacement" "$overlay"
  replacement=""
  catalog_changed=1
fi
for profile in web headless; do
  dir="$state/profiles/$profile"
  mkdir -p "$dir"
  if [[ ! -e "$dir/cordis.patch.yml" ]]; then
    cp "$tmp/default" "$dir/cordis.patch.yml"
  fi
done

# Restarts invalidate the printed login link. Restart only for meaningful
# changes, including key rotation (metadata only, no hash of the secret).
stamp="$( { stat -c '%y:%i:%s' "$key" "$release/.installed"; cat "$bin"; } | sha256sum | cut -d' ' -f1)"
cat > "$tmp/unit" <<EOF
[Unit]
Description=DeepSeek Harness web UI (lavasec-base)
After=network-online.target litellm.service tailscaled.service
Wants=network-online.target

[Service]
# Deployment fingerprint $stamp
User=$(id -un)
Environment=HOME=$HOME
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
WorkingDirectory=$HOME
RuntimeDirectory=lavasec-dsh
RuntimeDirectoryMode=0700
UMask=0077
ExecStart=/bin/bash -c 'exec "$bin" web --no-open --host $ip --port $port $trusted > "$log" 2>&1'
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
unit=/etc/systemd/system/dsh-web.service
recover_active=0
if ! sudo cmp -s "$tmp/unit" "$unit"; then
  sudo install -m 644 "$tmp/unit" "$unit"
  sudo systemctl daemon-reload
  sudo systemctl restart dsh-web
elif (( catalog_changed )); then
  sudo systemctl restart dsh-web
elif ! systemctl is-active --quiet dsh-web; then
  sudo systemctl start dsh-web
else
  recover_active=1
fi

# The startup link contains a bearer secret. Keep it in the private
# runtime directory, never in bootstrap output or the system journal.
url="http://$ip:$port"
for attempt in {1..90}; do
  listeners="$(ss -H -ltn "sport = :$port" | awk '{print $4}')"
  if [[ -n "$listeners" && "$listeners" != "$ip:$port" ]]; then
    sudo systemctl disable --now dsh-web
    fail "unexpected listener on $port, stopped dsh-web"
  fi
  if [[ -n "$listeners" ]]; then
    code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 3 "$url/api/remote.mux" || true)"
    if [[ "$code" != 000 && "$code" != 401 ]]; then
      sudo systemctl disable --now dsh-web
      fail "expected HTTP 401 from the protected API, received $code, stopped dsh-web"
    fi
    if [[ "$code" == 401 ]] && systemctl is-active --quiet dsh-web &&
        grep -qsF "dsh web: $url/?token=" "$log"; then
      if ! systemctl is-enabled --quiet dsh-web; then
        sudo systemctl enable dsh-web >/dev/null
      fi
      echo "67-dsh-web: DSH $version ready at $url (login required)"
      echo "67-dsh-web: retrieve the private login link on the VM with grep '^dsh web:' $log"
      exit 0
    fi
  fi
  # An unchanged active unit may be wedged or have lost its login link.
  # Allow three probes, then restart it once within the existing wait budget.
  if (( recover_active && attempt == 3 )); then
    echo "67-dsh-web: active service is not ready, restarting once" >&2
    sudo systemctl restart dsh-web
  fi
  sleep 1
done
sudo systemctl disable --now dsh-web
fail "DSH did not become ready, service disabled"
