#!/bin/bash
# =====================================================================
# 07  Production replica set rs-prod.              Runbook Step 7
#     The deployment itself is done in the Ops Manager UI (this script prints
#     the exact values), then this script verifies the result.
#     Run on ANY PRODUCTION SERVER:   sudo ./07-rs-prod.sh
#     Verify only (skip the UI guide):  sudo ./07-rs-prod.sh verify
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role prod om-active

if [ "${1:-}" != verify ]; then
  step "1/3 Security first - Ops Manager UI"
  cat <<EOF

  Deployment -> Security -> Settings -> Get Started (Edit Settings on later visits)
    MongoDB authentication ..................... Username/Password, SCRAM-SHA-256
    Agent authentication mechanism ............. SCRAM-SHA-256
    Require TLS for deployments and agents ..... On
    TLS CA file path (Linux) ................... ${CA_FILE}
    Client certificate mode .................... Optional
  Save -> Review & Deploy -> Confirm & Deploy
EOF
  pause_ui "Security settings deployed"

  step "2/3 Create rs-prod - Ops Manager UI"
  cat <<EOF

  Deployment -> Add -> New Replica Set
    Replica Set Id ............................. rs-prod
    Version .................................... MongoDB Enterprise 8.0.x (the one in ${MEDIA_DIR})
    Member 0 ................................... ${PROD1_FQDN}  port 27017  votes 1  priority 2
    Member 1 ................................... ${PROD2_FQDN}  port 27017  votes 1  priority 1
    Member 2 ................................... ${PROD3_FQDN}  port 27017  votes 1  priority 0.5
    Data directory ............................. /data/rs-prod
    Log file (required field) .................. /data/rs-prod/mongodb.log
    Advanced: tlsMode .......................... requireTLS   (without it the deploy fails: SSL is not enabled for process)
    Advanced: tlsCertificateKeyFile ............ ${CERT_DIR}/server.pem
    Advanced: oplogMinRetentionHours ........... 72
  Create Replica Set -> Review & Deploy -> Confirm & Deploy (green in 5 to 10 minutes)

  Then: Deployment -> Security -> MongoDB Users -> Add New User
    dbadmin  -> role root on admin (break-glass, password to the bank vault)
    one user per application -> readWrite on its own database
  Review & Deploy

  Then: Deployment -> Servers -> '...' on ${PROD1_FQDN} -> Activate Monitoring -> Review & Deploy
    (the red banner 'No Monitoring detected' disappears)
EOF
  pause_ui "rs-prod is green, the users are deployed and monitoring is active"
fi

step "3/3 Verify rs-prod"
command -v mongosh >/dev/null || install_mongosh
ask_pw P "dbadmin password"
URI=$(rs_uri rs-prod "${PROD1_FQDN}:27017,${PROD2_FQDN}:27017,${PROD3_FQDN}:27017")
OUT=$(msh_uri "$URI" -u dbadmin -p "$P" --eval '
  const st = rs.status(), conf = rs.conf().members, p = db.hello().primary;
  const opts = db.adminCommand({getCmdLineOpts: 1}).parsed;
  print("PRIMARY=" + p);
  print("PERCPU=" + db.serverStatus().tcmalloc.usingPerCPUCaches);
  print("OPLOGHOURS=" + ((opts.storage || {}).oplogMinRetentionHours || 0));
  st.members.forEach(m => { const c = conf.find(x => x.host === m.name);
    print("MEMBER=" + m.name + " " + m.stateStr + " votes=" + c.votes + " priority=" + c.priority); });') \
  || die "Cannot connect to rs-prod as dbadmin"
echo "$OUT" | grep '^MEMBER=' | sed 's/^MEMBER=/         /'
check "Primary is ${PROD1_FQDN}"                 grep -q "^PRIMARY=${PROD1_FQDN}:27017" <<<"$OUT"
check "3 members healthy (1 PRIMARY, 2 SECONDARY)" test "$(grep -cE '^MEMBER=.* (PRIMARY|SECONDARY) ' <<<"$OUT")" = 3
check "Member 1 priority 2"                      grep -qE "^MEMBER=${PROD1_FQDN}:27017 .* priority=2\$" <<<"$OUT"
check "Member 2 priority 1"                      grep -qE "^MEMBER=${PROD2_FQDN}:27017 .* priority=1\$" <<<"$OUT"
check "Member 3 (Mumbai) priority 0.5"           grep -qE "^MEMBER=${PROD3_FQDN}:27017 .* priority=0\.5\$" <<<"$OUT"
check "TCMalloc per-CPU caches on (THP correct)"  grep -q '^PERCPU=true' <<<"$OUT"
check "oplogMinRetentionHours = 72"              grep -q '^OPLOGHOURS=72' <<<"$OUT"
msh_uri "$URI" -u dbadmin -p "$P" --eval 'rs.printSecondaryReplicationInfo()' | sed 's/^/         /'
echo
info "Applications connect with:"
info "mongodb://<app_user>:<password>@${PROD1_FQDN}:27017,${PROD2_FQDN}:27017,${PROD3_FQDN}:27017/?replicaSet=rs-prod&tls=true&authSource=admin&retryWrites=true&retryReads=true&w=majority"
[ "$FAILS" -eq 0 ] && ok "Step 7 complete. Next: start backup in the UI, then ./08-restore-test.sh on the active Ops Manager host" \
  || die "$FAILS check(s) failed"
