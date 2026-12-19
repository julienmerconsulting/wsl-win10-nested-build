#requires -Version 5.1
<#
WSL NESTED MANAGER
Works with Windows PowerShell 5.1 and PowerShell 7, 64-bit.

USAGE
  .\wsl-nested.ps1
  .\wsl-nested.ps1 -Mode Status
  .\wsl-nested.ps1 -Mode Download
  .\wsl-nested.ps1 -Mode DownloadNested
  .\wsl-nested.ps1 -Mode Install -DryRun
  .\wsl-nested.ps1 -Mode Install
  .\wsl-nested.ps1 -Mode Uninstall
  .\wsl-nested.ps1 -Mode TestKvm -Distro Ubuntu-22.04

FILES EXPECTED IN -Work (defaults to the script's folder)
  wsl-official.msi : Microsoft installer of the currently installed version
  wsl-nested.msi   : the modified build

  -Mode Download fetches the first one from Microsoft's releases.
  -Mode DownloadNested fetches the second one from this project's release
  named by -NestedTag and checks its SHA256. You can also build it yourself.

SAFETY
  - Explicit confirmation for every operation that changes something.
  - -DryRun / -WhatIf: no change at all, no distribution started.
  - Checks the identity of both MSIs and the official Microsoft signature.
  - Optional SHA256 of the build, taken from your own trusted build.
  - Private copy of the official MSI and exact backup of .wslconfig.
  - The initial backup is kept until you are back on the official version.
  - Attempts to restore the official version if the modified install fails.
  - No automatic reboot.
  - Never removes or reinstalls distributions.
  - Never changes the execution policy or any Windows protection.

LIMITS
  - An unsigned MSI is still privileged code: confirming does not prove its origin.
  - An automatic restore can fail too.
  - The backup covers the engine and its configuration, not your Linux data.
  - Do not delete the -Work folder before the restore is complete.
#>

[CmdletBinding()]
param(
    [ValidateSet("Menu", "Status", "Download", "DownloadNested", "Install", "Uninstall", "TestKvm")]
    [string]$Mode = "Menu",

    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$NestedTag = "wsl-3.0.5.107-c29618c0",

    [string]$Work = $PSScriptRoot,

    [string]$Distro = "Ubuntu-22.04",

    [ValidatePattern('^$|^[a-fA-F0-9]{64}$')]
    [string]$NestedSha256 = "",

    [Alias("WhatIf")]
    [switch]$DryRun
)

Set-StrictMode -Version 2
$ErrorActionPreference = "Stop"

if ($env:OS -ne "Windows_NT" -or -not [Environment]::Is64BitProcess) {
    throw "Use 64-bit PowerShell on Windows."
}

$Work = [IO.Path]::GetFullPath($Work)
$official = Join-Path $Work "wsl-official.msi"
$modified = Join-Path $Work "wsl-nested.msi"
$config = Join-Path $env:USERPROFILE ".wslconfig"
$stateFile = Join-Path $Work "state.json"
$rollbackMsi = Join-Path $Work "rollback-official.msi"
$wslExe = Join-Path $env:SystemRoot "System32\wsl.exe"
$msiExe = Join-Path $env:SystemRoot "System32\msiexec.exe"

# Releases of the modified build, and the SHA256 of the wsl.msi each one carries.
$nestedRepo = "julienmerconsulting/wsl-win10-nested-build"
$knownNested = @{
    "wsl-3.0.5.107-c29618c0" = "F1495F2E668285EDFC9D5FC7DB5C62A4116549DCCB148F2D14430C13639666EF"
}

$script:LogFile = $null
$script:RestartRequired = $false

# -- DISPLAY ----------------------------------------------------------------

function Banner([string]$Title) {
    Write-Host ""
    Write-Host ("  " + ("=" * 66)) -ForegroundColor DarkCyan
    Write-Host "    WSL / NESTED VIRTUALIZATION" -ForegroundColor Cyan
    Write-Host "    $Title" -ForegroundColor White
    Write-Host ("  " + ("=" * 66)) -ForegroundColor DarkCyan
}

function Say(
    [string]$Text,
    [ValidateSet("INFO", "OK", "WARN", "FAIL", "STEP")]
    [string]$Kind = "INFO"
) {
    $colors = @{
        INFO = "Gray"; OK = "Green"; WARN = "Yellow"
        FAIL = "Red"; STEP = "Cyan"
    }

    $line = "[{0:HH:mm:ss}] [{1}] {2}" -f (Get-Date), $Kind, $Text
    Write-Host "  $line" -ForegroundColor $colors[$Kind]

    if ($script:LogFile) {
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    }
}

function Confirm-Action([string]$Text, [string]$Word) {
    Write-Host ""
    Write-Host "  $Text" -ForegroundColor Yellow
    $answer = Read-Host "  Type exactly $Word to continue; Enter cancels"
    if ($answer -cne $Word) {
        Say "Operation cancelled." "WARN"
        return $false
    }
    return $true
}

function Require-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)

    if (-not $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )) {
        throw "Open PowerShell as administrator, with the same user account."
    }
}

