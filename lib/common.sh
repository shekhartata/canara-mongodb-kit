#!/bin/bash
# Shared helpers for the Canara Bank MongoDB kit. Sourced by every script.
set -o pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERT_DIR=/etc/mongodb/certs
CA_FILE=$CERT_DIR/ca.pem
PROFILE_FILE=/etc/profile.d/mongodb-build.sh
LOG_DIR=/var/log/canara-mongodb-kit

# ---------- output ----------
step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m  [OK]\033[0m   %s\n' "$*"; }
info() { printf '         %s\n' "$*"; }
warn() { printf '\033[33m  [WARN]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m  [FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
FAILS=0
check() {  # check "description" command...   (records PASS/FAIL, never exits)
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else printf '\033[31m  [FAIL]\033[0m %s\n' "$d"; FAILS=$((FAILS+1)); fi
}

# ---------- preconditions ----------
need_root() { [ "$(id -u)" -eq 0 ] || die "Run as root: sudo $0 $*"; }

load_env() {
  [ -f "$KIT_DIR/kit.env" ] || die "kit.env not found in $KIT_DIR"
  # shellcheck disable=SC1091
  set -a; source "$KIT_DIR/kit.env"; set +a
  local v
  for v in PROD1_FQDN PROD2_FQDN PROD3_FQDN OM_FQDN OM2_FQDN OM_ALIAS OM_IP OM2_IP DATA_DEV NAS_EXPORT MEDIA_DIR OM_VERSION TOOLS_VERSION; do
    [ -n "${!v:-}" ] || die "kit.env: $v is empty"
  done
  PROD1_FQDN=${PROD1_FQDN,,}; PROD2_FQDN=${PROD2_FQDN,,}; PROD3_FQDN=${PROD3_FQDN,,}
  OM_FQDN=${OM_FQDN,,}; OM2_FQDN=${OM2_FQDN,,}; OM_ALIAS=${OM_ALIAS,,}
}

start_log() {
  mkdir -p "$LOG_DIR"
  LOG_FILE="$LOG_DIR/$(basename "$0" .sh)-$(date +%F-%H%M%S).log"
  exec > >(tee -a "$LOG_FILE") 2>&1
  info "Log file: $LOG_FILE"
}

this_host() { hostname -f | tr 'A-Z' 'a-z'; }

detect_role() {
  case "$(this_host)" in
    "$PROD1_FQDN"|"$PROD2_FQDN"|"$PROD3_FQDN") ROLE=prod ;;
    "$OM_FQDN")  ROLE=om-active ;;
    "$OM2_FQDN") ROLE=om-passive ;;
    *) ROLE=unknown ;;
  esac
  [ -n "${FORCE_ROLE:-}" ] && ROLE=$FORCE_ROLE
  return 0
}

require_role() {
  detect_role
  local r
  for r in "$@"; do [ "$ROLE" = "$r" ] && { ok "Host $(this_host) is $ROLE"; return 0; }; done
  die "This script runs on: $*. This host ($(this_host)) is '$ROLE'. Check kit.env (or set FORCE_ROLE)."
}

confirm_word() {  # confirm_word WORD "message"
  local a
  printf '\033[33m%s\033[0m\n' "$2"
  read -rp "Type $1 to continue: " a
  [ "$a" = "$1" ] || die "Stopped by operator."
}

pause_ui() {  # pause_ui "what to do in the UI"
  printf '\n\033[1;33m  ACTION IN OPS MANAGER UI:\033[0m %s\n' "$1"
  read -rp "  Press Enter when done... " _
}

ask_pw() {  # ask_pw VAR "prompt" [new]
  local __var=$1 prompt=$2 mode=${3:-existing} p1 p2
  while true; do
    read -rsp "  $prompt: " p1; echo
    if [ "$mode" = new ]; then
      [[ $p1 =~ ^[A-Za-z0-9]{20,}$ ]] || { warn "Use 20 or more letters and digits only (no symbols)."; continue; }
      read -rsp "  Repeat: " p2; echo
      [ "$p1" = "$p2" ] || { warn "The two entries differ. Try again."; continue; }
    else
      [ -n "$p1" ] || continue
    fi
    printf -v "$__var" '%s' "$p1"
    return 0
  done
}

ask_val() {  # ask_val VAR "prompt"
  local __var=$1 v
  while true; do read -rp "  $2: " v; [ -n "$v" ] && break; done
  printf -v "$__var" '%s' "$v"
}

# ---------- MongoDB helpers ----------
msh_local() {  # msh_local PORT [mongosh args...]   (TLS over localhost, so the localhost exception applies)
  local port=$1; shift
  mongosh --host localhost --port "$port" --tls --tlsCAFile "$CA_FILE" --tlsAllowInvalidHostnames --quiet "$@"
}

msh_uri() {  # msh_uri URI [mongosh args...]
  local uri=$1; shift
  mongosh "$uri" --quiet "$@"
}

rs_uri() {  # rs_uri RSNAME host:port,host:port...
  echo "mongodb://$2/?replicaSet=$1&authSource=admin&tls=true&tlsCAFile=$CA_FILE"
}

direct_uri() {  # direct_uri host:port
  echo "mongodb://$1/?directConnection=true&authSource=admin&tls=true&tlsCAFile=$CA_FILE"
}

wait_for() {  # wait_for SECONDS "description" command...
  local t=$1 d=$2 i=0; shift 2
  printf '         waiting for %s ' "$d"
  while ! "$@" >/dev/null 2>&1; do
    sleep 5; i=$((i+5)); printf '.'
    [ $i -ge "$t" ] && { echo; die "Timed out after ${t}s waiting for $d"; }
  done
  echo " done"
}

