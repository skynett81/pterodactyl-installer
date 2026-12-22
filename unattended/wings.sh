#!/bin/bash

set -e -o pipefail

######################################################################################
#                                                                                    #
# Project 'pterodactyl-installer' - unattended Wings installation                    #
#                                                                                    #
# Based on pterodactyl-installer (C) 2018 - 2026, Vilhelm Prytz, GPL-3.0-or-later.   #
# This script is not associated with the official Pterodactyl Project.               #
#                                                                                    #
######################################################################################
#
# Installs Wings on a node without any prompts, then fetches the node configuration from the
# panel (wings configure), starts Wings and checks that it answers. Installs only what a node
# needs: Docker, Wings, the systemd unit, and (for https nodes) certbot. No MariaDB/database host.
#
#   curl -fsSL https://panel.example/install-wings.sh | bash -s -- \
#       --panel-url https://panel.example --token <token> --node 1 [--fqdn node.example.com]
#
# GITHUB_BASE_URL and GITHUB_SOURCE decide where lib.sh and installers/wings.sh are fetched from.
# They MUST point at a pinned commit (40 hex characters) or a release tag, so it is traceable what runs.
# The panel's install-wings.sh wrapper sets them.
#
# Safe to run again: Docker and Wings are only (re)installed when missing or different, config.yml is not
# overwritten (use --reconfigure), and a running Wings is never restarted by this script.
#
# Flags:
#   --panel-url URL        Panel address (required)
#   --token TOKEN          Deploy token from the panel (required unless config.yml exists or --license is used)
#   --node ID              Node id (required unless config.yml exists or --license is used)
#   --license KEY          GamePanel licence key (GPL-XXXX-XXXX-XXXX-XXXX). Alternative to --token/--node:
#                          the panel validates the licence (before anything is installed), creates or reuses the
#                          node and returns config.yml. Needs --fqdn. The key can also be given as GP_LICENSE_KEY
#                          (then it is not visible in the process list). It is sent in a POST body, never in a URL.
#   --memory-mb N          Node memory for a new node (default: this server's RAM)   [with --license]
#   --disk-mb N            Node disk for a new node (default: size of /var/lib)      [with --license]
#   --name NAME            Node name in the panel (default: Wings <fqdn>)            [with --license]
#   --alloc IP:START-END   Create allocations for a new node, for example 203.0.113.5:25565-25664 [with --license]
#   --wings-sha256 HEX     Expected sha256 of the Wings binary (default: digest from the GitHub release)
#   --fqdn HOST            Node FQDN. Set it when the node uses https: a Let's Encrypt certificate is
#                          obtained with certbot (standalone, port 80) if it does not exist
#   --email ADDRESS        Let's Encrypt contact (optional)
#   --wings-version vX.Y.Z Pin the Wings version (default: latest release)
#   --reconfigure          Fetch config.yml again (overwrites the existing one)
#   --skip-dns-check       Do not verify that the FQDN points at this server
#   --force-virt           Continue on OpenVZ (LXC only gives a warning)
#   --allow-insecure       Allow a plain http panel URL (testing only)
#   -h, --help             Show this help
#
# Licence: with --license the panel is asked first (dry run) and nothing is installed unless the licence is valid; the report includes an HMAC
# fingerprint of this machine, the host name and the Wings version. With --token/--node the panel only hands out the configuration for a node that has an active licence.
#
# Exit codes: 0 ok, 1 error, 2 installed but not started (certificate), 3 started but not answering.

PANEL_URL="" TOKEN="" NODE_ID="" LICENSE="${GP_LICENSE_KEY:-}" MEM_MB="" DISK_MB="" NODE_NAME="" ALLOC="" WINGS_SHA="" FQDN="" EMAIL="" WINGS_VERSION="" RECONFIGURE=false SKIP_DNS=false FORCE_VIRT=false INSECURE=false

# Where to fetch the rest of the installer from: the fork, pinned. Never the default (upstream master).
export GITHUB_BASE_URL="${GITHUB_BASE_URL:-https://raw.githubusercontent.com/skynett81/pterodactyl-installer}"
if [ -z "${GITHUB_SOURCE:-}" ]; then
  echo "* ERROR: GITHUB_SOURCE (pinned commit or tag) must be set." >&2
  exit 1
