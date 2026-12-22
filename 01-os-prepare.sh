#!/bin/bash
# =====================================================================
# 01  Prepare the operating system.            Runbook Step 1
#     Run on ALL 5 SERVERS:   sudo ./01-os-prepare.sh
#     Safe to re-run. The only destructive action (formatting DATA_DEV)
#     asks you to type the device name first and is skipped if /data exists.
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; detect_role
[ "$ROLE" = unknown ] && die "$(this_host) is not listed in kit.env. Fix the FQDNs or the hostname first."
ok "Host $(this_host) is $ROLE"

step "1/8 Build variables ($PROFILE_FILE) and DNS"
write_profile; ok "Wrote $PROFILE_FILE"
for h in "$PROD1_FQDN" "$PROD2_FQDN" "$PROD3_FQDN" "$OM_FQDN" "$OM2_FQDN" "$OM_ALIAS"; do
  getent hosts "$h" >/dev/null && ok "resolves: $h" || die "DNS does not resolve $h"
done
[ -d "$MEDIA_DIR" ] || die "$MEDIA_DIR not found. Extract canara-mongodb-media.tar.gz into /srv first."
(cd "$MEDIA_DIR" && sha256sum -c --quiet SHA256SUMS) && ok "Media checksums verified" || die "Media checksum mismatch in $MEDIA_DIR"

step "2/8 OS packages and time sync (from the bank's RHEL 9 repository)"
dnf install -y initscripts cyrus-sasl cyrus-sasl-gssapi cyrus-sasl-plain krb5-libs \
  libcurl openldap openssl xz-libs chrony nfs-utils xfsprogs tar numactl tuned \
  policycoreutils-python-utils make checkpolicy policycoreutils selinux-policy-devel >/dev/null \
  || die "dnf install failed (check the bank RHEL repository)"
systemctl enable --now chronyd tuned >/dev/null 2>&1
ok "Packages installed; chronyd and tuned running"
chronyc tracking | grep -E 'Reference|System time' | sed 's/^/         /'

step "3/8 /data volume on $DATA_DEV"
if [ "$(findmnt -n -o FSTYPE /data 2>/dev/null)" = xfs ]; then
  ok "/data already mounted as XFS - skipping format"
else
  [ -b "$DATA_DEV" ] || die "$DATA_DEV is not a block device (check DATA_DEV in kit.env with lsblk)"
  lsblk "$DATA_DEV"
  [ -n "$(blkid -o value -s TYPE "$DATA_DEV" 2>/dev/null)" ] && warn "$DATA_DEV already holds a filesystem: it will be ERASED"
  confirm_word "$DATA_DEV" "This ERASES $DATA_DEV and creates /data (XFS)."
  mkfs.xfs -f "$DATA_DEV" >/dev/null && mkdir -p /data
  UUID=$(blkid -s UUID -o value "$DATA_DEV")
  grep -qE '[[:space:]]/data[[:space:]]' /etc/fstab || echo "UUID=$UUID /data xfs defaults,noatime 0 0" >> /etc/fstab
  systemctl daemon-reload && mount /data
  [ "$(findmnt -n -o FSTYPE /data)" = xfs ] && ok "/data mounted (XFS)" || die "/data is not XFS"
fi

step "4/8 Transparent Huge Pages (MongoDB 8.0 setting)"
cat > /etc/systemd/system/enable-transparent-huge-pages.service <<'EOF'
[Unit]
Description=Enable Transparent Huge Pages for MongoDB 8.0
DefaultDependencies=no
After=sysinit.target local-fs.target
Before=mongodb-mms-automation-agent.service mongodb-mms.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo always > /sys/kernel/mm/transparent_hugepage/enabled && echo defer+madvise > /sys/kernel/mm/transparent_hugepage/defrag && echo 0 > /sys/kernel/mm/transparent_hugepage/khugepaged/max_ptes_none && echo 1 > /proc/sys/vm/overcommit_memory'

[Install]
WantedBy=basic.target
EOF
systemctl daemon-reload && systemctl enable enable-transparent-huge-pages >/dev/null 2>&1 && systemctl restart enable-transparent-huge-pages
ok "THP service enabled"

step "5/8 Kernel profile, limits and readahead"
BASE=$(tuned-adm active | awk -F': ' '{print $2}'); [ -z "$BASE" ] || [ "$BASE" = mongodb ] && BASE=throughput-performance
mkdir -p /etc/tuned/mongodb
cat > /etc/tuned/mongodb/tuned.conf <<EOF
[main]
include=${BASE}

[vm]
transparent_hugepages=always

