#!/bin/bash
# =====================================================================
# DR  Planned DR drill, guided.                   Runbook "Planned DR drill"
#     Run on any production server:   sudo dr/drill-guide.sh
#     Walks through rows 1-6 one at a time. Each row is ONE change in the
#     Ops Manager UI (Deployment -> rs-prod -> Modify, then Review & Deploy).
#     After each row the script shows the replica set state. Nothing is forced.
# =====================================================================
source "$(dirname "$0")/../lib/common.sh"
need_root; load_env; start_log
STATUS="$(dirname "$0")/status.sh"
ask_pw DBADMIN_PW "dbadmin password (rs-prod)"; export DBADMIN_PW
show() { "$STATUS"; }

step "Before the drill"
show
cat <<'EOF'
  Confirm before continuing:
   [ ] Mumbai member lag under 10 seconds (above)
   [ ] Oplog window longer than the planned drill plus 24 hours (72 hours configured)
   [ ] Applications in Mumbai ready, same connection string, w=majority
   [ ] For a drill longer than a day: plan dr/om-switchover.sh after Bangalore goes down
EOF
confirm_word START "Start the drill?"

row() { step "Row $1: $2"; pause_ui "$3, then Review & Deploy and wait for goal state"; sleep 10; show; }
row 1 "${PROD3_FQDN} (Mumbai) priority 0.5 -> 3"  "Set priority of ${PROD3_FQDN} to 3 (primary moves to Mumbai)"
row 2 "${PROD2_FQDN} votes 1 -> 0, priority 1 -> 0" "Set votes 0 and priority 0 on ${PROD2_FQDN}"
row 3 "${PROD1_FQDN} votes 1 -> 0, priority 2 -> 0" "Set votes 0 and priority 0 on ${PROD1_FQDN}"

step "Take Bangalore down"
info "Shut down or isolate the Bangalore servers now. rs-prod keeps its primary in Mumbai;"
info "w=majority writes succeed on the Mumbai member alone. Ops Manager goes down with Bangalore"
info "(for a long drill run dr/om-switchover.sh on ${OM2_FQDN})."
read -rp "  Press Enter when the drill period is over and Bangalore is back up (Ops Manager loads)... " _
show
info "Wait until both Bangalore members show SECONDARY with lag near 0 before continuing."
confirm_word FAILBACK "Start the fail back?"

row 4 "${PROD1_FQDN} votes 0 -> 1, priority 0 -> 2" "Set votes 1 and priority 2 on ${PROD1_FQDN} (primary returns to Bangalore)"
row 5 "${PROD2_FQDN} votes 0 -> 1, priority 0 -> 1" "Set votes 1 and priority 1 on ${PROD2_FQDN}"
row 6 "${PROD3_FQDN} priority 3 -> 0.5"           "Set priority of ${PROD3_FQDN} back to 0.5"
ok "Drill complete: primary on ${PROD1_FQDN}, priorities 2 / 1 / 0.5 restored. Log: $LOG_FILE"
