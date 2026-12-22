#!/bin/bash
# =====================================================================
# 06  MongoDB Agent.                               Runbook Step 6
#     Run on EACH OF THE 3 PRODUCTION SERVERS:   sudo ./06-agent.sh
#     Asks for the Project ID and Agent API key from 04-ops-manager.sh finish.
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role prod
[ -f "$CA_FILE" ] && [ -e "$CERT_DIR/server.pem" ] || die "TLS files missing. Run ./02-tls.sh install first."
CFG=/etc/mongodb-mms/automation-agent.config
BASE="https://${OM_ALIAS}:8443"

step "1/4 Install mongosh and the agent (downloaded from Ops Manager)"
install_mongosh
[ "$(http_code --cacert "$CA_FILE" "$BASE/monitor/health")" = 200 ] || die "Ops Manager not reachable at $BASE (check DNS alias, flow 2, certificate)"
if rpm -q mongodb-mms-automation-agent-manager >/dev/null 2>&1; then
  ok "Agent already installed ($(rpm -q mongodb-mms-automation-agent-manager))"
else
  cd /tmp || exit 1
  GOT=""
  for f in mongodb-mms-automation-agent-manager-latest.x86_64.rhel9.rpm \
           mongodb-mms-automation-agent-manager-latest.x86_64.rhel8.rpm \
           mongodb-mms-automation-agent-manager-latest.x86_64.rpm; do
    if curl -fsSL --cacert "$CA_FILE" -o "/tmp/$f" "$BASE/download/agent/automation/$f"; then GOT=$f; break; fi
  done
  [ -n "$GOT" ] || die "Could not download the agent RPM from $BASE/download/agent/automation/"
  dnf install -y "/tmp/$GOT" >/dev/null || die "Agent RPM install failed"
  ok "Agent installed from $GOT"
fi

step "2/4 Point the agent at Ops Manager"
ask_val PROJECT_ID "Project ID of 'prod' (Ops Manager -> Project Settings)"
ask_pw  AGENT_KEY  "Agent API key"
set_prop "$CFG" mmsGroupId "$PROJECT_ID"
set_prop "$CFG" mmsApiKey "$AGENT_KEY"
set_prop "$CFG" mmsBaseUrl "$BASE"
set_prop "$CFG" httpsCAFile "$CA_FILE"
grep -E '^(mmsGroupId|mmsBaseUrl|httpsCAFile)=' "$CFG" | sed 's/^/         /'

step "3/4 Data directory, certificate ownership and service limits"
mkdir -p /data/rs-prod && chown -R mongod:mongod /data && restorecon -R /data 2>/dev/null
chown mongod:mongod "$CERT_DIR/$(this_host).pem" "$CA_FILE"
mkdir -p /etc/systemd/system/mongodb-mms-automation-agent.service.d
cat > /etc/systemd/system/mongodb-mms-automation-agent.service.d/override.conf <<'EOF'
[Unit]
After=enable-transparent-huge-pages.service

[Service]
Environment="GLIBC_TUNABLES=glibc.pthread.rseq=0"
LimitNOFILE=64000
LimitNPROC=64000
LimitMEMLOCK=infinity
TasksMax=infinity
EOF
systemctl daemon-reload
ok "Ready"

step "4/4 Start the agent"
systemctl enable -q --now mongodb-mms-automation-agent && systemctl restart mongodb-mms-automation-agent
wait_for 60 "agent service" systemctl is-active -q mongodb-mms-automation-agent
sleep 20
LOGF=/var/log/mongodb-mms-automation/automation-agent-verbose.log
if grep -qiE 'unauthorized|invalid api key|x509|certificate|connection refused' "$LOGF" 2>/dev/null; then
  tail -n 15 "$LOGF" | sed 's/^/         /'
  warn "The agent log shows errors (above). Check the Project ID, key, DNS and certificate."
else
  ok "Agent running. In Ops Manager: Deployment -> Agents should list $(this_host) with a recent ping."
fi
ok "Step 6 done on $(this_host). After all 3 servers: ./07-rs-prod.sh"
