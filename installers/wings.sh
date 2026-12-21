#!/bin/bash

set -e -o pipefail

######################################################################################
#                                                                                    #
# Project 'pterodactyl-installer'                                                    #
#                                                                                    #
# Copyright (C) 2018 - 2026, Vilhelm Prytz, <vilhelm@prytznet.se>                    #
#                                                                                    #
#   This program is free software: you can redistribute it and/or modify             #
#   it under the terms of the GNU General Public License as published by             #
#   the Free Software Foundation, either version 3 of the License, or                #
#   (at your option) any later version.                                              #
#                                                                                    #
#   This program is distributed in the hope that it will be useful,                  #
#   but WITHOUT ANY WARRANTY; without even the implied warranty of                   #
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the                    #
#   GNU General Public License for more details.                                     #
#                                                                                    #
#   You should have received a copy of the GNU General Public License                #
#   along with this program.  If not, see <https://www.gnu.org/licenses/>.           #
#                                                                                    #
# https://github.com/pterodactyl-installer/pterodactyl-installer/blob/master/LICENSE #
#                                                                                    #
# This script is not associated with the official Pterodactyl Project.               #
# https://github.com/pterodactyl-installer/pterodactyl-installer                     #
#                                                                                    #
######################################################################################

# Check if script is loaded, load if not or fail otherwise.
fn_exists() { declare -F "$1" >/dev/null; }
if ! fn_exists lib_loaded; then
  # shellcheck source=lib/lib.sh
  source /tmp/lib.sh || source <(curl -sSL "$GITHUB_BASE_URL/$GITHUB_SOURCE"/lib/lib.sh)
  ! fn_exists lib_loaded && echo "* ERROR: Could not load lib script" && exit 1
fi

# ------------------ Variables ----------------- #

INSTALL_MARIADB="${INSTALL_MARIADB:-false}"

# firewall
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-false}"

# SSL (Let's Encrypt)
CONFIGURE_LETSENCRYPT="${CONFIGURE_LETSENCRYPT:-false}"
FQDN="${FQDN:-}"
EMAIL="${EMAIL:-}"
# Unattended mode (set by unattended/wings.sh): never prompt, never touch other services (nginx),
# agree to the Let's Encrypt ToS, allow an empty EMAIL and restart wings after certificate renewal.
LETSENCRYPT_NONINTERACTIVE="${LETSENCRYPT_NONINTERACTIVE:-false}"

# Database host
CONFIGURE_DBHOST="${CONFIGURE_DBHOST:-false}"
CONFIGURE_DB_FIREWALL="${CONFIGURE_DB_FIREWALL:-false}"
MYSQL_DBHOST_HOST="${MYSQL_DBHOST_HOST:-127.0.0.1}"
MYSQL_DBHOST_USER="${MYSQL_DBHOST_USER:-pterodactyluser}"
MYSQL_DBHOST_PASSWORD="${MYSQL_DBHOST_PASSWORD:-}"

if [[ $CONFIGURE_DBHOST == true && -z "${MYSQL_DBHOST_PASSWORD}" ]]; then
  error "Mysql database host user password is required"
  exit 1
fi

# ----------- Installation functions ----------- #

enable_services() {
  [ "$INSTALL_MARIADB" == true ] && systemctl enable mariadb
  [ "$INSTALL_MARIADB" == true ] && systemctl start mariadb
  systemctl start docker
  systemctl enable docker
}

docker_present() {
  # Real Docker only: the podman-docker shim on Rocky/Alma also provides a "docker" command.
  command -v docker >/dev/null 2>&1 && ! docker --version 2>/dev/null | grep -qi podman
}

