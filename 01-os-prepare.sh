#!/bin/bash
# =====================================================================
# 01  Prepare the operating system (Ubuntu 24.04).   Runbook Step 1
#     Run on ALL 5 SERVERS:   sudo ./01-os-prepare.sh
#     Safe to re-run. The only destructive action (formatting DATA_DEV)
#     asks you to type the device name first and is skipped if /data exists.
# =====================================================================
source "$(dirname "$0")/lib/common.sh"
need_root; load_env; start_log; detect_role
[ "$ROLE" = unknown ] && die "$(this_host) is not listed in kit.env. Fix the FQDNs or the hostname first."
ok "Host $(this_host) is $ROLE"
# shellcheck disable=SC1091
. /etc/os-release
[ "${ID:-}" = ubuntu ] || die "This kit is for Ubuntu 24.04; this host runs ${PRETTY_NAME:-an unknown OS}"
[ "${VERSION_ID:-}" = 24.04 ] && ok "OS: $PRETTY_NAME" || warn "Written for Ubuntu 24.04; this host runs $PRETTY_NAME"

step "1/8 Build variables ($PROFILE_FILE) and DNS"
write_profile; ok "Wrote $PROFILE_FILE"
for h in "$PROD1_FQDN" "$PROD2_FQDN" "$PROD3_FQDN" "$OM_FQDN" "$OM2_FQDN" "$OM_ALIAS"; do
  getent hosts "$h" >/dev/null && ok "resolves: $h" || die "DNS does not resolve $h"
done
[ -d "$MEDIA_DIR" ] || die "$MEDIA_DIR not found. Extract canara-mongodb-media.tar.gz into /srv first."
(cd "$MEDIA_DIR" && sha256sum -c --quiet SHA256SUMS) && ok "Media checksums verified" || die "Media checksum mismatch in $MEDIA_DIR"

step "2/8 OS packages and time sync (from the bank's Ubuntu 24.04 apt mirror)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null || die "apt-get update failed (check the bank Ubuntu 24.04 mirror)"
# First line: the libraries MongoDB Enterprise needs on Ubuntu 24.04 (MongoDB install guide)
apt-get install -y -q libcurl4 libgssapi-krb5-2 libldap2 libwrap0 libsasl2-2 libsasl2-modules \
  libsasl2-modules-gssapi-mit snmp openssl liblzma5 \
  chrony nfs-common xfsprogs numactl cron curl tar ufw >/dev/null \
  || die "apt-get install failed (check the bank Ubuntu 24.04 mirror)"
systemctl enable --now chrony >/dev/null 2>&1
ok "Packages installed; chrony running (it replaces systemd-timesyncd)"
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

step "5/8 Kernel settings, limits and readahead"
cat > /etc/sysctl.d/90-mongodb.conf <<'EOF'
# Written by the Canara Bank MongoDB kit
vm.swappiness=1
vm.zone_reclaim_mode=0
vm.max_map_count=1048576
net.core.somaxconn=4096
net.ipv4.tcp_keepalive_time=120
EOF
sysctl --system >/dev/null && ok "Kernel settings applied (/etc/sysctl.d/90-mongodb.conf)"
cat > /etc/security/limits.d/99-mongodb.conf <<'EOF'
mongodb      soft  nofile  64000
mongodb      hard  nofile  64000
mongodb      soft  nproc   64000
mongodb      hard  nproc   64000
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

step "6/8 AppArmor (Ubuntu's equivalent of SELinux)"
if command -v aa-status >/dev/null && aa-status --enabled 2>/dev/null; then
  if aa-status 2>/dev/null | grep -qi mongo; then
    warn "An AppArmor profile mentions mongo - review it; MongoDB needs no AppArmor profile"
  else
    ok "AppArmor active with no MongoDB profile (none is needed)"
  fi
else
  ok "AppArmor not active - nothing to do"
fi

step "7/8 Host firewall (ufw)"
if [ "${USE_UFW:-yes}" = yes ]; then
  ufw allow 22/tcp >/dev/null                       # keep SSH open before ufw is switched on
  case "$ROLE" in
    prod)
      ufw allow 27017/tcp >/dev/null ;;
    om-active|om-passive)
      [ "$ROLE" = om-active ] && PEER_IP=$OM2_IP || PEER_IP=$OM_IP
      ufw allow 8443/tcp >/dev/null
      [ "$ROLE" = om-active ] && ufw allow 8080/tcp >/dev/null   # removed again by 04-ops-manager.sh finish
      ufw allow proto tcp from "$PEER_IP" to any port 27017:27019 >/dev/null
      ufw allow proto tcp from "$PEER_IP" to any port 27117:27119 >/dev/null ;;
  esac
  ufw --force enable >/dev/null && ok "ufw active with these rules:"
  ufw status | sed 's/^/         /'
else
  warn "USE_UFW=no: make sure the bank's host firewall allows the flows in the runbook"
fi

step "8/8 Verification"
check "THP enabled = always"            grep -q '\[always\]' /sys/kernel/mm/transparent_hugepage/enabled
check "THP defrag = defer+madvise"      grep -q '\[defer+madvise\]' /sys/kernel/mm/transparent_hugepage/defrag
check "khugepaged max_ptes_none = 0"    test "$(cat /sys/kernel/mm/transparent_hugepage/khugepaged/max_ptes_none)" = 0
check "vm.overcommit_memory = 1"        test "$(cat /proc/sys/vm/overcommit_memory)" = 1
check "vm.swappiness = 1"               test "$(sysctl -n vm.swappiness)" = 1
check "vm.max_map_count = 1048576"      test "$(sysctl -n vm.max_map_count)" = 1048576
check "readahead on $DATA_DEV = 32"     test "$(blockdev --getra "$DATA_DEV")" = 32
check "/data is XFS"                    test "$(findmnt -n -o FSTYPE /data)" = xfs
check "chrony running"                  systemctl is-active -q chrony
NUMA=$(lscpu | awk -F: '/NUMA node\(s\)/{gsub(/ /,"",$2);print $2}')
[ "${NUMA:-1}" -gt 1 ] && warn "$NUMA NUMA nodes: enable memory interleaving in the BIOS"
[ "$FAILS" -eq 0 ] && ok "Step 1 complete on $(this_host). Next: ./02-tls.sh request" || die "$FAILS check(s) failed - fix and re-run"
