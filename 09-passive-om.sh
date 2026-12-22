#!/bin/bash
# =====================================================================
# 09  Passive Ops Manager host in Mumbai.          Runbook Step 9
#     Three passes, in this order:
#       1. ACTIVE host:   sudo ./09-passive-om.sh export
#             -> /root/passive-om-bundle.tar (keyfiles, conf-mms.properties, gen.key). Copy it to the
#                passive host through the jump host, then delete both copies after step 2.
#       2. PASSIVE host:  sudo ./09-passive-om.sh build /root/passive-om-bundle.tar
#             -> 1 AppDB + 1 oplog store process, Ops Manager installed and STOPPED, NAS mount point (noauto)
#       3. ACTIVE host:   sudo ./09-passive-om.sh add-copies
#             -> adds the Mumbai processes to appdb and oplogstore as non-voting copies
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log

case "${1:-}" in
export)
  require_role om-active
  step "Bundle the secrets the passive host needs"
  B=/root/passive-om-bundle.tar
  tar -cf "$B" -C / etc/mongodb/appdb.key etc/mongodb/oplogstore.key opt/mongodb/mms/conf/conf-mms.properties etc/mongodb-mms/gen.key \
    || die "Bundle failed (run 03 and 04 first)"
  chmod 600 "$B"
  ok "Created $B ($(md5sum /etc/mongodb-mms/gen.key | cut -c1-8)... gen.key fingerprint)"
  warn "It contains keyfiles and gen.key: copy it to ${OM2_FQDN} through the jump host, then delete every copy after 'build'."
  ;;

