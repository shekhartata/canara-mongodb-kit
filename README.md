# Canara Bank MongoDB installation kit — Ubuntu 24.04 (VM / bare metal, air-gapped)

This kit runs the **3-Node Production runbook (Ubuntu 24.04 edition)** as scripts. Each script does one runbook step,
checks that it is on the right server, verifies its own result, and tells you what to run next.
Ops Manager UI steps (wizard, backup settings, creating `rs-prod`) are printed with the exact values,
and the script waits for you, then verifies the outcome.

Same architecture, steps and order as the RHEL 9 kit; only the operating-system parts differ (see the end of this file).

The runbook itself (Ubuntu 24.04 edition, commands formatted for copy-paste) is in `docs/`.

## The 5 servers

| Role | Example | kit.env variable |
| --- | --- | --- |
| rs-prod member 1, Bangalore (priority 2) | mdb-prod-blr-01 | `PROD1_FQDN` |
| rs-prod member 2, Bangalore (priority 1) | mdb-prod-blr-02 | `PROD2_FQDN` |
| rs-prod member 3, Mumbai (priority 0.5) | mdb-prod-mum-01 | `PROD3_FQDN` |
| Active Ops Manager host, Bangalore | om-blr-01 | `OM_FQDN` |
| Passive Ops Manager host, Mumbai | om-mum-01 | `OM2_FQDN` |

## Before you start

1. On the internet-connected staging machine: `./00-staging-download.sh` -> `canara-mongodb-media.tar.gz`.
   If it cannot fetch the Ops Manager DEB by itself, it tells you to download it from the Ops Manager download page
   (8.0.27, "Ubuntu 22.04, 24.04", DEB) into `mongodb-media/` and run it again.
2. Copy the **kit folder** and **canara-mongodb-media.tar.gz** to every server (through the approved transfer route).
3. On every server: `sudo tar -xzf canara-mongodb-media.tar.gz -C /srv` (creates `/srv/mongodb-media`).
4. Edit **kit.env** once and use the same file everywhere. Normally you change only the server names (FQDNs)
   and the two Ops Manager IPs; also check `DATA_DEV`, the NAS exports and SMTP.
5. Prerequisites from the runbook are done: Ubuntu 24.04 LTS on all 5 servers, DNS (forward and reverse, plus the alias),
   firewall flows, an empty data disk on every server, NAS share(s), and the bank's Ubuntu 24.04 apt mirror
   (main and universe) reachable.

Run every script as root from the kit folder: `cd <kit> && sudo ./<script>`.
Every run writes a log to `/var/log/canara-mongodb-kit/`.

## Run order

| # | Run on | Command | What it does | Done when the script prints |
| --- | --- | --- | --- | --- |
| 1 | All 5 servers | `sudo ./01-os-prepare.sh` | Packages (apt), `/data` (XFS, asks before erasing), THP, kernel settings, limits, AppArmor check, host firewall (ufw) | `Step 1 complete` |
| 2 | All 5 servers | `sudo ./02-tls.sh request` | Key + CSR in `/etc/mongodb/certs` for the bank PKI team | `Send ... .csr to the bank PKI team` |
| 3 | All 5 servers | `sudo ./02-tls.sh install` | After `<fqdn>.crt` and `ca.pem` are copied in: verifies and builds `server.pem` | `server.pem -> ...` |
| 4 | Active OM host | `sudo ./03-backing-dbs.sh` | AppDB (27017-27019) and oplog store (27117-27119), TLS, users (asks 4 new passwords) | `Steps 2 and 3 complete` |
| 5 | Active OM host | `sudo ./04-ops-manager.sh install` | Ops Manager DEB, AppDB connection, local mode, starts on 8080, prints wizard values | wizard values |
| 6 | Browser | First-run wizard | Values printed by step 5 | wizard finished |
| 7 | Active OM host | `sudo ./04-ops-manager.sh finish` | HTTPS 8443, health check, closes 8080, prints manifest/project/agent-key steps | `Ops Manager healthy on 8443` |
| 8 | Browser | Manifest, org, project, agent key | Printed by step 7; note the Project ID and agent key | |
| 9 | Active OM host | `sudo ./05-backup-store.sh setup` | NAS mount, nightly AppDB dump (runs one now), prints Admin -> Backup values | `AppDB dump written` |
| 10 | Browser | Admin -> Backup | Values printed by step 9 | |
| 11 | Active OM host | `sudo ./05-backup-store.sh restart` | Restart so the oplog store is read | `Ops Manager healthy` |
| 12 | Each prod server | `sudo ./06-agent.sh` | Agent DEB from Ops Manager, config, start (asks Project ID + agent key) | `Agent running` |
| 13 | Any prod server | `sudo ./07-rs-prod.sh` | Guides security settings + rs-prod creation in the UI, then verifies primary, priorities, THP, oplog hours | `Step 7 complete` |
| 14 | Active OM host | `sudo ./08-restore-test.sh` | Guides backup start, downloads a snapshot, opens it on localhost:27217, removes it | `Snapshot opened` |
| 15 | Active OM host | `sudo ./09-passive-om.sh export` | Bundles keyfiles, conf and gen.key for Mumbai | `Created /root/passive-om-bundle.tar` |
| 16 | Passive OM host | `sudo ./09-passive-om.sh build /root/passive-om-bundle.tar` | 1 AppDB + 1 oplog process, Ops Manager installed and stopped, NAS mount point | `Next: ... add-copies` |
| 17 | Active OM host | `sudo ./09-passive-om.sh add-copies` | Adds the Mumbai copies as non-voting members, waits for initial sync | `Step 9 complete` |
| 18 | Active OM host | `sudo ./10-validate.sh` | PASS/FAIL checks + manual test list for sign-off | `All automated checks passed` |

