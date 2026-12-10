# Installs mBridge on a Windows PC: compiles it, starts it, and sets it to start at login.
# Run it with one command (PowerShell):
#   irm https://raw.githubusercontent.com/iMacMax/mBridge/main/pc/install.ps1 | iex
#
# Run as administrator, it also lets mBridge answer "Do you want to allow this app to make changes?" prompts:
# it signs mBridge with a certificate made on this PC, installs it in Program Files with UI access
# (Windows only allows that for signed programs there), and shows those prompts on the normal screen
# instead of the dimmed one, which no program can touch.
$ErrorActionPreference = "Stop"

$repo = "https://raw.githubusercontent.com/iMacMax/mBridge/main/pc"
$dir = Join-Path $env:LOCALAPPDATA "mBridge"
$files = "Program.cs", "Controller.cs", "Native.cs", "Audio.cs"
$sources = $files | ForEach-Object { Join-Path $dir $_ }
$csc = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

New-Item -ItemType Directory -Force $dir | Out-Null
Get-Process mBridge -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 500

# next to this script when run from a download, otherwise fetched from GitHub
foreach ($file in $files) {
    if ($PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot $file))) {
        Copy-Item (Join-Path $PSScriptRoot $file) (Join-Path $dir $file) -Force
    } else {
        Invoke-WebRequest "$repo/$file" -OutFile (Join-Path $dir $file) -UseBasicParsing
    }
}

$built = Join-Path $dir "mBridge.exe"
if ($admin) {
    # UI access: lets mBridge click and type into windows that run with more rights, like the allow-changes prompt
    $manifest = Join-Path $dir "mBridge.manifest"
    Set-Content $manifest -Encoding UTF8 @'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security><requestedPrivileges><requestedExecutionLevel level="asInvoker" uiAccess="true"/></requestedPrivileges></security>
  </trustInfo>
</assembly>
'@
    & $csc /nologo /target:winexe /optimize "/out:$built" "/win32manifest:$manifest" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll $sources
} else {
    & $csc /nologo /target:winexe /optimize "/out:$built" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll $sources
}
if ($LASTEXITCODE -ne 0) { throw "Build failed" }

$exe = $built
if ($admin) {
    # a certificate made on this PC and trusted only here; its private key can't be copied off
    $cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -eq "CN=mBridge Local Signing" } | Select-Object -First 1
    if (-not $cert) {
        $cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=mBridge Local Signing" -CertStoreLocation Cert:\LocalMachine\My -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddYears(10)
    }
    foreach ($storeName in "Root", "TrustedPublisher") {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store($storeName, "LocalMachine")
        $store.Open("ReadWrite")
        if (-not ($store.Certificates | Where-Object { $_.Thumbprint -eq $cert.Thumbprint })) { $store.Add($cert) }
        $store.Close()
    }

    $programDir = Join-Path $env:ProgramFiles "mBridge"
    New-Item -ItemType Directory -Force $programDir | Out-Null
    $exe = Join-Path $programDir "mBridge.exe"
    Copy-Item $built $exe -Force
    $signed = Set-AuthenticodeSignature -FilePath $exe -Certificate $cert -HashAlgorithm SHA256
    if ($signed.Status -ne "Valid") { throw "Signing failed: $($signed.StatusMessage)" }

    # show allow-changes prompts on the normal screen, where mBridge can reach them
    Set-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" -Name PromptOnSecureDesktop -Value 0 -Type DWord
}

# Wi-Fi at full speed: power saving naps the radio between packets, which makes sound and the mouse arrive late.
# Wireless Adapter Settings > Power Saving Mode = Maximum Performance, plugged in and on battery.
try {
    powercfg /setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 0 | Out-Null
    powercfg /setdcvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 0 | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null
} catch { }
# and stop Windows switching the Wi-Fi adapter off to save power (needs administrator)
if ($admin) {
    # Mark mBridge's packets as "voice" (DSCP 46), so Wi-Fi sends them ahead of downloads and streams.
    # Outside a company network Windows only applies such marks with "Do not use NLA" set.
    try {
        $qos = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\QoS"
        New-Item -Path $qos -Force | Out-Null
        Set-ItemProperty $qos -Name "Do not use NLA" -Value "1" -Type String
        Remove-NetQosPolicy -Name "mBridge" -Confirm:$false -ErrorAction SilentlyContinue
        New-NetQosPolicy -Name "mBridge" -AppPathNameMatchCondition "mBridge.exe" -DSCPAction 46 -NetworkProfile All | Out-Null
    } catch { Write-Host "Couldn't set Wi-Fi priority: $_" }

    try {
        Get-NetAdapter -Physical | Where-Object { $_.Status -eq "Up" -and ($_.NdisPhysicalMedium -eq 9 -or $_.InterfaceDescription -match "Wi-?Fi|Wireless|802\.11") } |
            ForEach-Object { Disable-NetAdapterPowerManagement -Name $_.Name -NoRestart -ErrorAction SilentlyContinue }
    } catch { }
}

# lets the Mac reach this PC; skipped quietly when not running as administrator
try {
    Remove-NetFirewallRule -DisplayName "mBridge" -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName "mBridge" -Direction Inbound -Program $exe -Action Allow -Profile Private,Domain | Out-Null
} catch { }

Set-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -Name mBridge -Value "`"$exe`""
# started through Explorer, so it runs as you and not as administrator even from an administrator window
Start-Process explorer.exe "`"$exe`""
Write-Host "mBridge installed. Look for the monitor icon in the system tray."
if ($admin) {
    Write-Host "mBridge can now answer allow-changes prompts. To undo that: set PromptOnSecureDesktop back to 1 in"
    Write-Host "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System."
} else {
    Write-Host "Run this as administrator to let mBridge answer allow-changes prompts."
    Write-Host "If Windows asks about the firewall, allow it on Private networks."
}