fi
if ! [[ "$GITHUB_SOURCE" =~ ^([0-9a-f]{40}|v[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  echo "* ERROR: GITHUB_SOURCE must be a 40-character commit or a vX.Y.Z tag, not '$GITHUB_SOURCE'." >&2
  exit 1
fi
export GITHUB_SOURCE
export SCRIPT_RELEASE="unattended-${GITHUB_SOURCE:0:12}"

# Load lib.sh from the pinned source (root check, OS detection, helpers). lib.sh exits on unsupported systems.
rm -f /tmp/lib.sh
curl -fsSL -o /tmp/lib.sh "$GITHUB_BASE_URL/$GITHUB_SOURCE/lib/lib.sh"
# shellcheck source=lib/lib.sh
source /tmp/lib.sh
fn_exists() { declare -F "$1" >/dev/null; }
! fn_exists lib_loaded && echo "* ERROR: Could not load lib script" && exit 1

TMP_FILES=()
trap 'rm -f "${TMP_FILES[@]}"' EXIT
WINGS_CONF="/etc/pterodactyl/config.yml"
WINGS_BIN="/usr/local/bin/wings"
SCHEME="https"

usage() { sed -n '/^# Installs Wings/,/^# Exit codes/p' "${BASH_SOURCE[0]:-$0}" 2>/dev/null | sed 's/^# \{0,1\}//' || true; }

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
    --panel-url | --token | --node | --license | --memory-mb | --disk-mb | --name | --alloc | --wings-sha256 | --fqdn | --email | --wings-version)
      [ $# -ge 2 ] || { error "$1 requires a value."; exit 1; }
      case "$1" in
      --panel-url) PANEL_URL="$2" ;;
      --token) TOKEN="$2" ;;
      --node) NODE_ID="$2" ;;
      --license) LICENSE="$2" ;;
      --memory-mb) MEM_MB="$2" ;;
      --disk-mb) DISK_MB="$2" ;;
      --name) NODE_NAME="$2" ;;
      --alloc) ALLOC="$2" ;;
      --wings-sha256) WINGS_SHA="$2" ;;
      --fqdn) FQDN="$2" ;;
      --email) EMAIL="$2" ;;
      --wings-version) WINGS_VERSION="$2" ;;
      esac
      shift 2
      ;;
    --reconfigure) RECONFIGURE=true; shift ;;
    --skip-dns-check) SKIP_DNS=true; shift ;;
    --force-virt) FORCE_VIRT=true; shift ;;
    --allow-insecure) INSECURE=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) error "Unknown flag: $1 (see --help)"; exit 1 ;;
    esac
  done

  [ -n "$PANEL_URL" ] || { error "--panel-url is required."; exit 1; }
  PANEL_URL="${PANEL_URL%/}"
  [[ "$PANEL_URL" =~ ^https?://[A-Za-z0-9._:-]+(/[A-Za-z0-9._~/-]*)?$ ]] || { error "Invalid --panel-url: $PANEL_URL"; exit 1; }
  if [[ "$PANEL_URL" == http://* && "$INSECURE" != true ]]; then
    error "The panel URL uses http. Use https, or --allow-insecure for testing."
    exit 1
  fi
  unset GP_LICENSE_KEY
  if [ -n "$LICENSE" ]; then
    LICENSE=$(tr '[:lower:]' '[:upper:]' <<<"$LICENSE")
    [[ "$LICENSE" =~ ^GPL-[0-9A-Z]{4}(-[0-9A-Z]{4}){3}$ ]] || { error "The licence key looks wrong. It must look like GPL-XXXX-XXXX-XXXX-XXXX (copy all of it from the panel)."; exit 1; }
    [ -z "$TOKEN$NODE_ID" ] || { error "Use either --license or --token/--node, not both."; exit 1; }
    [ -n "$FQDN" ] || { error "--fqdn is required with --license (the node's host name, which must point at this server)."; exit 1; }
    for v in "$MEM_MB" "$DISK_MB"; do [ -z "$v" ] || [[ "$v" =~ ^[0-9]+$ ]] || { error "--memory-mb and --disk-mb must be whole numbers (MB)."; exit 1; }; done
    [ -z "$NODE_NAME" ] || [[ "$NODE_NAME" =~ ^[[:alnum:]\ ._-]{1,100}$ ]] || { error "Invalid --name."; exit 1; }
    [ -z "$ALLOC" ] || [[ "$ALLOC" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{4,5}-[0-9]{4,5}$ ]] || { error "--alloc must look like 203.0.113.5:25565-25664."; exit 1; }
  elif [ ! -f "$WINGS_CONF" ] || [ "$RECONFIGURE" == true ]; then
    [ -n "$TOKEN" ] || { error "--token is required (Configuration > Generate Token in the panel)."; exit 1; }
    [ -n "$NODE_ID" ] || { error "--node is required."; exit 1; }
    [[ "$TOKEN" =~ ^[A-Za-z0-9._-]+$ ]] || { error "--token contains invalid characters."; exit 1; }
    [[ "$NODE_ID" =~ ^[0-9]+$ ]] || { error "--node must be a number."; exit 1; }
  fi
  if [ -n "$WINGS_SHA" ] && ! [[ "$WINGS_SHA" =~ ^[0-9a-fA-F]{64}$ ]]; then
    error "--wings-sha256 must be 64 hex characters."
    exit 1
  fi
  if [ -n "$FQDN" ]; then
    FQDN="${FQDN%.}"
    valid_hostname "$FQDN" || { error "Invalid --fqdn."; exit 1; }
    if is_ip_address "$FQDN" || [ "$FQDN" == localhost ]; then
      error "Let's Encrypt requires a public hostname, not an IP address or localhost."
      exit 1
    fi
  fi
  if [ -n "$EMAIL" ]; then valid_email "$EMAIL" || { error "Invalid --email."; exit 1; }; fi
  if [ -n "$WINGS_VERSION" ] && ! [[ "$WINGS_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    error "--wings-version must look like v1.12.1."
    exit 1
  fi
}

check_system() {
  [ -d /run/systemd/system ] || { error "systemd is required."; exit 1; }

  # Virtualization: no extra package (virt-what) needed, systemd knows.
  local virt=""
  command -v systemd-detect-virt >/dev/null 2>&1 && virt=$(systemd-detect-virt 2>/dev/null || true)
  case "$virt" in
  openvz)
    if [ "$FORCE_VIRT" != true ]; then
      error "OpenVZ cannot run Docker/Wings reliably. Use --force-virt to continue anyway."
      exit 1
    fi
    warning "OpenVZ detected; continuing because of --force-virt."
    ;;
  lxc)
    warning "LXC container detected. Docker only works if the host allows nesting (security.nesting=true). Ask your hosting provider if unsure. Continuing."
    ;;
  esac
  if uname -r | grep -q "xxxx"; then
    error "Unsupported kernel detected."
    exit 1
  fi
  success "System: $OS $OS_VER ($ARCH)"
}

# Opens the ports in an ALREADY ACTIVE ufw/firewalld only. A firewall is never installed, enabled or reloaded here.
open_ports() {
  local p ports=("$@") fa=()
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    for p in "${ports[@]}"; do ufw allow "$p" >/dev/null; done
    success "ufw: opened ${ports[*]}"
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
    for p in "${ports[@]}"; do fa+=("--add-port=$p"); done
    # Not --reload: a reload can wipe Docker's rules. Runtime and permanent separately.
    firewall-cmd "${fa[@]}" >/dev/null
    firewall-cmd --permanent "${fa[@]}" >/dev/null
    success "firewalld: opened ${ports[*]}"
  fi
}

# DNS check without extra packages: Cloudflare DNS-over-HTTPS (independent of the local resolver / search domains).
verify_dns() {
  local ip records
  output "Checking that $FQDN points at this server ..."
  ensure_jq
  ip=$(curl -4 -fsSL -m 15 https://checkip.pterodactyl-installer.se 2>/dev/null) || ip=""
  records=$(curl -fsSL -m 15 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$FQDN&type=A" 2>/dev/null |
    jq -r '[.Answer[]? | select(.type == 1) | .data] | .[]' 2>/dev/null) || records=""
  if [ -z "$ip" ] || [ -z "$records" ]; then
    error "Could not verify DNS for $FQDN (public IP: '${ip:-unknown}', A records: '${records:-none}'). Fix DNS, or use --skip-dns-check."
    exit 1
  fi
  if ! grep -qxF "$ip" <<<"$records"; then
    error "The DNS record for $FQDN ($(tr '\n' ' ' <<<"$records")) does not match this server's IP ($ip)."
    output "Point an A record for $FQDN at $ip, WITHOUT Cloudflare proxy (grey cloud), or use --skip-dns-check."
    exit 1
  fi
  success "DNS verified ($FQDN -> $ip)"
}

port80_free() {
  # Something listens on 80 if a local connection succeeds (no dependency on ss/netstat).
  ! (exec 3<>/dev/tcp/127.0.0.1/80) 2>/dev/null
}

conf_ssl_value() {
  awk -v key="$1" '
    /^api:/ { inapi=1; next }
    inapi && /^[^ ]/ { inapi=0 }
    inapi && /^  ssl:/ { inssl=1; next }
    inssl && /^  [^ ]/ { inssl=0 }
    inssl && $1 == key":" { sub(/^[^:]*: */, ""); gsub(/["'\'']/, ""); print; exit }
  ' "$WINGS_CONF"
}

install_node() {
  local ports=(8080/tcp 2022/tcp) cert_present=false

  if [ -n "$FQDN" ]; then
    if [ -s "/etc/letsencrypt/live/$FQDN/fullchain.pem" ] && [ -s "/etc/letsencrypt/live/$FQDN/privkey.pem" ]; then
      cert_present=true
    else
      ports+=(80/tcp)
      [ "$SKIP_DNS" == true ] || verify_dns
      if ! port80_free; then
        error "Port 80 is in use by another service, so certbot (standalone) cannot verify $FQDN. Free the port temporarily and run this again. No other service is stopped by this script."
        exit 1
      fi
    fi
  fi

  open_ports "${ports[@]}"

  # Settings for installers/wings.sh (env driven). Only what a node needs; no database host, no firewall installation.
  export INSTALL_MARIADB=false CONFIGURE_FIREWALL=false CONFIGURE_DBHOST=false CONFIGURE_DB_FIREWALL=false
  export CONFIGURE_LETSENCRYPT=false FQDN="$FQDN" EMAIL="$EMAIL" LETSENCRYPT_NONINTERACTIVE=true
  [ -n "$FQDN" ] && [ "$cert_present" == false ] && export CONFIGURE_LETSENCRYPT=true
  [ -n "$WINGS_VERSION" ] && export PTERODACTYL_WINGS_VERSION="$WINGS_VERSION"
  [ -n "$WINGS_SHA" ] && export PTERODACTYL_WINGS_SHA256="${WINGS_SHA,,}"

  run_installer "wings"
}

# HMAC-SHA256 over "<machine-id>\n<host name>" with a fixed context key. The message goes in through stdin, so neither the machine id nor
# the host name ever appears in a process list, and only the 64-character digest is sent to the panel.
host_fingerprint() {
  local mid hn
  mid=$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null || true)
  hn=$(hostname 2>/dev/null || true)
  [ -n "$mid" ] || { error "This server has no /etc/machine-id, so it cannot be told apart from other machines. Create one with 'systemd-machine-id-setup' and run the command again." >&2; exit 1; }
  printf '%s\n%s' "$mid" "$hn" | openssl dgst -sha256 -hmac "gamepanel-wings-host-v1" -r | awk '{print $1}'
}

# Calls the panel's licence endpoint. Sends the key in a POST body (stdin to curl, never on a command line or in a URL).
# $1 = dry (validate only) | real. Result: body in $PROV_BODY, HTTP code in $PROV_CODE.
provision_call() {
  local mode="$1" mem disk proto=(--proto '=https' --tlsv1.2) accept="application/json" dry=false
  mem="${MEM_MB:-$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)}"
  disk="${DISK_MB:-$(df -Pm /var/lib 2>/dev/null | awk 'NR==2 {print $2}')}"
  [[ "$mem" =~ ^[0-9]+$ && "$disk" =~ ^[0-9]+$ ]] || { error "Could not detect memory/disk. Use --memory-mb and --disk-mb."; exit 1; }
  [ "$INSECURE" == true ] && proto=()
  [ "$mode" == dry ] && dry=true || accept="application/x-yaml"
  ensure_jq
  PROV_BODY=$(mktemp)
  TMP_FILES+=("$PROV_BODY")
  # The key goes to jq through the environment (not argv) and on to curl through stdin, so it is never in a process list.
  # Host report for the panel (licence = one machine per node): an HMAC of the machine id and host name (neither is sent), the host name and the Wings version.
  local fp hn
  command -v openssl >/dev/null 2>&1 || { error "openssl is missing (it is needed for the machine fingerprint). Install the openssl package and run the command again. Nothing has been installed yet."; exit 1; }
  fp=$(host_fingerprint) || exit 1
  hn=$(hostname 2>/dev/null | tr -d '\000-\037' | head -c 120 || true)
  PROV_CODE=$(GP_JQ_KEY="$LICENSE" jq -n --arg f "$FQDN" --arg n "$NODE_NAME" --arg a "$ALLOC" --arg fp "$fp" --arg hn "$hn" --arg wv "${WINGS_VERSION:-}" --argjson m "$mem" --argjson d "$disk" --argjson dry "$dry" '
      {license_key: $ENV.GP_JQ_KEY, fqdn: $f, scheme: "https", memory_mb: $m, disk_mb: $d, dry_run: $dry, host_fingerprint: $fp, hostname: $hn}
      + (if $wv != "" then {wings_version: $wv} else {} end)
      + (if $n != "" then {name: $n} else {} end)
      + (if $a != "" then {allocations: {ip: ($a | split(":")[0]), start: ($a | split(":")[1] | split("-")[0] | tonumber), end: ($a | split(":")[1] | split("-")[1] | tonumber)}} else {} end)' |
    curl -sS "${proto[@]}" -m 90 -o "$PROV_BODY" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H "Accept: $accept" \
      --data-binary @- "$PANEL_URL/api/gp-tenant/v1/wings/provision") || PROV_CODE="000"
}

provision_fail() {
  local msg kode
  msg=$(jq -r '.feil // empty' "$PROV_BODY" 2>/dev/null || true)
  kode=$(jq -r '.kode // empty' "$PROV_BODY" 2>/dev/null || true)
  case "$PROV_CODE" in
  000) error "Could not reach the panel at $PANEL_URL. Check the address and the network." ;;
  404) error "Licence not found: ${msg:-unknown key}" ;;
  403) error "The licence cannot be used: ${msg:-not active or suspended}" ;;
  409) error "Licence/host conflict: ${msg:-already linked to another node}" ;;
  429) error "Too many attempts: ${msg:-wait a little and try again}" ;;
  *) error "The panel refused (HTTP $PROV_CODE${kode:+, $kode}): ${msg:-no message}" ;;
  esac
  exit 1
}

