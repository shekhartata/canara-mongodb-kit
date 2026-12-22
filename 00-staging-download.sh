#!/bin/bash
# =====================================================================
# 00  Download every file the installation needs (Ubuntu 24.04 builds).
#     Run on the INTERNET-CONNECTED STAGING MACHINE (not on the servers).
#     Needs: bash, curl, sha256sum.  No root needed.
#     Output: canara-mongodb-media.tar.gz  (copy it to every server)
# =====================================================================
set -euo pipefail
cd "$(dirname "$0")"
OM_VERSION=8.0.27
# Ops Manager DEB: the exact file name is shown on the download page
# (https://www.mongodb.com/try/download/ops-manager -> 8.0.27, "Ubuntu 22.04, 24.04", DEB x86_64).
# The script tries these names; if none works, download the DEB from the page into
# ./mongodb-media and run this script again (it keeps a DEB that is already there).
OM_DEB_URLS=(
  "https://downloads.mongodb.com/on-prem-mms/deb/mongodb-mms-8.0.27.500.20260925T1753Z.amd64.deb"
  "https://downloads.mongodb.com/on-prem-mms/deb/mongodb-mms_8.0.27.500.20260925T1753Z_x86_64.deb"
  "https://downloads.mongodb.com/on-prem-mms/deb/mongodb-mms-8.0.27.500.20260925T1753Z.x86_64.deb"
)
TOOLS_URL="https://fastdl.mongodb.org/tools/db/mongodb-database-tools-ubuntu2404-x86_64-100.17.0.tgz"
MONGOSH_URL="https://downloads.mongodb.com/compass/mongodb-mongosh_2.14.0_amd64.deb"
MANIFEST_URL="https://opsmanager.mongodb.com/static/version_manifest/8.0.json"

OUT=mongodb-media
mkdir -p "$OUT" && cd "$OUT"
echo "==> 1/5 Version manifest"
curl -fsSLO "$MANIFEST_URL"

echo "==> 2/5 Newest MongoDB Enterprise 8.0 for Ubuntu 24.04 listed in the manifest"
MDB_PATH=$(grep -oE '/linux/mongodb-linux-x86_64-enterprise-ubuntu2404-8\.0\.[0-9]+\.tgz' 8.0.json \
  | sed -E 's/.*-(8\.0\.[0-9]+)\.tgz$/\1 &/' | sort -V | tail -n 1 | cut -d' ' -f2)
[ -n "$MDB_PATH" ] || { echo "Could not find an Ubuntu 24.04 build of 8.0 in the manifest"; exit 1; }
echo "    Selected: $MDB_PATH"
curl -fSLO "https://downloads.mongodb.com${MDB_PATH}"
curl -fSLO "https://downloads.mongodb.com${MDB_PATH}.sha256"
F=$(basename "$MDB_PATH")
[ "$(sha256sum "$F" | cut -d' ' -f1)" = "$(cut -d' ' -f1 "$F.sha256")" ] || { echo "Checksum mismatch for $F"; exit 1; }
echo "    Checksum OK"

echo "==> 3/5 Ops Manager ${OM_VERSION} DEB"
if ls mongodb-mms*"${OM_VERSION}"*.deb >/dev/null 2>&1; then
  echo "    Already present: $(ls mongodb-mms*"${OM_VERSION}"*.deb)"
else
  GOT=""
  for u in "${OM_DEB_URLS[@]}"; do
    if curl -fsSLO "$u"; then GOT=$(basename "$u"); break; fi
  done
  if [ -z "$GOT" ]; then
    echo "    Could not download the Ops Manager DEB automatically."
    echo "    Open https://www.mongodb.com/try/download/ops-manager, choose ${OM_VERSION},"
    echo "    Platform 'Ubuntu 22.04, 24.04', Package 'DEB' (x86_64), save it into $(pwd),"
    echo "    note the SHA-256 shown on the page, and run this script again."
    exit 1
  fi
  echo "    Downloaded: $GOT"
fi

echo "==> 4/5 Database Tools 100.17.0 (Ubuntu 24.04)"
curl -fSLO "$TOOLS_URL"
echo "==> 5/5 mongosh 2.14.0 (DEB)"
curl -fSLO "$MONGOSH_URL"

sha256sum ./*.deb ./*.tgz 8.0.json > SHA256SUMS
cat SHA256SUMS
cd ..
tar -czf canara-mongodb-media.tar.gz "$OUT"
echo
echo "Done. Compare the mongodb-mms line above with the SHA-256 on the download page."
echo "Transfer canara-mongodb-media.tar.gz and the kit folder to every server, then on each server:"
echo "  sudo tar -xzf canara-mongodb-media.tar.gz -C /srv && cd /srv/mongodb-media && sha256sum -c SHA256SUMS"
