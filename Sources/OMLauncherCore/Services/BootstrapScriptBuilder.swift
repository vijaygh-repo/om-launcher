import Foundation

public enum BootstrapScriptBuilder {
    /// Builds an idempotent Amazon Linux 2023 provisioning script that installs a 3-node colocated
    /// MongoDB AppDB Replica Set and the selected Ops Manager RPM, leaving Ops Manager ready at the
    /// Web First-Time Registration wizard.
    public static func buildScript(
        omRelease: OMRelease,
        appDBSeries: String,
        appDBEdition: AppDBEdition,
        centralURL: String,
        instanceMemoryGiB: Int
    ) -> String {
        let memoryPlan = AppDBMemoryPlan.calculate(instanceMemoryGiB: instanceMemoryGiB, memberCount: 3)
        let wtCacheStr = String(format: "%.1f", memoryPlan.perNodeWiredTigerCacheGB)
        let repoBaseURL = appDBEdition.yumBaseURL(series: appDBSeries)
        let gpgKeyURL = appDBEdition.gpgKeyURL(series: appDBSeries)
        let packagePrefix = appDBEdition.rawValue
        let escapedRPM = shellSingleQuote(omRelease.rpmURL.absoluteString)
        let escapedCentralURL = shellSingleQuote(centralURL)

        return """
        #!/usr/bin/env bash
        set -euo pipefail

        echo "[OM-STAGE 3/8] Preparing Amazon Linux 2023, kernel tuning & XFS storage..."

        # Expand root partition if underlying EBS volume was sized > AMI default (e.g. 100 GiB+)
        ROOT_SRC=$(findmnt -n -o SOURCE / || true)
        if [[ "$ROOT_SRC" =~ ^/dev/nvme[0-9]+n[0-9]+p[0-9]+$ ]]; then
            DISK_DEV="${ROOT_SRC%p*}"
            PART_NUM="${ROOT_SRC##*p}"
            sudo growpart "$DISK_DEV" "$PART_NUM" >/dev/null 2>&1 || true
            sudo xfs_growfs -d / >/dev/null 2>&1 || true
        elif [[ "$ROOT_SRC" =~ ^/dev/xvd[a-z][0-9]+$ ]]; then
            DISK_DEV="${ROOT_SRC%[0-9]*}"
            PART_NUM="${ROOT_SRC#$DISK_DEV}"
            sudo growpart "$DISK_DEV" "$PART_NUM" >/dev/null 2>&1 || true
            sudo xfs_growfs -d / >/dev/null 2>&1 || true
        fi

        # Ensure /etc/init.d exists and curl-minimal is available (AL2023 ships curl-minimal, which conflicts with 'curl')
        sudo mkdir -p /etc/init.d /etc/rc.d/init.d
        if ! command -v curl >/dev/null 2>&1; then
            sudo dnf install -y -q curl-minimal
        fi

        # Parallel Speedup: Immediately start background pre-fetching the ~2.0 GB Ops Manager RPM onto /var/tmp
        # (XFS EBS disk, never RAM-backed /tmp) while OS packages & 3-node AppDB install and elect PRIMARY.
        OM_RPM_URL=\(escapedRPM)
        RPM_FILE="/var/tmp/mongodb-mms-\(omRelease.semanticVersion).rpm"
        RPM_PART="${RPM_FILE}.part"
        RPM_DL_PID=""
        cleanup_bg_prefetch() {
            if [[ -n "${RPM_DL_PID:-}" ]]; then
                kill "$RPM_DL_PID" >/dev/null 2>&1 || true
            fi
        }
        trap cleanup_bg_prefetch EXIT

        INSTALLED_VER=$(rpm -q --qf '%{VERSION}' mongodb-mms 2>/dev/null || echo "none")
        if [[ "$INSTALLED_VER" != "\(omRelease.fullBuildString)" && ! -s "$RPM_FILE" ]]; then
            sudo rm -f /var/tmp/mongodb-mms-*.rpm /var/tmp/mongodb-mms-*.rpm.part
            echo "Starting parallel background pre-fetch of Ops Manager \(omRelease.semanticVersion) RPM (~2.0 GB) to /var/tmp..."
            (
                curl -fsSL --retry 3 --retry-delay 3 -o "$RPM_PART" "$OM_RPM_URL" \\
                    && mv -f "$RPM_PART" "$RPM_FILE"
            ) &
            RPM_DL_PID=$!
        fi

        # Configure MongoDB yum repository up front so a single parallelized dnf transaction installs OS + MongoDB packages
        sudo tee /etc/yum.repos.d/mongodb-\(appDBSeries).repo >/dev/null <<'EOF'
        [mongodb-appdb-\(appDBSeries)]
        name=MongoDB Repository (\(appDBEdition.rawValue) \(appDBSeries))
        baseurl=\(repoBaseURL)
        gpgcheck=1
        enabled=1
        gpgkey=\(gpgKeyURL)
        EOF

        STAGE3_PKGS=(
            procps-ng shadow-utils util-linux iproute ncurses
            tar gzip xz openssl tzdata python3 findutils hostname
            fontconfig freetype libxcrypt-compat
            cyrus-sasl cyrus-sasl-gssapi cyrus-sasl-plain
            krb5-libs net-snmp-libs openldap openldap-compat
        )
        DNF_OPTS=(--setopt=install_weak_deps=False --setopt=max_parallel_downloads=10)

        for dnf_try in 1 2 3; do
            if sudo dnf install -y -q "${DNF_OPTS[@]}" "${STAGE3_PKGS[@]}" \(packagePrefix)-server mongodb-mongosh-shared-openssl3 2>/dev/null \\
                || sudo dnf install -y -q "${DNF_OPTS[@]}" "${STAGE3_PKGS[@]}" \(packagePrefix)-server mongodb-mongosh; then
                break
            fi
            if [[ "$dnf_try" -eq 3 ]]; then
                echo "ERROR: Failed to install Amazon Linux 2023 OS and MongoDB \(appDBSeries) packages." >&2
                exit 1
            fi
            sleep 4
        done

        # OS & kernel tuning recommended for MongoDB AppDB + Ops Manager
        echo "vm.max_map_count=128000" | sudo tee /etc/sysctl.d/99-mongodb-om.conf >/dev/null
        echo "vm.swappiness=1" | sudo tee -a /etc/sysctl.d/99-mongodb-om.conf >/dev/null
        sudo sysctl --system >/dev/null 2>&1 || true

        sudo tee /etc/security/limits.d/99-mongodb-om.conf >/dev/null <<'EOF'
        * soft nofile 64000
        * hard nofile 64000
        * soft nproc 64000
        * hard nproc 64000
        mongod soft nofile 64000
        mongod hard nofile 64000
        mongod soft nproc 64000
        mongod hard nproc 64000
        mongodb-mms soft nofile 64000
        mongodb-mms hard nofile 64000
        mongodb-mms soft nproc 64000
        mongodb-mms hard nproc 64000
        EOF

        sudo tee /etc/systemd/system/disable-thp.service >/dev/null <<'EOF'
        [Unit]
        Description=Disable Transparent Huge Pages (THP)
        DefaultDependencies=no
        After=sysinit.target local-fs.target
        Before=om-appdb@1.service om-appdb@2.service om-appdb@3.service mongodb-mms.service

        [Service]
        Type=oneshot
        ExecStart=/bin/sh -c 'if [ -f /sys/kernel/mm/transparent_hugepage/enabled ]; then echo never > /sys/kernel/mm/transparent_hugepage/enabled; fi; if [ -f /sys/kernel/mm/transparent_hugepage/defrag ]; then echo never > /sys/kernel/mm/transparent_hugepage/defrag; fi'

        [Install]
        WantedBy=basic.target
        EOF
        sudo systemctl daemon-reload
        sudo systemctl enable --now disable-thp.service >/dev/null 2>&1 || true

        echo "[OM-STAGE 4/8] Installing MongoDB \(appDBSeries) & configuring 3-node colocated AppDB RS..."

        # Stop default standalone mongod if enabled by package
        sudo systemctl disable --now mongod >/dev/null 2>&1 || true

        sudo mkdir -p /etc/om-appdb /var/log/om-appdb /run/om-appdb
        for idx in 1 2 3; do
            PORT=$((27016 + idx))
            sudo mkdir -p "/var/lib/om-appdb/rs${idx}"
            sudo chown -R mongod:mongod "/var/lib/om-appdb/rs${idx}" /var/log/om-appdb /run/om-appdb
            sudo tee "/etc/om-appdb/mongod-${idx}.conf" >/dev/null <<EOF
        storage:
          dbPath: /var/lib/om-appdb/rs${idx}
          wiredTiger:
            engineConfig:
              cacheSizeGB: \(wtCacheStr)
        systemLog:
          destination: file
          logAppend: true
          path: /var/log/om-appdb/mongod-${idx}.log
        net:
          port: ${PORT}
          bindIp: 127.0.0.1
        processManagement:
          timeZoneInfo: /usr/share/zoneinfo
        replication:
          replSetName: appdb
        EOF
        done

        sudo tee /etc/systemd/system/om-appdb@.service >/dev/null <<'EOF'
        [Unit]
        Description=Colocated Ops Manager AppDB Replica Set Member %i
        After=network-online.target disable-thp.service
        Wants=network-online.target

        [Service]
        User=mongod
        Group=mongod
        ExecStart=/usr/bin/mongod --config /etc/om-appdb/mongod-%i.conf
        Restart=on-failure
        RestartSec=5
        LimitNOFILE=64000
        LimitNPROC=64000
        LimitFSIZE=infinity
        LimitCPU=infinity
        LimitAS=infinity
        TasksMax=infinity

        [Install]
        WantedBy=multi-user.target
        EOF

        sudo systemctl daemon-reload
        sudo systemctl enable --now om-appdb@1.service om-appdb@2.service om-appdb@3.service

        # Wait for all 3 mongod listeners with fast 1s polling
        for port in 27017 27018 27019; do
            NODE_UP=0
            for attempt in $(seq 1 45); do
                if mongosh --quiet --host 127.0.0.1 --port "$port" --eval "db.runCommand({ ping: 1 }).ok" >/dev/null 2>&1; then
                    NODE_UP=1
                    break
                fi
                sleep 1
            done
            if [[ "$NODE_UP" -ne 1 ]]; then
                echo "ERROR: AppDB mongod on port ${port} failed to start." >&2
                sudo tail -n 40 /var/log/om-appdb/mongod-*.log >&2 || true
                exit 1
            fi
        done

        # Idempotently initiate the 3-node AppDB replica set with fast election timeout
        mongosh --quiet --host 127.0.0.1 --port 27017 --eval '
        try {
          const st = rs.status();
          if (st.ok === 1) { print("AppDB replica set already initialized."); }
        } catch (e) {
          rs.initiate({
            _id: "appdb",
            settings: { electionTimeoutMillis: 5000 },
            members: [
              { _id: 0, host: "127.0.0.1:27017", priority: 2 },
              { _id: 1, host: "127.0.0.1:27018", priority: 1 },
              { _id: 2, host: "127.0.0.1:27019", priority: 1 }
            ]
          });
        }
        '

        # Wait until a writable PRIMARY is elected (fast 1s polling)
        PRIMARY_READY=0
        for attempt in $(seq 1 60); do
            IS_PRIM=$(mongosh --quiet "mongodb://127.0.0.1:27017,127.0.0.1:27018,127.0.0.1:27019/?replicaSet=appdb" --eval "db.hello().isWritablePrimary" 2>/dev/null || echo "false")
            if [[ "$IS_PRIM" == *"true"* ]]; then
                PRIMARY_READY=1
                break
            fi
            sleep 1
        done
        if [[ "$PRIMARY_READY" -ne 1 ]]; then
            echo "ERROR: AppDB replica set did not elect a writable PRIMARY in time." >&2
            exit 1
        fi

        echo "[OM-STAGE 5/8] Downloading & installing Ops Manager \(omRelease.semanticVersion) RPM..."

        if [[ "$INSTALLED_VER" != "\(omRelease.fullBuildString)" ]]; then
            if [[ -n "${RPM_DL_PID:-}" ]]; then
                while kill -0 "$RPM_DL_PID" >/dev/null 2>&1; do
                    CUR_MB=$(du -m "$RPM_PART" 2>/dev/null | awk '{print $1}' || true)
                    echo "[OM-STATUS] Pre-fetching Ops Manager RPM in background: ${CUR_MB:-0} MB / ~1965 MB written to /var/tmp..."
                    sleep 4
                done
                wait "$RPM_DL_PID" || true
                RPM_DL_PID=""
            fi
            if [[ ! -s "$RPM_FILE" ]]; then
                rm -f "$RPM_PART"
                echo "[OM-STATUS] Downloading Ops Manager \(omRelease.semanticVersion) RPM (~2.0 GB) to /var/tmp..."
                curl -fsSL --retry 3 --retry-delay 5 -o "$RPM_FILE" "$OM_RPM_URL"
            else
                echo "Parallel pre-fetch of Ops Manager \(omRelease.semanticVersion) RPM complete."
            fi
            if [[ "$INSTALLED_VER" == "none" ]]; then
                sudo rm -f /etc/init.d/mongodb-mms /etc/init.d/mongodb-mms-backup-daemon
            fi
            echo "[OM-STATUS] Unpacking ~2.0 GB Ops Manager \(omRelease.semanticVersion) RPM & bundled Adoptium JDK..."
            sudo rpm -Uvh --replacepkgs "$RPM_FILE"
            rm -f "$RPM_FILE" "$RPM_PART"
        else
            echo "Ops Manager \(omRelease.fullBuildString) is already installed."
        fi

        if [[ ! -f /usr/lib/systemd/system/mongodb-mms.service && -f /opt/mongodb/mms/conf/mms.systemd ]]; then
            sudo cp /opt/mongodb/mms/conf/mms.systemd /usr/lib/systemd/system/mongodb-mms.service
        fi

        echo "[OM-STAGE 6/8] Configuring conf-mms.properties & launching mongodb-mms..."

        sudo mkdir -p /etc/mongodb-mms
        if [[ ! -s /etc/mongodb-mms/gen.key ]]; then
            sudo rm -f /etc/mongodb-mms/gen.key
            if [[ -x /opt/mongodb/mms/bin/mms-gen-key ]]; then
                sudo /opt/mongodb/mms/bin/mms-gen-key -u mongodb-mms -f /etc/mongodb-mms/gen.key
            else
                sudo openssl rand 24 | sudo tee /etc/mongodb-mms/gen.key >/dev/null
            fi
        fi
        sudo chown mongodb-mms:mongodb-mms /etc/mongodb-mms/gen.key
        sudo chmod 0600 /etc/mongodb-mms/gen.key

        # Configure Ops Manager JVM heap size (MMS_HEAP_SIZE in OM 8/9 + literal -Xmx/-Xms + Backup Daemon cap)
        MMS_CONF="/opt/mongodb/mms/conf/mms.conf"
        sudo python3 - "$MMS_CONF" "\(memoryPlan.omJavaHeapMB)" <<'PYEOF'
        import pathlib, re, sys

        conf_path = pathlib.Path(sys.argv[1])
        heap_mb = sys.argv[2]
        if conf_path.exists():
            text = conf_path.read_text(encoding="utf-8")
            if re.search(r"^MMS_HEAP_SIZE=", text, flags=re.M):
                text = re.sub(r"^MMS_HEAP_SIZE=.*$", f"MMS_HEAP_SIZE={heap_mb}", text, flags=re.M)
            else:
                text += f"\\nMMS_HEAP_SIZE={heap_mb}\\n"
            text = re.sub(r"-Xmx[0-9]+[mMgG]", f"-Xmx{heap_mb}m", text)
            text = re.sub(r"-Xms[0-9]+[mMgG]", f"-Xms{heap_mb}m", text)
            daemon_lines = [l for l in text.splitlines() if l.strip().startswith("JAVA_DAEMON_OPTS=")]
            if daemon_lines and not any("-Xmx" in l for l in daemon_lines):
                text += '\\nJAVA_DAEMON_OPTS="${JAVA_DAEMON_OPTS} -Xmx1536m"\\n'
            conf_path.write_text(text, encoding="utf-8")
        PYEOF

        # Configure mongo.mongoUri (including uuidRepresentation=standard required by OM 8/9) and mms.centralUrl
        PROP_FILE="/opt/mongodb/mms/conf/conf-mms.properties"
        CENTRAL_URL=\(escapedCentralURL)
        APPDB_URI="mongodb://127.0.0.1:27017,127.0.0.1:27018,127.0.0.1:27019/?maxPoolSize=150&replicaSet=appdb&retryWrites=false&retryReads=false&uuidRepresentation=standard"

        sudo python3 - "$PROP_FILE" "$APPDB_URI" "$CENTRAL_URL" <<'PYEOF'
        import sys, pathlib

        prop_path = pathlib.Path(sys.argv[1])
        mongo_uri = sys.argv[2]
        central_url = sys.argv[3]

        lines = prop_path.read_text(encoding="utf-8").splitlines() if prop_path.exists() else []
        out = []
        wrote_uri = False
        wrote_central = False

        for line in lines:
            stripped = line.strip()
            if stripped.startswith("mongo.mongoUri="):
                out.append(f"mongo.mongoUri={mongo_uri}")
                wrote_uri = True
            elif stripped.startswith("mms.centralUrl="):
                out.append(f"mms.centralUrl={central_url}")
                wrote_central = True
            elif stripped.startswith("mms.ignoreInitialUiSetup="):
                # Explicitly omit ignoreInitialUiSetup so web First-Time Registration wizard is shown
                continue
            else:
                out.append(line)

        if not wrote_uri:
            out.append(f"mongo.mongoUri={mongo_uri}")
        if not wrote_central:
            out.append(f"mms.centralUrl={central_url}")

        prop_path.write_text("\\n".join(out) + "\\n", encoding="utf-8")
        PYEOF

        sudo chown mongodb-mms:mongodb-mms "$PROP_FILE"
        sudo chmod 0600 "$PROP_FILE"

        # Ensure systemd orders mongodb-mms after the 3 colocated AppDB members on boot
        sudo mkdir -p /etc/systemd/system/mongodb-mms.service.d
        sudo tee /etc/systemd/system/mongodb-mms.service.d/appdb-order.conf >/dev/null <<'EOF'
        [Unit]
        Wants=om-appdb@1.service om-appdb@2.service om-appdb@3.service
        After=network-online.target om-appdb@1.service om-appdb@2.service om-appdb@3.service

        [Service]
        LimitNOFILE=64000
        LimitNPROC=64000
        TimeoutStartSec=20min
        EOF

        sudo systemctl daemon-reload
        sudo systemctl enable mongodb-mms.service >/dev/null 2>&1 || true
        sudo systemctl restart mongodb-mms.service

        echo "[OM-STAGE 7/8] Running initial Ops Manager AppDB schema migrations..."
        echo "[OM-STATUS] Launching MigrationRunner JVM to initialize AppDB collections & compound indexes..."

        READY=0
        STAGE8_EMITTED=0
        for attempt in $(seq 1 300); do
            HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:8080/user/register 2>/dev/null || echo "000")
            if [[ "$HTTP_CODE" != "200" && "$HTTP_CODE" != "302" && "$HTTP_CODE" != "303" ]]; then
                HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:8080/ 2>/dev/null || echo "000")
            fi
            if [[ "$HTTP_CODE" == "200" || "$HTTP_CODE" == "302" || "$HTTP_CODE" == "303" ]]; then
                if [[ "$STAGE8_EMITTED" -eq 0 ]]; then
                    STAGE8_EMITTED=1
                    echo "[OM-STAGE 8/8] Starting Ops Manager Jetty web server & verifying :8080 UI..."
                fi
                echo "[OM-STATUS] Jetty web server responded HTTP ${HTTP_CODE} on :8080 — First-Time Registration UI is live!"
                READY=1
                break
            fi

            if sudo systemctl is-failed --quiet mongodb-mms.service; then
                echo "ERROR: mongodb-mms.service failed during startup/migrations." >&2
                sudo tail -n 40 /opt/mongodb/mms/logs/mms-migration.log /opt/mongodb/mms/logs/mms0-startup.log /opt/mongodb/mms/logs/mms0.log >&2 2>/dev/null || true
                exit 1
            fi

            SRV_PID=$(pgrep -f 'com\\.xgen\\.svc\\.core\\.ServerMain|/bin/mms-app' 2>/dev/null | head -n1 || true)
            if [[ "$STAGE8_EMITTED" -eq 0 && -n "$SRV_PID" ]]; then
                STAGE8_EMITTED=1
                echo "[OM-STAGE 8/8] Starting Ops Manager Jetty web server & verifying :8080 UI..."
                echo "[OM-STATUS] AppDB migrations finished! ServerMain JVM (PID ${SRV_PID}) wiring Guice services & Jetty servlets..."
            elif (( attempt % 3 == 0 )); then
                if [[ "$STAGE8_EMITTED" -eq 0 ]]; then
                    MIG_PID=$(pgrep -f 'MigrationRunner' 2>/dev/null | head -n1 || true)
                    MIG_LINES=$(sudo wc -l < /opt/mongodb/mms/logs/mms-migration.log 2>/dev/null | tr -d ' ' || true)
                    MIG_SNIP=$(sudo tail -n 20 /opt/mongodb/mms/logs/mms-migration.log 2>/dev/null | awk 'NF && !/^\\tat / && !/^Caused by:/ {line=$0} END {print line}' | sed -E 's/^[0-9T:.,+-]+[[:space:]]+(\\[[^]]+\\][[:space:]]+)?([A-Z]+[[:space:]]+)?//' | cut -c1-88 || true)
                    echo "[OM-STATUS] MigrationRunner JVM (PID ${MIG_PID:-starting}) • Building AppDB schema & indexes (${MIG_LINES:-0} log lines)${MIG_SNIP:+ — ${MIG_SNIP}}"
                else
                    MMS_LINES=$(sudo wc -l < /opt/mongodb/mms/logs/mms0.log 2>/dev/null | tr -d ' ' || true)
                    MMS_SNIP=$(sudo tail -n 20 /opt/mongodb/mms/logs/mms0.log 2>/dev/null | awk 'NF && !/^\\tat / && !/^Caused by:/ {line=$0} END {print line}' | sed -E 's/^[0-9T:.,+-]+[[:space:]]+(\\[[^]]+\\][[:space:]]+)?([A-Z]+[[:space:]]+)?//' | cut -c1-88 || true)
                    echo "[OM-STATUS] ServerMain JVM (PID ${SRV_PID:-active}) • Wiring Guice & starting Jetty on :8080 (${MMS_LINES:-0} log lines)${MMS_SNIP:+ — ${MMS_SNIP}}"
                fi
            fi
            sleep 2
        done

        if [[ "$READY" -ne 1 ]]; then
            echo "ERROR: Ops Manager web server did not respond on port 8080 within timeout." >&2
            sudo tail -n 40 /opt/mongodb/mms/logs/mms-migration.log /opt/mongodb/mms/logs/mms0-startup.log /opt/mongodb/mms/logs/mms0.log >&2 2>/dev/null || true
            exit 1
        fi

        SERVICE_HDR=$(curl -sI --max-time 5 http://127.0.0.1:8080/api/public/v1.0 2>/dev/null | tr -d '\\r' | awk -F': ' 'tolower($1)=="x-mongodb-service-version"{print $2}' || true)
        echo "OM_READY_VERSION=${SERVICE_HDR:-\(omRelease.semanticVersion)}"
        echo "Ops Manager \(omRelease.semanticVersion) is up and ready for First-Time Registration at ${CENTRAL_URL}"
        """
    }