dep_install() {
  output "Installing dependencies for $OS $OS_VER..."

  [ "$CONFIGURE_FIREWALL" == true ] && install_firewall && firewall_ports

  if docker_present; then
    # Docker is already installed (possibly from the distribution): do not add a second repository,
    # replace packages or remove podman/runc. Only what is still missing is installed below.
    success "Docker is already installed ($(docker --version 2>/dev/null | cut -d, -f1)), skipping Docker installation."
    [ "$OS" == "rocky" ] || [ "$OS" == "almalinux" ] && [ "$CONFIGURE_LETSENCRYPT" == true ] && install_packages "epel-release"
    [ "$INSTALL_MARIADB" == true ] && install_packages "mariadb-server"
    [ "$CONFIGURE_LETSENCRYPT" == true ] && install_packages "certbot"
    enable_services
    success "Dependencies installed!"
    return 0
  fi

  case "$OS" in
  ubuntu | debian)
    install_packages "ca-certificates gnupg lsb-release"

    mkdir -p /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/$OS/gpg" | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg

    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/$OS \
      $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list >/dev/null
    ;;

  rocky | almalinux)
    install_packages "dnf-plugins-core"
    # Podman and its standalone runc conflict with containerd.io's runtime.
    if rpm -q podman >/dev/null 2>&1 || rpm -q runc >/dev/null 2>&1; then
      dnf -y remove podman runc
    fi
    if [ "$OS_VER_MAJOR" == "10" ]; then
      dnf config-manager --add-repo=https://download.docker.com/linux/rhel/docker-ce.repo
    else
      dnf config-manager --add-repo=https://download.docker.com/linux/centos/docker-ce.repo
    fi

    [ "$CONFIGURE_LETSENCRYPT" == true ] && install_packages "epel-release"

    install_packages "device-mapper-persistent-data lvm2"
    if [ "$OS_VER_MAJOR" == "10" ] && ! modinfo xt_addrtype >/dev/null 2>&1; then
      # Docker's iptables backend needs the module for the running kernel.
      install_packages "kernel-modules-extra-$(uname -r)"
    fi
    ;;
  esac

  # Update the new repos
  update_repos

  # Install dependencies
  install_packages "docker-ce docker-ce-cli containerd.io"

  # Install mariadb if needed
  [ "$INSTALL_MARIADB" == true ] && install_packages "mariadb-server"
  [ "$CONFIGURE_LETSENCRYPT" == true ] && install_packages "certbot"

  enable_services

  success "Dependencies installed!"
}

# Expected sha256 of the wings binary, taken from the digest GitHub publishes for the release asset.
wings_expected_sha256() {
  local json
  json=$(curl -fsSL "https://api.github.com/repos/pterodactyl/wings/releases/tags/$PTERODACTYL_WINGS_VERSION") || return 1
  jq -er --arg n "wings_linux_$ARCH" \
    '.assets[] | select(.name == $n) | .digest | select(startswith("sha256:")) | ltrimstr("sha256:")' <<<"$json"
}

ptdl_dl() {
  local want have tmp

  echo "* Downloading Pterodactyl Wings.. "

  mkdir -p /etc/pterodactyl

  # PTERODACTYL_WINGS_SHA256 (set by unattended/wings.sh --wings-sha256) overrides the GitHub digest.
  want="${PTERODACTYL_WINGS_SHA256:-}"
  [ -n "$want" ] || want=$(wings_expected_sha256) || want=""
  if [[ ! "$want" =~ ^[0-9a-f]{64}$ ]]; then
    error "Could not find a sha256 digest for wings_linux_$ARCH in release $PTERODACTYL_WINGS_VERSION. Aborting (nothing installed)."
    exit 1
  fi

  # Idempotent: same binary already installed -> nothing to do (and a running wings is left alone).
  if [ -x /usr/local/bin/wings ]; then
    have=$(sha256sum /usr/local/bin/wings | cut -d' ' -f1)
    if [ "$have" == "$want" ]; then
      success "Pterodactyl Wings $PTERODACTYL_WINGS_VERSION is already installed."
      return 0
    fi
  fi

  # Download next to the target and rename into place: works while wings is running ("Text file busy").
  tmp=$(mktemp /usr/local/bin/.wings.XXXXXX)
  if ! curl -fL -o "$tmp" "$WINGS_DL_BASE_URL$ARCH"; then
    rm -f "$tmp"
    error "Download of Wings failed."
    exit 1
  fi
  have=$(sha256sum "$tmp" | cut -d' ' -f1)
  if [ "$have" != "$want" ]; then
    rm -f "$tmp"
    error "Checksum mismatch for Wings (expected $want, got $have). Aborting."
    exit 1
  fi
  chmod 0755 "$tmp"
  mv -f "$tmp" /usr/local/bin/wings

  success "Pterodactyl Wings downloaded successfully (checksum verified)"
}