# Validates the licence BEFORE anything is installed (dry run: nothing is created in the panel).
license_precheck() {
  output "Checking the licence with the panel ..."
  provision_call dry
  case "$PROV_CODE" in 200) ;; *) provision_fail ;; esac
  success "Licence accepted."
}

license_configure() {
  if [ -f "$WINGS_CONF" ] && [ "$RECONFIGURE" != true ]; then
    success "$WINGS_CONF already exists; not fetching it again (use --reconfigure)."
    return 0
  fi
  output "Creating/fetching the node in the panel ..."
  provision_call real
  case "$PROV_CODE" in 200 | 201) ;; *) provision_fail ;; esac
  if ! grep -q '^token:' "$PROV_BODY" || ! grep -q '^remote:' "$PROV_BODY"; then
    error "The panel's answer is not a Wings configuration."
    exit 1
  fi
  mkdir -p /etc/pterodactyl
  install -m 600 "$PROV_BODY" "$WINGS_CONF"
  success "Configuration saved to $WINGS_CONF (node $( [ "$PROV_CODE" == 201 ] && echo created || echo reused ))"
}

configure_wings() {
  if [ -f "$WINGS_CONF" ] && [ "$RECONFIGURE" != true ]; then
    success "$WINGS_CONF already exists; not fetching it again (use --reconfigure)."
    return 0
  fi
  local args=(configure --config-path "$WINGS_CONF" --panel-url "$PANEL_URL" --token "$TOKEN" --node "$NODE_ID")
  [ "$RECONFIGURE" == true ] && args+=(--override)
  [ "$INSECURE" == true ] && args+=(--allow-insecure)
  output "Fetching the node configuration from the panel ..."
  if ! "$WINGS_BIN" "${args[@]}"; then
    error "wings configure failed. The token may be used or expired (create a new one in the panel), or the node has no active licence (the panel refuses to hand out the configuration without one: check the node's licence in the panel). Also check that $PANEL_URL is reachable from here."
    exit 1
  fi
  chmod 600 "$WINGS_CONF"
  success "Configuration saved to $WINGS_CONF"
}

