#!/bin/bash
# =====================================================================
# 03  AppDB + oplog store (Ops Manager's own databases).   Runbook Steps 2 and 3
#     Run on the ACTIVE OPS MANAGER HOST:   sudo ./03-backing-dbs.sh
#     Creates replica set appdb (ports 27017-27019) and oplogstore (27117-27119),
#     TLS + keyfile + users. Asks for 4 new passwords (store them in the bank vault).
#     Safe to re-run: existing keyfiles, replica sets and users are kept.
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; require_role om-active
certs_ready

step "1/5 MongoDB binaries, mongosh and the mongod@ service"
install_backing_binaries
certs_ready

build_rs() {  # build_rs NAME BASEPORT CACHEGB
  local name=$1 p0=$2 cache=$3 i port key=/etc/mongodb/$1.key
  if [ ! -f "$key" ]; then
    openssl rand -base64 756 > "$key"; ok "Created keyfile $key"
  else
    ok "Keyfile $key exists - keeping it"
  fi
  chown mongodb:mongodb "$key" && chmod 400 "$key"
  for i in 1 2 3; do
    port=$((p0 + i - 1))
    mkdir -p "/data/$name/$i"
    write_mongod_conf "$name$i" "$name" "$port" "/data/$name/$i" "$cache" "$key"
  done
  chown -R mongodb:mongodb "/data/$name"
  for i in 1 2 3; do systemctl enable -q --now "mongod@$name$i"; done
  for i in 1 2 3; do
    wait_for 60 "mongod@$name$i" systemctl is-active -q "mongod@$name$i"
  done
  wait_for 60 "$name port $p0" msh_local "$p0" --eval 'db.hello().ok'
}

init_rs() {  # init_rs NAME BASEPORT
  local name=$1 p0=$2 set
  set=$(msh_local "$p0" --eval 'db.hello().setName || ""' 2>/dev/null)
  if [ "$set" = "$name" ]; then
    ok "Replica set $name already initiated"
  else
    msh_local "$p0" --eval "rs.initiate({_id:'$name', members:[
      {_id:0, host:'${OM_FQDN}:$p0', priority:2},
      {_id:1, host:'${OM_FQDN}:$((p0+1))', priority:1},
      {_id:2, host:'${OM_FQDN}:$((p0+2))', priority:1}]})" >/dev/null || die "rs.initiate failed for $name"
    ok "Replica set $name initiated"
  fi
  wait_for 120 "$name primary" sh -c "mongosh --host localhost --port $p0 --tls --tlsCAFile $CA_FILE --tlsAllowInvalidHostnames --quiet --eval 'db.hello().isWritablePrimary' | grep -q true"
}

create_users() {  # create_users NAME BASEPORT
  local name=$1 p0=$2 admin_pw om_pw n
  # While no user exists the localhost exception allows rs.status() but NOT usersInfo/getUsers(),
  # so probe with rs.status(): it answers 1 only while the first user still has to be created.
  n=$(msh_local "$p0" --eval 'rs.status().ok' 2>/dev/null)
  if [ "$n" != 1 ]; then
    ok "Users already exist on $name (localhost exception closed) - skipping user creation"
    return 0
  fi
  info "Create the users for $name. Use 20 or more letters and digits; store them in the bank vault."
  ask_pw admin_pw "New password for 'mdbadmin' on $name" new
  ask_pw om_pw    "New password for 'opsmanager' on $name" new
  msh_local "$p0" --eval "db.getSiblingDB('admin').createUser({user:'mdbadmin', pwd:'$admin_pw', roles:['root']})" >/dev/null \
    || die "Could not create mdbadmin on $name"
  msh_local "$p0" -u mdbadmin -p "$admin_pw" --authenticationDatabase admin --eval "
    db.getSiblingDB('admin').createUser({user:'opsmanager', pwd:'$om_pw', roles:['readWriteAnyDatabase','dbAdminAnyDatabase','clusterMonitor']})" >/dev/null \
    || die "Could not create opsmanager on $name"
  ok "Users mdbadmin and opsmanager created on $name"
  msh_uri "$(rs_uri "$name" "${OM_FQDN}:$p0,${OM_FQDN}:$((p0+1)),${OM_FQDN}:$((p0+2))")" -u opsmanager -p "$om_pw" \
    --eval 'rs.status().members.map(m => "         " + m.name + "  " + m.stateStr).join("\n")'
}

step "2/5 AppDB processes (ports 27017-27019)"
build_rs appdb 27017 "${APPDB_CACHE_GB:-4}"
step "3/5 AppDB replica set and users"
init_rs appdb 27017
create_users appdb 27017

step "4/5 Oplog store processes (ports 27117-27119)"
build_rs oplogstore 27117 "${OPLOG_CACHE_GB:-2}"
step "5/5 Oplog store replica set and users"
init_rs oplogstore 27117
create_users oplogstore 27117

step "Summary"
systemctl --no-pager --plain list-units 'mongod@*' | sed 's/^/         /'
ok "Steps 2 and 3 complete. Next: ./04-ops-manager.sh install"