Delete `/root/passive-om-bundle.tar` and every copy of it after step 16.

## DR scripts (`dr/`)

| Situation | Run on | Command |
| --- | --- | --- |
| See rs-prod state, votes, priorities, lag | Any server | `sudo dr/status.sh` |
| Planned DR drill (rows 1-6, nothing forced) | Any prod server | `sudo dr/drill-guide.sh` |
| Bangalore lost / long drill: start Ops Manager in Mumbai | Passive OM host | `sudo dr/om-switchover.sh` |
| Fail Ops Manager back to Bangalore | Passive, active, passive, active | `sudo dr/om-failback.sh stop-passive / reset-active / resync / start-active` |
| **Real disaster only**: Mumbai member becomes primary | Mumbai prod server | `sudo dr/force-mumbai-primary.sh` |

`force-mumbai-primary.sh` refuses to run if it can still reach a Bangalore member (two primaries would be possible)
and asks you to type `DISASTER-DECLARED`.

## Good to know

- **Safe to re-run.** Scripts skip work that is already done (existing `/data`, keyfiles, replica sets, users, packages).
- **Passwords** are typed when asked, never stored in the kit. New passwords must be 20+ letters and digits.
  The only password written to disk is the AppDB dump password (`/etc/mongodb/appdb-dump.yaml`, root only, as in the runbook).
- **Wrong server?** Each script checks the host role from kit.env and stops. `FORCE_ROLE=<role>` overrides it (rarely needed).
- **Host firewall:** `USE_UFW=yes` opens the ports with `ufw` (SSH 22 is allowed first). Set `USE_UFW=no` if the bank
  manages host firewalls with its own tool, and open the same ports there.
- The runbook remains the reference for architecture, sizing, network flows and the reasoning behind each step.

## What differs from the RHEL 9 kit

| Area | RHEL 9 kit | This kit (Ubuntu 24.04) |
| --- | --- | --- |
| Packages | `dnf` / `rpm`, bank RHEL repository | `apt-get` / `dpkg`, bank Ubuntu 24.04 apt mirror |
| Downloads | `rhel9` builds, RPMs | `ubuntu2404` builds, DEBs (Ops Manager, agent, `mongosh`) |
| MongoDB service account | `mongod` | `mongodb` (the name the MongoDB Agent uses on Ubuntu) |
| Mandatory access control | SELinux + MongoDB policy | AppArmor at its defaults (MongoDB needs no profile) |
| Kernel settings | `tuned` profile | `/etc/sysctl.d/90-mongodb.conf` |
| Host firewall | `firewalld` | `ufw` (or the bank's own tool with `USE_UFW=no`) |
| Time sync | `chronyd` | `chrony` (replaces `systemd-timesyncd`) |
| Ops Manager service | `service mongodb-mms ...` | `systemctl ... mongodb-mms` |