function Get-UserSid {
    return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
}

function Get-BootId {
    return (Get-CimInstance Win32_OperatingSystem).
        LastBootUpTime.ToUniversalTime().ToString("o")
}

function With-Lock([scriptblock]$Action) {
    $mutex = [Threading.Mutex]::new(
        $false, "Global\WslNestedManagerOperation"
    )
    $owned = $false

    try {
        try {
            $owned = $mutex.WaitOne(0)
        }
        catch [Threading.AbandonedMutexException] {
            $owned = $true
        }

        if (-not $owned) {
            throw "Another instance of the manager is already working."
        }
        & $Action
    }
    finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Start-Log {
    New-Item -ItemType Directory -Path $Work -Force | Out-Null
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss-fff"
    $script:LogFile = Join-Path $Work "operation-$stamp.log"
    Say "Log: $script:LogFile"
}

# -- READING AND VALIDATION -------------------------------------------------

function Hash([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Config-Hash {
    if (Test-Path -LiteralPath $config -PathType Leaf) {
        return Hash $config
    }
    return "ABSENT"
}

function Version-Key([string]$Value) {
    $v = [version]$Value
    return "{0}.{1}.{2}.{3}" -f $v.Major, $v.Minor,
        [Math]::Max(0, $v.Build), [Math]::Max(0, $v.Revision)
}

function Installed-Wsl {
    $roots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"
    )

    $found = @(
        foreach ($root in $roots) {
            if (-not (Test-Path $root)) { continue }

            foreach ($key in Get-ChildItem $root) {
                $entry = Get-ItemProperty $key.PSPath
                $name = $entry.PSObject.Properties["DisplayName"]

                if ($name -and
                    $name.Value -eq "Windows Subsystem for Linux" -and
                    $entry.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') {

                    [pscustomobject]@{
                        Code = $entry.PSChildName
                        Version = [string]$entry.DisplayVersion
                    }
                }
            }
        }
    )

    if ($found.Count -gt 1) {
        throw "Several WSL MSI packages found. No automatic uninstall."
    }
    if ($found.Count -eq 1) { return $found[0] }
    return $null
}

function Read-State {
    if (-not (Test-Path -LiteralPath $stateFile)) { return $null }

    $s = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json

    if ($s.Schema -ne 1 -or
        $s.Computer -ne $env:COMPUTERNAME -or
        $s.UserSid -ne (Get-UserSid)) {
        throw "The restore state belongs to another machine, version or user."
    }
    return $s
}

function Save-State($State) {
    $temp = "$stateFile.tmp"
    $json = $State | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))

    if (Test-Path -LiteralPath $stateFile) {
        [IO.File]::Replace($temp, $stateFile, [NullString]::Value)
    }
    else {
        [IO.File]::Move($temp, $stateFile)
    }
}

function Set-Phase($State, [string]$Phase) {
    $State.Phase = $Phase
    Save-State $State
    Say $Phase "STEP"
}

