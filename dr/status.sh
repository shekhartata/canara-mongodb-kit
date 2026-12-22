#!/bin/bash
# =====================================================================
# DR  rs-prod state, votes, priorities and replication lag.
#     Run on any production server or Ops Manager host:   sudo dr/status.sh
#     Read-only. Use it before, during and after every drill row.
# =====================================================================
source "$(dirname "$0")/../lib/common.sh"
need_root; load_env
command -v mongosh >/dev/null || die "mongosh not installed on this host"
[ -n "${DBADMIN_PW:-}" ] || ask_pw DBADMIN_PW "dbadmin password (rs-prod)"
msh_uri "$(rs_uri rs-prod "${PROD1_FQDN}:27017,${PROD2_FQDN}:27017,${PROD3_FQDN}:27017")&serverSelectionTimeoutMS=8000" \
  -u dbadmin -p "$DBADMIN_PW" --eval '
  const c = rs.conf().members, st = rs.status(), p = st.members.find(m => m.stateStr === "PRIMARY");
  print("  " + "member".padEnd(42) + "state".padEnd(12) + "votes".padEnd(7) + "priority".padEnd(10) + "lag (s)");
  st.members.forEach(m => { const x = c.find(y => y.host === m.name);
    const lag = (p && m.optimeDate) ? ((p.optimeDate - m.optimeDate) / 1000).toFixed(0) : "-";
    print("  " + m.name.padEnd(42) + m.stateStr.padEnd(12) + String(x.votes).padEnd(7) + String(x.priority).padEnd(10) + lag); });
  print("  oplog window on the primary: " + db.getReplicationInfo().timeDiffHours + " hours");' \
  || die "Cannot reach rs-prod. If Bangalore is down, connect directly: mongosh \"$(direct_uri "${PROD3_FQDN}:27017")\" -u dbadmin"
