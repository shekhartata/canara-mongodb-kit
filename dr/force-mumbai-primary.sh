#!/bin/bash
# =====================================================================
# DR  REAL DISASTER ONLY: make the Mumbai member a 1-member primary.
#     Runbook "Unplanned DC loss (real disaster)", steps 2 and 3.
#     Run on the MUMBAI PRODUCTION SERVER (${PROD3_FQDN}) only, after the bank
#     declares a disaster and Bangalore is FENCED:   sudo dr/force-mumbai-primary.sh
#     Writes that had not reached Mumbai are lost (normally under a second).
#     Never use this for a planned drill (use dr/drill-guide.sh).
# =====================================================================
source "$(dirname "$0")/../lib/common.sh"
need_root; load_env; start_log; require_role prod
[ "$(this_host)" = "$PROD3_FQDN" ] || die "Run this only on the Mumbai member ${PROD3_FQDN}"

step "1/3 Safety checks"
for h in "$PROD1_FQDN" "$PROD2_FQDN"; do
  if timeout 5 bash -c "</dev/tcp/$h/27017" 2>/dev/null; then
    die "$h:27017 is reachable from here. Bangalore is NOT fenced - two primaries would be possible. Stop."
  fi
  ok "$h:27017 unreachable"
done
confirm_word DISASTER-DECLARED "Only the bank's declared disaster process allows this step."

step "2/3 Stop the agent so it cannot undo the change"
systemctl stop mongodb-mms-automation-agent && ok "Agent stopped"

step "3/3 Force a 1-member replica set on ${PROD3_FQDN}"
ask_pw P "dbadmin password (rs-prod)"
msh_uri "$(direct_uri "${PROD3_FQDN}:27017")" -u dbadmin -p "$P" --eval "
  cfg = rs.conf();
  cfg.members = cfg.members.filter(m => m.host === '${PROD3_FQDN}:27017');
  cfg.members[0].priority = 1; cfg.members[0].votes = 1;
  rs.reconfig(cfg, {force: true});" >/dev/null || die "Forced reconfiguration failed"
wait_for 120 "${PROD3_FQDN} to become primary" sh -c "mongosh '$(direct_uri "${PROD3_FQDN}:27017")' -u dbadmin -p '$P' --quiet --eval 'db.hello().isWritablePrimary' | grep -q true"
ok "${PROD3_FQDN} is PRIMARY. Applications reconnect on their own."
cat <<EOF

  Next, in this order:
  [ ] On ${OM2_FQDN}: sudo dr/om-switchover.sh
  [ ] In Ops Manager: remove ${PROD1_FQDN} and ${PROD2_FQDN} from rs-prod -> Review & Deploy
  [ ] Here: sudo systemctl start mongodb-mms-automation-agent
  [ ] Keep the Bangalore database servers isolated until each is cleaned (agent disabled, mongod stopped,
      /data/rs-prod cleared); then add them back in Ops Manager so they resync from Mumbai.
EOF
