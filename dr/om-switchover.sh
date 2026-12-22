#!/bin/bash
# =====================================================================
# DR  Switch Ops Manager to the passive host in Mumbai.
#     Run on the PASSIVE OPS MANAGER HOST (Mumbai):   sudo dr/om-switchover.sh
#     Use when Bangalore is lost, or for a planned drill longer than a day.
#     Only one Ops Manager may run at a time. Takes about 30 minutes.
# =====================================================================
source "$(dirname "$0")/../lib/common.sh"
need_root; load_env; start_log; require_role om-passive

step "1/5 Check that the Bangalore Ops Manager is down"
if [ "$(http_code --cacert "$CA_FILE" "https://${OM_FQDN}:8443/monitor/health")" = 200 ]; then
  warn "Ops Manager on ${OM_FQDN} is still answering!"
  confirm_word BLR-IS-FENCED "Stop it first (systemctl stop mongodb-mms on ${OM_FQDN}). Continue only if it is stopped or isolated."
else
  ok "Bangalore Ops Manager does not answer"
fi
confirm_word SWITCHOVER "This forces the Mumbai AppDB and oplog store copies to become 1-member primaries."

step "2/5 Promote the Mumbai copies of AppDB and the oplog store"
for PORT in 27017 27117; do
  [ $PORT = 27017 ] && NAME=appdb || NAME=oplogstore
  ask_pw P "mdbadmin password ($NAME)"
  msh_uri "$(direct_uri "${OM2_FQDN}:${PORT}")" -u mdbadmin -p "$P" --eval "
    const h = db.hello();
    if (h.isWritablePrimary && rs.conf().members.length === 1) { print('already primary'); }
    else {
      cfg = rs.conf();
      cfg.members = cfg.members.filter(m => m.host === '${OM2_FQDN}:${PORT}');
      cfg.members[0].priority = 1; cfg.members[0].votes = 1;
      rs.reconfig(cfg, {force: true});
    }" | sed 's/^/         /' || die "Forced reconfiguration of $NAME failed"
  wait_for 120 "$NAME primary in Mumbai" sh -c "mongosh '$(direct_uri "${OM2_FQDN}:${PORT}")' -u mdbadmin -p '$P' --quiet --eval 'db.hello().isWritablePrimary' | grep -q true"
  ok "$NAME is primary on ${OM2_FQDN}:${PORT}"
done

step "3/5 Mount the Mumbai NAS copy"
info "The storage team must make the Mumbai copy writable first."
read -rp "  Press Enter when the storage team confirms... " _
mountpoint -q /backup/filestore || mount /backup/filestore || die "Mount failed"
runuser -u mongodb-mms -- touch /backup/filestore/.write-test && rm -f /backup/filestore/.write-test && ok "NAS copy mounted and writable" \
  || die "NAS copy is read-only - ask the storage team"

step "4/5 Start Ops Manager in Mumbai"
systemctl enable mongodb-mms >/dev/null 2>&1 || true
systemctl start mongodb-mms >/dev/null 2>&1 || true
wait_for 900 "https://${OM2_FQDN}:8443/monitor/health = 200" sh -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 --cacert $CA_FILE https://${OM2_FQDN}:8443/monitor/health)\" = 200 ]"
ok "Ops Manager healthy on ${OM2_FQDN}"

step "5/5 Finish"
cat <<EOF

  [ ] DNS team: point ${OM_ALIAS} to ${OM2_FQDN}. Agents reconnect within minutes.
  [ ] Ops Manager UI: Admin -> Backup -> Daemons: enable the daemon on ${OM2_FQDN}
      (head directory /data/backup-daemon) and disable the Bangalore daemon.
  [ ] Continuous Backup: confirm backups resume (a full snapshot runs first if the outage passed 72 hours).
  To fail back later: dr/om-failback.sh (see its header for the order).
EOF
