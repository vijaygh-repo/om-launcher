# MongoDB Ops Manager Launcher (macOS)

A native macOS SwiftUI application for provisioning, launching, and managing **MongoDB Ops Manager 9, 8, and 7** (with a colocated 3-node AppDB Replica Set) on **AWS EC2 (Amazon Linux 2023)**.

## Key Capabilities

1. **Ops Manager 9, 8 & 7 Release Catalog + Colocated AppDB RS**
   - Includes all verified public `9.x`, `8.x`, and `7.x` minor/patch RPM releases from `downloads.mongodb.com`, plus one-click live catalog refresh from MongoDB's release archive.
   - Provisions a colocated **3-node MongoDB AppDB Replica Set** (`127.0.0.1:27017–27019`, RS `appdb`) from public Amazon Linux 2023 repositories (`repo.mongodb.org` or `repo.mongodb.com`) with automatic per-node WiredTiger cache and Ops Manager JVM heap sizing to prevent OOM kills.
   - Leaves fresh Ops Manager deployments at the **Web First-Time Registration** screen for manual setup.

2. **1-Card Quick Launch, Progressive Disclosure & Accelerated Deployment**
   - **Quick Launch + Auto-Configured Summary Strip**: Pick just **Ops Manager Version**, **AWS Region**, **Instance Size**, and **Keep Until**—pre-warmed defaults (Default VPC, `igw-*` Public Subnet, live caller-IP Security Group check, newest AL2023 AMI, Keychain SSH Key, and live AWS daily/monthly cost) appear in a single summary strip, with collapsible **Advanced Settings** tucked away unless needed.
   - **High-Speed Parallel 8-Stage Bootstrap**: Pre-fetches the ~2.0 GB Ops Manager RPM in the background onto `/var/tmp` while OS tuning, single-pass parallel `dnf` (`max_parallel_downloads=10`), and parallel 3-node `om-appdb` Replica Set initiation run concurrently, with live sub-stage telemetry across `MigrationRunner` and `ServerMain`/Jetty `:8080` and a collapsible live console (auto-expanding on error).
   - Defaults to **`m6i.xlarge`** (`x86_64`) and **`100 GB` `gp3`** encrypted EBS storage (with automatic `gp2` fallback in constrained/Local Zones) and parallel **AWS Price List API** cost estimates.

3. **AWS SSO Reuse, Explicit Network Selection & Keychain Security**
   - Compact toolbar **AWS Account & Profile Menu** (`🟢 profile`) discovers profiles from `~/.aws/config`, reuses active AWS SSO sessions, and supports 1-click browser re-authentication (`aws sso login`).
   - Verifies Security Group `IpRanges` against your Mac's current public IPv4 and VPC Route Tables for `igw-*` Internet Gateways, offers 1-click `/32` Security Group creation/authorization (`:22` & `:8080`), and stores PEM keys exclusively in **macOS Keychain** (`WhenUnlockedThisDeviceOnly`) via an isolated ephemeral `ssh-agent`.

4. **Clean Multi-Region Sidebar, Consolidated Instance View & Batch Cleanup**
   - Clean 2-line sidebar rows across all tracked regions with a compact filter/cleanup menu (`All`, `Running`, `Stopped`, `Attention`, region filter, and **Batch Clean Up Instances**).
   - Focused **Instance Detail** view with **1 context-aware Primary CTA** (`Open Ops Manager`, `Resume Setup`, or `Start Instance`), **`SSH Terminal`**, a unified **`Actions ⋯` menu**, and **2 tabs** (**Overview** with live health tiles + inline tag editor popover, and **Logs**).

## Build, Test & Run

```bash
git clone https://github.com/vijaygh-repo/om-launcher.git
cd om-launcher

# Run unit tests
swift test

# Package & install standalone macOS app (persists after closing Terminal, includes Dock/Finder icon)
chmod +x scripts/bundle-app.sh
./scripts/bundle-app.sh --install --open

# Or package only in dist/ and launch detached from Terminal via LaunchServices:
./scripts/bundle-app.sh --open

# (Development only — attached to the current Terminal session)
swift run -c release OMLauncherApp
```
