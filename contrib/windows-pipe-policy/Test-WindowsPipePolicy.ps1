#Requires -Version 7.0
<#
.SYNOPSIS
  Isolated integration tests for the downstream Windows named-pipe policy.
.DESCRIPTION
  Never installs Podman, changes PATH, changes Docker contexts, or resets
  existing machines. -Run is required to create a temporary test machine.
  Global alias and crash recovery exercises require explicit opt-in.
#>
[CmdletBinding()]
param(
    [ValidateSet('wsl', 'hyperv', 'both')]
    [string]$Provider = 'wsl',
    [string]$PodmanPath = (Join-Path $PSScriptRoot 'podman.exe'),
    [string]$ReportDirectory,
    [string]$SandboxParent = ([IO.Path]::GetTempPath()),
    [switch]$Run,
    [switch]$SelfTest,
    [switch]$CrashRecovery,
    [switch]$TestGlobalAliasOnIsolatedHost,
    [switch]$KeepSandbox,
    [switch]$IncludeAllPipes,
    [switch]$RequireHyperVGuest,
    [ValidateRange(1, 16)][int]$CPUs = 2,
    [ValidateRange(1024, 32768)][int]$MemoryMiB = 2048,
    [ValidateRange(10, 100)][int]$DiskGiB = 20
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'This script requires Windows and PowerShell 7.' }
if ($Run -and $SelfTest) { throw 'Choose -Run or -SelfTest, not both.' }
if (($CrashRecovery -or $TestGlobalAliasOnIsolatedHost) -and -not $Run) {
    throw 'Optional VM tests require -Run.'
}

$script:Checks = [System.Collections.Generic.List[object]]::new()
$script:Commands = [System.Collections.Generic.List[object]]::new()
$script:RunId = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$script:Bundle = $null
$script:WslExe = Join-Path ([Environment]::SystemDirectory) 'wsl.exe'
$script:CurlExe = Join-Path ([Environment]::SystemDirectory) 'curl.exe'
$script:WatchedPipes = @('docker_engine', 'dockerDesktopLinuxEngine', 'dockerDesktopWindowsEngine')
$script:ProtectedPodmanPipes = @()
$script:ObservationContext = $null
$script:GuestIsolation = $false
$script:Root = $null
$script:RootCreated = $false
$script:ReportCreated = $false
$script:BundleCommit = $null

function Add-Check {
    param([string]$Name, [string]$Status, [string]$Detail = '')
    $script:Checks.Add([pscustomobject]@{ name = $Name; status = $Status; detail = $Detail })
    Write-Host "[$Status] $Name - $Detail"
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Test-InDirectory {
    param([string]$Path, [string]$Directory)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [IO.Path]::IsPathFullyQualified($Path)) { return $false }
    $root = [IO.Path]::GetFullPath($Directory).TrimEnd('\') + '\'
    $full = [IO.Path]::GetFullPath($Path)
    return $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
}

function Convert-NativeOutput {
    param([byte[]]$Bytes, [bool]$Wsl = $false)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    $unicode = $Bytes.Length -ge 2 -and $Bytes[0] -eq 255 -and $Bytes[1] -eq 254
    # The redirected WSL CLI can return UTF-16LE without a BOM. In particular,
    # the CR/LF of quiet listings always contains a NUL in that encoding.
    if ($Wsl -and -not $unicode -and $Bytes.Length % 2 -eq 0) {
        for ($i = 1; $i -lt $Bytes.Length; $i += 2) {
            if ($Bytes[$i] -eq 0) { $unicode = $true; break }
        }
    }
    $encoding = if ($unicode) { [Text.Encoding]::Unicode } else { [Text.Encoding]::UTF8 }
    return $encoding.GetString($Bytes).TrimStart([char]0xFEFF)
}

function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$Exe,
        [Parameter(Mandatory)][string[]]$Arguments,
        [hashtable]$Environment,
        [int]$TimeoutSeconds = 120,
        [switch]$AllowFailure,
        [string]$ObservationLabel
    )
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.FileName = $Exe
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.RedirectStandardInput = $true
    $si.RedirectStandardOutput = $true
    $si.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $si.ArgumentList.Add($argument) }
    if ($null -ne $Environment) {
        if ($Environment.ContainsKey('USERPROFILE')) { $si.WorkingDirectory = $Environment['USERPROFILE'] }
        foreach ($key in $Environment.Keys) {
            if ($null -eq $Environment[$key]) {
                [void]$si.Environment.Remove($key)
            } else {
                $si.Environment[$key] = [string]$Environment[$key]
            }
        }
    }
    $process = [Diagnostics.Process]::new()
    $stdoutBuffer = [IO.MemoryStream]::new()
    $stderrBuffer = [IO.MemoryStream]::new()
    $loggedArgs = if ($ObservationLabel) { @($ObservationLabel) } else { $Arguments }
    $process.StartInfo = $si
    try {
        [void]$process.Start()
        $process.StandardInput.Close()
        $stdoutTask = $process.StandardOutput.BaseStream.CopyToAsync($stdoutBuffer)
        $stderrTask = $process.StandardError.BaseStream.CopyToAsync($stderrBuffer)
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            # Kill only the CLI process we created; not its entire process tree.
            try { $process.Kill() } catch { }
            [void]$process.WaitForExit(5000)
            $message = "Timed out after $TimeoutSeconds seconds: $([IO.Path]::GetFileName($Exe)) $($loggedArgs -join ' ')"
            if ($AllowFailure) {
                $script:Commands.Add([pscustomobject]@{ exe = [IO.Path]::GetFileName($Exe); arguments = $loggedArgs; exitCode = 124; stderr = $message })
                return [pscustomobject]@{ exitCode = 124; stdout = ''; stderr = $message }
            }
            throw $message
        }
        if (-not $stdoutTask.Wait(5000) -or -not $stderrTask.Wait(5000)) {
            throw "Output streams did not close: $Exe"
        }
        $wslOutput = [IO.Path]::GetFileName($Exe) -ieq 'wsl.exe'
        $stdout = Convert-NativeOutput $stdoutBuffer.ToArray() $wslOutput
        $stderr = Convert-NativeOutput $stderrBuffer.ToArray() $wslOutput
        $result = [pscustomobject]@{
            exitCode = $process.ExitCode
            stdout = $stdout
            stderr = $stderr
        }
        # Keep diagnostics bounded; do not dump configuration files or secrets.
        $script:Commands.Add([pscustomobject]@{
            exe = [IO.Path]::GetFileName($Exe)
            arguments = $loggedArgs
            exitCode = $result.exitCode
            stderr = $(if ($ObservationLabel) { '<inventory diagnostic omitted>' } else { $stderr.Substring(0, [Math]::Min(2000, $stderr.Length)) })
        })
        if (-not $AllowFailure -and $result.exitCode -ne 0) {
            throw "Exit $($result.exitCode): $Exe $($Arguments -join ' ') - $stderr $stdout"
        }
        return $result
    } finally {
        $process.Dispose()
        $stdoutBuffer.Dispose()
        $stderrBuffer.Dispose()
    }
}

