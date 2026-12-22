#!/bin/bash
# =====================================================================
# DR  Fail Ops Manager back to Bangalore.         Runbook "Fail Ops Manager back to Bangalore"
#     Four passes, in this order:
#       1. PASSIVE host (Mumbai):  sudo dr/om-failback.sh stop-passive   -> stop Ops Manager, unmount NAS
#       2. ACTIVE host (BLR):      sudo dr/om-failback.sh reset-active   -> wipe stale AppDB/oplog store data, restart processes
#       3. PASSIVE host (Mumbai):  sudo dr/om-failback.sh resync         -> add BLR members back, move primary home, Mumbai non-voting again
#       4. ACTIVE host (BLR):      sudo dr/om-failback.sh start-active   -> start Ops Manager after NAS replication is restored
# =====================================================================
source "$(dirname "$0")/../lib/common.sh"
need_root; load_env; start_log

case "${1:-}" in
stop-passive)
  require_role om-passive
  step "Stop Ops Manager in Mumbai and unmount the NAS copy"
  service mongodb-mms stop >/dev/null 2>&1 || true
  systemctl disable mongodb-mms >/dev/null 2>&1 || chkconfig mongodb-mms off 2>/dev/null
  mountpoint -q /backup/filestore && umount /backup/filestore
  ok "Ops Manager stopped and disabled on ${OM2_FQDN}; NAS unmounted. Next: reset-active on ${OM_FQDN}"
  ;;

reset-active)
  require_role om-active
  service mongodb-mms stop >/dev/null 2>&1 || true
  confirm_word WIPE "This deletes the stale AppDB and oplog store data on $(this_host) so it resyncs from Mumbai."
  for n in appdb1 appdb2 appdb3 oplogstore1 oplogstore2 oplogstore3; do systemctl stop "mongod@$n"; done
  rm -rf /data/appdb/*/* /data/oplogstore/*/*
  for n in appdb1 appdb2 appdb3 oplogstore1 oplogstore2 oplogstore3; do systemctl start "mongod@$n"; done
  ok "6 empty processes running. Next: resync on ${OM2_FQDN}"
  ;;

resync)
  require_role om-passive
  for RS in "appdb 27017 27018 27019" "oplogstore 27117 27118 27119"; do
    set -- $RS
    step "$1: add Bangalore members, move the primary home, make Mumbai non-voting"
    ask_pw P "mdbadmin password ($1)"
    U=$(direct_uri "${OM2_FQDN}:$2")
    for PORT in $2 $3 $4; do
      msh_uri "$U" -u mdbadmin -p "$P" --eval "
        if (!rs.conf().members.some(m => m.host === '${OM_FQDN}:${PORT}')) rs.add({host:'${OM_FQDN}:${PORT}', priority: 0});" >/dev/null \
        || die "rs.add ${OM_FQDN}:${PORT} failed"
    done
    wait_for 7200 "3 Bangalore members of $1 to reach SECONDARY" \
      sh -c "mongosh '$U' -u mdbadmin -p '$P' --quiet --eval \"rs.status().members.filter(m => m.name.startsWith('${OM_FQDN}:') && m.stateStr === 'SECONDARY').length\" | grep -qx 3"
    msh_uri "$U" -u mdbadmin -p "$P" --eval "cfg = rs.conf(); cfg.members.forEach(m => {
      if (m.host === '${OM_FQDN}:$2') m.priority = 2; else if (m.host.startsWith('${OM_FQDN}:')) m.priority = 1; });
      rs.reconfig(cfg)" >/dev/null || die "Priority change failed on $1"
    BLR=$(rs_uri "$1" "${OM_FQDN}:$2,${OM_FQDN}:$3,${OM_FQDN}:$4")
    wait_for 300 "$1 primary back on ${OM_FQDN}:$2" \
      sh -c "mongosh '$BLR' -u mdbadmin -p '$P' --quiet --eval 'db.hello().primary' | grep -q '${OM_FQDN}:$2'"
    msh_uri "$BLR" -u mdbadmin -p "$P" --eval "cfg = rs.conf(); cfg.members.forEach(m => {
      if (m.host === '${OM2_FQDN}:$2') { m.priority = 0; m.votes = 0; } }); rs.reconfig(cfg)" >/dev/null || die "Could not make the Mumbai member non-voting"
    ok "$1 restored: primary ${OM_FQDN}:$2, Mumbai copy votes 0"
  done
  ok "Next: storage team restores NAS replication Bangalore -> Mumbai, then start-active on ${OM_FQDN}"
  ;;

start-active)
  require_role om-active
  read -rp "  Press Enter when the storage team confirms Bangalore -> Mumbai NAS replication is restored... " _
  mountpoint -q /backup/filestore || mount /backup/filestore || die "NAS mount failed"
  service mongodb-mms start >/dev/null 2>&1 || true
  wait_for 900 "https://${OM_FQDN}:8443/monitor/health = 200" sh -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert $CA_FILE https://${OM_FQDN}:8443/monitor/health)\" = 200 ]"
  ok "Ops Manager healthy on ${OM_FQDN}"
  cat <<EOF

  [ ] DNS team: point ${OM_ALIAS} back to ${OM_FQDN}.
  [ ] Admin -> Backup -> Daemons: enable the Bangalore daemon, disable the Mumbai daemon.
  [ ] Run ./10-validate.sh
EOF
  ;;
*) echo "Usage: sudo $0 stop-passive | reset-active | resync | start-active"; exit 1 ;;
esac
