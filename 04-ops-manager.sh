#!/bin/bash
# =====================================================================
# 04  Ops Manager in local mode.                 Runbook Step 4
#     Run on the ACTIVE OPS MANAGER HOST, in two passes:
#       sudo ./04-ops-manager.sh install   -> installs, connects to AppDB, starts on 8080, prints the wizard values
#       (complete the first-run wizard in the browser)
#       sudo ./04-ops-manager.sh finish    -> restarts on HTTPS 8443, checks health, closes 8080
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role om-active
CONF=/opt/mongodb/mms/conf/conf-mms.properties
VD=/opt/mongodb/mms/mongodb-releases

case "${1:-}" in
install)
  certs_ready
  step "1/5 Install the Ops Manager DEB"
  if pkg_installed mongodb-mms; then
    ok "Ops Manager already installed ($(pkg_version mongodb-mms))"
  else
    DEB=$(ls "$MEDIA_DIR"/mongodb-mms*"$OM_VERSION"*.deb 2>/dev/null | head -n 1)
    [ -n "$DEB" ] || die "No mongodb-mms*$OM_VERSION*.deb in $MEDIA_DIR"
    dpkg -i "$DEB" || die "DEB install failed"
  fi

  step "2/5 Point Ops Manager at AppDB (TLS)"
  ask_pw OM_DB_PW "Password of 'opsmanager' on appdb (from 03-backing-dbs.sh)"
  msh_uri "$(rs_uri appdb "${OM_FQDN}:27017,${OM_FQDN}:27018,${OM_FQDN}:27019")" -u opsmanager -p "$OM_DB_PW" \
    --eval 'db.hello().isWritablePrimary || db.hello().primary' >/dev/null || die "Cannot log in to appdb as opsmanager - check the password"
  URI="mongodb://opsmanager:${OM_DB_PW}@${OM_FQDN}:27017,${OM_FQDN}:27018,${OM_FQDN}:27019,${OM2_FQDN}:27017/?replicaSet=appdb&authSource=admin"
  set_prop "$CONF" mongo.mongoUri "$URI"
  set_prop "$CONF" mongo.ssl true
  set_prop "$CONF" mongodb.ssl.CAFile /etc/mongodb-mms/certs/ca.pem
  grep '^mongo.mongoUri' "$CONF" | sed 's/:[^:@]*@/:****@/' | sed 's/^/         /'
  ok "conf-mms.properties updated (includes the future Mumbai AppDB member)"

  step "3/5 Certificate, local-mode binaries and Backup Daemon directory"
  mkdir -p /etc/mongodb-mms/certs
  cp "$CERT_DIR/$(this_host).pem" /etc/mongodb-mms/certs/server.pem && cp "$CA_FILE" /etc/mongodb-mms/certs/ca.pem
  chown -R mongodb-mms:mongodb-mms /etc/mongodb-mms/certs && chmod 600 /etc/mongodb-mms/certs/server.pem
  mkdir -p "$VD"
  cp "$MEDIA_DIR"/mongodb-linux-x86_64-enterprise-ubuntu2404-8.0.*.tgz "$MEDIA_DIR"/mongodb-database-tools-*-"$TOOLS_VERSION".tgz "$VD"/
  chown -R mongodb-mms:mongodb-mms "$VD" && chmod 755 "$VD" && chmod 640 "$VD"/*.tgz
  mkdir -p /data/backup-daemon && chown mongodb-mms:mongodb-mms /data/backup-daemon
  ls -1 "$VD" | sed 's/^/         /'
  ok "Local-mode directory ready"

  step "4/5 Start Ops Manager (first start takes 3 to 5 minutes)"
  systemctl start mongodb-mms >/dev/null 2>&1 || true
  wait_for 900 "Ops Manager on http://${OM_FQDN}:8080" sh -c "c=\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 http://${OM_FQDN}:8080); [ \"\$c\" = 200 ] || [ \"\$c\" = 303 ]"
  ok "Ops Manager answers on 8080"
  cp /etc/mongodb-mms/gen.key "/root/gen.key.$(date +%F)" && chmod 600 "/root/gen.key.$(date +%F)"
  warn "Copy /root/gen.key.$(date +%F) and $CONF to the bank vault, then delete the copy in /root"

  step "5/5 First-run wizard - do this in the browser now"
  cat <<EOF

  Open  http://${OM_FQDN}:8080  from the jump host and click Sign Up
  (the first user becomes Global Owner). Fill these pages, leave the rest at defaults:

    Web Server & Email   URL to Access Ops Manager ........ https://${OM_ALIAS}:8443
    Web Server & Email   HTTPS PEM Key File ............... /etc/mongodb-mms/certs/server.pem
    Web Server & Email   From / admin / reply-to email .... ${ALERT_EMAIL:-<bank mailbox>}
    Web Server & Email   SMTP host and port ............... ${SMTP_HOST:-<smtp>} : ${SMTP_PORT:-25}
    User Authentication  Method ........................... Application Database
    Permissions          Usage Information Collection ..... on by default: follow the bank policy
    Miscellaneous        Installer Download Source ........ local
    Miscellaneous        Versions Directory ............... ${VD}
    Miscellaneous        Backup Versions Auto Download .... true (and Enterprise Builds true)

  When the wizard is finished, run:  sudo $0 finish
EOF
  ;;

finish)
  step "1/3 Restart Ops Manager on HTTPS 8443"
  systemctl restart mongodb-mms >/dev/null 2>&1 || true
  wait_for 900 "https://${OM_FQDN}:8443/monitor/health = 200" sh -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert $CA_FILE https://${OM_FQDN}:8443/monitor/health)\" = 200 ]"
  ok "Ops Manager healthy on 8443"
  [ "$(http_code --cacert "$CA_FILE" "https://${OM_ALIAS}:8443/monitor/health")" = 200 ] \
    && ok "Reachable through the alias https://${OM_ALIAS}:8443" || warn "Alias ${OM_ALIAS} does not answer yet - check DNS"

  step "2/3 Close port 8080"
  if [ "${USE_UFW:-yes}" = yes ]; then
    ufw delete allow 8080/tcp >/dev/null 2>&1 || true
    ok "8080 closed. ufw rules now:"
    ufw status | sed 's/^/         /'
  else
    warn "USE_UFW=no: ask the bank to close port 8080 on ${OM_FQDN}"
  fi

  step "3/3 Version manifest, project and agent key - do this in the browser now"
  cat <<EOF

  1. Copy ${MEDIA_DIR}/8.0.json to the jump host. In Ops Manager:
     Admin -> General -> Version Manifest -> Update MongoDB Version Manifest -> paste -> Save
  2. Create organisation 'Canara-Bank' and project 'prod'.
  3. In project 'prod': Deployment -> Agents -> Agent API Keys -> Generate.
     Copy the key (shown once) and the Project ID (Project Settings). 06-agent.sh asks for both.

  Next: sudo ./05-backup-store.sh setup
EOF
  ;;
*) echo "Usage: sudo $0 install | finish"; exit 1 ;;
esac
