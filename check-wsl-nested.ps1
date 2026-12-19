#requires -Version 5.1
<#
CHECK WSL NESTED
Checks that the WSL build with KVM (wsl-nested.msi) is still installed.
If Windows Update has replaced it with the official version, asks in a
Yes / No dialog whether to reinstall it.

USAGE
  .\check-wsl-nested.ps1          real check (for the scheduled task)
  .\check-wsl-nested.ps1 -Test    simulation : displays the dialogs, does NOTHING

IN -Test MODE
  - simulates having the official version 3.0.5.0 installed ;
  - displays the same Yes / No dialog as in real mode, marked [SIMULATION] ;
  - Yes : displays what would run (msiexec, KVM test), without running it ;
  - No : displays that the version would be ignored, without saving anything ;
  - no installation, no WSL startup, no state changes.

FILES (next to the script)
  wsl-nested.msi               the build with KVM
  check-wsl-nested.state.json  version declined by selecting "No" (real mode only)
  check-wsl-nested.log         check log
#>

[CmdletBinding()]
param(
    [switch]$Test,
    [string]$NestedMsi = "",
    [string]$NestedCode = "{F5F77383-146E-4A93-9D27-088E61CAE7F2}",
    [string]$Distro = "Ubuntu-22.04"
)

Set-StrictMode -Version 2
$ErrorActionPreference = "Stop"

# Windows PowerShell 5.1 leaves $PSScriptRoot empty in the default values of param().
if (-not $NestedMsi) { $NestedMsi = Join-Path $PSScriptRoot "wsl-nested.msi" }
$stateFile = Join-Path $PSScriptRoot "check-wsl-nested.state.json"
$logFile = Join-Path $PSScriptRoot "check-wsl-nested.log"
$msiExe = Join-Path $env:SystemRoot "System32\msiexec.exe"
$wslExe = Join-Path $env:SystemRoot "System32\wsl.exe"
$title = if ($Test) { "[SIMULATION] WSL with KVM" } else { "WSL with KVM" }

function Log([string]$Text) {
    $line = "[{0:yyyy-MM-dd HH:mm:ss}] {1}{2}" -f (Get-Date), $(if ($Test) { "[TEST] " } else { "" }), $Text
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
}

function Show-Box([string]$Text, [string]$Buttons = "OK", [string]$Icon = "Information") {
    Add-Type -AssemblyName System.Windows.Forms
    # Invisible foreground window to keep the dialog from being hidden behind other windows.
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    $owner.ShowInTaskbar = $false
    $owner.WindowState = "Minimized"
    try {
        return [System.Windows.Forms.MessageBox]::Show($owner, $Text, $title,
            [System.Windows.Forms.MessageBoxButtons]::$Buttons,
            [System.Windows.Forms.MessageBoxIcon]::$Icon)
    }
    finally { $owner.Dispose() }
}

function Get-InstalledWsl {
    $roots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
    )
    foreach ($root in $roots) {
        foreach ($key in Get-ChildItem $root -ErrorAction SilentlyContinue) {
            $e = Get-ItemProperty $key.PSPath
            if ($e.PSObject.Properties["DisplayName"] -and $e.DisplayName -eq "Windows Subsystem for Linux") {
                return [pscustomobject]@{ Code = $key.PSChildName; Version = [string]$e.DisplayVersion }
            }
        }
    }
    return $null
}

function Read-IgnoredVersion {
    if (-not (Test-Path -LiteralPath $stateFile)) { return "" }
    try { return [string](Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json).IgnoredVersion }
    catch { return "" }
}

function Test-Kvm {
    # True if /dev/kvm exists in the distribution.
    & $wslExe -d $Distro -u root -- test -c /dev/kvm
    return ($LASTEXITCODE -eq 0)
}

# Only one check at a time (hourly task + event-triggered task).
$mutex = New-Object System.Threading.Mutex($false, "Local\CheckWslNested")
if (-not $mutex.WaitOne(0)) { exit 0 }

try {
    # --- Detection
    if ($Test) {
        $installed = [pscustomobject]@{ Code = "{8ACC61B3-7BB9-4E69-9382-B0F4AA8F2677}"; Version = "3.0.5.0" }
        Log "simulated detection : official WSL $($installed.Version) installed"
    }
    else {
        $installed = Get-InstalledWsl
        if (-not $installed) { Log "no WSL installation found : nothing to do"; exit 0 }
        if ($installed.Code -eq $NestedCode) { Log "KVM build in place ($($installed.Version)) : nothing to do"; exit 0 }
        if ((Read-IgnoredVersion) -eq $installed.Version) { Log "WSL $($installed.Version) already declined : nothing to do"; exit 0 }
        Log "official WSL $($installed.Version) detected in place of the KVM build"
    }

    if (-not (Test-Path -LiteralPath $NestedMsi)) {
        Log "MSI not found : $NestedMsi"
        [void](Show-Box "Windows Update installed WSL $($installed.Version), without KVM.`n`nThe build with KVM could not be found :`n$NestedMsi" "OK" "Warning")
        exit 1
    }

    # --- Question
    $answer = Show-Box ("Windows Update installed WSL {0} in place of your build with KVM.`n`nWithout it, /dev/kvm is no longer available (QEMU VMs).`n`nReinstall the build with KVM?" -f $installed.Version) "YesNo" "Question"

    if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
        Log "answer : Yes"
        if ($Test) {
            [void](Show-Box ("SIMULATION - nothing is run.`n`nThe following would run :`n1. msiexec /i `"{0}`" (Windows requests permission)`n2. wsl -d {1} -u root -- test -c /dev/kvm`n3. a dialog with the KVM test result" -f $NestedMsi, $Distro))
            exit 0
        }
        $p = Start-Process -FilePath $msiExe -ArgumentList "/i `"$NestedMsi`"" -Wait -PassThru
        Log "msiexec finished, exit code $($p.ExitCode)"
        $after = Get-InstalledWsl
        if ($after -and $after.Code -eq $NestedCode) {
            $kvm = Test-Kvm
            Log "KVM build reinstalled ($($after.Version)), /dev/kvm present : $kvm"
            if ($kvm) { [void](Show-Box "Build with KVM reinstalled ($($after.Version)).`n`nKVM test : OK, /dev/kvm present.") }
            else { [void](Show-Box "Build reinstalled ($($after.Version)), but /dev/kvm is missing.`n`nRun : wsl-nested.ps1 -Mode TestKvm" "OK" "Warning") }
        }
        else {
            [void](Show-Box "Reinstallation failed (msiexec exit code $($p.ExitCode)).`n`nInstalled WSL : $(if ($after) { $after.Version } else { 'none' })" "OK" "Error")
        }
    }
    else {
        Log "answer : No"
        if ($Test) {
            [void](Show-Box "SIMULATION - nothing is saved.`n`nIn real mode, WSL $($installed.Version) would be marked as declined : no more prompts until the next version.")
            exit 0
        }
        @{ IgnoredVersion = $installed.Version; Date = (Get-Date).ToString("o") } | ConvertTo-Json |
            Set-Content -LiteralPath $stateFile -Encoding UTF8
        Log "WSL $($installed.Version) marked as declined"
    }
}
finally {
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