build)
  require_role om-passive
  B=${2:-/root/passive-om-bundle.tar}
  [ -f "$B" ] || die "Bundle $B not found. Run '09-passive-om.sh export' on the active host and copy it here."
  [ -f "$CA_FILE" ] && [ -e "$CERT_DIR/server.pem" ] || die "TLS files missing. Run ./02-tls.sh install first."

  step "1/5 MongoDB binaries and service template"
  install_backing_binaries
  certs_ready

  step "2/5 Restore keyfiles, conf-mms.properties and gen.key from the bundle"
  tar -xf "$B" -C / || die "Cannot extract $B"
  chown mongod:mongod /etc/mongodb/appdb.key /etc/mongodb/oplogstore.key && chmod 400 /etc/mongodb/appdb.key /etc/mongodb/oplogstore.key
  ok "Keyfiles in place"

  step "3/5 One AppDB process (27017) and one oplog store process (27117)"
  mkdir -p /data/appdb/1 /data/oplogstore/1 && chown -R mongod:mongod /data/appdb /data/oplogstore
  restorecon -R /data 2>/dev/null; label_port 27117
  write_mongod_conf appdb1      appdb      27017 /data/appdb/1      "${APPDB_CACHE_GB:-4}" /etc/mongodb/appdb.key
  write_mongod_conf oplogstore1 oplogstore 27117 /data/oplogstore/1 "${OPLOG_CACHE_GB:-2}" /etc/mongodb/oplogstore.key
  systemctl enable -q --now mongod@appdb1 mongod@oplogstore1
  wait_for 60 "mongod@appdb1"      systemctl is-active -q mongod@appdb1
  wait_for 60 "mongod@oplogstore1" systemctl is-active -q mongod@oplogstore1
  ok "Both processes running (they join the replica sets in 'add-copies')"

  step "4/5 Ops Manager installed, configured and kept STOPPED"
  if ! rpm -q mongodb-mms >/dev/null 2>&1; then
    # the RPM would overwrite conf-mms.properties, so keep the bundled copy aside and restore it
    cp /opt/mongodb/mms/conf/conf-mms.properties /root/conf-mms.properties.bundle
    RPM=$(ls "$MEDIA_DIR"/mongodb-mms-"$OM_VERSION".*.x86_64.rpm 2>/dev/null | head -n 1)
    [ -n "$RPM" ] || die "No mongodb-mms-$OM_VERSION rpm in $MEDIA_DIR"
    rpm -ivh --replacefiles "$RPM" >/dev/null || die "RPM install failed"
    cp /root/conf-mms.properties.bundle /opt/mongodb/mms/conf/conf-mms.properties && rm -f /root/conf-mms.properties.bundle
    tar -xf "$B" -C / etc/mongodb-mms/gen.key
  fi
  chown mongodb-mms:mongodb-mms /opt/mongodb/mms/conf/conf-mms.properties /etc/mongodb-mms/gen.key
  chmod 600 /etc/mongodb-mms/gen.key
  mkdir -p /etc/mongodb-mms/certs
  cp "$CERT_DIR/$(this_host).pem" /etc/mongodb-mms/certs/server.pem && cp "$CA_FILE" /etc/mongodb-mms/certs/ca.pem
  chown -R mongodb-mms:mongodb-mms /etc/mongodb-mms/certs && chmod 600 /etc/mongodb-mms/certs/server.pem
  VD=/opt/mongodb/mms/mongodb-releases; mkdir -p "$VD"
  cp "$MEDIA_DIR"/mongodb-linux-x86_64-enterprise-rhel9*-8.0.*.tgz "$MEDIA_DIR"/mongodb-database-tools-*-"$TOOLS_VERSION".tgz "$VD"/
  chown -R mongodb-mms:mongodb-mms "$VD" && chmod 755 "$VD" && chmod 640 "$VD"/*.tgz
  mkdir -p /data/backup-daemon && chown mongodb-mms:mongodb-mms /data/backup-daemon
  service mongodb-mms stop >/dev/null 2>&1; systemctl disable mongodb-mms >/dev/null 2>&1 || chkconfig mongodb-mms off 2>/dev/null
  ok "Ops Manager installed and stopped. gen.key fingerprint $(md5sum /etc/mongodb-mms/gen.key | cut -c1-8)... (must match the active host)"

  step "5/5 Mount point for the Mumbai NAS copy (mounted only during DR)"
  mkdir -p /backup/filestore
  grep -qE '[[:space:]]/backup/filestore[[:space:]]' /etc/fstab \
    || echo "${NAS_EXPORT_MUM:?NAS_EXPORT_MUM missing in kit.env} /backup/filestore nfs4 rw,hard,noatime,_netdev,noauto 0 0" >> /etc/fstab
  systemctl daemon-reload
  ok "fstab entry added (noauto)"
  warn "Delete $B now (and the copy on the jump host and the active host)."
  ok "Next: on the ACTIVE host run  sudo ./09-passive-om.sh add-copies"
  ;;

add-copies)
  require_role om-active
  for RS in "appdb 27017 27018 27019" "oplogstore 27117 27118 27119"; do
    set -- $RS
    step "Add ${OM2_FQDN}:$2 to $1 as a non-voting copy"
    ask_pw P "mdbadmin password ($1)"
    URI=$(rs_uri "$1" "${OM_FQDN}:$2,${OM_FQDN}:$3,${OM_FQDN}:$4")
    HAVE=$(msh_uri "$URI" -u mdbadmin -p "$P" --eval "rs.conf().members.some(m => m.host === '${OM2_FQDN}:$2')") \
      || die "Cannot log in to $1 as mdbadmin"
    if [ "$HAVE" = true ]; then
      ok "Already a member"
    else
      msh_uri "$URI" -u mdbadmin -p "$P" --eval "rs.add({host:'${OM2_FQDN}:$2', priority: 0, votes: 0})" >/dev/null || die "rs.add failed for $1"
      ok "Added"
    fi
    wait_for 3600 "${OM2_FQDN}:$2 to reach SECONDARY (initial sync)" \
      sh -c "mongosh '$URI' -u mdbadmin -p '$P' --quiet --eval \"rs.status().members.find(m => m.name === '${OM2_FQDN}:$2').stateStr\" | grep -q SECONDARY"
    msh_uri "$URI" -u mdbadmin -p "$P" --eval '
      const c = rs.conf().members;
      rs.status().members.forEach(m => { const x = c.find(y => y.host === m.name);
        print("         " + m.name + "  " + m.stateStr + "  votes=" + x.votes + "  priority=" + x.priority); });'
  done
  ok "Step 9 complete. Next: ./10-validate.sh"
  ;;
*) echo "Usage: sudo $0 export | build [bundle.tar] | add-copies"; exit 1 ;;
esac
