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
if pkg_installed mongodb-mms-automation-agent-manager; then
  ok "Agent already installed ($(pkg_version mongodb-mms-automation-agent-manager))"
else
  cd /tmp || exit 1
  # Ops Manager 8.0.27 serves a dedicated agent DEB for Ubuntu 24.04 (x86_64); it runs as the 'mongodb' user
  f=mongodb-mms-automation-agent-manager_latest_amd64.ubuntu2404.deb
  curl -fsSL --cacert "$CA_FILE" -o "/tmp/$f" "$BASE/download/agent/automation/$f" \
    || die "Could not download $f from $BASE/download/agent/automation/"
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q "/tmp/$f" >/dev/null || die "Agent DEB install failed"
  ok "Agent installed from $f"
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
mkdir -p /data/rs-prod && chown -R mongodb:mongodb /data
chown mongodb:mongodb "$CERT_DIR/$(this_host).pem" "$CA_FILE"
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
LOGF=/var/log/mongodb-mms-automation/automation-agent-verbose.log
SEEN=$(cat "$LOGF" 2>/dev/null | wc -l)   # only judge log lines written after this start
systemctl enable -q --now mongodb-mms-automation-agent && systemctl restart mongodb-mms-automation-agent
wait_for 60 "agent service" systemctl is-active -q mongodb-mms-automation-agent
sleep 20
# Only [.error] lines count: the normal start-up header also contains the word "Certificate"
if tail -n +$((SEEN+1)) "$LOGF" 2>/dev/null | grep -F '[.error]' | grep -qiE 'unauthorized|401|invalid api key|x509|certificate|connection refused|no such host'; then
  tail -n 15 "$LOGF" | sed 's/^/         /'
  warn "The agent log shows errors (above). Check the Project ID, key, DNS and certificate."
else
  ok "Agent running. In Ops Manager: Deployment -> Agents should list $(this_host) with a recent ping."
fi
ok "Step 6 done on $(this_host). After all 3 servers: ./07-rs-prod.sh"