http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }

write_profile() {
  cat > "$PROFILE_FILE" <<EOF
# Written by the Canara Bank MongoDB kit
export PROD1_FQDN=$PROD1_FQDN
export PROD2_FQDN=$PROD2_FQDN
export PROD3_FQDN=$PROD3_FQDN
export OM_FQDN=$OM_FQDN
export OM2_FQDN=$OM2_FQDN
export OM_ALIAS=$OM_ALIAS
export DATA_DEV=$DATA_DEV
export NAS_EXPORT=$NAS_EXPORT
export SMTP_HOST=$SMTP_HOST
EOF
  chmod 644 "$PROFILE_FILE"
}

# Install MongoDB Enterprise binaries, mongosh, the mongod@ unit (Ops Manager hosts only)
install_backing_binaries() {
  local tgz
  tgz=$(ls "$MEDIA_DIR"/mongodb-linux-x86_64-enterprise-rhel9*-8.0.*.tgz 2>/dev/null | sort -V | tail -n 1)
  [ -n "$tgz" ] || die "No mongodb-linux-x86_64-enterprise-rhel9*-8.0.*.tgz in $MEDIA_DIR"
  mkdir -p /opt/mongodb/server
  if [ ! -d "/opt/mongodb/server/$(basename "$tgz" .tgz)" ]; then
    tar -xzf "$tgz" -C /opt/mongodb/server
  fi
  ln -sfn "/opt/mongodb/server/$(basename "$tgz" .tgz)" /opt/mongodb/server/current
  ln -sf /opt/mongodb/server/current/bin/mongod /usr/local/bin/mongod
  ok "MongoDB binaries: $(basename "$tgz")"
  install_mongosh
  getent group mongod >/dev/null || groupadd -r mongod
  id mongod >/dev/null 2>&1 || useradd -r -g mongod -d /data -s /sbin/nologin -c MongoDB mongod
  if [ "$SELINUX_MODE" = enforcing ]; then
    semanage fcontext -a -t mongod_exec_t '/opt/mongodb/server/[^/]+/bin/mongod' 2>/dev/null \
      || semanage fcontext -m -t mongod_exec_t '/opt/mongodb/server/[^/]+/bin/mongod'
    restorecon -R /opt/mongodb/server
  fi
  mkdir -p /etc/mongodb /var/log/mongodb && chown mongod:mongod /var/log/mongodb
  cat > /etc/systemd/system/mongod@.service <<'EOF'
[Unit]
Description=MongoDB backing database for Ops Manager (%i)
After=network-online.target enable-transparent-huge-pages.service
Wants=network-online.target

[Service]
User=mongod
Group=mongod
Environment="GLIBC_TUNABLES=glibc.pthread.rseq=0"
ExecStart=/usr/local/bin/mongod --config /etc/mongodb/%i.conf
LimitFSIZE=infinity
LimitCPU=infinity
LimitAS=infinity
LimitNOFILE=64000
LimitNPROC=64000
LimitMEMLOCK=infinity
TasksMax=infinity
TasksAccounting=false
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  ok "mongod@ service template installed ($(/usr/local/bin/mongod --version | head -n 1))"
}

install_mongosh() {
  if command -v mongosh >/dev/null; then ok "mongosh present ($(mongosh --version))"; return 0; fi
  local rpm
  rpm=$(ls "$MEDIA_DIR"/mongodb-mongosh-*.x86_64.rpm 2>/dev/null | sort -V | tail -n 1)
  [ -n "$rpm" ] || die "No mongodb-mongosh-*.x86_64.rpm in $MEDIA_DIR"
  dnf install -y "$rpm" >/dev/null || die "mongosh install failed"
  ok "mongosh installed ($(mongosh --version))"
}

write_mongod_conf() {  # name replSet port dbPath cacheGB keyFile
  cat > "/etc/mongodb/$1.conf" <<EOF
storage:
  dbPath: $4
  wiredTiger:
    engineConfig:
      cacheSizeGB: $5
systemLog:
  destination: file
  path: /var/log/mongodb/$1.log
  logAppend: true
  logRotate: reopen
net:
  port: $3
  bindIp: localhost,$(this_host)
  tls:
    mode: requireTLS
    certificateKeyFile: $CERT_DIR/server.pem
    CAFile: $CA_FILE
    allowConnectionsWithoutCertificates: true
replication:
  replSetName: $2
security:
  authorization: enabled
  keyFile: $6
processManagement:
  timeZoneInfo: /usr/share/zoneinfo
EOF
  chown mongod:mongod "/etc/mongodb/$1.conf"
}

label_port() {  # label_port PORT   (SELinux)
  [ "$SELINUX_MODE" = enforcing ] || return 0
  semanage port -a -t mongod_port_t -p tcp "$1" 2>/dev/null || semanage port -m -t mongod_port_t -p tcp "$1" 2>/dev/null || true
}

certs_ready() {
  [ -f "$CA_FILE" ] && [ -e "$CERT_DIR/server.pem" ] || die "TLS files missing. Run ./02-tls.sh install first."
  chown mongod:mongod "$CERT_DIR/$(this_host).pem" "$CA_FILE" 2>/dev/null || true
}

set_prop() {  # set_prop FILE KEY VALUE   (key=value properties file)
  local f=$1 k=$2 v=$3 esc
  esc=$(printf '%s' "$v" | sed 's/[&|\\]/\\&/g')
  if grep -q "^${k}=" "$f"; then sed -i "s|^${k}=.*|${k}=${esc}|" "$f"; else echo "${k}=${v}" >> "$f"; fi
}
