<# :
@echo off
setlocal
title TurboWiFi
set "TWF_SELF=%~f0"
set "TWF_ARGS=%*"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -Command "& ([ScriptBlock]::Create([IO.File]::ReadAllText($env:TWF_SELF)))"
exit /b %errorlevel%
#>

# ==============================================================================
#   TURBO-WIFI : measure first, change only what helps, undo exactly
#   Single file, no dependencies, Windows PowerShell 5.1 and PowerShell 7
# ==============================================================================

# ------------------------------------------------------------------ system access
# Everything that touches the PC lives in this section, so tests can replace it.

function Test-Elevated {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Test-Interactive {
    try { [Environment]::UserInteractive -and -not [Console]::IsInputRedirected } catch { $false }
}
function Get-OsBuild { [Environment]::OSVersion.Version.Build }
function Read-Key {
    try {
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::Escape) { 'Escape' } else { "$($k.KeyChar)".ToUpper() }
    } catch {
        $r = "$(Read-Host 'Key (empty to exit)')".Trim()
        if ($r) { $r.Substring(0, 1).ToUpper() } else { 'Escape' }
    }
}
function Read-Answer([string]$Prompt) { Read-Host $Prompt }
function Clear-Screen { try { if (-not [Console]::IsOutputRedirected) { Clear-Host } } catch { } }
function Start-Pause([int]$Milliseconds) { Start-Sleep -Milliseconds $Milliseconds }
function Exit-Script([int]$Code) { exit $Code }
function Start-Elevated([string]$Path, [string]$Arguments) {
    # Returns the elevated copy's exit code, or nothing when UAC is declined.
    try { $p = Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList (Get-ElevationArgs $Path $Arguments) -Verb RunAs -Wait -PassThru -ErrorAction Stop }
    catch { return }
    [int]$p.ExitCode
}

function Get-RegValue([string]$Path, [string]$Name) {
    if (Test-Path -LiteralPath $Path) {
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($key.GetValueNames() -contains $Name) { return [pscustomobject]@{ Exists = $true; Value = $key.GetValue($Name) } }
    }
    [pscustomobject]@{ Exists = $false; Value = $null }
}
function Set-RegValue([string]$Path, [string]$Name, $Value, [string]$Kind) {
    # New-Item -Force on an existing key erases all of its values, so only create a missing one.
    if (-not (Test-Path -LiteralPath $Path)) { $null = New-Item -Path $Path -Force -ErrorAction Stop }
    $null = New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $Kind -Force -ErrorAction Stop
}
function Remove-RegValue([string]$Path, [string]$Name) {
    if ((Get-RegValue $Path $Name).Exists) { Remove-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop }
}
function Test-RegKey([string]$Path) { Test-Path -LiteralPath $Path }
function Remove-RegKey([string]$Path) {
    # Only ever removes an empty key.
    if (Test-Path -LiteralPath $Path) {
        $key = Get-Item -LiteralPath $Path -ErrorAction Stop
        if ($key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0) { Remove-Item -LiteralPath $Path -ErrorAction Stop }
    }
}
function Remove-RegTree([string]$Path) { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop }

function Invoke-Netsh([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $out = @(& netsh.exe @Arguments 2>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}
function Invoke-PowerCfg([string[]]$Arguments) {
    $ErrorActionPreference = 'Continue'
    $out = @(& powercfg.exe @Arguments 2>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

function Get-Adapters { Get-NetAdapter -Physical -ErrorAction Stop }
function Get-NetworkInterfaces {
    foreach ($n in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        [pscustomobject]@{ Id = $n.Id; Type = "$($n.NetworkInterfaceType)"; Description = $n.Description; Status = "$($n.OperationalStatus)" }
    }
}
function Get-DefaultRoutes {
    Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object {
        [pscustomobject]@{ ifIndex = $_.ifIndex; NextHop = $_.NextHop; Metric = [int]$_.RouteMetric + [int]$_.InterfaceMetric }
    }
}
function Get-AdapterProps([string]$Name) {
    Get-NetAdapterAdvancedProperty -Name ([WildcardPattern]::Escape($Name)) -ErrorAction SilentlyContinue
}
function Set-AdapterProp([string]$Name, [string]$Keyword, [string[]]$Value) {
    Set-NetAdapterAdvancedProperty -Name ([WildcardPattern]::Escape($Name)) -RegistryKeyword ([WildcardPattern]::Escape($Keyword)) -RegistryValue $Value -NoRestart -ErrorAction Stop
}
function Restart-Adapter([string]$Name) { Restart-NetAdapter -Name ([WildcardPattern]::Escape($Name)) -Confirm:$false -ErrorAction Stop }

function Get-DnsServers($ifIndex) {
    $all = @((Get-DnsClientServerAddress -InterfaceIndex $ifIndex -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ -and $_ -notmatch '^fec0:' })
    @($all | Where-Object { $_ -notmatch ':' }) + @($all | Where-Object { $_ -match ':' })
}
function Set-DnsServers($ifIndex, [string[]]$Servers) { Set-DnsClientServerAddress -InterfaceIndex $ifIndex -ServerAddresses $Servers -ErrorAction Stop }
function Reset-DnsServers($ifIndex) { Set-DnsClientServerAddress -InterfaceIndex $ifIndex -ResetServerAddresses -ErrorAction Stop }
function Get-DnsSuffix($ifIndex) { (Get-DnsClient -InterfaceIndex $ifIndex -ErrorAction Stop).ConnectionSpecificSuffix }
function Clear-DnsCache { Clear-DnsClientCache -ErrorAction SilentlyContinue }
function Measure-DnsQuery([string]$Server, [string]$Name) {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $null = Resolve-DnsName -Name $Name -Server $Server -Type A -DnsOnly -QuickTimeout -NoHostsFile -ErrorAction Stop
        $watch.Elapsed.TotalMilliseconds
    } catch { }
}
function Get-DohEntry([string]$Ip) { Get-DnsClientDohServerAddress -ServerAddress $Ip -ErrorAction SilentlyContinue | Select-Object -First 1 }
function Set-DohEntry([string]$Ip, [string]$Template, [bool]$Fallback, [bool]$Auto) {
    Set-DnsClientDohServerAddress -ServerAddress $Ip -DohTemplate $Template -AllowFallbackToUdp $Fallback -AutoUpgrade $Auto -ErrorAction Stop
}
function Add-DohEntry([string]$Ip, [string]$Template, [bool]$Fallback, [bool]$Auto) {
    $null = Add-DnsClientDohServerAddress -ServerAddress $Ip -DohTemplate $Template -AllowFallbackToUdp $Fallback -AutoUpgrade $Auto -ErrorAction Stop
}
function Remove-DohEntry([string]$Ip) { Remove-DnsClientDohServerAddress -ServerAddress $Ip -ErrorAction Stop }
function Get-TcpEcn { try { "$((Get-NetTCPSetting -SettingName Internet -ErrorAction Stop).EcnCapability)" } catch { } }
function Test-DomainJoined { [bool](Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).PartOfDomain }
function Get-CaptiveText {
    try {
        $request = [System.Net.HttpWebRequest]::Create('http://www.msftconnecttest.com/connecttest.txt')
        $request.Timeout = 4000
        $request.ReadWriteTimeout = 4000
        $request.AllowAutoRedirect = $false
        $response = $request.GetResponse()
        try { (New-Object System.IO.StreamReader($response.GetResponseStream())).ReadToEnd() } finally { $response.Close() }
    } catch { }
}
function Start-Ping([string]$Address) {
    try { (New-Object System.Net.NetworkInformation.Ping).SendPingAsync($Address, 1000) } catch { }
}
function Start-Download([string]$Url) {
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    $client = New-Object System.Net.WebClient
    [pscustomobject]@{ Client = $client; Task = $client.DownloadDataTaskAsync($Url) }
}
function Stop-Download($Download) { $Download.Client.CancelAsync(); $Download.Client.Dispose() }

# ------------------------------------------------------------------ output
function Get-ElevationArgs([string]$Path, [string]$Arguments) { '/s /c ""' + $Path + '" ' + $Arguments + '"' }

function Write-Result([string]$Status, [string]$Text) {
    $badge = @{ Applied = '[+]', 'Green'; Restored = '[+]', 'Green'; Info = '[=]', 'Cyan'; Warn = '[!]', 'Yellow'; Failed = '[x]', 'Red' }[$Status]
    if ($Status -eq 'Failed') { $script:HadFailure = $true }
    $word = ''
    if ($Status -in 'Applied', 'Restored', 'Failed') { $word = "${Status}: " }
    Write-Host "  $($badge[0]) $word$Text" -ForegroundColor $badge[1]
}

function Show-Header {
    Clear-Screen
    Write-Host '=================================================================' -ForegroundColor Cyan
    Write-Host '          TURBO-WIFI : Autonomous Network Engine' -ForegroundColor White
    Write-Host '=================================================================' -ForegroundColor Cyan
}

function Show-Usage {
    Write-Host 'Usage: TurboWiFi.cmd [--diagnose | --apply | --undo | --help]'
    Write-Host '  (no option)   show findings, then choose with one key'
    Write-Host '  --diagnose    read-only report, no administrator needed'
    Write-Host '  --apply       apply the recommended changes (never changes DNS)'
    Write-Host '  --undo        restore what TurboWiFi changed (also --restore, -u)'
}

# ------------------------------------------------------------------ measurement
function Get-Stats([object[]]$Samples) {
    $all = @($Samples)
    $ok = @(foreach ($s in $all) { if ($null -ne $s) { [double]$s } })
    $lost = $all.Count - $ok.Count
    $loss = 0
    if ($all.Count) { $loss = [math]::Round(100 * $lost / $all.Count) }
    $median = $null; $p95 = $null; $jitter = $null
    if ($ok.Count) {
        $sorted = @($ok | Sort-Object)
        $n = $sorted.Count
        $median = ($sorted[[math]::Floor(($n - 1) / 2)] + $sorted[[math]::Floor($n / 2)]) / 2
        $p95 = $sorted[[int][math]::Ceiling(0.95 * $n) - 1]
        $sum = 0
        for ($i = 1; $i -lt $n; $i++) { $sum += [math]::Abs($ok[$i] - $ok[$i - 1]) }
        $jitter = $sum / [math]::Max(1, $n - 1)
    }
    [pscustomobject]@{ Sent = $all.Count; Lost = $lost; Loss = $loss; Median = $median; P95 = $p95; Jitter = $jitter }
}

function Get-PingTime($Task) {
    try {
        if ($Task -and $Task.Wait(2000) -and $Task.Result.Status -eq 'Success') { return [double]$Task.Result.RoundtripTime }
    } catch { }
    $null
}

function Measure-Latency([string[]]$Targets, [int]$Count = 20, [scriptblock]$Until) {
    $tasks = @{}
    foreach ($t in $Targets) { $tasks[$t] = New-Object System.Collections.ArrayList }
    for ($i = 0; $i -lt $Count; $i++) {
        foreach ($t in $Targets) { [void]$tasks[$t].Add((Start-Ping $t)) }
        Start-Pause 100
        if ($Until -and (& $Until)) { break }
    }
    $result = [ordered]@{}
    foreach ($t in $Targets) { $result[$t] = Get-Stats @(foreach ($task in $tasks[$t]) { Get-PingTime $task }) }
    $result
}

function Format-Ms($Stats) {
    if ($null -eq $Stats -or $null -eq $Stats.Median) { return 'no reply' }
    "$([math]::Round($Stats.Median)) ms"
}

function Format-Latency([string]$Label, $Stats, [int]$SlowAt) {
    if ($null -eq $Stats) { return ' {0,-9} unavailable' -f $Label }
    if ($null -eq $Stats.Median) { return ' {0,-9} no reply   {1}% loss' -f $Label, $Stats.Loss }
    $rating = 'good'
    if ($Stats.Jitter -gt 30) { $rating = 'unstable' }
    if ($Stats.Median -gt $SlowAt) { $rating = 'slow' }
    if ($Stats.Loss -ge 5) { $rating = 'lossy' }
    ' {0,-9}{1,4} ms   (p95 {2})   {3}% loss   {4}' -f $Label, [math]::Round($Stats.Median), [math]::Round($Stats.P95), $Stats.Loss, $rating
}

function Get-Verdict($Before, $After) {
    if ($null -eq $Before -or $null -eq $After -or $null -eq $Before.Median -or $null -eq $After.Median) { return 'not comparable' }
    $delta = $After.Median - $Before.Median
    $noise = [math]::Max([math]::Max([double]2, [double](0.2 * $Before.Median)), [double]$Before.Jitter)
    if ([math]::Abs($delta) -le $noise) { return 'no measurable change' }
    if ($delta -lt 0) { 'faster' } else { 'slower' }
}

function Write-Comparison([string]$Label, $Before, $After) {
    Write-Host ('  {0,-9} {1} -> {2}   ({3})' -f $Label, (Format-Ms $Before), (Format-Ms $After), (Get-Verdict $Before $After))
}

function Get-RfInfo([string]$Guid) {
    # Read by value shape, because netsh labels are translated.
    $rf = [pscustomobject]@{ Signal = 'unavailable'; Radio = 'unavailable'; Band = 'unavailable'; Channel = 'unavailable' }
    try { $r = Invoke-Netsh @('wlan', 'show', 'interfaces') } catch { return $rf }
    if ($r.Code -ne 0) { return $rf }
    $inBlock = $false
    foreach ($line in $r.Out) {
        if (-not $inBlock) { $inBlock = $line -match [regex]::Escape($Guid.Trim('{}')); continue }
        if ($line.Trim() -eq '') { break }
        if ($line -notmatch '^\s*(.+?)\s*:\s+(.*?)\s*$') { continue }
        $label = $Matches[1]; $value = $Matches[2]
        if ($value -match '^(\d{1,3})\s*%') { $rf.Signal = "$($Matches[1])%" }
        elseif ($value -match '^802\.11') { $rf.Radio = $value }
        elseif ($value -match '^\d([.,]\d+)?\s*GHz') { $rf.Band = $value }
        elseif ($label -match '^(Channel|Canal|Kanal|Canale|Kanaal)$' -and $value -match '^\d+$') { $rf.Channel = $value }
    }
    $rf
}

# ------------------------------------------------------------------ network facts
function Get-WifiAdapter {
    $wifi = @(Get-Adapters | Where-Object {
            $_ -and $_.NdisPhysicalMedium -eq 9 -and $_.Status -eq 'Up' -and -not $_.Virtual -and $_.InterfaceDescription -notmatch 'Wi-Fi Direct|Virtual' })
    if ($wifi.Count -gt 1) {
        foreach ($route in @(Get-DefaultRoutes | Sort-Object Metric)) {
            $match = @($wifi | Where-Object { $_.ifIndex -eq $route.ifIndex })
            if ($match.Count) { return $match[0] }
        }
    }
    if ($wifi.Count) { $wifi[0] }
}

function Get-AdapterByGuid([string]$Guid) { @(Get-Adapters | Where-Object { $_.InterfaceGuid -eq $Guid })[0] }

function Get-Gateway($Wifi) {
    $routes = @(Get-DefaultRoutes | Where-Object { $_ -and $_.NextHop -and $_.NextHop -ne '0.0.0.0' } | Sort-Object Metric)
    $best = @($routes | Where-Object { $Wifi -and $_.ifIndex -eq $Wifi.ifIndex }) + $routes
    if ($best.Count) { $best[0].NextHop }
}

function Get-ActiveScheme {
    $r = Invoke-PowerCfg @('/getactivescheme')
    if ($r.Code -eq 0 -and ($r.Out -join ' ') -match '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}') { $Matches[0] }
}

function Get-PowerIndex([string]$Scheme, [string]$Rail) {
    # /qh because the setting can be hidden. The last two hex numbers are AC then DC, in any language.
    if (-not $Scheme) { return }
    $setting = '12bbebe6-58d6-4636-95bb-3217ef867c1a'
    $r = Invoke-PowerCfg @('/qh', $Scheme, '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1', $setting)
    $text = $r.Out -join "`n"
    if ($r.Code -ne 0 -or $text -notmatch $setting) { return }
    $hex = @([regex]::Matches($text, '0x[0-9a-fA-F]+') | ForEach-Object { $_.Value })
    if ($hex.Count -lt 2) { return }
    if ($Rail -eq 'ac') { [Convert]::ToInt32($hex[-2], 16) } else { [Convert]::ToInt32($hex[-1], 16) }
}

function Set-PowerIndex([string]$Scheme, [string]$Rail, [int]$Value) {
    $r = Invoke-PowerCfg @("/set${Rail}valueindex", $Scheme, '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1', '12bbebe6-58d6-4636-95bb-3217ef867c1a', "$Value")
    if ($r.Code -ne 0) { throw "powercfg failed: $($r.Out -join ' ')" }
    if ((Get-ActiveScheme) -eq $Scheme) {
        if ((Invoke-PowerCfg @('/setactive', $Scheme)).Code -ne 0) { throw 'powercfg could not activate the power plan' }
    }
}

function Get-RtoValue {
    foreach ($line in (Invoke-Netsh @('int', 'tcp', 'show', 'global')).Out) {
        if ($line -match 'RTO.*:\s*(\d+)\s*$') { return [int]$Matches[1] }
    }
}

function Set-TcpGlobal([string]$Setting) {
    $r = Invoke-Netsh @('int', 'tcp', 'set', 'global', $Setting)
    if ($r.Code -ne 0) { throw "netsh failed: $($r.Out -join ' ')" }
}

function Get-ManualDns([string]$Stack, [string]$Guid) {
    # An empty NameServer value means automatic.
    $v = Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\$Stack\Parameters\Interfaces\$Guid" 'NameServer'
    # Normalised, so a restored IPv6 address compares equal however it was typed.
    "$($v.Value)" -split '[,\s]+' | Where-Object { $_ } | ForEach-Object {
        $ip = $null
        if ([Net.IPAddress]::TryParse($_, [ref]$ip)) { $ip.ToString() } else { $_ }
    }
}

function Get-Prop($Target) {
    $a = Get-AdapterByGuid $Target.guid
    if ($a) { @(Get-AdapterProps $a.Name | Where-Object { $_.RegistryKeyword -eq $Target.keyword })[0] }
}

# ------------------------------------------------------------------ settings
# The one list. Read returns the current state (nothing = unavailable), Wanted the new
# state (nothing = leave it), Write makes the PC match a state, so it also restores.
# Script blocks are not closures, so the paths they need come from functions.
function Get-DoPolicyKey { 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' }
function Get-ProfileKey { 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' }
function Get-Settings {
    $driverRead = {
        param($t)
        $p = Get-Prop $t
        if ($p -and @($p.RegistryValue).Count) { [pscustomobject]@{ value = @($p.RegistryValue) } }
    }
    $driverWrite = {
        param($t, $v)
        $a = Get-AdapterByGuid $t.guid
        if (-not $a) { throw 'adapter not present' }
        Set-AdapterProp $a.Name $t.keyword ([string[]]@($v.value))
    }
    $all = @{
        power = @{
            Label  = 'Wi-Fi power saving'
            Finding = 'Wi-Fi power saving is on', 'turn off while plugged in'
            Read   = { param($t) $v = Get-PowerIndex $t.scheme $t.rail; if ($null -ne $v) { [pscustomobject]@{ value = $v } } }
            Wanted = { param($t, $cur) if ($cur.value -ne 0) { [pscustomobject]@{ value = 0 } } }
            Write  = { param($t, $v) Set-PowerIndex $t.scheme $t.rail $v.value }
        }
        band  = @{
            Label  = 'Preferred Wi-Fi band'
            Finding = 'The adapter does not prefer 5 GHz', 'prefer 5 GHz'
            Driver = $true
            Read   = $driverRead
            Write  = $driverWrite
            Wanted = {
                param($t, $cur)
                $p = Get-Prop $t
                $number = '^\s*\d+\.\s*'
                $now = "$($p.DisplayValue)" -replace $number, ''
                # Only move away from "2.4" or "no preference": 6 GHz and unknown (translated) values stay.
                if (-not ($now -match '^no preference\s*$' -or ($now -match '2[.,]4' -and $now -notmatch '[56]([.,]\d)?\s*G'))) { return }
                # "No preference" on a 6 GHz card may already pick 6 GHz, so forcing 5 GHz could be a downgrade.
                if ($now -match '^no preference' -and @($p.ValidDisplayValues) -match '6\s*G') { return }
                $i = 0
                foreach ($option in @($p.ValidDisplayValues)) {
                    $o = $option -replace $number, ''
                    if ($o -match '5([.,]\d)?\s*G' -and $o -notmatch '2[.,]4|6\s*G|only') { return [pscustomobject]@{ value = @(@($p.ValidRegistryValues)[$i]) } }
                    $i++
                }
            }
        }
        mimo  = @{
            Label  = 'Antenna power saving'
            Finding = 'Antenna (MIMO) power saving is on', 'keep all antennas on'
            Driver = $true
            Read   = $driverRead
            Write  = $driverWrite
            Wanted = {
                param($t, $cur)
                $p = Get-Prop $t
                if ($p.DisplayValue -match '^\s*(\d+\.\s*)?(No SMPS|Disabled)\s*$') { return }
                foreach ($word in 'No SMPS', 'Disabled') {
                    $i = 0
                    foreach ($option in @($p.ValidDisplayValues)) {
                        if ($option -match "^\s*(\d+\.\s*)?$word\s*$") { return [pscustomobject]@{ value = @(@($p.ValidRegistryValues)[$i]) } }
                        $i++
                    }
                }
            }
        }
        do    = @{
            Label  = 'Windows update sharing'
            Finding = 'Windows uploads updates to internet PCs', 'share on your local network only'
            Read   = {
                param($t)
                $v = Get-RegValue (Get-DoPolicyKey) 'DODownloadMode'
                [pscustomobject]@{ exists = $v.Exists; value = $v.Value; keyExisted = [bool](Test-RegKey (Get-DoPolicyKey)) }
            }
            Wanted = {
                param($t, $cur)
                $mode = 1
                $config = Get-RegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config' 'DODownloadMode'
                if ($config.Exists) { $mode = $config.Value }
                if ($cur.exists) { $mode = $cur.value }
                if ($mode -eq 3) { [pscustomobject]@{ exists = $true; value = 1; keyExisted = $cur.keyExisted } }
            }
            Write  = {
                param($t, $v)
                if ($v.exists) { Set-RegValue (Get-DoPolicyKey) 'DODownloadMode' ([int]$v.value) 'DWord' }
                else { Remove-RegValue (Get-DoPolicyKey) 'DODownloadMode' }
                if (-not $v.keyExisted) { Remove-RegKey (Get-DoPolicyKey) }
            }
            Match  = { param($a, $b) $a.exists -eq $b.exists -and (-not $b.exists -or $a.value -eq $b.value) }
        }
        dns   = @{
            Label  = 'DNS servers'
            Read   = {
                param($t)
                if (Get-AdapterByGuid $t.guid) {
                    [pscustomobject]@{ v4 = @(Get-ManualDns 'Tcpip' $t.guid); v6 = @(Get-ManualDns 'Tcpip6' $t.guid) }
                }
            }
            Write  = {
                param($t, $v)
                $a = Get-AdapterByGuid $t.guid
                if (-not $a) { throw 'adapter not present' }
                Reset-DnsServers $a.ifIndex
                $servers = @(@($v.v4) + @($v.v6) | Where-Object { $_ })
                if ($servers.Count) { Set-DnsServers $a.ifIndex ([string[]]$servers) }
            }
        }
        doh   = @{
            Label  = 'Encrypted DNS entry'
            Read   = {
                param($t)
                if ((Get-OsBuild) -lt 22000) { return }
                $e = Get-DohEntry $t.ip
                if ($e) { [pscustomobject]@{ exists = $true; template = "$($e.DohTemplate)"; fallback = [bool]$e.AllowFallbackToUdp; auto = [bool]$e.AutoUpgrade } }
                else { [pscustomobject]@{ exists = $false; template = ''; fallback = $false; auto = $false } }
            }
            Wanted = {
                param($t, $cur)
                if ($cur.auto) { return }
                $template = $cur.template
                if (-not $template) {
                    $template = 'https://dns.google/dns-query'
                    if ($t.ip -match '^(1\.|2606:4700)') { $template = 'https://cloudflare-dns.com/dns-query' }
                }
                [pscustomobject]@{ exists = $true; template = $template; fallback = $true; auto = $true }
            }
            Write  = {
                param($t, $v)
                $present = [bool](Get-DohEntry $t.ip)
                if (-not $v.exists) { if ($present) { Remove-DohEntry $t.ip } }
                elseif ($present) { Set-DohEntry $t.ip $v.template $v.fallback $v.auto }
                else { Add-DohEntry $t.ip $v.template $v.fallback $v.auto }
            }
        }
        # The last three have no Wanted: they are only used to remove TurboWiFi v1 leftovers.
        mm    = @{
            Label = 'Multimedia profile'
            Read  = { param($t) [pscustomobject]@{ value = (Get-RegValue (Get-ProfileKey) $t.name).Value } }
            Write = { param($t, $v) Set-RegValue (Get-ProfileKey) $t.name ([int]$v.value) 'DWord' }
        }
        ecn   = @{
            Label = 'TCP ECN'
            Read  = { param($t) $e = Get-TcpEcn; if ($e) { [pscustomobject]@{ value = $e.ToLower() } } }
            Write = { param($t, $v) Set-TcpGlobal "ecncapability=$($v.value)" }
            # "default" cannot be read back as a word; netsh's exit code is the check.
            Match = { param($a, $b) $b.value -eq 'default' -or $a.value -eq $b.value }
        }
        rto   = @{
            Label = 'TCP initial RTO'
            Read  = { param($t) $r = Get-RtoValue; if ($r) { [pscustomobject]@{ value = $r } } }
            Write = { param($t, $v) Set-TcpGlobal "initialrto=$([int]$v.value)" }
        }
    }
    foreach ($s in $all.Values) {
        if (-not $s.Match) { $s.Match = { param($a, $b) Test-SameState $a $b } }
    }
    $all
}

function Test-SameState($A, $B) {
    if ($null -eq $A) { return $false }
    foreach ($p in $B.PSObject.Properties.Name) {
        if ((@($A.$p) -join ',') -ne (@($B.$p) -join ',')) { return $false }
    }
    $true
}

function New-Change([string]$Id, $Target, $Current, $New) {
    $parts = @($Id) + @(foreach ($n in 'guid', 'scheme', 'rail', 'keyword', 'ip', 'name') { if ($Target.$n) { $Target.$n } })
    [pscustomobject]@{ Key = $parts -join '|'; Id = $Id; Target = $Target; Current = $Current; New = $New }
}

function Get-Plan($Wifi) {
    $settings = Get-Settings
    $items = @(); $missing = @(); $targets = @()
    if ($Wifi) {
        try { $targets += , @('power', [pscustomobject]@{ scheme = (Get-ActiveScheme); rail = 'ac' }) } catch { $missing += $settings.power.Label }
        $props = @()
        try { $props = @(Get-AdapterProps $Wifi.Name) } catch { }
        $keywords = @{ band = '^\*?(PreferBand|PreferredBand|BandPreference|BandPref|RoamingPreferredBandType)$'; mimo = 'MIMOPowerSave|SMPS' }
        foreach ($id in 'band', 'mimo') {
            $p = @($props | Where-Object { $_.RegistryKeyword -match $keywords[$id] })
            if ($p.Count) { $targets += , @($id, [pscustomobject]@{ guid = $Wifi.InterfaceGuid; keyword = $p[0].RegistryKeyword }) }
            else { $missing += $settings[$id].Label }
        }
    }
    $targets += , @('do', [pscustomobject]@{ })
    foreach ($pair in $targets) {
        $id = $pair[0]; $target = $pair[1]; $s = $settings[$id]
        try {
            $current = & $s.Read $target
            if ($null -eq $current) { $missing += $s.Label; continue }
            $new = & $s.Wanted $target $current
            if ($new) { $items += New-Change $id $target $current $new }
        } catch { $missing += $s.Label }
    }
    [pscustomobject]@{ Items = @($items); Missing = @($missing) }
}

# ------------------------------------------------------------------ save, write, read back, undo
function Read-State {
    $v = Get-RegValue 'HKLM:\SOFTWARE\TurboWiFi' 'State'
    if (-not $v.Exists) { return }
    try { $state = "$($v.Value)" | ConvertFrom-Json } catch { $state = $null }
    if ($state.version -ne 1) { throw 'The saved state in HKLM\SOFTWARE\TurboWiFi is unreadable or from another version. Nothing was touched.' }
    $state.entries
}

function Save-State([object[]]$Entries) {
    $key = 'HKLM:\SOFTWARE\TurboWiFi'
    if (-not $Entries.Count) {
        Remove-RegValue $key 'State'
        Remove-RegKey $key
        return
    }
    $json = ConvertTo-Json -InputObject @{ version = 1; entries = @($Entries) } -Depth 6 -Compress
    Set-RegValue $key 'State' $json 'String'
    if ((Get-RegValue $key 'State').Value -cne $json) { throw 'the saved state did not read back' }
}

function Invoke-Change([object[]]$Items) {
    # Returns $false when the originals could not be saved, in which case nothing was written.
    $settings = Get-Settings
    try {
        $entries = @(Read-State)
        $known = @($entries | ForEach-Object { $_.key })
        $new = @(foreach ($i in $Items) {
                if ($known -notcontains $i.Key) { [pscustomobject]@{ key = $i.Key; id = $i.Id; target = $i.Target; original = $i.Current } }
            })
        if ($new.Count) { Save-State ($entries + $new) }
    } catch {
        Write-Result Failed "could not save the current settings, so nothing was changed. $($_.Exception.Message)"
        return $false
    }
    foreach ($i in $Items) {
        $s = $settings[$i.Id]
        try {
            $null = & $s.Write $i.Target $i.New
            if (-not (& $s.Match (& $s.Read $i.Target) $i.New)) { throw 'the value did not stick (read back differs)' }
            Write-Result Applied $s.Label
        } catch { Write-Result Failed "$($s.Label): $($_.Exception.Message)" }
    }
    $true
}

function Restore-Entries([object[]]$Entries, [scriptblock]$OnRestored) {
    # Newest first. Returns the adapters whose driver settings changed.
    $settings = Get-Settings
    $restart = @{}
    for ($n = $Entries.Count - 1; $n -ge 0; $n--) {
        $e = $Entries[$n]
        $label = $e.id
        try {
            $s = $settings[$e.id]
            if (-not $s) { throw 'unknown setting' }
            $label = $s.Label
            $current = & $s.Read $e.target
            if ($null -eq $current) { throw 'not available now (adapter or power plan missing?)' }
            # Already original (say the write failed during apply): nothing to write or restart.
            if (-not (Test-SameState $current $e.original)) {
                $null = & $s.Write $e.target $e.original
                if ($s.Driver) { $restart[$e.target.guid] = $true }
                if (-not (& $s.Match (& $s.Read $e.target) $e.original)) { throw 'read back differs' }
            }
            if ($OnRestored) { $null = & $OnRestored $e }
            Write-Result Restored $label
        } catch { Write-Result Failed "${label}: $($_.Exception.Message)" }
    }
    $restart.Keys
}

function Wait-Adapter([string]$Guid, [bool]$Routed) {
    for ($i = 0; $i -lt 30; $i++) {
        Start-Pause 1000
        $a = Get-AdapterByGuid $Guid
        if ($a.Status -eq 'Up' -and (-not $Routed -or @(Get-DefaultRoutes | Where-Object { $_.ifIndex -eq $a.ifIndex }).Count)) { return $true }
    }
    $false
}

function Restart-Drivers([string[]]$Guids) {
    foreach ($guid in $Guids) {
        try {
            $a = Get-AdapterByGuid $guid
            # Restarting a disabled adapter would enable it; it loads the values when it next starts.
            # A disconnected one is still restarted, or it would keep running the old values.
            if (-not $a -or $a.Status -in 'Disabled', 'Not Present') { continue }
            $wasUp = $a.Status -eq 'Up'
            $routed = [bool]@(Get-DefaultRoutes | Where-Object { $_.ifIndex -eq $a.ifIndex }).Count
            Write-Result Warn "Restarting $($a.Name): Wi-Fi drops for a few seconds..."
            Restart-Adapter $a.Name
            if ($wasUp) {
                if (-not (Wait-Adapter $guid $routed)) { throw 'it did not reconnect within 30 s' }
                Write-Result Info 'Reconnected.'
            }
        } catch { Write-Result Failed "adapter restart: $($_.Exception.Message)" }
    }
}

# ------------------------------------------------------------------ actions
function Invoke-Apply {
    $wifi = Get-WifiAdapter
    if (-not $wifi) { Write-Result Warn 'No connected Wi-Fi adapter: driver and Wi-Fi power settings are not touched.' }
    $plan = Get-Plan $wifi
    if (-not $plan.Items.Count) { Write-Result Info 'Nothing to change.'; return }

    $targets = @(@((Get-Gateway $wifi), '1.1.1.1') | Where-Object { $_ })
    $before = $null
    try { $before = Measure-Latency $targets } catch { Write-Result Warn "Could not measure first: $($_.Exception.Message)" }

    $settings = Get-Settings
    $driver = @($plan.Items | Where-Object { $settings[$_.Id].Driver })
    if ($driver.Count) { Write-Result Warn 'Wi-Fi will drop for a few seconds while the adapter restarts.' }
    if (-not (Invoke-Change $plan.Items)) { return }
    if ($driver.Count) { Restart-Drivers @($wifi.InterfaceGuid) }

    try {
        $after = Measure-Latency $targets
        Write-Host ''
        foreach ($t in $targets) {
            $label = 'Router'
            if ($t -eq '1.1.1.1') { $label = 'Internet' }
            Write-Comparison $label $before[$t] $after[$t]
        }
    } catch { Write-Result Warn "Could not measure afterwards: $($_.Exception.Message)" }
}

function Invoke-Undo {
    try { $script:Pending = @(Read-State) } catch { Write-Result Failed $_.Exception.Message; return }
    if (-not $script:Pending.Count) { Write-Result Info 'Nothing to undo.'; return }
    $restart = @(Restore-Entries $script:Pending {
            param($e)
            $script:Pending = @($script:Pending | Where-Object { $_.key -ne $e.key })
            Save-State $script:Pending
        })
    if ($restart.Count) { Restart-Drivers $restart }
    try { Clear-DnsCache } catch { }
    if ($script:Pending.Count) { Write-Result Warn 'Some settings are still saved. Run undo again once the problem is fixed.' }
}

function Get-DnsProviders {
    [ordered]@{
        Cloudflare = '1.1.1.1', '1.0.0.1', '2606:4700:4700::1111', '2606:4700:4700::1001'
        Google     = '8.8.8.8', '8.8.4.4', '2001:4860:4860::8888', '2001:4860:4860::8844'
    }
}

function Measure-DnsBench($Resolvers) {
    $names = 'google.com', 'youtube.com', 'wikipedia.org', 'microsoft.com', 'apple.com', 'amazon.com', 'cloudflare.com', 'github.com', 'netflix.com', 'reddit.com'
    $keys = @($Resolvers.Keys)
    $samples = @{}
    foreach ($k in $keys) { $samples[$k] = New-Object System.Collections.ArrayList }
    for ($i = 0; $i -lt $names.Count; $i++) {
        for ($j = 0; $j -lt $keys.Count; $j++) {
            $k = $keys[($i + $j) % $keys.Count]
            [void]$samples[$k].Add((Measure-DnsQuery $Resolvers[$k] $names[$i]))
        }
    }
    $result = [ordered]@{}
    foreach ($k in $keys) { $result[$k] = Get-Stats $samples[$k].ToArray() }
    $result
}

function Get-DnsOffer($Bench) {
    # Offer only when clearly faster: <= 70% of the current median, >= 20 ms better, no more failures.
    $current = $Bench['current']
    if ($null -eq $current -or $null -eq $current.Median) { return }
    $best = $null
    foreach ($name in 'Cloudflare', 'Google') {
        $c = $Bench[$name]
        if ($null -eq $c -or $null -eq $c.Median) { continue }
        if ($c.Median -le 0.7 * $current.Median -and $current.Median - $c.Median -ge 20 -and $c.Lost -le $current.Lost) {
            if (-not $best -or $c.Median -lt $Bench[$best].Median) { $best = $name }
        }
    }
    $best
}

function Get-DnsReport($ifIndex) {
    $resolvers = [ordered]@{}
    if ($ifIndex) {
        $current = @(Get-DnsServers $ifIndex)
        if ($current.Count) { $resolvers['current'] = $current[0] }
    }
    $providers = Get-DnsProviders
    foreach ($name in $providers.Keys) { $resolvers[$name] = $providers[$name][0] }
    $bench = Measure-DnsBench $resolvers
    [pscustomobject]@{ Bench = $bench; Offer = (Get-DnsOffer $bench) }
}

function Get-DnsBlock($Wifi) {
    # Returns why DNS must be left alone, or nothing.
    try {
        foreach ($n in @(Get-NetworkInterfaces)) {
            if ($n.Status -ne 'Up') { continue }
            if ($n.Description -match 'VPN|WireGuard|Wintun|TAP-Windows|OpenVPN|Tailscale|ZeroTier|AnyConnect|Fortinet|GlobalProtect|WARP|NordLynx' -or
                ($n.Type -match 'Tunnel|Ppp' -and $n.Description -notmatch 'Teredo|ISATAP|6to4')) { return 'a VPN is active' }
        }
        $physical = @(Get-Adapters | Where-Object { -not $_.Virtual } | ForEach-Object { $_.ifIndex })
        if (@(Get-DefaultRoutes | Where-Object { $_ -and $physical -notcontains $_.ifIndex }).Count) { return 'traffic leaves through a virtual adapter (VPN?)' }
        if (Test-DomainJoined) { return 'this PC is joined to a domain' }
        if ((Get-DnsSuffix $Wifi.ifIndex) -match '(^|\.)(corp|internal|intranet|local|ad)\.?$') { return 'this looks like an internal company or home network' }
        if ("$(Get-CaptiveText)".Trim() -ne 'Microsoft Connect Test') { return 'there is a sign-in page (captive portal) or no internet' }
    } catch { "the network could not be checked ($($_.Exception.Message))" }
}

function Invoke-DnsSwitch {
    $wifi = Get-WifiAdapter
    if (-not $wifi) { Write-Result Warn 'DNS left alone: no connected Wi-Fi adapter.'; return }
    $block = Get-DnsBlock $wifi
    if ($block) { Write-Result Warn "DNS left alone: $block."; return }
    $report = Get-DnsReport $wifi.ifIndex
    if (-not $report.Offer) { Write-Result Info 'DNS left alone: nothing is clearly faster.'; return }
    Write-Result Warn "Switching DNS to $($report.Offer). If your current DNS blocks ads or trackers, that stops."

    $settings = Get-Settings
    $ips = (Get-DnsProviders)[$report.Offer]
    $items = @()
    foreach ($ip in $ips) {
        $target = [pscustomobject]@{ ip = $ip }
        try {
            $current = & $settings.doh.Read $target
            if ($current) {
                $new = & $settings.doh.Wanted $target $current
                if ($new) { $items += New-Change 'doh' $target $current $new }
            }
        } catch { Write-Result Warn "Encrypted DNS unavailable for ${ip}: $($_.Exception.Message)" }
    }
    $target = [pscustomobject]@{ guid = $wifi.InterfaceGuid }
    $new = [pscustomobject]@{ v4 = @($ips | Where-Object { $_ -notmatch ':' }); v6 = @($ips | Where-Object { $_ -match ':' }) }
    $items += New-Change 'dns' $target (& $settings.dns.Read $target) $new

    if (-not (Invoke-Change $items)) { return }
    try {
        Clear-DnsCache
        $after = Measure-DnsBench ([ordered]@{ current = $ips[0] })
        Write-Host ''
        Write-Comparison 'DNS' $report.Bench['current'] $after['current']
    } catch { Write-Result Warn "Could not measure afterwards: $($_.Exception.Message)" }
    if ((Get-OsBuild) -ge 22000) { Write-Result Info 'Windows was asked to encrypt DNS (DoH). Plain DNS stays allowed as a fallback.' }
}

function Invoke-LoadTest {
    Write-Result Info 'The load test downloads about 50 MB from speed.cloudflare.com and measures delay meanwhile.'
    if ((Read-Answer 'Continue? [y/N]') -notmatch '^\s*y(es)?\s*$') { return }
    try {
        $idle = (Measure-Latency @('1.1.1.1'))['1.1.1.1']
        $download = Start-Download 'https://speed.cloudflare.com/__down?bytes=50000000'
        try {
            # 200 rounds of 100 ms: about 20 s at most.
            $loaded = (Measure-Latency @('1.1.1.1') 200 { $download.Task.IsCompleted })['1.1.1.1']
            $failed = $download.Task.IsFaulted
        } finally { Stop-Download $download }
        if ($failed) { Write-Result Failed 'the download did not work, so there is no result.'; return }
        Write-Host "  idle $(Format-Ms $idle) -> loaded $(Format-Ms $loaded)   ($($loaded.Loss)% loss while loaded)"
        if ($null -eq $idle.Median) { Write-Result Warn 'No ping replies, so this cannot be judged.' }
        elseif ($null -eq $loaded.Median -or $loaded.Median - $idle.Median -gt 30) {
            Write-Result Warn 'Delay rises a lot under load. Turn on SQM / Smart Queue on your router.'
        } else { Write-Result Info 'Delay holds up well under load.' }
    } catch { Write-Result Failed "load test: $($_.Exception.Message)" }
}

# ------------------------------------------------------------------ TurboWiFi v1 leftovers
function Get-SavedNumber($Value, [long]$Min, [long]$Max) {
    if ("$Value" -match '^\d{1,9}$' -and [long]"$Value" -ge $Min -and [long]"$Value" -le $Max) { [int]"$Value" }
}

function Get-V1Plan {
    # The snapshot is in HKCU (user-writable): every value is validated. A saved value equal to
    # what v1 itself wrote is not evidence of the original, so the Windows default is used.
    # A setting is only touched while it still holds the value v1 wrote.
    $snap = @{}
    foreach ($n in 'OriginalDns', 'OriginalEcn', 'OriginalRto', 'OriginalDO', 'OriginalNetThrottle', 'OriginalSysResp', 'OriginalPowerAc', 'OriginalPowerDc') {
        $v = Get-RegValue 'HKCU:\Software\TurboWiFi\Snapshot' $n
        if ($v.Exists) { $snap[$n] = $v.Value }
    }
    $settings = Get-Settings
    $items = New-Object System.Collections.ArrayList
    $notes = @(); $unreadable = $false
    $add = {
        param($id, $target, $state, $text)
        $change = New-Change $id $target $null $null
        [void]$items.Add([pscustomobject]@{ key = $change.Key; id = $id; target = $target; original = $state; text = $text })
    }

    $saved = @("$($snap.OriginalDns)" -split ',' | Where-Object { $_ })
    $bad = @($saved | Where-Object { $ip = $null; $_ -notmatch '^(\d{1,3}\.){3}\d{1,3}$' -or -not [Net.IPAddress]::TryParse($_, [ref]$ip) })
    # v1 also saved router-assigned (DHCP) servers. Pinning a private one would break DNS elsewhere.
    $private = @($saved | Where-Object { $_ -match '^(10\.|127\.|192\.168\.|169\.254\.|172\.(1[6-9]|2\d|3[01])\.)' })
    if ($bad.Count -or $private.Count -or ($saved -join ',') -eq '1.1.1.1,1.0.0.1,8.8.8.8') { $saved = @() }
    $dnsFound = $false
    foreach ($a in @(Get-Adapters | Where-Object { $_ -and -not $_.Virtual })) {
        $target = [pscustomobject]@{ guid = $a.InterfaceGuid }
        $current = & $settings.dns.Read $target
        if ((@($current.v4) -join ',') -ne '1.1.1.1,1.0.0.1,8.8.8.8') { continue }
        $dnsFound = $true
        $dhcp = @("$((Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($a.InterfaceGuid)" 'DhcpNameServer').Value)" -split '[,\s]+')
        $restore = $saved
        if (-not @($saved | Where-Object { $dhcp -notcontains $_ }).Count) { $restore = @() }
        $text = 'automatic'
        if ($restore.Count) { $text = $restore -join ', ' }
        & $add 'dns' $target ([pscustomobject]@{ v4 = @($restore); v6 = @($current.v6) }) "DNS on $($a.Name): $text"
    }
    if (-not $dnsFound) { $notes += 'DNS left as it is: it is not the list TurboWiFi v1 wrote.' }

    $none = [pscustomobject]@{ }
    $current = & $settings.ecn.Read $none
    if ($null -eq $current) { $unreadable = $true }
    elseif ($current.value -eq 'enabled') {
        $value = 'default'
        if ("$($snap.OriginalEcn)" -eq 'disabled') { $value = 'disabled' }
        & $add 'ecn' $none ([pscustomobject]@{ value = $value }) "TCP ECN: $value"
    }
    $current = & $settings.rto.Read $none
    if ($null -eq $current) { $unreadable = $true }
    elseif ($current.value -eq 300) {
        $value = Get-SavedNumber $snap.OriginalRto 301 3000
        if (-not $value) { $value = 1000 }
        & $add 'rto' $none ([pscustomobject]@{ value = $value }) "TCP initial RTO: $value ms"
    }

    $current = & $settings.do.Read $none
    if ($current.exists -and "$($current.value)" -eq '0') {
        $value = Get-SavedNumber $snap.OriginalDO 1 100
        if (@(1, 2, 3, 99, 100) -notcontains $value) { $value = $null }
        $text = 'remove the policy (Windows default)'
        if ($value) { $text = "mode $value" }
        & $add 'do' $none ([pscustomobject]@{ exists = [bool]$value; value = $value; keyExisted = $true }) "Windows update sharing: $text"
    }

    foreach ($entry in @(
            @{ Name = 'NetworkThrottlingIndex'; Wrote = @('-1', '4294967295'); Saved = 'OriginalNetThrottle'; Max = 70; Default = 10 },
            @{ Name = 'SystemResponsiveness'; Wrote = @('0'); Saved = 'OriginalSysResp'; Max = 100; Default = 20 })) {
        $target = [pscustomobject]@{ name = $entry.Name }
        $current = & $settings.mm.Read $target
        if ($entry.Wrote -notcontains "$($current.value)") { continue }
        $value = Get-SavedNumber $snap[$entry.Saved] 1 $entry.Max
        if (-not $value) { $value = $entry.Default }
        & $add 'mm' $target ([pscustomobject]@{ value = $value }) "$($entry.Name): $value"
    }

    # No saved power value means v1 could not read the setting, so it did not write it either.
    $scheme = Get-ActiveScheme
    foreach ($rail in 'ac', 'dc') {
        if (-not $snap.ContainsKey("OriginalPower$rail")) { continue }
        $target = [pscustomobject]@{ scheme = $scheme; rail = $rail }
        $current = & $settings.power.Read $target
        if ($null -eq $current) { $unreadable = $true; continue }
        if ($current.value -ne 0) { continue }
        $value = Get-SavedNumber $snap["OriginalPower$rail"] 1 3
        if (-not $value) {
            $default = Get-RegValue "HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerSettings\19cbb8fa-5279-450e-9fac-8a3d5fedd0c1\12bbebe6-58d6-4636-95bb-3217ef867c1a\DefaultPowerSchemeValues\$scheme" "$($rail.ToUpper())SettingIndex"
            $value = @{ ac = 0; dc = 2 }[$rail]
            if ($default.Exists) { $value = [int]$default.Value }
        }
        if ($value -ne 0) { & $add 'power' $target ([pscustomobject]@{ value = $value }) "Wi-Fi power saving ($($rail.ToUpper())): level $value" }
    }

    if ((Get-OsBuild) -ge 22000) {
        $one = [pscustomobject]@{ ip = '1.1.1.1' }; $eight = [pscustomobject]@{ ip = '8.8.8.8' }
        $a = & $settings.doh.Read $one; $b = & $settings.doh.Read $eight
        if ($a.auto -and $b.auto) {
            foreach ($pair in @($one, $a), @($eight, $b)) {
                $state = [pscustomobject]@{ exists = $true; template = $pair[1].template; fallback = $false; auto = $false }
                & $add 'doh' $pair[0] $state "Encrypted DNS auto-upgrade for $($pair[0].ip): off"
            }
        }
    }
    $notes += 'Preferred band: v1 may have changed it but did not save the old value, so it is left as it is.'
    [pscustomobject]@{ Items = @($items.ToArray()); Notes = $notes; Unreadable = $unreadable }
}

function Invoke-Cleanup {
    $snapshot = 'HKCU:\Software\TurboWiFi\Snapshot'
    if (-not (Test-RegKey $snapshot)) { Write-Result Info 'No old TurboWiFi settings found.'; return }
    try { $plan = Get-V1Plan } catch { Write-Result Failed "could not check the old settings: $($_.Exception.Message)"; return }
    Write-Host ''
    Write-Host 'Removing old TurboWiFi settings will change:'
    if (-not $plan.Items.Count) { Write-Host '  nothing (only the old snapshot is removed)' }
    foreach ($i in $plan.Items) { Write-Host "  - $($i.text)" }
    foreach ($note in $plan.Notes) { Write-Result Info $note }
    if ($plan.Unreadable) { Write-Result Warn 'Some current values cannot be read, so the old snapshot will be kept.' }
    if ((Read-Answer 'Make these changes? [y/N]') -notmatch '^\s*y(es)?\s*$') { Write-Result Info 'Nothing changed.'; return }

    $failedBefore = $script:HadFailure
    $script:HadFailure = $false
    $null = Restore-Entries $plan.Items
    $ok = -not $script:HadFailure -and -not $plan.Unreadable
    $script:HadFailure = $failedBefore -or $script:HadFailure
    try {
        Clear-DnsCache
        if ($ok) {
            Remove-RegTree $snapshot
            Remove-RegKey 'HKCU:\Software\TurboWiFi'
            Write-Result Info 'Old TurboWiFi snapshot removed.'
        } else { Write-Result Warn 'The old snapshot was kept.' }
    } catch { Write-Result Failed "could not remove the old snapshot: $($_.Exception.Message)" }
}

# ------------------------------------------------------------------ diagnose and menu
function Get-Diagnosis {
    Write-Host 'Measuring, usually 10 to 30 seconds...'
    $d =[pscustomobject]@{ Wifi = $null; Rf = $null; Router = $null; Internet = $null; Bench = $null; Offer = $null; Block = $null; Plan = $null; Saved = 0; V1 = $false; Errors = @() }
    try { $d.Wifi = Get-WifiAdapter; if ($d.Wifi) { $d.Rf = Get-RfInfo $d.Wifi.InterfaceGuid } } catch { $d.Errors += "adapter: $($_.Exception.Message)" }
    try {
        $gateway = Get-Gateway $d.Wifi
        $ping = Measure-Latency @(@($gateway, '1.1.1.1') | Where-Object { $_ })
        if ($gateway) { $d.Router = $ping[$gateway] }
        $d.Internet = $ping['1.1.1.1']
    } catch { $d.Errors += "ping: $($_.Exception.Message)" }
    try {
        $index = $d.Wifi.ifIndex
        if (-not $index) { $index = @(Get-DefaultRoutes | Sort-Object Metric)[0].ifIndex }
        $report = Get-DnsReport $index
        $d.Bench = $report.Bench
        if ($d.Wifi) {
            $d.Block = Get-DnsBlock $d.Wifi
            if (-not $d.Block) { $d.Offer = $report.Offer }
        }
    } catch { $d.Errors += "DNS: $($_.Exception.Message)" }
    try { $d.Plan = Get-Plan $d.Wifi } catch { $d.Errors += "settings: $($_.Exception.Message)" }
    try { $d.Saved = @(Read-State).Count } catch { $d.Errors += $_.Exception.Message }
    try { $d.V1 = [bool](Test-RegKey 'HKCU:\Software\TurboWiFi\Snapshot') } catch { }
    $d
}

function Show-Diagnosis($d) {
    Show-Header
    if ($d.Wifi) {
        $channel = $d.Rf.Channel
        if ($channel -ne 'unavailable') { $channel = "ch $channel" } else { $channel = 'channel unavailable' }
        Write-Host " Wi-Fi  |  band $($d.Rf.Band)  |  $channel  |  $($d.Rf.Radio)  |  signal $($d.Rf.Signal)"
        if ($d.Rf.Signal -eq 'unavailable') { Write-Host ' (Windows 11 may require location permission to read Wi-Fi details.)' -ForegroundColor Gray }
    } else { Write-Host ' No connected Wi-Fi adapter: driver settings will not be changed.' -ForegroundColor Yellow }

    Write-Host (Format-Latency 'Router' $d.Router 20)
    Write-Host (Format-Latency 'Internet' $d.Internet 80)
    if ($d.Bench) {
        $line = ' {0,-9} ' -f 'DNS'
        if ($d.Bench['current']) { $line += Format-Ms $d.Bench['current'] } else { $line += 'unavailable' }
        foreach ($name in 'Cloudflare', 'Google') { $line += "   $name $(Format-Ms $d.Bench[$name])" }
        if ($d.Offer) { $line += '   slow' }
        Write-Host $line
    }

    Write-Host ' FINDINGS'
    $count = 0
    $settings = Get-Settings
    foreach ($i in @($d.Plan.Items)) {
        if (-not $i) { continue }
        $finding = $settings[$i.Id].Finding
        Write-Host ('  ! {0,-42} -> {1}' -f $finding[0], $finding[1]) -ForegroundColor Yellow
        $count++
    }
    if ($d.Offer) { Write-Host "  ! DNS is slower than $($d.Offer) -> press [D] (loses ad-blocking, if yours has it)" -ForegroundColor Yellow; $count++ }
    if ($d.Router -and ($d.Router.Loss -ge 5 -or $d.Router.Median -gt 20)) {
        Write-Host '  ! The router replies slowly or drops pings  -> move closer or try another channel' -ForegroundColor Yellow
        $count++
    }
    if (-not $count) { Write-Host '  Nothing worth changing.' }
    if ($d.Block) { Write-Result Info "DNS left alone: $($d.Block)." }
    if ($d.Plan.Missing.Count) { Write-Host "  Not available here: $($d.Plan.Missing -join ', ')" -ForegroundColor Gray }
    foreach ($e in $d.Errors) { Write-Result Warn $e }
}

function Show-Menu {
    while ($true) {
        $d = Get-Diagnosis
        Show-Diagnosis $d
        $keys = [ordered]@{}
        $changes = @($d.Plan.Items | Where-Object { $_ }).Count
        if ($changes) { $keys['A'] = "Apply $changes change(s)" }
        if ($d.Offer) { $keys['D'] = 'Switch DNS' }
        if ($d.Internet -and $null -ne $d.Internet.Median) { $keys['T'] = 'Load test' }
        if ($d.Saved) { $keys['U'] = 'Undo' }
        if ($d.V1) { $keys['L'] = 'Remove old TurboWiFi settings' }
        Write-Host ''
        Write-Host (((@($keys.Keys | ForEach-Object { "[$_] $($keys[$_])" }) + '[Esc] Exit')) -join '  ') -ForegroundColor Cyan

        do { $key = Read-Key } until ($key -eq 'Escape' -or ($key -and $keys.Contains($key)))
        if ($key -eq 'Escape') { return }
        try {
            switch ($key) {
                'A' { Invoke-Apply }
                'D' { Invoke-DnsSwitch }
                'T' { Invoke-LoadTest }
                'U' { Invoke-Undo }
                'L' { Invoke-Cleanup }
            }
        } catch { Write-Result Failed $_.Exception.Message }
        Write-Host ''
        Write-Host 'Press any key to return to the menu.'
        $null = Read-Key
    }
}

# ------------------------------------------------------------------ entry point
function Read-Options([string]$Line) {
    $options = @{ Action = 'menu'; Elevated = $false }
    foreach ($a in @($Line -split '\s+' | ForEach-Object { $_.Trim('"') } | Where-Object { $_ })) {
        if ($a -eq '--elevated') { $options.Elevated = $true; continue }
        $name = switch ($a) { '--diagnose' { 'diagnose' } '--apply' { 'apply' } '--undo' { 'undo' } '--restore' { 'undo' } '-u' { 'undo' } '--help' { 'help' } }
        if (-not $name -or $options.Action -ne 'menu') { return }
        $options.Action = $name
    }
    $options
}

function Invoke-Action($Options, [string]$Self) {
    # Sets $script:ExitCode and $script:Hold (keep the window open).
    $action = $Options.Action
    if ($action -eq 'help') { Show-Usage; return }
    if ($action -eq 'diagnose') { Show-Diagnosis (Get-Diagnosis); return }
    if ($action -eq 'menu' -and -not (Test-Interactive)) {
        Show-Diagnosis (Get-Diagnosis)
        Write-Result Info 'Input is not interactive: nothing was changed. Use --apply to apply.'
        return
    }

    if (-not (Test-Elevated)) {
        # $Self is empty under "irm | iex"; --elevated marks the relaunched copy, so there is no loop.
        if ($Self -and -not $Options.Elevated) {
            Write-Host 'Asking for administrator rights...'
            $arguments = '--elevated'
            if ($action -ne 'menu') { $arguments = "--$action --elevated" }
            $code = Start-Elevated $Self $arguments
            if ($null -ne $code) { $script:ExitCode = $code; return }
        }
        Show-Diagnosis (Get-Diagnosis)
        if ($Self) { Write-Result Warn 'Administrator rights were not granted. Running read-only: nothing was changed.' }
        else { Write-Result Warn 'Running read-only. To apply changes, open PowerShell as Administrator and run the same command again.' }
        if ($action -ne 'menu') { $script:ExitCode = 1 }
        $script:Hold = $true
        return
    }

    switch ($action) {
        'menu' { Show-Menu }
        'apply' { Invoke-Apply }
        'undo' { Invoke-Undo }
    }
    $script:ExitCode = [int]$script:HadFailure
    if ($action -ne 'menu') { $script:Hold = $Options.Elevated -or $script:HadFailure }
}

function Invoke-Main {
    param([string]$CommandLine = $env:TWF_ARGS, [string]$Self = $env:TWF_SELF)
    $ErrorActionPreference = 'Stop'
    $script:HadFailure = $false
    $script:ExitCode = 0
    $script:Hold = $false
    if (-not $Self) { $CommandLine = '' }
    $options = Read-Options $CommandLine
    if (-not $options) {
        Show-Usage
        $script:ExitCode = 2
        $script:Hold = $true
    } else {
        try { Invoke-Action $options $Self }
        catch {
            Write-Result Failed $_.Exception.Message
            $script:ExitCode = 1
            $script:Hold = $true
        }
    }
    # Never exit under "irm | iex": that would close the user's shell.
    if ($Self) {
        if ($script:Hold -and (Test-Interactive)) { $null = Read-Answer 'Press Enter to close' }
        Exit-Script $script:ExitCode
    }
}

Invoke-Main