    /// Builds a lightweight script to update `mms.centralUrl` (for example after an EC2 Stop/Start assigns a new Public IP) and restart `mongodb-mms`.
    public static func buildUpdateCentralURLScript(newCentralURL: String) -> String {
        let escaped = shellSingleQuote(newCentralURL)
        return """
        #!/usr/bin/env bash
        set -euo pipefail
        PROP_FILE="/opt/mongodb/mms/conf/conf-mms.properties"
        NEW_URL=\(escaped)
        sudo python3 - "$PROP_FILE" "$NEW_URL" <<'PYEOF'
        import sys, pathlib
        p = pathlib.Path(sys.argv[1])
        url = sys.argv[2]
        lines = p.read_text(encoding="utf-8").splitlines()
        updated = False
        out = []
        for line in lines:
            if line.strip().startswith("mms.centralUrl="):
                out.append(f"mms.centralUrl={url}")
                updated = True
            else:
                out.append(line)
        if not updated:
            out.append(f"mms.centralUrl={url}")
        p.write_text("\\n".join(out) + "\\n", encoding="utf-8")
        PYEOF
        sudo chown mongodb-mms:mongodb-mms "$PROP_FILE"
        sudo chmod 0600 "$PROP_FILE"
        sudo systemctl start om-appdb@1 om-appdb@2 om-appdb@3 || true
        sudo systemctl restart mongodb-mms.service
        for attempt in $(seq 1 80); do
            CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/ 2>/dev/null || echo "000")
            if [[ "$CODE" == "200" || "$CODE" == "302" || "$CODE" == "303" ]]; then
                echo "Updated mms.centralUrl to ${NEW_URL} and verified Ops Manager HTTP readiness."
                exit 0
            fi
            sleep 4
        done
        echo "Timed out waiting for Ops Manager HTTP readiness after restart." >&2
        exit 1
        """
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
