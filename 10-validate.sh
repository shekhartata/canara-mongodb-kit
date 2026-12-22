#!/bin/bash
# =====================================================================
# 10  Platform checks before sign-off.            Runbook Step 10
#     Run on the ACTIVE OPS MANAGER HOST:   sudo ./10-validate.sh
#     Prints PASS/FAIL for every automated check, then the manual test list.
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role om-active

step "Ops Manager"
check "https://${OM_ALIAS}:8443 healthy with the bank certificate" test "$(http_code --cacert "$CA_FILE" "https://${OM_ALIAS}:8443/monitor/health")" = 200
[ "${USE_UFW:-yes}" = yes ] && check "Port 8080 closed in ufw" sh -c "! ufw status | grep -q '^8080/tcp'"
check "Passive Ops Manager is stopped"     sh -c "! curl -s --max-time 5 -o /dev/null --cacert $CA_FILE https://${OM2_FQDN}:8443/monitor/health"
check "gen.key present"                    test -s /etc/mongodb-mms/gen.key
check "Nightly AppDB dump scheduled"       test -s /etc/cron.d/appdb-dump
check "An AppDB dump exists on the NAS"    sh -c "ls /backup/filestore/appdb-dumps/appdb-*.gz"
check "NAS mounted"                        mountpoint -q /backup/filestore

rs_check() {  # rs_check NAME P1 P2 P3
  local P OUT
  ask_pw P "mdbadmin password ($1)"
  OUT=$(msh_uri "$(rs_uri "$1" "${OM_FQDN}:$2,${OM_FQDN}:$3,${OM_FQDN}:$4")" -u mdbadmin -p "$P" --eval '
    const c = rs.conf().members;
    rs.status().members.forEach(m => { const x = c.find(y => y.host === m.name);
      print(m.name + " " + m.stateStr + " votes=" + x.votes + " priority=" + x.priority); });') || { check "log in to $1" false; return; }
  echo "$OUT" | sed 's/^/         /'
  check "$1: primary on ${OM_FQDN}:$2"            grep -q "^${OM_FQDN}:$2 PRIMARY" <<<"$OUT"
  check "$1: 2 Bangalore secondaries"            test "$(grep -c "^${OM_FQDN}:[0-9]* SECONDARY" <<<"$OUT")" = 2
  check "$1: Mumbai copy SECONDARY with 0 votes" grep -q "^${OM2_FQDN}:$2 SECONDARY votes=0 priority=0" <<<"$OUT"
}
step "AppDB";        rs_check appdb 27017 27018 27019
step "Oplog store";  rs_check oplogstore 27117 27118 27119

step "rs-prod"
ask_pw P "dbadmin password (rs-prod)"
OUT=$(msh_uri "$(rs_uri rs-prod "${PROD1_FQDN}:27017,${PROD2_FQDN}:27017,${PROD3_FQDN}:27017")" -u dbadmin -p "$P" --eval '
  const c = rs.conf().members, st = rs.status(), p = st.members.find(m => m.stateStr === "PRIMARY");
  st.members.forEach(m => { const x = c.find(y => y.host === m.name);
    print(m.name + " " + m.stateStr + " votes=" + x.votes + " priority=" + x.priority + " lag=" + (p ? (p.optimeDate - m.optimeDate)/1000 : "?")); });') \
  || die "Cannot log in to rs-prod as dbadmin"
echo "$OUT" | sed 's/^/         /'
check "rs-prod primary on ${PROD1_FQDN}" grep -q "^${PROD1_FQDN}:27017 PRIMARY" <<<"$OUT"
check "rs-prod Mumbai lag under 10 s"    awk -v h="${PROD3_FQDN}:27017" '$1==h { split($5,a,"="); exit !(a[2] < 10) }' <<<"$OUT"

step "Summary"
if [ "$FAILS" -eq 0 ]; then ok "All automated checks passed"; else warn "$FAILS automated check(s) failed"; fi
cat <<'EOF'

  Manual tests (runbook Step 10), record results in the sign-off table:
    1 Primary failover     rs.stepDown(60) on the primary -> new Bangalore primary < 15 s
    2 Member loss          Ops Manager Modify -> Shutdown one secondary -> writes continue
    3 Server reboot        reboot one production server -> THP still [always], member rejoins
    4 Ops Manager outage   systemctl stop/start mongodb-mms -> applications unaffected
    5 Backup and restore   ./08-restore-test.sh -> restore time recorded
    6 Alerting             test alert reaches the bank mailbox
    7 DR drill rehearsal   dr/drill-guide.sh (all 6 rows, incl. passive Ops Manager switch-over and fail back)
    8 Disaster walkthrough read dr/force-mumbai-primary.sh with real hostnames; do NOT run it in production
  Keep gen.key, conf-mms.properties, all passwords and the agent key in the bank vault.
EOF
