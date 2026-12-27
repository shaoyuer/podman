#Requires -Version 7.0
<#
.SYNOPSIS
  Prepare ONLY a dedicated disposable Windows VM for nested Hyper-V testing.
.DESCRIPTION
  Run inside the dedicated Windows guest, not on the outer workstation.
  Never installs Hyper-V, edits the outer host, resets existing registrations,
  or creates a virtual machine. Only after explicit acknowledgement and
  safety checks, invoke the bundled Podman hyperv-prep once inside the guest.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$ExpectedComputerName,
    [switch]$ConfirmDisposableGuest,
    [string]$PodmanPath = (Join-Path $PSScriptRoot 'podman.exe')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Windows and PowerShell 7 are required.' }
if (-not $ConfirmDisposableGuest) { throw 'Explicitly acknowledge the dedicated disposable guest with -ConfirmDisposableGuest.' }
if ($env:COMPUTERNAME -ine $ExpectedComputerName) { throw 'Computer name does not match the intended guest.' }

$system = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
if ($system.Manufacturer -ne 'Microsoft Corporation' -or $system.Model -ne 'Virtual Machine') {
    throw 'This computer does not identify as a Microsoft Hyper-V virtual machine. Refusing to prepare an outer/physical host.'
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run an elevated PowerShell 7 session INSIDE the dedicated guest as the same user who will run the tests.'
}
if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
    throw 'Install and enable Hyper-V inside this dedicated guest first, then reboot it. No feature was installed by this script.'
}
if (@(Get-VM -ErrorAction Stop).Count -ne 0) {
    throw 'This guest already owns nested VMs. Refusing to prepare a non-empty host.'
}
$processes = @(Get-Process | Where-Object { $_.ProcessName -match '^(Docker Desktop|com\.docker.*|dockerd|podman|gvproxy|win-sshproxy)$' })
if ($processes.Count -ne 0) { throw 'Docker or Podman processes are running in this guest.' }
$pipeNames = @([IO.Directory]::GetFiles('\\.\pipe\') | ForEach-Object { $_.Substring('\\.\pipe\'.Length) })
if (@($pipeNames | Where-Object { $_ -in @('docker_engine','dockerDesktopLinuxEngine','dockerDesktopWindowsEngine') }).Count -ne 0) {
    throw 'Docker API pipes are present. Use an unused guest.'
}
$config = Join-Path $env:USERPROFILE '.config\containers\podman\machine'
if ((Test-Path -LiteralPath $config -PathType Container) -and @(Get-ChildItem -LiteralPath $config -Recurse -File -Filter '*.json').Count -ne 0) {
    throw 'This guest already has Podman machine configurations.'
}
$lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
if (Test-Path -LiteralPath $lxss) {
    foreach ($key in @(Get-ChildItem -LiteralPath $lxss)) {
        $values = Get-ItemProperty -LiteralPath $key.PSPath
        if ($values.PSObject.Properties['DistributionName'] -and $values.DistributionName -like 'podman-*') {
            throw 'An existing Podman WSL distribution was found. Use a clean guest.'
        }
    }
}
$hvsock = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\GuestCommunicationServices'
if (-not (Test-Path -LiteralPath $hvsock)) { throw 'Guest Hyper-V Socket service registry is unavailable. Check whether nested Hyper-V is functioning.' }
foreach ($key in @(Get-ChildItem -LiteralPath $hvsock)) {
    $values = Get-ItemProperty -LiteralPath $key.PSPath
    if ($values.PSObject.Properties['ToolName'] -and $values.ToolName -eq 'podman') {
        if (-not $values.PSObject.Properties['KeepAfterMachineRemove'] -or $values.KeepAfterMachineRemove -eq 0) {
            throw 'Nonpersistent Podman HVSock entries are already present. Do not reset them with this tool.'
        }
    }
}

$podman = (Resolve-Path -LiteralPath $PodmanPath).ProviderPath
$manifestPath = Join-Path (Split-Path -Parent $podman) 'manifest.json'
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'Use the unmodified portable CI bundle with manifest.json.' }
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$expected = $manifest.sha256.PSObject.Properties['podman.exe']
if ($null -eq $expected -or (Get-FileHash -LiteralPath $podman -Algorithm SHA256).Hash -ne $expected.Value) {
    throw 'Podman executable hash differs from the bundle manifest.'
}

if ($PSCmdlet.ShouldProcess($ExpectedComputerName, 'Prepare persistent Podman Network/Events HVSock services and Hyper-V Administrators membership ONLY in this disposable guest')) {
    # --mounts=0 creates Network and Events only. Guest test VM volumes are
    # explicitly disabled. Do not reset all services or change the outer host.
    & $podman system hyperv-prep --mounts=0
    if ($LASTEXITCODE -ne 0) { throw "Guest-only hyperv-prep failed with exit code $LASTEXITCODE." }
    Write-Host 'Guest preparation finished. Sign out and back in to refresh group membership.'
    Write-Host 'Then open a non-elevated PowerShell 7 session INSIDE this guest and run:'
    Write-Host '.\Test-WindowsPipePolicy.ps1 -Run -Provider hyperv -RequireHyperVGuest'
}