function Read-Msi([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "MSI not found: $Path"
    }

    $installer = $null
    $db = $null
    $view = $null
    $record = $null

    try {
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $db = $installer.OpenDatabase([IO.Path]::GetFullPath($Path), 0)
        $properties = @{}

        foreach ($property in @(
            "ProductName", "ProductVersion", "ProductCode", "UpgradeCode"
        )) {
            $view = $db.OpenView(
                "SELECT ``Value`` FROM ``Property`` WHERE ``Property``='$property'"
            )
            [void]$view.Execute()
            $record = $view.Fetch()

            if (-not $record) { throw "MSI property missing: $property" }
            $properties[$property] = [string]$record.StringData(1)

            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($record)
            $record = $null
            [void]$view.Close()
            [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
            $view = $null
        }

        if ($properties.ProductName -ne "Windows Subsystem for Linux") {
            throw "This package is not a recognised WSL MSI: $Path"
        }
        if ($properties.ProductCode -notmatch '^\{[0-9A-Fa-f-]{36}\}$') {
            throw "Invalid MSI ProductCode."
        }

        $signature = Get-AuthenticodeSignature -LiteralPath $Path

        return [pscustomobject]@{
            Path = $Path
            Code = $properties.ProductCode
            Version = $properties.ProductVersion
            UpgradeCode = $properties.UpgradeCode
            Hash = Hash $Path
            Signature = $signature
        }
    }
    finally {
        foreach ($item in @($record, $view, $db, $installer)) {
            if ($null -ne $item -and
                [Runtime.InteropServices.Marshal]::IsComObject($item)) {
                [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($item)
            }
        }
    }
}

function Assert-Official($Info) {
    $sig = $Info.Signature
    if ($sig.Status -ne "Valid" -or
        -not $sig.SignerCertificate -or
        $sig.SignerCertificate.Subject -notmatch
            '(^|,\s*)O=Microsoft Corporation(,|$)') {
        throw "The official MSI does not carry a valid Microsoft signature."
    }
}

function Assert-Rollback($State) {
    $info = Read-Msi $rollbackMsi
    Assert-Official $info

    if ($info.Hash -ne $State.OfficialHash -or
        $info.Code -ne $State.OriginalCode -or
        (Version-Key $info.Version) -ne (Version-Key $State.OriginalVersion)) {
        throw "The rollback MSI no longer matches the backup."
    }
}

# -- CONFIGURATION ----------------------------------------------------------

function Enable-NestedText([string]$Text) {
    $newline = "`r`n"
    if ($Text -and -not $Text.Contains("`r`n")) { $newline = "`n" }

    $lines = [Collections.Generic.List[string]]::new()
    if ($Text.Length -gt 0) {
        $lines.AddRange([string[]]($Text -split '\r?\n'))
    }

    $sections = @(
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\[wsl2\]\s*(?:[#;].*)?$') { $i }
        }
    )

    if ($sections.Count -gt 1) {
        throw "Several [wsl2] sections: fix .wslconfig before going on."
    }

    if ($sections.Count -eq 0) {
        if ($lines.Count -gt 0) { $lines.Add("") }
        $lines.Add("[wsl2]")
        $lines.Add("nestedVirtualization=true")
    }
    else {
        $start = $sections[0]
        $end = $lines.Count

        for ($i = $start + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*\[') { $end = $i; break }
        }

        for ($i = $end - 1; $i -gt $start; $i--) {
            if ($lines[$i] -match '^\s*nestedVirtualization\s*=') {
                $lines.RemoveAt($i)
            }
        }
        $lines.Insert($start + 1, "nestedVirtualization=true")
    }

    return (($lines -join $newline).TrimEnd("`r", "`n") + $newline)
}

function Write-AtomicBytes([string]$Path, [byte[]]$Bytes) {
    $temp = "$Path.wsl-nested-$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllBytes($temp, $Bytes)
        if (Test-Path -LiteralPath $Path) {
            [IO.File]::Replace($temp, $Path, [NullString]::Value)
        }
        else {
            [IO.File]::Move($temp, $Path)
        }
    }
    finally {
        if (Test-Path -LiteralPath $temp) {
            Remove-Item -LiteralPath $temp -Force
        }
    }
}

function Restore-Config($State) {
    # Also keeps any change made since the install.
    if (Test-Path -LiteralPath $config -PathType Leaf) {
        $copy = Join-Path $Work (
            "wslconfig-before-restore-{0}.bak" -f
            [guid]::NewGuid().ToString("N")
        )
        Copy-Item -LiteralPath $config -Destination $copy
        Say "Current configuration kept: $copy"
    }

    if ($State.ConfigExisted) {
        Write-AtomicBytes $config (
            [Convert]::FromBase64String($State.ConfigBase64)
        )
    }
    elseif (Test-Path -LiteralPath $config) {
        Remove-Item -LiteralPath $config -Force
    }

    Say "Initial configuration restored." "OK"
}

# -- WINDOWS EXECUTION ------------------------------------------------------

function Stop-Wsl {
    Say "Stopping WSL distributions and the processes they host." "STEP"
    & $wslExe --shutdown
    if ($LASTEXITCODE -ne 0) {
        throw "wsl --shutdown failed: code $LASTEXITCODE."
    }
}

function Run-Msi(
    [ValidateSet("Install", "Remove")]
    [string]$Action,
    [string]$Target,
    [switch]$Repair
) {
    if ($Target.Contains('"')) { throw "Invalid MSI argument." }

    $stamp = Get-Date -Format "yyyyMMdd-HHmmss-fff"
    $log = Join-Path $Work "msi-$Action-$stamp.log"

    if ($Action -eq "Remove") {
        if ($Target -notmatch '^\{[0-9A-Fa-f-]{36}\}$') {
            throw "Invalid product code: uninstall refused."
        }
        $arguments = "/x $Target"
    }
    else {
        $arguments = "/i `"$Target`""
        if ($Repair) { $arguments += " REINSTALL=ALL REINSTALLMODE=vomus" }
    }

    $arguments += " /qb /norestart REBOOT=ReallySuppress /L*v `"$log`""
    Say "MSI $Action; log: $log" "STEP"

    $process = Start-Process -FilePath $msiExe -ArgumentList $arguments `
        -Wait -PassThru

    $code = $process.ExitCode
    Say "Windows Installer exit code: $code"

    if ($code -in 3010, 1641) {
        $script:RestartRequired = $true
        return $code
    }
    if ($code -ne 0) {
        throw "MSI failed ($code). See $log"
    }
    return 0
}

function Require-RebootBeforeContinuing($State, [int]$Code) {
    if ($Code -in 3010, 1641) {
        $State.WaitBoot = Get-BootId
        Set-Phase $State "RebootRequired"
        throw "Reboot required. Restart Windows, then run -Mode Uninstall to restore."
    }
}

function Check-RebootGate($State) {
    if ($State.WaitBoot -and $State.WaitBoot -eq (Get-BootId)) {
        throw "Windows must be restarted before the recovery."
    }
}

function Restore-Core($State) {
    Check-RebootGate $State
    Assert-Rollback $State
    $current = Installed-Wsl

    if ($current -and
        $current.Code -notin @($State.OriginalCode, $State.NestedCode)) {
        throw "Another WSL package is installed. Automatic restore refused."
    }

    if ($current) { Stop-Wsl }

    if ($current -and $current.Code -ne $State.OriginalCode) {
        Set-Phase $State "RemovingNested"
        $rc = Run-Msi Remove $current.Code
        Require-RebootBeforeContinuing $State $rc
    }

    Set-Phase $State "RestoringOfficial"
    $repair = $current -and $current.Code -eq $State.OriginalCode
    $rc = Run-Msi Install $rollbackMsi -Repair:$repair

    $installed = Installed-Wsl
    if (-not $installed -or $installed.Code -ne $State.OriginalCode -or
        (Version-Key $installed.Version) -ne (Version-Key $State.OriginalVersion)) {
        throw "The expected official package is not confirmed in the registry."
    }

    Restore-Config $State
    $State.WaitBoot = ""
    Set-Phase $State "Restored"

    Say "Official WSL $($State.OriginalVersion) restored." "OK"
    if ($rc -in 3010, 1641) {
        Say "Restart Windows before starting WSL again." "WARN"
    }
}

# -- ACTIONS ----------------------------------------------------------------

function Show-Status {
    Banner "Local status - no distribution started"
    $current = Installed-Wsl
    $state = Read-State

    if ($current) { Say "WSL installed: $($current.Version)" }
    else { Say "No WSL MSI package found." "WARN" }

    Say "Account/configuration: $env:USERPROFILE"
    Say "Working folder       : $Work"

    foreach ($path in @($official, $modified)) {
        $present = Test-Path -LiteralPath $path -PathType Leaf
        Say ("{0}: {1}" -f [IO.Path]::GetFileName($path),
            $(if ($present) { "present" } else { "missing" }))
    }

    if ($state) { Say "Last phase: $($state.Phase)" }
    if (Test-Path -LiteralPath $config -PathType Leaf) {
        Say ".wslconfig present."
    }
    else {
        Say ".wslconfig missing."
    }
}

function Download-Official {
    if ($DryRun) {
        Say "DRY RUN: download the Microsoft MSI of the original version." "WARN"
        return
    }

    With-Lock {
        $state = Read-State
        $installed = Installed-Wsl

        if ($state -and $state.Phase -ne "Restored") {
            $version = $state.OriginalVersion
        }
        elseif ($installed) {
            $version = $installed.Version
        }
        else {
            throw "Original official version not found."
        }

        $version = Version-Key $version
        $tag = $version -replace '\.0$', ''
        $asset = "wsl.$version.x64.msi"
        $uri = "https://github.com/microsoft/WSL/releases/download/$tag/$asset"

        $sizeText = "unknown size"
        $oldTlsHead = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol =
                $oldTlsHead -bor [Net.SecurityProtocolType]::Tls12
            $head = Invoke-WebRequest -Uri $uri -Method Head -UseBasicParsing
            $length = @($head.Headers["Content-Length"])[0]
            if ($length) { $sizeText = "{0:N1} MB" -f ([double]$length / 1MB) }
        }
        catch { }
        finally {
            [Net.ServicePointManager]::SecurityProtocol = $oldTlsHead
        }

        if (-not (Confirm-Action "Download $asset ($sizeText) from Microsoft/GitHub?" "DOWNLOAD")) {
            return
        }

        Start-Log
        $temp = Join-Path $Work "download-$([guid]::NewGuid().ToString('N')).msi"
        $oldTls = [Net.ServicePointManager]::SecurityProtocol

        try {
            [Net.ServicePointManager]::SecurityProtocol =
                $oldTls -bor [Net.SecurityProtocolType]::Tls12

            Invoke-WebRequest -Uri $uri -OutFile $temp -UseBasicParsing
            $info = Read-Msi $temp
            Assert-Official $info

            if ((Version-Key $info.Version) -ne $version) {
                throw "The downloaded version does not match the requested one."
            }

            Move-Item -LiteralPath $temp -Destination $official -Force
            Say "Official MSI verified: $official" "OK"
            Say "SHA256: $($info.Hash)"
        }
        finally {
            [Net.ServicePointManager]::SecurityProtocol = $oldTls
            if (Test-Path -LiteralPath $temp) {
                Remove-Item -LiteralPath $temp -Force
            }
            $script:LogFile = $null
        }
    }
}

function Download-Nested {
    $uri = "https://github.com/$nestedRepo/releases/download/$NestedTag/wsl.msi"

    if ($DryRun) {
        Say "DRY RUN: download the modified build of release $NestedTag and check its SHA256." "WARN"
        Say $uri "STEP"
        return
    }

    With-Lock {
        $state = Read-State
        if ($state -and $state.Phase -ne "Restored") {
            throw "A session already exists ($($state.Phase)). Its build is never replaced."
        }
        if (Test-Path -LiteralPath $modified) {
            throw "wsl-nested.msi already exists in $Work. Move it away or use a fresh -Work folder."
        }

        # An explicit -NestedSha256 wins; otherwise the hash recorded for this release.
        $expected = $NestedSha256
        if (-not $expected -and $knownNested.ContainsKey($NestedTag)) {
            $expected = $knownNested[$NestedTag]
        }
        if (-not $expected) {
            throw "No SHA256 is recorded for release $NestedTag. Pass -NestedSha256 from a trusted source."
        }
        $expected = $expected.ToUpperInvariant()

        $sizeText = "unknown size"
        $oldTlsHead = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol =
                $oldTlsHead -bor [Net.SecurityProtocolType]::Tls12
            $head = Invoke-WebRequest -Uri $uri -Method Head -UseBasicParsing
            $length = @($head.Headers["Content-Length"])[0]
            if ($length) { $sizeText = "{0:N1} MB" -f ([double]$length / 1MB) }
        }
        catch { }
        finally {
            [Net.ServicePointManager]::SecurityProtocol = $oldTlsHead
        }

        if (-not (Confirm-Action "Download the unsigned wsl.msi ($sizeText) of release $NestedTag from GitHub?" "DOWNLOAD")) {
            return
        }

        Start-Log
        $temp = Join-Path $Work "download-$([guid]::NewGuid().ToString('N')).msi"
        $oldTls = [Net.ServicePointManager]::SecurityProtocol

        try {
            [Net.ServicePointManager]::SecurityProtocol =
                $oldTls -bor [Net.SecurityProtocolType]::Tls12

            Invoke-WebRequest -Uri $uri -OutFile $temp -UseBasicParsing

            $actual = Hash $temp
            if ($actual -ne $expected) {
                throw "SHA256 mismatch. Expected $expected, got $actual. The file was discarded."
            }

            $info = Read-Msi $temp
            Move-Item -LiteralPath $temp -Destination $modified
            Say "Build verified: $modified" "OK"
            Say "Version: $($info.Version)   ProductCode: $($info.Code)"
            Say "SHA256: $actual"
        }
        finally {
            [Net.ServicePointManager]::SecurityProtocol = $oldTls
            if (Test-Path -LiteralPath $temp) {
                Remove-Item -LiteralPath $temp -Force
            }
            $script:LogFile = $null
        }
    }
}

function Install-Nested {
    Banner "Installing the modified build"

    if ($DryRun) {
        Say "DRY RUN - no write, WSL is not stopped." "WARN"
        @(
            "Check both MSIs: version, identity and signatures.",
            "Ask for confirmation; keep the official MSI and .wslconfig.",
            "Stop WSL; remove the official package; install the build.",
            "Enable nestedVirtualization in [wsl2].",
            "On failure: try to go back to the official version; keep the logs."
        ) | ForEach-Object { Say $_ "STEP" }
        return
    }

    Require-Admin

    With-Lock {
        $previous = Read-State
        if ($previous -and $previous.Phase -ne "Restored") {
            throw "A session already exists ($($previous.Phase)). Use Uninstall/recovery."
        }

        $current = Installed-Wsl
        if (-not $current) {
            throw "No WSL MSI installed. Use the recovery if a session exists."
        }

        $stock = Read-Msi $official
        $custom = Read-Msi $modified
        Assert-Official $stock

        if ($stock.Code -ne $current.Code -or
            (Version-Key $stock.Version) -ne (Version-Key $current.Version)) {
            throw "The official MSI does not exactly match the WSL currently installed."
        }
        if (-not $stock.UpgradeCode -or
            $stock.UpgradeCode -ne $custom.UpgradeCode) {
            throw "The two MSIs do not belong to the same WSL family."
        }
        if ($stock.Code -eq $custom.Code) {
            throw "Both MSIs share their ProductCode: ambiguous switch, refused."
        }
        if ($NestedSha256 -and $custom.Hash -ne $NestedSha256) {
            throw "The build's SHA256 does not match the one given."
        }
        if ($custom.Signature.Status -notin "Valid", "NotSigned") {
            throw "Invalid build signature: $($custom.Signature.Status)."
        }

        # Validate the configuration before any uninstall.
        $originalText = ""
        $existed = Test-Path -LiteralPath $config -PathType Leaf
        if ($existed) { $originalText = [IO.File]::ReadAllText($config) }
        $newText = Enable-NestedText $originalText
        $configHashBefore = Config-Hash

        Say "Official: $($stock.Version) -> build: $($custom.Version)"
        Say "Build SHA256: $($custom.Hash)"
        Say "Build signature: $($custom.Signature.Status)"
        Say "Running Linux/WSL processes will be stopped." "WARN"
        Say "On failure, the script will try to put the official MSI back." "WARN"

        if ($custom.Signature.Status -eq "NotSigned") {
            if (-not (Confirm-Action `
                "This unsigned build will run administrator code. Confirm where it comes from." `
                "TRUSTED BUILD")) {
                return
            }
        }

        if (-not (Confirm-Action "Install this build and allow going back to the official version on failure?" "INSTALL")) {
            return
        }

        # Check again after waiting for the user.
        if ((Hash $official) -ne $stock.Hash -or
            (Hash $modified) -ne $custom.Hash -or
            (Config-Hash) -ne $configHashBefore) {
            throw "A file changed during the confirmation. Run the checks again."
        }

        Start-Log
        $state = $null
        $destructiveStarted = $false
        $script:RestartRequired = $false

        try {
            if ($previous) {
                Copy-Item -LiteralPath $stateFile -Destination (
                    Join-Path $Work "history-$([guid]::NewGuid().ToString('N')).json"
                )
            }

            Copy-Item -LiteralPath $official -Destination $rollbackMsi -Force

            $base64 = ""
            if ($existed) {
                $base64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($config))
            }

            $state = [pscustomobject]@{
                Schema = 1
                Computer = $env:COMPUTERNAME
                UserSid = Get-UserSid
                Created = (Get-Date).ToString("o")
                Phase = "Prepared"
                OriginalCode = $stock.Code
                OriginalVersion = $stock.Version
                OfficialHash = $stock.Hash
                NestedCode = $custom.Code
                NestedVersion = $custom.Version
                NestedHash = $custom.Hash
                ConfigExisted = $existed
                ConfigBase64 = $base64
                WaitBoot = ""
            }

            Save-State $state
            Assert-Rollback $state
            Stop-Wsl

            # The rollback copy is already in place before this step.
            Set-Phase $state "RemovingOfficial"
            $destructiveStarted = $true
            $rc = Run-Msi Remove $current.Code
            Require-RebootBeforeContinuing $state $rc

            if ((Hash $modified) -ne $state.NestedHash) {
                throw "The build changed before the install."
            }

            Set-Phase $state "InstallingNested"
            $rc = Run-Msi Install $modified

            $installed = Installed-Wsl
            if (-not $installed -or $installed.Code -ne $state.NestedCode) {
                throw "The expected build is not confirmed in the registry."
            }

            Write-AtomicBytes $config (
                [Text.UTF8Encoding]::new($false).GetBytes($newText)
            )

            Set-Phase $state "Active"
            Say "Build installed; nestedVirtualization=true." "OK"

            if ($rc -in 3010, 1641) {
                Say "Restart Windows before the KVM test." "WARN"
            }
            else {
                Say "Use the Test KVM menu entry to check that a VM can be created."
            }
        }
        catch {
            $initialError = $_.Exception.Message
            Say $initialError "FAIL"

            if ($destructiveStarted -and -not $script:RestartRequired) {
                Say "Trying to restore the official version..." "WARN"
                try {
                    Restore-Core $state
                }
                catch {
                    Say "RESTORE NOT COMPLETE: $($_.Exception.Message)" "FAIL"
                    Say "Keep $Work; run -Mode Uninstall again to recover." "WARN"
                }
            }
            elseif ($destructiveStarted) {
                Say "Restart Windows, then run -Mode Uninstall." "WARN"
            }

            throw "Install not complete: $initialError"
        }
        finally {
            $script:LogFile = $null
        }
    }
}

function Uninstall-Nested {
    Banner "Back to official / recovery"

    if ($DryRun) {
        Say "DRY RUN: check the backup, put the official MSI back, restore .wslconfig." "WARN"
        return
    }

    Require-Admin

    With-Lock {
        $state = Read-State
        if (-not $state) {
            throw "No state.json: automatic restore impossible."
        }
        if ($state.Phase -eq "Restored") {
            Say "The session is already marked as restored. Check the local status." "OK"
            return
        }

        Check-RebootGate $state
        Assert-Rollback $state

        Say "Version to restore: $($state.OriginalVersion)"
        Say "The initial configuration will be restored; the current one will be copied aside." "WARN"

        if (-not (Confirm-Action "Restore the official WSL engine and its initial configuration?" "RESTORE")) {
            return
        }

        Start-Log
        $script:RestartRequired = $false
        try { Restore-Core $state }
        finally { $script:LogFile = $null }
    }
}

function Test-Kvm {
    Banner "KVM functional test"

    if ($DryRun) {
        Say "DRY RUN: start $Distro and test an empty KVM VM." "WARN"
        return
    }

    if (-not (Confirm-Action `
        "Start $Distro and test KVM as root, with no disk and no guest OS?" `
        "TEST")) {
        return
    }

    $python = @'
import os
import sys
import fcntl

fds = []
try:
    kvm = os.open("/dev/kvm", os.O_RDWR)
    fds.append(kvm)
    version = fcntl.ioctl(kvm, 0xAE00, 0)
    print("KVM API:", version)
    if version != 12:
        raise RuntimeError("Unexpected KVM API version")

    vm = fcntl.ioctl(kvm, 0xAE01, 0)
    fds.append(vm)

    vcpu = fcntl.ioctl(vm, 0xAE41, 0)
    fds.append(vcpu)
    print("OK: KVM VM and vCPU created.")
    print("Booting a real guest OS is not tested here.")
except Exception as error:
    print("KVM FAILED:", error)
    sys.exit(1)
finally:
    for fd in reversed(fds):
        os.close(fd)
'@

    $oldUtf8 = $env:WSL_UTF8
    try {
        $env:WSL_UTF8 = "1"
        $python | & $wslExe -d $Distro -u root -- python3 -
        if ($LASTEXITCODE -ne 0) {
            throw "KVM test failed, or Python 3 missing in $Distro."
        }
    }
    finally {
        $env:WSL_UTF8 = $oldUtf8
    }
}

function Invoke-Mode([string]$Selected) {
    switch ($Selected) {
        "Status"    { Show-Status }
        "Download"  { Download-Official }
        "DownloadNested" { Download-Nested }
        "Install"   { Install-Nested }
        "Uninstall" { Uninstall-Nested }
        "TestKvm"   { Test-Kvm }
    }
}

# -- ENTRY ------------------------------------------------------------------

if ($Mode -ne "Menu") {
    try {
        Invoke-Mode $Mode
    }
    catch {
        Say $_.Exception.Message "FAIL"
        exit 1
    }
    return
}

while ($true) {
    Clear-Host
    Banner "Choose an action"
    Write-Host "    1   Local status                no distribution started"
    Write-Host "    2   Download the official MSI"
    Write-Host "    3   Simulate the install"
    Write-Host "    4   Install the build           confirmation required" -ForegroundColor Yellow
    Write-Host "    5   Simulate going back to official"
    Write-Host "    6   Restore / recover           confirmation required" -ForegroundColor Green
    Write-Host "    7   Test KVM in $Distro"
    Write-Host "    8   Download the modified build  release $NestedTag"
    Write-Host "    Q   Quit"
    Write-Host ""

    $choice = (Read-Host "  Choice").Trim().ToUpperInvariant()
    if ($choice -eq "Q") { break }

    # Keep the global -DryRun: no menu entry can bypass it.
    $initialDryRun = [bool]$DryRun

    try {
        switch ($choice) {
            "1" { Show-Status }
            "2" { Download-Official }
            "3" { $DryRun = $true; Install-Nested }
            "4" { Install-Nested }
            "5" { $DryRun = $true; Uninstall-Nested }
            "6" { Uninstall-Nested }
            "7" { Test-Kvm }
            "8" { Download-Nested }
            default { Say "Unknown choice." "WARN" }
        }
    }
    catch {
        Say $_.Exception.Message "FAIL"
    }
    finally {
        $DryRun = $initialDryRun
        $script:LogFile = $null
    }

    [void](Read-Host "`n  Enter to go back to the menu")
}