# Returns 0 if the config does not need a certificate or it exists; sets PROBLEM otherwise.
check_certificate() {
  SCHEME="http"
  [ "$(conf_ssl_value enabled)" == "true" ] || { output "The node uses http (SSL is off in config.yml)."; return 0; }
  SCHEME="https"
  local cert key
  cert=$(conf_ssl_value cert)
  key=$(conf_ssl_value key)
  if [ -s "$cert" ] && [ -s "$key" ]; then
    success "Certificate found: $cert"
    return 0
  fi
  if [[ "$cert" =~ ^/etc/letsencrypt/live/([^/]+)/fullchain\.pem$ ]]; then
    PROBLEM="The node uses https but there is no certificate for ${BASH_REMATCH[1]}. Run this command again with --fqdn ${BASH_REMATCH[1]} (DNS must point here without Cloudflare proxy, and port 80 must be open and free), or set the node to http in the panel."
  else
    PROBLEM="The certificate $cert is missing and is not a Let's Encrypt path. Put it there yourself, or set the node to http in the panel."
  fi
  return 1
}

main() {
  local before_sha="" after_sha="" PROBLEM="" code="000"

  parse_args "$@"
  check_system
  [ -z "$LICENSE" ] || license_precheck
  [ -x "$WINGS_BIN" ] && before_sha=$(sha256sum "$WINGS_BIN" | cut -d' ' -f1)

  install_node

  after_sha=$(sha256sum "$WINGS_BIN" | cut -d' ' -f1)
  if [ -n "$LICENSE" ]; then license_configure; else configure_wings; fi

  if ! check_certificate; then
    warning "$PROBLEM"
    warning "Wings is installed and configured, but NOT started."
    exit 2
  fi

  if systemctl is-active --quiet wings; then
    if [ -n "$before_sha" ] && [ "$before_sha" != "$after_sha" ]; then
      warning "Wings is running and has a new binary. NOT restarted automatically (active players). Run 'systemctl restart wings' when it suits."
    else
      success "Wings is already running; not restarted."
    fi
  else
    output "Starting Wings ..."
    systemctl start wings
  fi

  for _ in $(seq 1 30); do
    code=$(curl -ksS -m 3 -o /dev/null -w '%{http_code}' "$SCHEME://localhost:8080/api/system" 2>/dev/null || true)
    case "$code" in 200 | 401 | 403) break ;; esac
    sleep 1
  done
  echo
  systemctl --no-pager --lines=0 status wings 2>/dev/null | sed -n '1,3p' || true
  case "$code" in
  200 | 401 | 403) success "Wings answers on $SCHEME://localhost:8080/api/system (HTTP $code; 401 is correct without a token)." ;;
  *)
    warning "Wings did not answer on $SCHEME://localhost:8080/api/system (HTTP $code). See: journalctl -u wings -n 50 --no-pager"
    exit 3
    ;;
  esac
  echo
  success "Done. Check in the panel that the node is green (heartbeat)."
}

main "$@" </dev/null
