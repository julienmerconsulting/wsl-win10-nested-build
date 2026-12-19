![WSL Nested: run QEMU with KVM acceleration in WSL 2 on Windows 10](assets/wsl-nested-banner.png)

# KVM in WSL 2 on Windows 10

[![Build WSL](https://github.com/julienmerconsulting/wsl-win10-nested-build/actions/workflows/build.yml/badge.svg)](https://github.com/julienmerconsulting/wsl-win10-nested-build/actions/workflows/build.yml)
[![Upstream PR](https://img.shields.io/badge/upstream-WSL%20%2341914-0969da)](https://github.com/microsoft/WSL/pull/41914)
[![Hardware validation](https://img.shields.io/badge/Windows%2010%20Home%2022H2-KVM%20verified-16833e)](https://github.com/microsoft/WSL/pull/41914#issuecomment-6354537510)

> 🇫🇷 **En français.** Cette page est en anglais, mais l'outil s'utilise sans la lire. Clonez le dépôt et ouvrez le menu : il propose chaque étape et demande une confirmation avant tout changement.
>
> ```powershell
> git clone https://github.com/julienmerconsulting/wsl-win10-nested-build.git
> cd wsl-win10-nested-build
> .\wsl-nested.ps1
> ```
>
> Dans l'ordre : `8` télécharge la build, `2` télécharge l'installateur officiel de secours, `3` simule l'installation, `4` installe, `7` teste KVM. Les messages du script sont en anglais. La build est expérimentale et non signée : lisez l'avertissement ci-dessous avant d'installer.

Run a hardware-accelerated QEMU guest inside WSL 2 on a compatible Windows 10 x64 host. This repository builds the WSL engine from a selected upstream revision, provides a way back to the original Microsoft MSI and checks whether Linux can create a KVM virtual machine and a virtual CPU.

```mermaid
flowchart TD
    host["Windows 10 x64 host<br/>Hyper-V hypervisor"]
    hcs["Host Compute Service (HCS)<br/>validates the VM request"]
    vm["WSL 2 utility VM<br/>Linux kernel with kvm_intel"]
    kvm["/dev/kvm"]
    qemu["QEMU with accel=kvm"]
    guest["Guest operating system"]
    host --> hcs --> vm --> kvm --> qemu --> guest
```

On a **Dell Inspiron 3481 with a Core i3-7020U**, switching a Windows 7 guest from software emulation to KVM reduced the time to start a Java IDE from **217.8 to 77.6 seconds**.

[Hardware results](#hardware-results) · [Build the MSI](#build-the-msi) · [Install](#install) · [Verify KVM](#verify-kvm) · [Restore](#restore) · [After an update](#after-an-update)

```mermaid
flowchart TD
    probe{"TestKvm already passes?"}
    keep["Keep your current WSL engine"]
    build["Build the MSI"]
    install["Install"]
    verify["Verify KVM"]
    run["Run QEMU guests with KVM"]
    check["After an update"]
    restore["Restore"]
    probe -- yes --> keep
    probe -- no --> build
    build --> install
    install --> verify
    verify --> run
    run -. package replaced .-> check
    run -- go back --> restore
```

> [!WARNING]
> This experimental build replaces the machine-wide WSL engine. The tested MSI is unsigned and runs with administrator privileges. Review the selected source and use a trusted build. Save work in **all** WSL distributions and shut down guest VMs before changing packages. Back up Linux data separately.

## Hardware results

Julien Mer reported these results on [23 October 2026 in microsoft/WSL#41914](https://github.com/microsoft/WSL/pull/41914#issuecomment-6354537510). The comparison used the same physical host and existing Ubuntu installation. It covers the [22 October revision](https://github.com/microsoft/WSL/commit/498cdb33017366e85218f88efc9cf9fc0564adaa). The head of the pull request has since changed, and the [current head](#current-pull-request-head) was built and checked on the same host on 19 December 2026.

### KVM checks

The checks ran as root in Ubuntu 22.04. A Python probe opened the device and issued the [KVM ioctls](https://docs.kernel.org/virt/kvm/api.html) in order. The manual check covered the device and CPU flags examined by `UnitTests::NestedVirtualization` in the upstream project.

| Check | Official WSL 2.7.3.0 | PR build 3.0.4.18 |
|---|---|---|
| Open `/dev/kvm` for reading and writing | Failed with `ENODEV` (errno 19) | Succeeded |
| `KVM_GET_API_VERSION` | Blocked by open failure | `12` |
| `KVM_CREATE_VM` | Blocked by open failure | VM created |
| `KVM_CREATE_VCPU` | Blocked by open failure | vCPU created |
| CPU flags in `/proc/cpuinfo` | Not checked | `vmx`, `ept`, `unrestricted_guest`, `vpid` |

On the PR build, Linux loaded `kvm_intel` and `kvm`. The device had permissions `crw-rw----`, owner `root`, group `kvm` and device numbers `10, 232`.

### Windows 7 guest workload

The [dockur/windows](https://github.com/dockur/windows) project ran a Windows 7 guest under QEMU in a Docker container inside WSL 2. The baseline used QEMU's TCG software emulator. The accelerated run used `accel=kvm`, `-enable-kvm` and `-cpu host`. Both measurements track application startup **inside the guest**.

| Milestone | TCG | KVM | Time saved | Speedup |
|---|---:|---:|---:|---:|
| Java IDE ready | 217.8 s | 77.6 s | 140.2 s | 2.81× |
| Interpreter ready | 261.2 s | 82.3 s | 178.9 s | 3.17× |

The two rows are separate milestones in the same workload. The ratios are TCG time divided by KVM time. Results apply to this setup. Docker, WSLg and `virtioproxy` networking also continued to work during the session.

<details>
<summary><strong>Test environment, installer identity and SHA-256</strong></summary>

| Component | Recorded value |
|---|---|
| Host | Dell Inspiron 3481 · Intel Core i3-7020U (Kaby Lake) · VT-x and EPT |
| Operating system | Windows 10 Home 22H2 · build `19045.7807` |
| Distribution | Ubuntu 22.04 on WSL 2 |
| Toolchain | [GitHub Actions run 3](https://github.com/julienmerconsulting/wsl-win10-nested-build/actions/runs/39817174780) · `windows-2022` · Visual Studio 2022 17.14 · SDK 26100 · Release x64 |
| WSL source | `498cdb33017366e85218f88efc9cf9fc0564adaa` |
| Binary build time | 22 October 2026, 17:00:12 |
| Package | `wsl.msi` · `3.0.4.18` · unsigned |
| MSI ProductCode | `{6AD5F7CB-81C0-4D8D-984B-EDE5A6752DD6}` |
| Kernel and WSLg | `6.18.54.1-1` · `1.0.79` |
| Package switch | `msiexec` removed `2.7.3.0` and installed `3.0.4.18`. Both operations returned `0`. No reboot was requested. The distribution was preserved. |

The full SHA-256 below was computed from **`wsl.msi` extracted from run 3**. It expands the abbreviated hash in the field report. A rebuild can have a different hash and ProductCode even at the same source revision.

```text
4EC9464182736696D5CD12850EE2B58605C2D7BA934E6D6F180D91CF7F70FD75
```

The measured configuration used these settings. Only `nestedVirtualization` is managed by the installation script.

```ini
[wsl2]
nestedVirtualization=true
processors=2
networkingMode=virtioproxy
```

</details>

### Current pull request head

On 19 December 2026 the same host ran the head of the pull request, [`c29618c0`](https://github.com/microsoft/WSL/commit/c29618c0c81d8d69759fc2bf38727b77f58224d0), built by [GitHub Actions run 4](https://github.com/julienmerconsulting/wsl-win10-nested-build/actions/runs/50395949932). The package replaced the October build `3.0.4.18` on the existing Ubuntu installation.

| Check | PR build 3.0.5.107 |
|---|---|
| `wsl.exe --version` | Reports `3.0.5.107` and commit `c29618c0` |
| `KVM_GET_API_VERSION` | `12` |
| `KVM_CREATE_VM` and `KVM_CREATE_VCPU` | VM and vCPU created |
| QEMU guest with `accel=kvm` and `-cpu host` | An Oracle Solaris 11.4 guest with 2 vCPUs and 4 GB of memory booted to its GNOME desktop |

The guest ran in the [qemux/qemu](https://github.com/qemus/qemu) container image with `/dev/kvm` passed through. The QEMU command line has no fallback to software emulation. No timing was recorded for this revision.

<details>
<summary><strong>December build: environment, installer identity and SHA-256</strong></summary>

| Component | Recorded value |
|---|---|
| Host and operating system | Same Dell Inspiron 3481 · Windows 10 Home 22H2 · build `19045.7807` |
| Toolchain | [GitHub Actions run 4](https://github.com/julienmerconsulting/wsl-win10-nested-build/actions/runs/50395949932) · `windows-2022` · 34 minutes |
| WSL source | `c29618c0c81d8d69759fc2bf38727b77f58224d0` |
| Binary build time | 18 December 2026, 22:03:46 |
| Package | `wsl.msi` · `3.0.5.107` · unsigned |
| MSI ProductCode | `{F5F77383-146E-4A93-9D27-088E61CAE7F2}` |
| Kernel and WSLg | `6.18.58.1-1` · `1.0.79` |

SHA-256 of **`wsl.msi` extracted from run 4**:

```text
F1495F2E668285EDFC9D5FC7DB5C62A4116549DCCB148F2D14430C13639666EF
```

</details>

## Why the WSL build matters

On affected Windows 10 installations, setting `nestedVirtualization=true` in `%USERPROFILE%\.wslconfig` can still leave KVM unusable. The WSL service relies on a processor capability query that the Windows 10 Host Compute Service (HCS) may not provide. See [the original issue](https://github.com/microsoft/WSL/issues/40735).

[Upstream PR #41914](https://github.com/microsoft/WSL/pull/41914) keeps the explicit x64 opt-in and lets HCS validate the VM request. It also avoids requesting child performance counters (PMU/LBR) alongside nested virtualization, a combination Windows 10 Hyper-V rejects. The existing Windows 11 check remains in place. Windows 10 ARM64 is outside the scope of the change.

This repository checks out the selected `microsoft/WSL` source directly. The workflow applies no additional patch. Choosing a revision without the change can produce a valid MSI that still lacks working nested virtualization.

## Before you start

- Use a working WSL 2 distribution on Windows 10 x64. The tested hardware supports Intel VT-x and EPT, with virtualization enabled in firmware. [Microsoft lists Windows 11 or later for AMD client hosts](https://learn.microsoft.com/en-us/windows-server/virtualization/hyper-v/enable-nested-virtualization).
- Use 64-bit Windows PowerShell 5.1 or PowerShell 7 on Windows. The manager expects exactly one installed **Windows Subsystem for Linux** MSI and a matching Microsoft installer for recovery.
- Install Python 3 in the distribution for the functional probe. QEMU and Docker are optional for that check.
- Run the commands below from the directory containing the scripts. Use the same Windows account throughout. Change `Ubuntu-22.04` to the exact name from `wsl.exe --list --verbose`.

```powershell
wsl.exe --version
wsl.exe --list --verbose
$distro = 'Ubuntu-22.04'
$work = Join-Path $env:LOCALAPPDATA 'WslNested'
.\wsl-nested.ps1 -Mode Status -Work $work
.\wsl-nested.ps1 -Mode TestKvm -Distro $distro
```

Type `TEST` to run the probe. **If it already passes, you can keep your current WSL engine.** If the only error is a missing Python interpreter or a distribution name mismatch, fix that first.

## Build the MSI

Building is optional. The MSI of the December revision is attached to the [`wsl-3.0.5.107-c29618c0` release](https://github.com/julienmerconsulting/wsl-win10-nested-build/releases/tag/wsl-3.0.5.107-c29618c0), and the manager can [download and verify it](#1-prepare-both-installers). Build it yourself to audit the chain or to try another revision.

1. Open [Actions → build-wsl-win10-nested](https://github.com/julienmerconsulting/wsl-win10-nested-build/actions/workflows/build.yml). To [dispatch the workflow](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow), use a repository where you have write access. You can run it in your own fork with Actions enabled.
2. Select **Run workflow**. The branch selector chooses this repository's workflow. The **microsoft/WSL ref to build** field chooses the upstream source.
3. Keep `refs/pull/41914/head` to build the latest PR revision, or supply one of the two tested source revisions: `c29618c0c81d8d69759fc2bf38727b77f58224d0` (December) or `498cdb33017366e85218f88efc9cf9fc0564adaa` (October). Record the resolved commit in the checkout log.
4. Sign in to GitHub and [download the `wsl-msi` artifact](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts) from the successful run. Extract `wsl.msi`. Artifacts expire, so retain the installer you intend to use.

<details>
<summary><strong>What the build job runs</strong></summary>

[build.yml](.github/workflows/build.yml) uses manual dispatch, a `windows-2022` runner and a 240-minute timeout. It checks out the upstream history, locates Visual Studio 2022, installs the components from the selected revision's `.vsconfig` and streams installer diagnostics every 30 seconds.

```powershell
cmake . -G "Visual Studio 17 2022" -A x64 -DCMAKE_BUILD_TYPE=Release
cmake --build . --config Release -- /m
```

These commands run in the **upstream WSL source tree**. The `vs-installer-logs` artifact contains Visual Studio setup diagnostics when available. The job packages `bin/x64/Release/wsl.msi` as `wsl.msi` in the `wsl-msi` artifact. A green run confirms packaging. The hardware checks run on your Windows host.

</details>

## Install

[`wsl-nested.ps1`](wsl-nested.ps1) provides an interactive menu and individual commands. It uses its own directory by default. These examples keep installers, recovery files and logs in **`%LOCALAPPDATA%\WslNested`**, outside the checkout. Reuse that directory for every operation, including recovery.

Run `.\wsl-nested.ps1 -Work $work` to open the menu. The `Install` and `Uninstall` modes require an elevated session for real changes. You can also run each step separately as shown below.

### 1. Prepare both installers

The manager can fetch both installers. `DownloadNested` downloads `wsl.msi` from the release named by `-NestedTag`, compares its SHA-256 with the value recorded in the script and saves it as `wsl-nested.msi`. `Download` fetches the matching official installer from Microsoft.

```powershell
$work = Join-Path $env:LOCALAPPDATA 'WslNested'
.\wsl-nested.ps1 -Mode DownloadNested -Work $work
.\wsl-nested.ps1 -Mode Download -Work $work
.\wsl-nested.ps1 -Mode Install -Work $work -DryRun
```

Type `DOWNLOAD` for each download. `DownloadNested` refuses to run when `wsl-nested.msi` already exists in the work directory or when a session is active. For a release other than the default one, pass its tag with `-NestedTag` and its hash with `-NestedSha256`.

**With your own build**, copy the extracted MSI instead of running `DownloadNested`. Inspect its SHA-256 first. The GitHub archive digest covers the ZIP. `-NestedSha256` expects the hash of the **extracted MSI**. Compare it with a value from a trusted source.

```powershell
$work = Join-Path $env:LOCALAPPDATA 'WslNested'
New-Item -ItemType Directory -Path $work -Force | Out-Null
if (Test-Path -LiteralPath (Join-Path $work 'state.json')) {
    throw 'Existing session detected. Check Status before preparing another installer.'
}
$source = Read-Host 'Full path to the extracted wsl.msi without quotes'
$nested = Join-Path $work 'wsl-nested.msi'
Copy-Item -LiteralPath $source -Destination $nested -ErrorAction Stop
Get-FileHash -LiteralPath $nested -Algorithm SHA256
.\wsl-nested.ps1 -Mode Download -Work $work
.\wsl-nested.ps1 -Mode Install -Work $work -DryRun
```

Start with a fresh work directory for a new installation. Never overwrite files in an active recovery session. Type `DOWNLOAD` to fetch the matching **official** x64 installer from [Microsoft's WSL releases](https://github.com/microsoft/WSL/releases). The manager verifies the Microsoft signature and version before saving `wsl-official.msi`. You can also supply the exact signed MSI under that filename.

`-DryRun` (alias `-WhatIf`) describes the operation. It skips actual MSI validation, downloads, writes, shutdowns and distribution startup.

### 2. Protect your data and switch engines

Stop running guests, containers and applications cleanly. The manager backs up the engine installer and configuration only. It never unregisters a distribution. For a separate [distribution backup](https://learn.microsoft.com/en-us/windows/wsl/basic-commands#export-a-distribution), choose a new destination with enough space and verify that the export succeeds.

```powershell
$distro = 'Ubuntu-22.04'
$backup = Read-Host 'Full path to a new backup .tar file'
wsl.exe --export $distro $backup
if ($LASTEXITCODE -ne 0) { throw 'WSL export failed' }
```

Open a **64-bit administrator PowerShell under the same Windows account** and return to the scripts directory. The example uses the optional hash check.

```powershell
$work = Join-Path $env:LOCALAPPDATA 'WslNested'
$expected = Read-Host 'Trusted SHA-256 of the extracted MSI'
if ($expected -notmatch '^[0-9a-fA-F]{64}$') { throw 'Expected 64 hexadecimal characters' }
.\wsl-nested.ps1 -Mode Install -Work $work -NestedSha256 $expected
```

The manager checks the official MSI against the installed version and ProductCode. Both installers must share an UpgradeCode and have different ProductCodes. An unsigned build requires `TRUSTED BUILD` followed by `INSTALL`. Confirmations are case-sensitive. Press Enter to cancel.

After confirmation, the manager saves the original installer and configuration, calls `wsl.exe --shutdown`, removes the official package and installs the selected build. It checks the resulting ProductCode and sets `nestedVirtualization=true` under `[wsl2]`. Follow any restart prompt before testing.

## Verify KVM

```powershell
$distro = 'Ubuntu-22.04'
wsl.exe --version
wsl.exe -d $distro -- ls -l /dev/kvm
wsl.exe -d $distro -- grep -m 1 -E 'vmx|svm' /proc/cpuinfo
.\wsl-nested.ps1 -Mode TestKvm -Distro $distro
```

After `TEST`, the script runs Python as Linux root, opens `/dev/kvm` and creates a VM and one vCPU. It closes the descriptors without attaching a disk or executing guest code.

```text
KVM API: 12
OK: KVM VM and vCPU created.
Booting a real guest OS is not tested here.
```

**Optional QEMU check.** In a WSL shell, run the following as the account that will run QEMU. This starts a paused VM with KVM required and no guest image.

```bash
qemu-system-x86_64 -accel kvm -cpu host -m 256M -nodefaults -display none -S -monitor stdio
```

In the [QEMU monitor](https://www.qemu.org/docs/master/system/monitor.html), enter `info kvm` and verify that KVM is enabled. Enter `quit` to exit. If the root probe passes but QEMU fails, check `id` and `ls -l /dev/kvm` for the runtime user. For a container, also verify access to the device inside the container.

## Restore

Use the original work directory, computer and account. In an administrator PowerShell, run the following commands and type `RESTORE` when ready.

```powershell
$work = Join-Path $env:LOCALAPPDATA 'WslNested'
.\wsl-nested.ps1 -Mode Status -Work $work
.\wsl-nested.ps1 -Mode Uninstall -Work $work -DryRun
.\wsl-nested.ps1 -Mode Uninstall -Work $work
```

`Uninstall` returns to the **original Microsoft WSL version**. It checks the rollback copy, reinstalls or repairs the original package, saves the current configuration separately and restores the original `.wslconfig` byte for byte. If the file was initially absent, the manager removes the one it created.

The manager records each step as a phase in `state.json`. `Status` prints the last one.

```mermaid
stateDiagram-v2
    [*] --> Prepared: Install confirmed
    Prepared --> RemovingOfficial
    RemovingOfficial --> InstallingNested
    InstallingNested --> Active: ProductCode verified
    Active --> RemovingNested: Uninstall
    RemovingNested --> RestoringOfficial
    RestoringOfficial --> Restored
    Restored --> [*]
    RemovingOfficial --> RebootRequired: restart requested
    RemovingNested --> RebootRequired: restart requested
    RebootRequired --> RestoringOfficial: Uninstall after restart
    InstallingNested --> RestoringOfficial: failure, recovery attempt
```

`RemovingNested` is skipped when no custom package is left to remove.

| Work directory file | Purpose |
|---|---|
| `wsl-nested.msi` / `wsl-official.msi` | Custom build and matching Microsoft installer |
| `rollback-official.msi` | Recovery copy checked for a valid Microsoft signature and matching hash, version and ProductCode |
| `state.json` | Machine, user SID, package identities, hashes, phase and original configuration in Base64 |
| `wslconfig-before-restore-*.bak` | Configuration immediately before recovery, including subsequent edits |
| `history-*.json` | State from a previous completed session |
| `operation-*.log` / `msi-*.log` | Manager and Windows Installer diagnostics |

Keep the files private and together. **Base64 is reversible.** Redact personal paths, identifiers and configuration before sharing diagnostics.

## After an update

[`check-wsl-nested.ps1`](check-wsl-nested.ps1) is an optional interactive check. It compares the installed package's ProductCode with the expected one. A mismatch alone cannot identify the updater or establish whether KVM still works. The checker neither blocks updates nor registers a scheduled task. Run it from a writable directory. By default it looks for `wsl-nested.msi` next to the script. Use `-NestedMsi` to point to a different file.

Its default ProductCode belongs to the **MSI of the `wsl-3.0.5.107-c29618c0` release**. With any other build, pass its own ProductCode. Otherwise the checker reports the custom build as a replacement. For a build installed through the manager, use the saved identity. The example verifies the local file against its recorded hash before prompting.

```powershell
$work = Join-Path $env:LOCALAPPDATA 'WslNested'
$state = Get-Content -LiteralPath (Join-Path $work 'state.json') -Raw | ConvertFrom-Json
if ($state.Phase -ne 'Active') { throw 'Expected an active installation' }
$msi = Join-Path $work 'wsl-nested.msi'
if ((Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash -ne $state.NestedHash) {
    throw 'The local installer differs from the recorded build'
}
$check = @{
    NestedMsi  = $msi
    NestedCode = $state.NestedCode
    Distro     = 'Ubuntu-22.04'
}
.\check-wsl-nested.ps1 @check -Test
```

For a real check, run `.\check-wsl-nested.ps1 @check` in the same interactive session. Keep the script in a writable location outside version control when scheduling it. Use a task that runs only while the user is logged on so the prompt is visible.

| Event | Behavior |
|---|---|
| `-Test` | Simulates version `3.0.5.0`. Requires the MSI path to exist for the Yes/No prompt. Writes a log, without starting WSL, installing or saving a preference. |
| No matching WSL entry, expected ProductCode or previously declined version | Logs the result and exits. |
| **No** | Records the declined version in `check-wsl-nested.state.json` beside the checker. Rename that file to be prompted again. |
| **Yes** | Runs `msiexec /i` directly. If the expected code appears, checks `test -c /dev/kvm` as root. Run `TestKvm` afterwards for the full check. |

The checker writes `check-wsl-nested.log` next to itself. **Yes bypasses the manager's signature, backup and rollback checks.** Review the MSI, stop workloads and consider any fixes in the newer version before reinstalling.

## Troubleshooting

| Symptom | Next step |
|---|---|
| No WSL MSI detected or several entries found | Check the installed packages. The manager requires one identifiable MSI. Leave distributions registered. |
| Missing official MSI or version mismatch | Obtain the exact signed x64 package that matches the installed ProductCode and version. |
| Multiple `[wsl2]` sections | Merge them in [`.wslconfig`](https://learn.microsoft.com/en-us/windows/wsl/wsl-config) before retrying. |
| `/dev/kvm` missing or `ENODEV` | Check firmware virtualization, WSL 2 mode, the installed commit and CPU flags. After manual configuration changes, stop workloads, run `wsl.exe --shutdown` and restart the distribution. |
| Installation interrupted or `RebootRequired` | Keep the work directory. Restart Windows if requested, then use `-Mode Uninstall`. After removal begins, the manager attempts recovery on failure when no reboot is pending. Recovery can also fail. |
| Missing `state.json` or an unexpected third ProductCode | Automatic recovery cannot safely identify the original installation. Preserve the files and inspect the MSI logs before any manual repair. Do not edit the saved GUIDs to force recovery. |
| `wslc` fails with `CO_E_SERVER_EXEC_FAILURE`, then `ERROR_TIMEOUT`, right after installation | An antivirus can hold the unsigned executables on first launch. This was observed with Avast and `wslcsession.exe`. Wait for the scan to finish, stop the stuck `wslcsession.exe` process, then retry. |

## Credits

The fix comes from [huong8373tt-beep's upstream pull request](https://github.com/microsoft/WSL/pull/41914), following [sirredbeard's report](https://github.com/microsoft/WSL/issues/40735). [Julien Mer](https://github.com/julienmerconsulting) provided the build workflow, PowerShell tools and Windows 10 hardware results. See [Microsoft's WSL license](https://github.com/microsoft/WSL/blob/master/LICENSE) for the upstream source.

The build workflow and the PowerShell scripts in this repository are released under the [MIT License](LICENSE). The WSL sources and the MSI built from them remain under Microsoft's license.

This project is not affiliated with, endorsed by or sponsored by Microsoft. Windows and WSL are trademarks of the Microsoft group of companies.
