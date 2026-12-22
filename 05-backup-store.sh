#!/bin/bash
# =====================================================================
# 05  Backup store (NAS) and nightly AppDB dump.   Runbook Step 5
#     Run on the ACTIVE OPS MANAGER HOST, in two passes:
#       sudo ./05-backup-store.sh setup     -> mounts the NAS, schedules the AppDB dump, prints the Admin -> Backup values
#       (fill Admin -> Backup in the browser)
#       sudo ./05-backup-store.sh restart   -> restarts Ops Manager so it reads the oplog store, checks health
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role om-active

case "${1:-}" in
setup)
  step "1/3 Mount the NAS share $NAS_EXPORT at /backup/filestore"
  info "The share must be owned by mongodb-mms: $(id mongodb-mms)"
  mkdir -p /backup/filestore
  grep -qE '[[:space:]]/backup/filestore[[:space:]]' /etc/fstab \
    || echo "${NAS_EXPORT} /backup/filestore nfs4 rw,hard,noatime,_netdev 0 0" >> /etc/fstab
  systemctl daemon-reload
  mountpoint -q /backup/filestore || mount /backup/filestore || die "NAS mount failed - check the export and flow 6"
  df -hT /backup/filestore | sed 's/^/         /'
  sudo_mms() { runuser -u mongodb-mms -- "$@"; }
  sudo_mms touch /backup/filestore/.write-test && sudo_mms rm /backup/filestore/.write-test \
    && ok "NAS writable by mongodb-mms" || die "mongodb-mms cannot write to /backup/filestore - ask the NAS team to fix ownership"

  step "2/3 Nightly AppDB dump (01:30, keeps 7 days)"
  mkdir -p /opt/mongodb/tools
  [ -x /opt/mongodb/tools/bin/mongodump ] || tar -xzf "$MEDIA_DIR"/mongodb-database-tools-*-"$TOOLS_VERSION".tgz -C /opt/mongodb/tools --strip-components=1
  ask_pw ADMIN_PW "Password of 'mdbadmin' on appdb (from 03-backing-dbs.sh)"
  APPDB_URI="mongodb://mdbadmin@${OM_FQDN}:27017,${OM_FQDN}:27018,${OM_FQDN}:27019/?replicaSet=appdb&authSource=admin&tls=true&tlsCAFile=$CA_FILE"
  msh_uri "$(rs_uri appdb "${OM_FQDN}:27017,${OM_FQDN}:27018,${OM_FQDN}:27019")" -u mdbadmin -p "$ADMIN_PW" --eval 'db.hello().ok' >/dev/null \
    || die "Cannot log in to appdb as mdbadmin - check the password"
  (umask 077; printf 'password: %s\n' "$ADMIN_PW" > /etc/mongodb/appdb-dump.yaml)
  mkdir -p /backup/filestore/appdb-dumps && chown mongodb-mms:mongodb-mms /backup/filestore/appdb-dumps
  cat > /etc/cron.d/appdb-dump <<EOF
30 1 * * * root /opt/mongodb/tools/bin/mongodump --uri='${APPDB_URI}' --config=/etc/mongodb/appdb-dump.yaml --gzip --archive=/backup/filestore/appdb-dumps/appdb-\$(date +\%F).gz && find /backup/filestore/appdb-dumps -name 'appdb-*.gz' -mtime +7 -delete
EOF
  chmod 644 /etc/cron.d/appdb-dump
  info "Running one dump now to prove it works..."
  /opt/mongodb/tools/bin/mongodump --uri="$APPDB_URI" --config=/etc/mongodb/appdb-dump.yaml --gzip \
    --archive="/backup/filestore/appdb-dumps/appdb-$(date +%F).gz" --quiet || die "Test dump failed"
  ok "AppDB dump written: $(ls -lh /backup/filestore/appdb-dumps/appdb-"$(date +%F)".gz | awk '{print $5, $9}')"

  step "3/3 Admin -> Backup - do this in the browser now"
  cat <<EOF

    Daemon            Head Directory ............ /data/backup-daemon, then Enable Daemon
    Snapshot Storage  File System Store ......... name filestore-blr, path /backup/filestore,
                                                  WiredTiger compression off, New Assignment Enabled
    Oplog Storage     Name ...................... oplogstore-blr
    Oplog Storage     <hostname>:<port> ......... ${OM_FQDN}:27117,${OM_FQDN}:27118,${OM_FQDN}:27119,${OM2_FQDN}:27117
    Oplog Storage     Username / password ....... opsmanager / its oplog store password
    Oplog Storage     Use TLS ................... Checked
    Oplog Storage     Connection Options ........ replicaSet=oplogstore&authSource=admin
    Oplog Storage     New Assignment Enabled .... Checked

  Keep /etc/mongodb-mms/gen.key and /opt/mongodb/mms/conf/conf-mms.properties in the bank vault.
  When saved, run:  sudo $0 restart
EOF
  ;;

restart)
  step "Restart Ops Manager so it reads the oplog store"
  systemctl restart mongodb-mms >/dev/null 2>&1 || true
  wait_for 900 "https://${OM_FQDN}:8443/monitor/health = 200" sh -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert $CA_FILE https://${OM_FQDN}:8443/monitor/health)\" = 200 ]"
  ok "Ops Manager healthy. Check Admin -> Backup shows daemon, snapshot store and oplog store as active."
  ok "Next: on each of the 3 production servers run  sudo ./02-tls.sh install  (if not done) and  sudo ./06-agent.sh"
  ;;
*) echo "Usage: sudo $0 setup | restart"; exit 1 ;;
esac