systemd_file() {
  output "Installing systemd service.."

  curl -fsSL -o /etc/systemd/system/wings.service "$GITHUB_URL"/configs/wings.service
  systemctl daemon-reload
  systemctl enable wings

  success "Installed systemd service!"
}

firewall_ports() {
  output "Opening port 22 (SSH), 8080 (Wings Port), 2022 (Wings SFTP Port)"

  [ "$CONFIGURE_LETSENCRYPT" == true ] && firewall_allow_ports "80 443"
  [ "$CONFIGURE_DB_FIREWALL" == true ] && firewall_allow_ports "3306"

  firewall_allow_ports "22"
  output "Allowed port 22"
  firewall_allow_ports "8080"
  output "Allowed port 8080"
  firewall_allow_ports "2022"
  output "Allowed port 2022"

  success "Firewall ports opened!"
}

letsencrypt() {
  FAILED=false

  output "Configuring LetsEncrypt.."

  if [ -f "/etc/letsencrypt/live/$FQDN/fullchain.pem" ] && [ -f "/etc/letsencrypt/live/$FQDN/privkey.pem" ]; then
    success "Using existing Let's Encrypt certificate."
    return 0
  fi

  local certbot_args=(certonly --no-eff-email --standalone -d "$FQDN")

  if [ "$LETSENCRYPT_NONINTERACTIVE" == true ]; then
    # Unattended: no prompts, and no stopping of other services (port 80 must be free, checked by the caller).
    certbot_args+=(--non-interactive --agree-tos --deploy-hook "systemctl try-restart wings")
    if [ -n "$EMAIL" ]; then certbot_args+=(--email "$EMAIL"); else certbot_args+=(--register-unsafely-without-email); fi
    certbot "${certbot_args[@]}" || FAILED=true
  else
    # If user has nginx
    systemctl stop nginx || true

    # Obtain certificate
    certbot "${certbot_args[@]}" --email "$EMAIL" || FAILED=true

    systemctl start nginx || true
  fi

  # Check if it succeded
  if [ ! -d "/etc/letsencrypt/live/$FQDN/" ] || [ "$FAILED" == true ]; then
    warning "The process of obtaining a Let's Encrypt certificate failed!"
  else
    success "The process of obtaining a Let's Encrypt certificate succeeded!"
  fi
}

configure_mysql() {
  output "Configuring MySQL.."

  valid_database_identifier "$MYSQL_DBHOST_USER"
  check_database_connection
  create_db_user "$MYSQL_DBHOST_USER" "$MYSQL_DBHOST_PASSWORD" "$MYSQL_DBHOST_HOST"
  grant_all_privileges "*" "$MYSQL_DBHOST_USER" "$MYSQL_DBHOST_HOST"

  if [ "$MYSQL_DBHOST_HOST" != "127.0.0.1" ]; then
    echo "* Changing MySQL bind address.."

    case "$OS" in
    debian | ubuntu)
      sed -i -E 's/^[#[:space:]]*bind-address[[:space:]]*=.*/bind-address=0.0.0.0/' /etc/mysql/mariadb.conf.d/50-server.cnf
      ;;
    rocky | almalinux)
      sed -i -E 's/^[#[:space:]]*bind-address[[:space:]]*=.*/bind-address=0.0.0.0/' /etc/my.cnf.d/mariadb-server.cnf
      ;;
    esac

    systemctl restart mariadb
  fi

  success "MySQL configured!"
}

# --------------- Main functions --------------- #

perform_install() {
  get_latest_versions wings
  output "Installing pterodactyl wings.."
  dep_install
  ptdl_dl
  systemd_file
  [ "$CONFIGURE_DBHOST" == true ] && configure_mysql
  [ "$CONFIGURE_LETSENCRYPT" == true ] && letsencrypt

  return 0
}

# ---------------- Installation ---------------- #

perform_install
