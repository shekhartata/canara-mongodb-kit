#!/bin/bash
# =====================================================================
# 08  Start backup and prove a restore.            Runbook Step 8
#     Run on the ACTIVE OPS MANAGER HOST:   sudo ./08-restore-test.sh
#     Opens a downloaded snapshot in a temporary mongod on localhost:27217,
#     lists the databases, then deletes everything. Never touches rs-prod.
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role om-active
RT=/data/restore-test

step "1/3 Start backup - Ops Manager UI"
cat <<EOF

  Project prod -> Continuous Backup -> Overview -> Start (next to rs-prod), keep the default sync source.
  Edit Snapshot Schedule:
    Base snapshot every 24 hours, kept 2 days
    Weekly snapshot kept 2 weeks, monthly snapshot kept 1 month
    Point-in-time window 24 hours
  Wait until the first snapshot shows as completed (hours for a large data set).
  Then: open rs-prod -> latest snapshot -> Restore -> Download -> copy the one-time link.
EOF
pause_ui "first snapshot completed and download link copied"

step "2/3 Download and open the snapshot"
NEED=$(df --output=avail -k /data | tail -n 1)
info "Free space in /data: $((NEED/1024/1024)) GB (must be at least the data size)"
ask_val LINK "Paste the download link"
cleanup() { mongosh --port 27217 --quiet --eval 'db.getSiblingDB("admin").shutdownServer()' >/dev/null 2>&1; rm -rf "$RT" /var/log/mongodb/restore-test.log; }
trap cleanup EXIT
rm -rf "$RT" && mkdir -p "$RT" && cd "$RT" || exit 1
START=$(date +%s)
curl -fSL --cacert "$CA_FILE" -o snapshot.tar.gz "$LINK" || die "Download failed (link used already or expired?)"
tar -xzf snapshot.tar.gz && rm -f snapshot.tar.gz
DBPATH=$(dirname "$(find "$RT" -name WiredTiger -type f | head -n 1)")
[ -d "$DBPATH" ] || die "No WiredTiger data found in the snapshot"
chown -R mongod:mongod "$RT"; restorecon -R "$RT" 2>/dev/null
runuser -u mongod -- env GLIBC_TUNABLES=glibc.pthread.rseq=0 /usr/local/bin/mongod --dbpath "$DBPATH" \
  --port 27217 --bind_ip localhost --fork --logpath /var/log/mongodb/restore-test.log >/dev/null || die "Temporary mongod did not start (see /var/log/mongodb/restore-test.log)"
END=$(date +%s)

step "3/3 Result"
mongosh --port 27217 --quiet --eval 'db.adminCommand({listDatabases: 1}).databases.forEach(d => print("         " + d.name + "  " + (d.sizeOnDisk/1048576).toFixed(1) + " MB"))'
ok "Snapshot opened. Download + open time: $(( (END-START)/60 )) min $(( (END-START)%60 )) s  (record this as the restore time)"
info "Optional: compare a count now, for example:"
info "  mongosh --port 27217 --quiet --eval 'db.getSiblingDB(\"<db>\").<coll>.countDocuments()'"
read -rp "  Press Enter to shut down and delete the test copy... " _
ok "Test copy removed. Next: ./09-passive-om.sh build on the Mumbai Ops Manager host"
