#!/bin/bash
# =====================================================================
# 00  Download every file the installation needs.
#     Run on the INTERNET-CONNECTED STAGING MACHINE (not on the servers).
#     Needs: bash, curl, sha256sum, unzip or git.  No root needed.
#     Output: canara-mongodb-media.tar.gz  (copy it to every server)
# =====================================================================
set -euo pipefail
cd "$(dirname "$0")"
OM_RPM_URL="https://downloads.mongodb.com/on-prem-mms/rpm/mongodb-mms-8.0.27.500.20260925T1753Z.x86_64.rpm"
TOOLS_URL="https://fastdl.mongodb.org/tools/db/mongodb-database-tools-rhel93-x86_64-100.17.0.tgz"
MONGOSH_URL="https://downloads.mongodb.com/compass/mongodb-mongosh-2.14.0.x86_64.rpm"
MANIFEST_URL="https://opsmanager.mongodb.com/static/version_manifest/8.0.json"
SELINUX_ZIP_URL="https://github.com/mongodb/mongodb-selinux/archive/refs/heads/master.zip"

OUT=mongodb-media
mkdir -p "$OUT" && cd "$OUT"
echo "==> 1/6 Version manifest"
curl -fsSLO "$MANIFEST_URL"

echo "==> 2/6 Newest MongoDB Enterprise 8.0 for RHEL 9 listed in the manifest"
MDB_PATH=$(grep -oE '/linux/mongodb-linux-x86_64-enterprise-rhel9[0-9]*-8\.0\.[0-9]+\.tgz' 8.0.json \
  | sed -E 's/.*-(8\.0\.[0-9]+)\.tgz$/\1 &/' | sort -V | tail -n 1 | cut -d' ' -f2)
[ -n "$MDB_PATH" ] || { echo "Could not find a RHEL 9 build of 8.0 in the manifest"; exit 1; }
echo "    Selected: $MDB_PATH"
curl -fSLO "https://downloads.mongodb.com${MDB_PATH}"
curl -fSLO "https://downloads.mongodb.com${MDB_PATH}.sha256"
F=$(basename "$MDB_PATH")
[ "$(sha256sum "$F" | cut -d' ' -f1)" = "$(cut -d' ' -f1 "$F.sha256")" ] || { echo "Checksum mismatch for $F"; exit 1; }
echo "    Checksum OK"

echo "==> 3/6 Ops Manager 8.0.27 RPM"
curl -fSLO "$OM_RPM_URL"
echo "==> 4/6 Database Tools 100.17.0"
curl -fSLO "$TOOLS_URL"
echo "==> 5/6 mongosh 2.14.0"
curl -fSLO "$MONGOSH_URL"

echo "==> 6/6 MongoDB SELinux policy"
rm -rf mongodb-selinux
if command -v git >/dev/null && git clone -q https://github.com/mongodb/mongodb-selinux.git; then
  rm -rf mongodb-selinux/.git
else
  curl -fSL -o mongodb-selinux.zip "$SELINUX_ZIP_URL" && unzip -q mongodb-selinux.zip && mv mongodb-selinux-master mongodb-selinux && rm -f mongodb-selinux.zip
fi

sha256sum ./*.rpm ./*.tgz 8.0.json > SHA256SUMS
cat SHA256SUMS
cd ..
tar -czf canara-mongodb-media.tar.gz "$OUT"
echo
echo "Done. Transfer canara-mongodb-media.tar.gz and the kit folder to every server, then on each server:"
echo "  sudo tar -xzf canara-mongodb-media.tar.gz -C /srv && cd /srv/mongodb-media && sha256sum -c SHA256SUMS"