[sysctl]
vm.swappiness=1
vm.zone_reclaim_mode=0
vm.max_map_count=262144
net.core.somaxconn=4096
net.ipv4.tcp_keepalive_time=120
EOF
tuned-adm profile mongodb && ok "tuned profile 'mongodb' (based on $BASE)"
cat > /etc/security/limits.d/99-mongodb.conf <<'EOF'
mongod       soft  nofile  64000
mongod       hard  nofile  64000
mongod       soft  nproc   64000
mongod       hard  nproc   64000
mongodb-mms  soft  nofile  64000
mongodb-mms  hard  nofile  64000
mongodb-mms  soft  nproc   200000
mongodb-mms  hard  nproc   500000
EOF
KDEV=$(basename "$(readlink -f "$DATA_DEV")")
echo "ACTION==\"add|change\", KERNEL==\"$KDEV\", ATTR{bdi/read_ahead_kb}=\"16\"" > /etc/udev/rules.d/60-mongodb-readahead.rules
udevadm control --reload && udevadm trigger
blockdev --setra 32 "$DATA_DEV"
ok "Limits and readahead set"

step "6/8 SELinux ($SELINUX_MODE)"
if [ "$SELINUX_MODE" = enforcing ]; then
  [ "$(getenforce)" = Enforcing ] || warn "SELinux is $(getenforce), not Enforcing"
  if semodule -l | grep -q '^mongodb'; then
    ok "MongoDB SELinux policy already installed"
  else
    rm -rf /tmp/mongodb-selinux && cp -r "$MEDIA_DIR/mongodb-selinux" /tmp/mongodb-selinux
    (cd /tmp/mongodb-selinux && make >/dev/null && make install >/dev/null) || die "SELinux policy build failed"
    ok "MongoDB SELinux policy installed"
  fi
  semanage fcontext -a -t mongod_var_lib_t '/data(/.*)?' 2>/dev/null || semanage fcontext -m -t mongod_var_lib_t '/data(/.*)?'
  restorecon -R /data && ok "/data labelled for MongoDB"
else
  setenforce 0 2>/dev/null || true
  sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
  warn "SELinux set to permissive (bank approval required)"
fi

step "7/8 Host firewall"
if systemctl is-active -q firewalld; then
  case "$ROLE" in
    prod)
      firewall-cmd -q --permanent --add-port=27017/tcp ;;
    om-active|om-passive)
      [ "$ROLE" = om-active ] && PEER_IP=$OM2_IP || PEER_IP=$OM_IP
      firewall-cmd -q --permanent --add-port=8443/tcp
      [ "$ROLE" = om-active ] && firewall-cmd -q --permanent --add-port=8080/tcp   # removed again by 04-ops-manager.sh finish
      for p in 27017 27018 27019 27117 27118 27119; do
        firewall-cmd -q --permanent --add-rich-rule="rule family=ipv4 source address=${PEER_IP} port port=$p protocol=tcp accept"
      done ;;
  esac
  firewall-cmd -q --reload && ok "Open ports: $(firewall-cmd --list-ports)"
else
  warn "firewalld is not running; make sure the network firewall allows the flows in the runbook"
fi

step "8/8 Verification"
check "THP enabled = always"            grep -q '\[always\]' /sys/kernel/mm/transparent_hugepage/enabled
check "THP defrag = defer+madvise"      grep -q '\[defer+madvise\]' /sys/kernel/mm/transparent_hugepage/defrag
check "khugepaged max_ptes_none = 0"    test "$(cat /sys/kernel/mm/transparent_hugepage/khugepaged/max_ptes_none)" = 0
check "vm.overcommit_memory = 1"        test "$(cat /proc/sys/vm/overcommit_memory)" = 1
check "vm.swappiness = 1"               test "$(sysctl -n vm.swappiness)" = 1
check "vm.max_map_count = 262144"       test "$(sysctl -n vm.max_map_count)" = 262144
check "readahead on $DATA_DEV = 32"     test "$(blockdev --getra "$DATA_DEV")" = 32
check "/data is XFS"                    test "$(findmnt -n -o FSTYPE /data)" = xfs
check "chronyd running"                 systemctl is-active -q chronyd
NUMA=$(lscpu | awk -F: '/NUMA node\(s\)/{gsub(/ /,"",$2);print $2}')
[ "${NUMA:-1}" -gt 1 ] && warn "$NUMA NUMA nodes: enable memory interleaving in the BIOS"
[ "$FAILS" -eq 0 ] && ok "Step 1 complete on $(this_host). Next: ./02-tls.sh request" || die "$FAILS check(s) failed - fix and re-run"