function Get-PipeNames {
    return @([IO.Directory]::GetFiles('\\.\pipe\') | ForEach-Object {
        $_.Substring('\\.\pipe\'.Length)
    } | Sort-Object -Unique)
}

function Initialize-PipeProbe {
    if ('PipePolicy.Native' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace PipePolicy {
    public static class Native {
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe, out uint serverProcessId);
    }
}
'@
}

function Get-PipeProbe {
    param([string]$Name, [switch]$ApiVersion)
    Initialize-PipeProbe
    $stream = [IO.Pipes.NamedPipeClientStream]::new('.', $Name,
        [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
    try {
        $stream.Connect(1500)
        [uint32]$serverPid = 0
        if (-not [PipePolicy.Native]::GetNamedPipeServerProcessId($stream.SafePipeHandle, [ref]$serverPid)) {
            throw 'GetNamedPipeServerProcessId failed.'
        }
        $exe = $null
        $processName = $null
        try {
            $proc = Get-Process -Id $serverPid -ErrorAction Stop
            $processName = $proc.ProcessName
            $exe = $proc.Path
        } catch { }
        $response = $null
        if ($ApiVersion) {
            $crlf = [string][char]13 + [char]10
            $request = "GET /version HTTP/1.1" + $crlf + "Host: localhost" + $crlf +
                "Connection: close" + $crlf + $crlf
            $bytes = [Text.Encoding]::ASCII.GetBytes($request)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush()
            $reader = [IO.StreamReader]::new($stream)
            try {
                $read = $reader.ReadToEndAsync()
                if (-not $read.Wait(15000)) { throw "Timed out reading API response from $Name." }
                $response = $read.GetAwaiter().GetResult()
            } finally { $reader.Dispose() }
            Assert-True ($response -match '^HTTP/1\.[01] 200\b') "Pipe $Name did not return HTTP 200."
            Assert-True ($response -match '(?i)Podman Engine|libpod') "Pipe $Name did not identify the Podman API."
        }
        return [pscustomobject]@{ present = $true; pid = $serverPid; process = $processName; path = $exe; error = $null }
    } catch {
        if ($ApiVersion) { throw }
        return [pscustomobject]@{ present = $true; pid = $null; process = $null; path = $null; error = $_.Exception.Message }
    } finally {
        $stream.Dispose()
    }
}

function Get-WatchedPipes {
    $names = Get-PipeNames
    $result = [ordered]@{}
    foreach ($name in @($script:WatchedPipes + $script:ProtectedPodmanPipes | Sort-Object -Unique)) {
        if ($names -contains $name) {
            $result[$name] = Get-PipeProbe -Name $name
        } else {
            $result[$name] = [pscustomobject]@{ present = $false; pid = $null; process = $null; path = $null; error = $null }
        }
    }
    return $result
}

function Assert-ProtectedPipes {
    param($Before, $After, [switch]$IgnoreDockerAlias)
    foreach ($name in @($script:WatchedPipes + $script:ProtectedPodmanPipes | Sort-Object -Unique)) {
        if ($IgnoreDockerAlias -and $name -eq 'docker_engine') { continue }
        $a = $Before[$name]
        $b = $After[$name]
        Assert-True ($a.present -eq $b.present) "Protected pipe changed presence: $name"
        if ($null -ne $a.pid) {
            Assert-True ($null -ne $b.pid -and $a.pid -eq $b.pid) "Protected pipe owner changed or is no longer observable: $name"
        } elseif ($a.present) {
            # Do not pretend ownership was verified when access was denied.
            Write-Warning "Owner unavailable for $name; presence only was compared."
        }
    }
}

function Get-FileFingerprint {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '<absent>' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-ConfigFingerprint {
    # Only fingerprints; never store or print the contents of these files.
    $testHome = [Environment]::GetEnvironmentVariable('USERPROFILE')
    $dockerConfig = if ($env:DOCKER_CONFIG) { $env:DOCKER_CONFIG } else { Join-Path $testHome '.docker' }
    $containers = Join-Path $testHome '.config\containers'
    $files = [ordered]@{}
    $files['Docker/config.json'] = Get-FileFingerprint (Join-Path $dockerConfig 'config.json')
    $files['Podman/containers.conf'] = Get-FileFingerprint (Join-Path $containers 'containers.conf')
    $connections = if ($env:PODMAN_CONNECTIONS_CONF) { $env:PODMAN_CONNECTIONS_CONF } else { Join-Path $containers 'podman-connections.json' }
    $files['Podman/connections'] = Get-FileFingerprint $connections
    if ($env:CONTAINERS_CONF) { $files['Podman/CONTAINERS_CONF'] = Get-FileFingerprint $env:CONTAINERS_CONF }
    if ($env:CONTAINERS_CONF_OVERRIDE) { $files['Podman/CONTAINERS_CONF_OVERRIDE'] = Get-FileFingerprint $env:CONTAINERS_CONF_OVERRIDE }
    foreach ($item in @(
            @{ Root = (Join-Path $dockerConfig 'contexts\meta'); Label = 'Docker/context'; Filter = '*.json' },
            @{ Root = (Join-Path $containers 'podman\machine'); Label = 'Podman/machine'; Filter = '*.json' },
            @{ Root = (Join-Path $containers 'containers.conf.d'); Label = 'Podman/conf.d'; Filter = '*.conf' }
        )) {
        if (Test-Path -LiteralPath $item.Root -PathType Container) {
            foreach ($file in (Get-ChildItem -LiteralPath $item.Root -File -Recurse -Filter $item.Filter | Sort-Object FullName)) {
                if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                $relative = [IO.Path]::GetRelativePath($item.Root, $file.FullName)
                $files["$($item.Label)/$relative"] = Get-FileFingerprint $file.FullName
            }
        }
    }
    return $files
}

function Get-DockerObservation {
    $docker = @(Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($docker.Count -eq 0) { return [pscustomobject]@{ activeContext = $null; desktopVersion = $null; available = $false; containers = (New-Inventory 'unavailable' @() 'Docker CLI is absent.') } }
    $active = Invoke-Native -Exe $docker[0].Source -Arguments @('context', 'show') -TimeoutSeconds 15 -AllowFailure
    # Inspect context metadata before sending any server request. Never use an
    # implicit default, arbitrary remote endpoint or context override.
    $endpoint = Invoke-Native -Exe $docker[0].Source -Arguments @('context', 'inspect', 'desktop-linux', '--format', '{{.Endpoints.docker.Host}}') -TimeoutSeconds 15 -AllowFailure -ObservationLabel 'Docker Desktop local endpoint'
    $desktop = $null
    $containers = New-Inventory 'unavailable' @() 'Desktop context could not be verified as a local Named Pipe.'
    if ($endpoint.exitCode -eq 0 -and $endpoint.stdout.Trim() -in @('npipe:////./pipe/dockerDesktopLinuxEngine', 'npipe:////./pipe/docker_engine', 'npipe:////./pipe/docker_engine_linux')) {
        $desktop = Invoke-Native -Exe $docker[0].Source -Arguments @('--context', 'desktop-linux', 'version', '--format', '{{.Server.Version}}') -TimeoutSeconds 20 -AllowFailure
        if ($desktop.exitCode -eq 0) {
            $containers = Get-ContainerInventory -Exe $docker[0].Source -Prefix @('--context','desktop-linux') -Label 'Docker Desktop'
        } else { $containers = New-Inventory 'unavailable' @() 'Docker Desktop API was unavailable.' }
    }
    return [pscustomobject]@{
        containers = $containers
        activeContext = $(if ($active.exitCode -eq 0) { $active.stdout.Trim() } else { $null })
        desktopVersion = $(if ($null -ne $desktop -and $desktop.exitCode -eq 0) { $desktop.stdout.Trim() } else { $null })
        available = ($null -ne $desktop -and $desktop.exitCode -eq 0)
    }
}

function Get-JsonProperty {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Get-ConfiguredPodmanMachines {
    # The machine JSON is read locally only; never include its SSH key path,
    # guest user name, mounts or full contents in the result report.
    $root = Join-Path ([Environment]::GetEnvironmentVariable('USERPROFILE')) '.config\containers\podman\machine'
    foreach ($providerName in @('wsl', 'hyperv')) {
        $directory = Join-Path $root $providerName
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $directory -File -Filter '*.json' | Sort-Object Name)) {
            if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            try {
                $config = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
                $name = [string](Get-JsonProperty $config 'Name')
                if ([string]::IsNullOrWhiteSpace($name)) { continue }
                $policy = Get-JsonProperty $config 'WindowsPipe'
                $pipe = $null
                if ($null -eq $policy -or (Get-JsonProperty $policy 'NamedPipe' $true)) {
                    $pipe = [string](Get-JsonProperty $policy 'NamedPipeName')
                    if (-not $pipe) {
                        $pipe = if ($name.StartsWith('podman-')) { $name } else { "podman-$name" }
                    }
                }
                [pscustomobject]@{
                    name = $name; provider = $providerName; pipe = $pipe
                    ssh = (Get-JsonProperty $config 'SSH'); hostUser = (Get-JsonProperty $config 'HostUser')
                }
            } catch {
                # The file hash is still checked; never guess an API target.
                Write-Warning "A $providerName machine configuration could not be parsed."
            }
        }
    }
}

function Get-RunPipeNames {
    foreach ($letter in @('w', 'h')) {
        $name = "podman-pp-$($script:RunId)-$letter"
        $name
        "$name-a"
        "$name-b"
    }
    "podman-pp-probe-$($script:RunId)"
}

function Get-ReportedPipeNames {
    param([string[]]$Names, [switch]$All)
    if ($All) { return @($Names | Sort-Object -Unique) }
    $allowed = @($script:WatchedPipes + $script:ProtectedPodmanPipes + @('docker_engine_linux') + @(Get-RunPipeNames))
    return @($Names | Where-Object { $_ -in $allowed } | Sort-Object -Unique)
}

function New-Inventory {
    param([string]$Status, [object[]]$Items = @(), [string]$Detail = '')
    return [pscustomobject]@{ status = $Status; items = @($Items); detail = $Detail }
}

function Get-WslInventory {
    param($Configured)
    $lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    try {
        if (-not (Test-Path -LiteralPath $lxss)) { return New-Inventory 'observed' }
        $registered = @(Get-ChildItem -LiteralPath $lxss -ErrorAction Stop | ForEach-Object {
            $value = Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction Stop
            $name = Get-JsonProperty $value 'DistributionName'
            if ($name) {
                [pscustomobject]@{ id = $_.PSChildName; name = [string]$name; version = (Get-JsonProperty $value 'Version') }
            }
        })
        if ($registered.Count -eq 0) { return New-Inventory 'observed' }
        $all = Invoke-Native -Exe $script:WslExe -Arguments @('--list', '--quiet') -TimeoutSeconds 30 -AllowFailure -ObservationLabel 'WSL distribution inventory'
        $run = Invoke-Native -Exe $script:WslExe -Arguments @('--list', '--running', '--quiet') -TimeoutSeconds 30 -AllowFailure -ObservationLabel 'WSL running distribution inventory'
        $allNames = @($all.stdout -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $running = @($run.stdout -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $statesKnown = $all.exitCode -eq 0 -and $run.exitCode -eq 0
        if ($statesKnown) {
            foreach ($d in $registered) { if ($d.name -notin $allNames) { $statesKnown = $false } }
            foreach ($name in $running) { if ($name -notin $registered.name) { $statesKnown = $false } }
        }
        $known = @($Configured | Where-Object provider -eq 'wsl' | ForEach-Object name)
        $entries = @($registered | Sort-Object id | ForEach-Object {
            $related = $_.name -in $known -or $_.name -in @('docker-desktop', 'docker-desktop-data')
            [pscustomobject]@{
                id = [string]$_.id; name = $(if ($related) { $_.name } else { $null })
                version = $_.version
                state = $(if (-not $statesKnown) { 'unknown' } elseif ($_.name -in $running) { 'running' } else { 'stopped' })
            }
        })
        if (-not $statesKnown) { return New-Inventory 'partial' $entries 'Registry identities observed; WSL running-state output could not be verified.' }
        return New-Inventory 'observed' $entries
    } catch { return New-Inventory 'unavailable' @() 'WSL inventory could not be read.' }
}

function Get-HyperVInventory {
    param($Configured)
    if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
        return New-Inventory 'unavailable' @() 'Hyper-V PowerShell cmdlets are unavailable.'
    }
    try {
        $known = @($Configured | Where-Object provider -eq 'hyperv' | ForEach-Object name)
        $items = @(Get-VM -ErrorAction Stop | Sort-Object Id | ForEach-Object {
            $related = $_.Name -in $known -or $_.Name -in @('DockerDesktopVM', 'MobyLinuxVM')
            [pscustomobject]@{ id = [string]$_.Id; name = $(if ($related) { $_.Name } else { $null }); state = [string]$_.State }
        })
        return New-Inventory 'observed' $items
    } catch { return New-Inventory 'unavailable' @() 'Hyper-V inventory could not be read with current rights.' }
}

function Convert-ContainerInspectLine {
    param([string]$Line)
    $fields = $Line.Split('|')
    if ($fields.Count -ne 5 -or $fields[0] -notmatch '^[a-fA-F0-9]{64}$' -or -not $fields[1]) {
        throw 'Unexpected container inspect output.'
    }
    [pscustomobject]@{ id = $fields[0]; state = $fields[1]; startedAt = $fields[2]; finishedAt = $fields[3]; restartCount = $fields[4] }
}

function Get-ContainerInventory {
    param([string]$Exe, [string[]]$Prefix, [hashtable]$Environment, [string]$Label)
    try {
        $list = Invoke-Native -Exe $Exe -Arguments ($Prefix + @('ps', '--all', '--quiet', '--no-trunc')) -Environment $Environment -TimeoutSeconds 30 -AllowFailure -ObservationLabel "$Label container IDs"
        if ($list.exitCode -ne 0) { return New-Inventory 'unavailable' @() 'Container listing failed.' }
        $ids = @($list.stdout -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object -Unique)
        foreach ($id in $ids) { if ($id -notmatch '^[a-fA-F0-9]{64}$') { return New-Inventory 'unavailable' @() 'Unexpected container ID output.' } }
        $items = [System.Collections.Generic.List[object]]::new()
        $format = '{{.Id}}|{{.State.Status}}|{{json .State.StartedAt}}|{{json .State.FinishedAt}}|{{.RestartCount}}'
        for ($i = 0; $i -lt $ids.Count; $i += 48) {
            $end = [Math]::Min($i + 47, $ids.Count - 1)
            $r = Invoke-Native -Exe $Exe -Arguments ($Prefix + @('inspect', '--type', 'container', '--format', $format) + @($ids[$i..$end])) -Environment $Environment -TimeoutSeconds 60 -AllowFailure -ObservationLabel "$Label container state/startedAt"
            if ($r.exitCode -ne 0) { return New-Inventory 'unavailable' @() 'Container inspection failed or the container set changed while reading.' }
            foreach ($line in @($r.stdout -split '\r?\n' | Where-Object { $_ })) { $items.Add((Convert-ContainerInspectLine $line)) }
        }
        $observed = @($items.ToArray() | Sort-Object id)
        if (($ids -join ',') -ne (@($observed | ForEach-Object id) -join ',')) {
            return New-Inventory 'unavailable' @() 'Container listing and inspection disagree.'
        }
        return New-Inventory 'observed' $observed
    } catch { return New-Inventory 'unavailable' @() 'Container inventory could not be read.' }
}

function Get-PodmanMachineInventory {
    param($Configured, $WslInventory, $HyperVInventory)
    foreach ($m in @($Configured | Sort-Object provider,name)) {
        $inventory = if ($m.provider -eq 'wsl') { $WslInventory } else { $HyperVInventory }
        $match = @($inventory.items | Where-Object { $_.name -eq $m.name })
        $state = if ($inventory.status -eq 'unavailable') { 'unknown' } elseif ($match.Count -eq 1) { $match[0].state } else { 'not-registered' }
        $id = if ($match.Count -eq 1) { $match[0].id } else { $null }
        $containers = New-Inventory 'unavailable' @() 'Only already-running, known local Podman machines are queried.'
        if ($state -eq 'running') {
            # Reconstruct ONLY the machine-local SSH endpoint from its config
            # (the upstream connection/add.go convention), never use a default
            # or arbitrary remote connection. Use an isolated client home.
            try {
                $port = [int](Get-JsonProperty $m.ssh 'Port' 0)
                $key = [string](Get-JsonProperty $m.ssh 'IdentityPath')
                $uid = [int](Get-JsonProperty $m.hostUser 'UID' -1)
                $user = [string](Get-JsonProperty $m.ssh 'RemoteUsername')
                $rootful = Get-JsonProperty $m.hostUser 'Rootful' $false
                if ($port -gt 0 -and $port -le 65535 -and (Test-Path -LiteralPath $key -PathType Leaf) -and
                    ($rootful -or ($uid -ge 0 -and $user -match '^[a-zA-Z0-9_.-]+$'))) {
                    if ($null -eq $script:ObservationContext) { $script:ObservationContext = New-TestContext 'wsl' -Observation }
                    $uri = if ($rootful) { "ssh://root@127.0.0.1:$port/run/podman/podman.sock" } else { "ssh://$user@127.0.0.1:$port/run/user/$uid/podman/podman.sock" }
                    $containers = Get-ContainerInventory -Exe $script:Bundle.Podman -Prefix @('--url', $uri, '--identity', $key) -Environment $script:ObservationContext.Env -Label 'Existing local Podman'
                }
            } catch { $containers = New-Inventory 'unavailable' @() 'Local Podman SSH endpoint could not be inspected.' }
        }
        [pscustomobject]@{ name = $m.name; provider = $m.provider; id = $id; state = $state; pipe = $m.pipe; containers = $containers }
    }
}

function Get-HVSockRegistryFingerprint {
    $key = $null
    try {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\GuestCommunicationServices', $false)
        if ($null -eq $key) { return [pscustomobject]@{ status = 'observed'; sha256 = '<absent>' } }
        $values = [ordered]@{}
        foreach ($name in @($key.GetSubKeyNames() | Sort-Object)) {
            $sub = $key.OpenSubKey($name, $false)
            if ($null -eq $sub) { throw 'Registry entry changed during observation.' }
            try {
                $data = [ordered]@{}
                foreach ($v in @($sub.GetValueNames() | Sort-Object)) {
                    $data[$v] = [ordered]@{ kind = [string]$sub.GetValueKind($v); value = $sub.GetValue($v, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
                }
                $values[$name] = $data
            } finally { $sub.Dispose() }
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $values -Depth 6 -Compress))
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
        } finally { $sha.Dispose() }
        return [pscustomobject]@{ status = 'observed'; sha256 = $hash }
    } catch { return [pscustomobject]@{ status = 'unavailable'; sha256 = $null } }
    finally { if ($null -ne $key) { $key.Dispose() } }
}

function Get-HostSnapshot {
    $configured = @(Get-ConfiguredPodmanMachines)
    $wsl = Get-WslInventory $configured
    $hyperv = Get-HyperVInventory $configured
    return [pscustomobject]@{
        pipes = @(Get-ReportedPipeNames -Names @(Get-PipeNames) -All:$IncludeAllPipes)
        watched = Get-WatchedPipes
        configHashes = Get-ConfigFingerprint
        hvsockRegistry = Get-HVSockRegistryFingerprint
        docker = Get-DockerObservation
        wsl = $wsl
        hyperv = $hyperv
        podmanMachines = @(Get-PodmanMachineInventory $configured $wsl $hyperv)
    }
}

function Assert-InventoryUnchanged {
    param([string]$Name, $Before, $After)
    if ($Before.status -eq 'unavailable') {
        Add-Check $Name 'SKIP' $Before.detail
        return
    }
    Assert-True ($After.status -ne 'unavailable') "$Name inventory became unavailable."
    if ($Before.status -eq 'partial') {
        $a = @($Before.items | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name; version = $_.version } })
        $b = @($After.items | ForEach-Object { [pscustomobject]@{ id = $_.id; name = $_.name; version = $_.version } })
        Assert-True ((ConvertTo-Json -InputObject $a -Compress) -eq (ConvertTo-Json -InputObject $b -Compress)) "$Name registered identities changed."
        Add-Check "$Name/identities" 'PASS' 'Registered identities are unchanged.'
        Add-Check "$Name/state" 'SKIP' $Before.detail
        return
    }
    Assert-True ($After.status -eq 'observed') "$Name inventory is no longer fully observable."
    Assert-True ((ConvertTo-Json -InputObject @($Before.items) -Depth 8 -Compress) -eq (ConvertTo-Json -InputObject @($After.items) -Depth 8 -Compress)) "$Name identities, states or timestamps changed."
    Add-Check $Name 'PASS' 'Observable identities, states and relevant timestamps are unchanged.'
}

function Assert-HostUnchanged {
    param($Before, $After)
    Assert-ProtectedPipes $Before.watched $After.watched
    Assert-True (('docker_engine_linux' -in $Before.pipes) -eq ('docker_engine_linux' -in $After.pipes)) 'Protected Docker Linux alias changed presence.'
    Assert-True ((ConvertTo-Json -InputObject $Before.configHashes -Compress) -eq (ConvertTo-Json -InputObject $After.configHashes -Compress)) 'Existing Docker or Podman configuration fingerprints changed.'
    Assert-True ($Before.docker.activeContext -eq $After.docker.activeContext) 'Selected Docker Context changed.'
    if ($Before.docker.available) {
        Assert-True ($After.docker.available -and $Before.docker.desktopVersion -eq $After.docker.desktopVersion) 'Previously reachable Docker Desktop context changed or is now unavailable.'
    } else { Add-Check 'docker-desktop-api' 'SKIP' 'The desktop-linux context was not reachable at baseline.' }
    if ($Before.hvsockRegistry.status -eq 'observed') {
        Assert-True ($After.hvsockRegistry.status -eq 'observed' -and $Before.hvsockRegistry.sha256 -eq $After.hvsockRegistry.sha256) 'Global Hyper-V Socket service registry changed or became unreadable.'
        Add-Check 'hvsock-global-registry' 'PASS' 'The HVSock service registry fingerprint is unchanged.'
    } else { Add-Check 'hvsock-global-registry' 'SKIP' 'Registry fingerprint unavailable at baseline.' }
    Assert-InventoryUnchanged 'docker-containers' $Before.docker.containers $After.docker.containers
    Assert-InventoryUnchanged 'wsl-distributions' $Before.wsl $After.wsl
    Assert-InventoryUnchanged 'hyperv-vms' $Before.hyperv $After.hyperv
    $a = @($Before.podmanMachines | ForEach-Object { [pscustomobject]@{ name = $_.name; provider = $_.provider; pipe = $_.pipe } })
    $b = @($After.podmanMachines | ForEach-Object { [pscustomobject]@{ name = $_.name; provider = $_.provider; pipe = $_.pipe } })
    Assert-True ((ConvertTo-Json -InputObject $a -Compress) -eq (ConvertTo-Json -InputObject $b -Compress)) 'Existing Podman machine identities changed.'
    for ($i = 0; $i -lt $Before.podmanMachines.Count; $i++) {
        $old = $Before.podmanMachines[$i]; $new = $After.podmanMachines[$i]
        if ($null -ne $old.id) { Assert-True ($old.id -eq $new.id) "Existing Podman machine identity changed: $($old.name)" }
        if ($old.state -ne 'unknown') { Assert-True ($old.state -eq $new.state) "Existing Podman machine state changed: $($old.name)" }
        else { Add-Check "podman-machine/$($old.name)/state" 'SKIP' 'Machine state was not observable at baseline.' }
        Assert-InventoryUnchanged "podman-machine/$($old.name)/containers" $old.containers $new.containers
    }
    Add-Check 'host-coexistence' 'PASS' 'Protected pipes, config hashes, selected context and observable inventories are unchanged; see individual SKIP entries for coverage.'
}

function Get-WslNames {
    $r = Invoke-Native -Exe $script:WslExe -Arguments @('--list', '--quiet') -TimeoutSeconds 30 -AllowFailure
    if ($r.exitCode -ne 0) {
        # WSL can return a nonzero exit code when no distribution is registered.
        # Only accept an empty list when the registry agrees and WSL status works.
        $lxss = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
        $registered = @()
        if (Test-Path -LiteralPath $lxss) {
            $registered = @(Get-ChildItem -LiteralPath $lxss | ForEach-Object {
                $value = Get-ItemProperty -LiteralPath $_.PSPath
                if ($value.PSObject.Properties['DistributionName']) { $value.DistributionName }
            })
        }
        $status = Invoke-Native -Exe $script:WslExe -Arguments @('--status') -TimeoutSeconds 30 -AllowFailure
        if ($registered.Count -eq 0 -and $status.exitCode -eq 0) { return @() }
        throw "WSL distribution enumeration failed: $($r.stderr) $($r.stdout)"
    }
    return @($r.stdout -split '\r?\n' | ForEach-Object { $_.Trim().TrimStart([char]0xFEFF) } | Where-Object { $_ })
}

function Get-HyperVRegistry {
    $path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Virtualization\GuestCommunicationServices'
    $entries = @()
    foreach ($key in (Get-ChildItem -LiteralPath $path -ErrorAction Stop)) {
        $values = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
        $tool = $values.PSObject.Properties['ToolName']
        $purpose = $values.PSObject.Properties['Purpose']
        $keep = $values.PSObject.Properties['KeepAfterMachineRemove']
        if ($null -ne $tool -and $tool.Value -eq 'podman' -and $null -ne $purpose) {
            $entries += [pscustomobject]@{
                key = $key.PSChildName
                purpose = [string]$purpose.Value
                persistent = ($null -ne $keep -and [int]$keep.Value -ne 0)
            }
        }
    }
    return @($entries | Sort-Object key)
}

function Get-ProviderBlockReason {
    param([string]$Backend)
    try {
        if ($Backend -eq 'wsl') {
            if (-not (Test-Path -LiteralPath $script:WslExe)) { return 'WSL executable is unavailable.' }
            $status = Invoke-Native -Exe $script:WslExe -Arguments @('--status') -TimeoutSeconds 30 -AllowFailure
            $version = Invoke-Native -Exe $script:WslExe -Arguments @('--version') -TimeoutSeconds 30 -AllowFailure
            if ($status.exitCode -ne 0 -or $version.exitCode -ne 0) { return 'WSL is not ready; the test will not install or update it.' }
            $match = [regex]::Match($version.stdout, '\d+\.\d+\.\d+(\.\d+)?')
            if (-not $match.Success -or [version]$match.Value -lt [version]'2.5.1') { return 'WSL 2.5.1 or later is required.' }
            [void](Get-WslNames)
        } else {
            if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) { return 'Hyper-V PowerShell cmdlets are unavailable.' }
            # The provider uses shared Podman HVSock entries and counts machines
            # from its own config directory. Refuse any nonpersistent entries.
            $registry = @(Get-HyperVRegistry)
            if (@($registry | Where-Object { -not $_.persistent }).Count -ne 0) {
                return 'Nonpersistent Podman HVSock entries exist. The test will not risk removing them.'
            }
            foreach ($purpose in @('Network', 'Events')) {
                if (@($registry | Where-Object { $_.purpose -eq $purpose -and $_.persistent }).Count -eq 0) {
                    return "Persistent Podman HVSock entry for $purpose is missing. The test will not prepare this host; use a dedicated nested Hyper-V guest."
                }
            }
            # A running Podman VM outside the isolated config tree is invisible
            # to the fork's exclusive-start check. Permit only known Docker VMs.
            $other = @(Get-VM -ErrorAction Stop | Where-Object {
                $_.State -ne 'Off' -and $_.Name -notin @('DockerDesktopVM', 'MobyLinuxVM')
            })
            if ($other.Count -gt 0) { return 'Other Hyper-V VMs are running or not Off. The test will not stop them.' }
        }
        return $null
    } catch { return $_.Exception.Message }
}

function New-TestContext {
    param([string]$Backend, [switch]$Observation)
    $leaf = if ($Observation) { 'o' } else { $Backend.Substring(0, 1) }
    $root = Join-Path $script:Root $leaf
    Assert-True (-not (Test-Path -LiteralPath $root)) "Test directory already exists: $root"
    $testHome = Join-Path $root 'h'
    $data = Join-Path $root 'd'
    $temp = Join-Path $root 't'
    $cache = Join-Path $root 'c'
    $appData = Join-Path $root 'a'
    $localData = Join-Path $root 'l'
    $name = "podman-pp-$($script:RunId)-$($Backend.Substring(0, 1))"
    # The Go client uses a maximum 103-character AF_UNIX path. Fail before
    # provisioning rather than relying on links outside the test directory.
    $longest = Join-Path $temp "podman\$name-api.sock"
    Assert-True ($longest.Length -lt 100) "Temporary path is too long for a Windows Unix socket ($($longest.Length) characters); use -SandboxParent with a short existing writable directory."
    foreach ($dir in @($testHome, $data, $temp, $cache, $appData, $localData)) {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    $conf = Join-Path $root 'containers.conf'
    $connections = Join-Path $root 'connections.json'
    # No host directory mounts or shared WSL user-mode networking.
    @"
[machine]
provider = "$Backend"
volumes = []
"@ | Set-Content -LiteralPath $conf -Encoding utf8NoBOM
    $envMap = @{
        USERPROFILE = $testHome
        HOME = $testHome
        APPDATA = $appData
        LOCALAPPDATA = $localData
        XDG_CONFIG_HOME = (Join-Path $testHome '.config')
        XDG_DATA_HOME = $data
        XDG_CACHE_HOME = $cache
        XDG_RUNTIME_DIR = $temp
        TEMP = $temp
        TMP = $temp
        CONTAINERS_CONF = $conf
        CONTAINERS_CONF_OVERRIDE = $null
        CONTAINERS_CONF_MODULES = $null
        CONTAINERS_MACHINE_PROVIDER = $Backend
        PODMAN_CONNECTIONS_CONF = $connections
        PODMAN_MACHINE_NO_HOST_SETUP = '1'
        CONTAINER_HOST = $null
        CONTAINER_CONNECTION = $null
        CONTAINER_SSHKEY = $null
        REGISTRY_AUTH_FILE = $null
        CONTAINERS_REGISTRIES_CONF = $null
        CONTAINERS_REGISTRIES_CONF_DIR = $null
        CONTAINERS_STORAGE_CONF = $null
        DOCKER_HOST = $null
        DOCKER_CONTEXT = $null
        DOCKER_CONFIG = (Join-Path $testHome '.docker')
        WSLENV = $null
    }
    return [pscustomobject]@{
        Root = $root; Backend = $Backend; Name = $name; Env = $envMap
        Config = $conf; Connections = $connections
        PrivateA = "$name-a"; PrivateB = "$name-b"; VMId = $null
    }
}

function Invoke-TestPodman {
    param($Context, [string[]]$Arguments, [int]$TimeoutSeconds = 120, [switch]$AllowFailure)
    return Invoke-Native -Exe $script:Bundle.Podman -Arguments $Arguments -Environment $Context.Env -TimeoutSeconds $TimeoutSeconds -AllowFailure:$AllowFailure
}

function Assert-InitialIsolation {
    param($Context)
    $help = Invoke-TestPodman $Context @('machine', 'init', '--help')
    foreach ($flag in @('--named-pipe', '--named-pipe-name', '--docker-compatibility')) {
        Assert-True ($help.stdout.Contains($flag)) "Selected Podman binary does not support $flag."
    }
    $raw = Invoke-TestPodman $Context @('machine', 'info', '--format', 'json')
    $info = $raw.stdout | ConvertFrom-Json
    Assert-True ($info.Host.NumberOfMachines -eq 0) 'The isolated Machine directory is not empty.'
    Assert-True ($info.Host.VMType -eq $Context.Backend) 'Incorrect provider selected.'
    foreach ($path in @($info.Host.MachineConfigDir, $info.Host.MachineImageDir, $info.Host.EventsDir)) {
        Assert-True (Test-InDirectory $path $Context.Root) "Podman resolved a path outside the sandbox: $path"
    }
    $connections = Invoke-TestPodman $Context @('system', 'connection', 'list', '--format', 'json')
    $listed = @($connections.stdout | ConvertFrom-Json | Where-Object { $null -ne $_ })
    Assert-True ($listed.Count -eq 0) 'The isolated Podman connection list was not empty.'
}

function Get-TestInspect {
    param($Context, [switch]$AllowMissing)
    $r = Invoke-TestPodman $Context @('machine', 'inspect', $Context.Name) -AllowFailure:$AllowMissing
    if ($r.exitCode -ne 0 -and $AllowMissing) { return $null }
    $machines = @($r.stdout | ConvertFrom-Json)
    Assert-True ($machines.Count -eq 1 -and $machines[0].Name -eq $Context.Name) 'Unexpected inspect result.'
    $m = $machines[0]
    Assert-True (Test-InDirectory $m.ConfigDir.Path $Context.Root) 'Machine config path is outside the sandbox.'
    Assert-True (Test-InDirectory $m.ConnectionInfo.PodmanSocket.Path $Context.Root) 'Machine API socket is outside the sandbox.'
    Assert-True (Test-InDirectory $m.SSHConfig.IdentityPath $Context.Root) 'Machine SSH key is outside the sandbox.'
    if ($m.ConnectionInfo.PodmanSocket.PSObject.Properties['symlink'] -and $m.ConnectionInfo.PodmanSocket.symlink) {
        Assert-True (Test-InDirectory $m.ConnectionInfo.PodmanSocket.symlink $Context.Root) 'Machine API socket link is outside the sandbox.'
    }
    return $m
}

function Assert-TestPipe {
    param($Context, [string]$Name)
    $p = Get-PipeProbe -Name $Name -ApiVersion
    $expected = if ($Context.Backend -eq 'wsl') { $script:Bundle.SshProxy } else { $script:Bundle.GvProxy }
    Assert-True ($null -ne $p.path -and [string]::Equals($p.path, $expected, [StringComparison]::OrdinalIgnoreCase)) "Pipe $Name is not served by the expected portable proxy."
    Add-Check "$($Context.Backend)/pipe/$Name" 'PASS' "Podman API, owner PID $($p.pid), $($p.process)"
    return $p
}

function Assert-CollisionListenerOwner {
    param([IO.Pipes.NamedPipeServerStream]$Listener, [string]$Name)
    $pending = $Listener.WaitForConnectionAsync()
    $probe = Get-PipeProbe -Name $Name
    Assert-True ($pending.Wait(5000)) 'Synthetic collision listener did not accept the probe.'
    Assert-True ($probe.pid -eq $PID) 'The synthetic collision listener is not owned by this test process.'
    $Listener.Disconnect()
}

function Wait-PipeAbsent {
    param([string]$Name)
    for ($i = 0; $i -lt 30; $i++) {
        if ((Get-PipeNames) -notcontains $Name) { return }
        Start-Sleep -Milliseconds 300
    }
    throw "Test pipe remains after stop: $Name"
}

function Start-TestMachine {
    param($Context)
    [void](Invoke-TestPodman $Context @('machine', 'start', '--update-connection=false', $Context.Name) -TimeoutSeconds 300)
}

function Stop-TestMachine {
    param($Context)
    [void](Invoke-TestPodman $Context @('machine', 'stop', $Context.Name) -TimeoutSeconds 180)
}

function Assert-RunningPolicy {
    param($Context, [bool]$Private, [string]$Name, [bool]$DockerAlias, $HostBefore)
    $m = Get-TestInspect $Context
    Assert-True ($m.State -eq 'running') "Machine is not running: $($m.State)"
    Assert-True ($m.WindowsPipe.NamedPipe -eq $Private -and $m.WindowsPipe.DockerCompatibility -eq $DockerAlias) 'Unexpected persisted pipe flags.'
    Assert-True ($m.WindowsPipe.NamedPipeName -eq $Name) 'Unexpected persisted pipe name.'
    if ($Private) {
        Assert-True ($null -ne $m.ConnectionInfo.PodmanPipe -and $m.ConnectionInfo.PodmanPipe.Path -eq "\\.\pipe\$Name") 'Inspect did not report the requested private pipe.'
        [void](Assert-TestPipe $Context $Name)
    } else {
        Assert-True ($null -eq $m.ConnectionInfo.PodmanPipe) 'Inspect advertised a disabled private pipe.'
        Wait-PipeAbsent $Name
    }

    if ($DockerAlias) { [void](Assert-TestPipe $Context 'docker_engine') }
    Assert-ProtectedPipes $HostBefore.watched (Get-WatchedPipes) -IgnoreDockerAlias:$DockerAlias

    $sock = $m.ConnectionInfo.PodmanSocket.Path
    if ($m.ConnectionInfo.PodmanSocket.PSObject.Properties['symlink'] -and $m.ConnectionInfo.PodmanSocket.symlink) {
        $sock = $m.ConnectionInfo.PodmanSocket.symlink
    }
    $ping = Invoke-Native -Exe $script:CurlExe -Arguments @('--noproxy', '*', '--fail', '--silent', '--show-error', '--max-time', '15', '--unix-socket', $sock, 'http://localhost/_ping') -Environment $Context.Env
    Assert-True ($ping.stdout.Trim() -eq 'OK') 'Unix socket did not respond to the API ping.'
    $ssh = Invoke-TestPodman $Context @('--connection', $Context.Name, 'version', '--format', '{{.Server.Version}}')
    Assert-True (-not [string]::IsNullOrWhiteSpace($ssh.stdout)) 'The explicitly selected isolated SSH connection did not return a server version.'
    Add-Check "$($Context.Backend)/transport" 'PASS' "Unix API and SSH work; private=$Private, alias=$DockerAlias"
}

function Assert-ProviderAbsent {
    param($Context)
    if ($Context.Backend -eq 'wsl') {
        Assert-True ((Get-WslNames) -notcontains $Context.Name) "Test WSL distribution still exists: $($Context.Name)"
    } else {
        $remaining = @(Get-VM -ErrorAction Stop | Where-Object Name -eq $Context.Name)
        Assert-True ($remaining.Count -eq 0) "Test Hyper-V VM still exists: $($Context.Name)"
    }
}

function Invoke-CrashRecovery {
    param($Context, $HostBefore)
    [void](Get-TestInspect $Context)
    if ($Context.Backend -eq 'wsl') {
        Assert-True ((Get-WslNames) -contains $Context.Name) 'Test WSL distribution is not registered.'
        [void](Invoke-Native -Exe $script:WslExe -Arguments @('--terminate', $Context.Name))
    } else {
        $vm = @(Get-VM -ErrorAction Stop | Where-Object Name -eq $Context.Name)
        Assert-True ($vm.Count -eq 1 -and $vm[0].Id -eq $Context.VMId) 'Hyper-V identity mismatch; refusing to stop a VM.'
        Stop-VM -VM $vm[0] -TurnOff -Force -ErrorAction Stop
    }
    Start-TestMachine $Context
    Assert-RunningPolicy $Context $true $Context.PrivateB $false $HostBefore
    Add-Check "$($Context.Backend)/external-stop-recovery" 'PASS' 'Restarted the unique test VM after an external stop.'
}

function Invoke-ProviderTests {
    param([string]$Backend, $HostBefore)
    $blocked = Get-ProviderBlockReason $Backend
    if ($blocked) {
        Add-Check "$Backend/preflight" 'SKIP' $blocked
        return 'skip'
    }
    $ctx = New-TestContext $Backend
    $initialized = $false
    $attempted = $false
    $passed = $false
    $clean = $false
    $registryBefore = if ($Backend -eq 'hyperv') { @(Get-HyperVRegistry) } else { @() }
    try {
        Assert-InitialIsolation $ctx
        Assert-ProviderAbsent $ctx
        foreach ($name in @($ctx.Name, $ctx.PrivateA, $ctx.PrivateB)) {
            Assert-True ((Get-PipeNames) -notcontains $name) "Random test name already in use: $name"
        }
        Add-Check "$Backend/isolation" 'PASS' "Empty isolated config, data, events and connection directories: $($ctx.Root)"

        $initArgs = @('machine', 'init', "--provider=$Backend", "--cpus=$CPUs", "--memory=$MemoryMiB",
            "--disk-size=$DiskGiB", '--rootful=false', '--named-pipe=true',
            "--named-pipe-name=$($ctx.PrivateA)", '--docker-compatibility=false', '--update-connection=false')
        if ($Backend -eq 'wsl') { $initArgs += '--user-mode-networking=false' }

        $attempted = $true
        [void](Invoke-TestPodman $ctx ($initArgs + $ctx.Name) -TimeoutSeconds 1200)
        [void](Get-TestInspect $ctx)
        $initialized = $true
        if ($Backend -eq 'hyperv') {
            $vm = @(Get-VM -ErrorAction Stop | Where-Object Name -eq $ctx.Name)
            Assert-True ($vm.Count -eq 1) 'Could not identify the unique created Hyper-V VM.'
            $ctx.VMId = $vm[0].Id
        }

        Start-TestMachine $ctx
        Assert-RunningPolicy $ctx $true $ctx.PrivateA $false $HostBefore
        Stop-TestMachine $ctx
        Wait-PipeAbsent $ctx.PrivateA
        Add-Check "$Backend/private-only" 'PASS' 'Private pipe enabled; Docker alias untouched.'

        # A fake listener is created on a uniquely generated pipe, never docker_engine.
        $listener = [IO.Pipes.NamedPipeServerStream]::new($ctx.PrivateA, [IO.Pipes.PipeDirection]::InOut, 1, [IO.Pipes.PipeTransmissionMode]::Byte, [IO.Pipes.PipeOptions]::Asynchronous)
        try {
            Assert-CollisionListenerOwner $listener $ctx.PrivateA
            $collision = Invoke-TestPodman $ctx @('machine', 'start', '--update-connection=false', $ctx.Name) -TimeoutSeconds 120 -AllowFailure
            Assert-True ($collision.exitCode -eq 125 -and $collision.stderr -match '(?i)named pipe.+is in use') 'Startup did not reject the occupied private pipe with the expected error.'
            Assert-True ((Get-PipeNames) -contains $ctx.PrivateA) 'The collision listener was removed.'
            Assert-CollisionListenerOwner $listener $ctx.PrivateA
            Add-Check "$Backend/custom-name-collision" 'PASS' "Occupied private pipe rejected startup; unchanged synthetic owner PID $PID."
        } finally { $listener.Dispose() }
        Wait-PipeAbsent $ctx.PrivateA

        [void](Invoke-TestPodman $ctx @('machine', 'set', '--named-pipe=false', $ctx.Name))
        Start-TestMachine $ctx
        Assert-RunningPolicy $ctx $false $ctx.PrivateA $false $HostBefore
        Stop-TestMachine $ctx
        Add-Check "$Backend/no-named-pipes" 'PASS' 'Both named pipes disabled; Unix and SSH remain available.'

        [void](Invoke-TestPodman $ctx @('machine', 'set', '--named-pipe=true', "--named-pipe-name=$($ctx.PrivateB)", $ctx.Name))
        Start-TestMachine $ctx
        Wait-PipeAbsent $ctx.PrivateA
        Assert-RunningPolicy $ctx $true $ctx.PrivateB $false $HostBefore
        Add-Check "$Backend/rename" 'PASS' 'Changed private pipe name without leaving the old listener.'
        if ($CrashRecovery) { Invoke-CrashRecovery $ctx $HostBefore } else {
            Add-Check "$Backend/external-stop-recovery" 'SKIP' 'Pass -CrashRecovery to externally stop only the test VM.'
        }
        Stop-TestMachine $ctx
        Wait-PipeAbsent $ctx.PrivateB

        [void](Invoke-TestPodman $ctx @('machine', 'set', '--named-pipe-name=', $ctx.Name))
        Start-TestMachine $ctx
        Assert-RunningPolicy $ctx $true $ctx.Name $false $HostBefore
        Stop-TestMachine $ctx
        Wait-PipeAbsent $ctx.Name
        Add-Check "$Backend/reset-name" 'PASS' 'Restored the default machine-derived name.'

        if ($TestGlobalAliasOnIsolatedHost) {
            Assert-True ((Get-PipeNames) -notcontains 'docker_engine') 'The alias is no longer free; refusing to test it.'
            foreach ($private in @($true, $false)) {
                $privateText = $private.ToString().ToLowerInvariant()
                [void](Invoke-TestPodman $ctx @('machine', 'set', "--named-pipe=$privateText", '--docker-compatibility=true', $ctx.Name))
                Start-TestMachine $ctx
                Assert-RunningPolicy $ctx $private $ctx.Name $true $HostBefore
                Stop-TestMachine $ctx
                Wait-PipeAbsent 'docker_engine'
                Wait-PipeAbsent $ctx.Name
                Add-Check "$Backend/global-alias-private-$privateText" 'PASS' 'Global alias was explicitly enabled on the isolated host.'
            }
            [void](Invoke-TestPodman $ctx @('machine', 'set', '--docker-compatibility=false', $ctx.Name))
        } else {
            Add-Check "$Backend/global-alias" 'SKIP' 'Global alias tests are intentionally disabled on coexistence hosts.'
        }
        $passed = $true
    } catch {
        Add-Check "$Backend/integration" 'FAIL' $_.Exception.Message
    } finally {
        if ($attempted) {
            try {
                if ($initialized) {
                    [void](Get-TestInspect $ctx)
                    Stop-TestMachine $ctx
                    foreach ($name in @($ctx.Name, $ctx.PrivateA, $ctx.PrivateB)) { Wait-PipeAbsent $name }
                    if ($TestGlobalAliasOnIsolatedHost) { Wait-PipeAbsent 'docker_engine' }
                    [void](Invoke-TestPodman $ctx @('machine', 'rm', '--force', $ctx.Name) -TimeoutSeconds 180)
                }
                # If init failed part way through, do not blindly unregister a
                # distro or delete a VHD: preserve evidence if it still exists.
                Assert-ProviderAbsent $ctx
                if ($Backend -eq 'hyperv') {
                    $registryAfter = @(Get-HyperVRegistry)
                    Assert-True ((ConvertTo-Json -InputObject $registryBefore -Compress) -eq (ConvertTo-Json -InputObject $registryAfter -Compress)) 'Podman HVSock registry fingerprints changed.'
                }
                $clean = $true
                Add-Check "$Backend/cleanup" 'PASS' 'Only the test machine was removed and its absence verified.'
            } catch {
                Add-Check "$Backend/cleanup" 'FAIL' "Preserving $($ctx.Root): $($_.Exception.Message)"
            }
        } else { $clean = $true }
        if (-not $KeepSandbox -and $passed -and $clean) {
            Remove-Item -LiteralPath $ctx.Root -Recurse -Force
        } else {
            Write-Host "Sandbox retained: $($ctx.Root)"
        }
    }
    if ($passed -and $clean) { return 'pass' }
    return 'fail'
}

function Assert-GlobalTestHost {
    param($Before)
    Assert-True (-not $Before.watched['docker_engine'].present) 'docker_engine already exists; global alias test is unsafe here.'
    Assert-True (-not $Before.watched['dockerDesktopLinuxEngine'].present -and -not $Before.watched['dockerDesktopWindowsEngine'].present) 'Docker Desktop pipes are present.'
    $dockerProcesses = @(Get-Process | Where-Object { $_.ProcessName -match '^(Docker Desktop|com\.docker.*|dockerd|podman|gvproxy|win-sshproxy)$' })
    Assert-True ($dockerProcesses.Count -eq 0) 'Existing Docker or Podman processes are running; refusing global alias tests.'
    Assert-True (@($Before.configHashes.Keys | Where-Object { $_ -like 'Podman/machine/*' }).Count -eq 0) 'Existing Podman machines are configured; refusing global alias tests.'
    Assert-True (-not $Before.docker.available) 'Docker Desktop is reachable; refusing global alias tests.'
}

function Test-HyperVGuest {
    try {
        $system = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        return $system.Manufacturer -eq 'Microsoft Corporation' -and $system.Model -eq 'Virtual Machine'
    } catch { return $false }
}

function Invoke-SelfTest {
    $ctx = New-TestContext 'wsl'
    try {
        Assert-InitialIsolation $ctx
        Assert-True (Test-InDirectory (Join-Path $ctx.Root 'file') $ctx.Root) 'Path guard rejected an inside path.'
        Assert-True (-not (Test-InDirectory ($ctx.Root + '-outside\file') $ctx.Root)) 'Path guard accepted an outside path.'
        $name = "podman-pp-probe-$($script:RunId)"
        $listener = [IO.Pipes.NamedPipeServerStream]::new($name, [IO.Pipes.PipeDirection]::InOut, 1, [IO.Pipes.PipeTransmissionMode]::Byte, [IO.Pipes.PipeOptions]::Asynchronous)
        try {
            Assert-True ((Get-PipeNames) -contains $name) 'Pipe enumeration did not find the unique test listener.'
            Assert-CollisionListenerOwner $listener $name
            Assert-CollisionListenerOwner $listener $name
            $filtered = @(Get-ReportedPipeNames -Names @($name,'unrelated-private-session','docker_engine'))
            Assert-True ($filtered.Count -eq 2 -and $filtered -notcontains 'unrelated-private-session') 'Default pipe report leaked an unrelated name.'
            Assert-True (@(Get-ReportedPipeNames -Names @($name,'unrelated-private-session') -All).Count -eq 2) 'Explicit full pipe inventory failed.'
            $unicode = '測試-WSL' + [char]10
            Assert-True ((Convert-NativeOutput ([Text.Encoding]::Unicode.GetBytes($unicode)) $true) -ceq $unicode) 'WSL UTF-16LE decoder failed.'
            Assert-True ((Convert-NativeOutput ([Text.Encoding]::UTF8.GetBytes($unicode)) $true) -ceq $unicode) 'WSL UTF-8 decoder failed.'
            $id = 'a' * 64
            $container = Convert-ContainerInspectLine "$id|running|start|finish|0"
            Assert-True ($container.id -eq $id -and $container.startedAt -eq 'start') 'Container inventory parser failed.'
            $fixture = New-Inventory 'observed' @($container)
            Assert-InventoryUnchanged 'selftest/container-comparison' $fixture $fixture
            $changed = New-Inventory 'observed' @((Convert-ContainerInspectLine "$id|running|later|finish|1"))
            $rejected = $false
            try { Assert-InventoryUnchanged 'selftest/changed-fixture' $fixture $changed } catch { $rejected = $true }
            Assert-True $rejected 'Container start/restart change was not detected.'
        } finally { $listener.Dispose() }
        Wait-PipeAbsent $name
        $fixtureSnapshot = Get-HostSnapshot
        Assert-True ($null -ne $fixtureSnapshot.wsl -and $null -ne $fixtureSnapshot.hyperv -and $null -ne $fixtureSnapshot.docker.containers -and $null -ne $fixtureSnapshot.hvsockRegistry) 'Host inventory shape is incomplete.'
        Add-Check 'selftest' 'PASS' 'Actual isolated paths/connections, repeat owner probe, pipe privacy, WSL encoding and container comparison verified without starting a VM.'
    } finally {
        Remove-Item -LiteralPath $ctx.Root -Recurse -Force
    }
}

$exitCode = 0
$before = $null
$after = $null
$results = [ordered]@{}
try {
    $podman = (Resolve-Path -LiteralPath $PodmanPath).ProviderPath
    $bin = Split-Path -Parent $podman
    $script:Bundle = [pscustomobject]@{
        Podman = $podman
        GvProxy = (Join-Path $bin 'gvproxy.exe')
        SshProxy = (Join-Path $bin 'win-sshproxy.exe')
    }
    foreach ($file in @($script:Bundle.Podman, $script:Bundle.GvProxy, $script:Bundle.SshProxy)) {
        Assert-True (Test-Path -LiteralPath $file -PathType Leaf) "Portable binary missing: $file"
    }
    $manifestPath = Join-Path $bin 'manifest.json'
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        foreach ($exe in @($script:Bundle.Podman, $script:Bundle.GvProxy, $script:Bundle.SshProxy)) {
            $name = [IO.Path]::GetFileName($exe)
            $entry = $manifest.sha256.PSObject.Properties[$name]
            Assert-True ($null -ne $entry -and (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash -eq $entry.Value) "Binary hash mismatch: $name"
        }
        $script:BundleCommit = [string]$manifest.commit
    }
    if (-not $ReportDirectory) { $ReportDirectory = Join-Path (Get-Location).Path "pipe-policy-report-$($script:RunId)" }
    $ReportDirectory = [IO.Path]::GetFullPath($ReportDirectory)
    Assert-True (-not (Test-Path -LiteralPath $ReportDirectory)) 'Report directory already exists; refusing to overwrite it.'
    [void][IO.Directory]::CreateDirectory($ReportDirectory)
    $script:ReportCreated = $true
    $parent = (Resolve-Path -LiteralPath $SandboxParent).ProviderPath
    Assert-True (Test-Path -LiteralPath $parent -PathType Container) 'Sandbox parent must be an existing writable directory.'
    $script:Root = Join-Path $parent "p$($script:RunId)"
    Assert-True (-not (Test-Path -LiteralPath $script:Root)) 'Temporary sandbox path already exists.'
    [void][IO.Directory]::CreateDirectory($script:Root)
    $script:RootCreated = $true

    $script:GuestIsolation = Test-HyperVGuest
    if ($RequireHyperVGuest) {
        Assert-True $script:GuestIsolation 'Expected a Microsoft Hyper-V Windows guest; refusing to run on the outer host.'
    }
    if ($SelfTest) {
        Invoke-SelfTest
    } elseif (-not $Run) {
        $providers = if ($Provider -eq 'both') { @('wsl', 'hyperv') } else { @($Provider) }
        foreach ($backend in $providers) {
            $blocked = Get-ProviderBlockReason $backend
            if ($blocked) { Add-Check "$backend/preflight" 'SKIP' $blocked } else { Add-Check "$backend/preflight" 'PASS' 'Provider prerequisites appear ready.' }
        }
        Write-Host 'Preflight only. Add -Run to create and test a uniquely named temporary machine.'
    } else {
        $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        Assert-True (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) 'Run from a non-elevated PowerShell session; the test must not have rights to install features or alter shared Hyper-V registry entries.'
        Assert-True (Test-Path -LiteralPath $script:CurlExe -PathType Leaf) 'Windows curl.exe is required for Unix socket verification.'
        $script:ProtectedPodmanPipes = @(Get-ConfiguredPodmanMachines | ForEach-Object pipe | Where-Object { $_ } | Sort-Object -Unique)
        $before = Get-HostSnapshot
        if ($TestGlobalAliasOnIsolatedHost) { Assert-GlobalTestHost $before }
        $providers = if ($Provider -eq 'both') { @('wsl', 'hyperv') } else { @($Provider) }
        foreach ($backend in $providers) {
            $results[$backend] = Invoke-ProviderTests $backend $before
        }
        $after = Get-HostSnapshot
        Assert-HostUnchanged $before $after
        if ($results.Values -contains 'fail') { $exitCode = 1 }
        elseif ($results.Values -contains 'skip') { $exitCode = 2 }
    }
} catch {
    Add-Check 'fatal' 'FAIL' $_.Exception.Message
    $exitCode = 1
} finally {
    if ($null -ne $before -and $null -eq $after) {
        try {
            $after = Get-HostSnapshot
            Assert-HostUnchanged $before $after
        } catch { Add-Check 'final-host-observation' 'FAIL' $_.Exception.Message; $exitCode = 1 }
    }
    if ($null -ne $script:ObservationContext -and -not $KeepSandbox -and (Test-Path -LiteralPath $script:ObservationContext.Root -PathType Container)) {
        try { Remove-Item -LiteralPath $script:ObservationContext.Root -Recurse -Force }
        catch { Add-Check 'observation-cleanup' 'FAIL' 'Could not remove isolated observation directory.'; $exitCode = 1 }
    }
    if ($script:RootCreated -and (Test-Path -LiteralPath $script:Root -PathType Container)) {
        if (-not $KeepSandbox -and @(Get-ChildItem -LiteralPath $script:Root -Force).Count -eq 0) {
            Remove-Item -LiteralPath $script:Root
        }
    }
    $report = [ordered]@{
        schemaVersion = 2; runId = $script:RunId; provider = $Provider; bundleCommit = $script:BundleCommit
        fullPipeInventory = [bool]$IncludeAllPipes; detectedHyperVGuest = $script:GuestIsolation
        timeUtc = [DateTimeOffset]::UtcNow.ToString('o'); exitCode = $exitCode
        sandbox = $script:Root; results = $results; checks = @($script:Checks.ToArray())
        before = $before; after = $after; commands = @($script:Commands.ToArray())
    }
    if ($script:ReportCreated -and (Test-Path -LiteralPath $ReportDirectory -PathType Container)) {
        $reportFile = Join-Path $ReportDirectory 'report.json'
        # The directory was required to be new; never overwrite a preexisting report.
        if (-not (Test-Path -LiteralPath $reportFile)) {
            $report | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $reportFile -Encoding utf8NoBOM
            Write-Host "Report: $reportFile"
        }
    }
}
exit $exitCode
