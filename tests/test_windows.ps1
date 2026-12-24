# Tests for TurboWiFi.cmd. No Pester. Run:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_windows.ps1
# Every system call is replaced by an in-memory fake; the entry point is never evaluated.
# -Launcher additionally runs ONLY "--help" and a bogus option through cmd.exe.
param([switch]$Launcher)

Import-Module Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility
$ErrorActionPreference = 'Stop'
$target = Join-Path (Split-Path $PSScriptRoot -Parent) 'TurboWiFi.cmd'

$script:Fails = 0
$script:Passes = 0
function Assert($cond, $msg) { if (-not $cond) { throw "assert: $msg" } }
function T([string]$name, [scriptblock]$body) {
    try { New-World; & $body; $script:Passes++ }
    catch { $script:Fails++; "FAIL $name : $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }
}

# ---------------------------------------------------------------- static checks
$parseErrors = $null; $tokens = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($target, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { $parseErrors | ForEach-Object { "FAIL parse: $($_.Message) line $($_.Extent.StartLineNumber)" }; exit 1 }

$statements = @($ast.EndBlock.Statements)
$functions = @($statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
$other = @($statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
if ($other.Count -ne 1 -or $other[0].Extent.Text -ne 'Invoke-Main' -or $statements[-1].Extent.Text -ne 'Invoke-Main') {
    "FAIL top level must be function definitions plus one final 'Invoke-Main'"; exit 1
}

$raw = [IO.File]::ReadAllBytes($target)
$text = [IO.File]::ReadAllText($target)
$stub = $text.Substring(0, $text.IndexOf('#>'))
if ($raw[0] -eq 0xEF) { "FAIL file has a BOM"; exit 1 }
if (@($raw | Where-Object { $_ -gt 127 }).Count) { "FAIL file is not pure ASCII"; exit 1 }
if ($stub -match '(?im)^\s*:\w|\bgoto\b') { "FAIL batch stub has a label or goto"; exit 1 }
if ($stub -notmatch 'set "TWF_SELF=%~f0"' -or $stub -notmatch 'set "TWF_ARGS=%\*"') { "FAIL stub does not set TWF_SELF/TWF_ARGS"; exit 1 }
if ($stub -match "ReadAllText\('") { "FAIL stub splices the path into PowerShell"; exit 1 }

# Functions allowed to touch the system. Each one MUST have a fake below.
$wrappers = 'Test-Elevated','Test-Interactive','Get-OsBuild','Read-Key','Read-Answer','Clear-Screen','Start-Pause','Exit-Script','Start-Elevated',
    'Get-RegValue','Set-RegValue','Remove-RegValue','Test-RegKey','Remove-RegKey','Remove-RegTree','Invoke-Netsh','Invoke-PowerCfg',
    'Get-Adapters','Get-NetworkInterfaces','Get-DefaultRoutes','Get-AdapterProps','Set-AdapterProp','Restart-Adapter',
    'Get-DnsServers','Set-DnsServers','Reset-DnsServers','Get-DnsSuffix','Clear-DnsCache','Measure-DnsQuery',
    'Get-DohEntry','Set-DohEntry','Add-DohEntry','Remove-DohEntry','Get-TcpEcn','Test-DomainJoined','Get-CaptiveText',
    'Start-Ping','Start-Download','Stop-Download'
$systemPattern = '\b(Get|Set|New|Remove|Add|Clear)-(Item|ItemProperty|ItemPropertyValue)\b|\bTest-Path\b|\bGet-Net(Adapter|Route|TCPSetting|IPConfiguration)\w*\b|\b(Set|Restart|Enable|Disable)-NetAdapter\w*|-DnsClient\w*|\bResolve-DnsName\b|\bGet-CimInstance\b|\bStart-Process\b|\bStart-Sleep\b|\bRead-Host\b|\bClear-Host\b|\b(netsh|powercfg|ipconfig|cmd|fltmc|reg|sc)\.exe|\[(System\.)?(Net\.(NetworkInformation|WebClient|WebRequest|HttpWebRequest|Sockets)|Console\]|Security\.|Diagnostics\.Process|IO\.File)|Microsoft\.Win32|(?m)^\s*(netsh|powercfg|ipconfig)\s'
$leaks = @($functions | Where-Object { $wrappers -notcontains $_.Name -and $_.Extent.Text -match $systemPattern } | ForEach-Object { $_.Name })
if ($leaks.Count) { "FAIL system access outside wrappers: $($leaks -join ', ')"; exit 1 }

# From here on an unmocked system call must fail instead of reaching the PC.
$PSModuleAutoLoadingPreference = 'None'
$savedPath = $env:PATH
$env:PATH = ''
foreach ($f in $functions) { . ([ScriptBlock]::Create($f.Extent.Text)) }
$real = @{}
foreach ($w in $wrappers) {
    $item = Get-Item "function:$w" -ErrorAction SilentlyContinue
    if (-not $item) { "FAIL wrapper missing: $w"; exit 1 }
    $real[$w] = $item.ScriptBlock
}

# ---------------------------------------------------------------- fake world
$G = '{11111111-2222-3333-4444-555555555555}'
$G2 = '{99999999-2222-3333-4444-555555555555}'
$SCHEME = '381b4222-f694-41f0-9685-ff5bb260df2e'
$SUB = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
$SET = '12bbebe6-58d6-4636-95bb-3217ef867c1a'
$TCPIP = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
$TCPIP6 = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters\Interfaces'
$DOP = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
$DOC = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization\Config'
$SNAP = 'HKCU:\Software\TurboWiFi\Snapshot'
$STATE = 'HKLM:\SOFTWARE\TurboWiFi'
$MM = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'

function New-Adapter($name, $guid, $index, $medium, $virtual, $status, $desc) {
    [pscustomobject]@{ Name = $name; InterfaceGuid = $guid; ifIndex = $index; NdisPhysicalMedium = $medium; Virtual = $virtual; Status = $status; InterfaceDescription = $desc }
}
function New-World {
    $script:Out = New-Object System.Collections.ArrayList
    $script:W = @{
        Elevated = $true; Interactive = $false; Build = 22631; ElevateResult = 0
        Keys = New-Object System.Collections.ArrayList; Answers = New-Object System.Collections.ArrayList
        Log = New-Object System.Collections.ArrayList; Fail = @{}; Exit = $null
        Adapters = @(
            (New-Adapter 'Wi-Fi Direct' '{dddddddd-0000-0000-0000-000000000000}' 9 9 $true 'Up' 'Microsoft Wi-Fi Direct Virtual Adapter'),
            (New-Adapter 'Ethernet' '{eeeeeeee-0000-0000-0000-000000000000}' 3 14 $false 'Disconnected' 'Realtek PCIe GbE'),
            (New-Adapter 'Wi-Fi' $G 7 9 $false 'Up' 'Realtek 8852CE WiFi 6E PCI-E NIC')
        )
        Routes = @([pscustomobject]@{ ifIndex = 7; NextHop = '192.168.1.1'; Metric = 35 })
        Interfaces = @([pscustomobject]@{ Id = $G; Type = 'Wireless80211'; Description = 'Realtek 8852CE'; Status = 'Up' })
        Props = @{ 'Wi-Fi' = @{
            PreferBand = @{ Value = '1'; Regs = @('0','1','2','3'); Valid = @('1. No Preference','2. 2.4G first','3. 5G first','4. 6G first') }
            MIMOPowerSaveMode = @{ Value = '0'; Regs = @('0','1','2','3'); Valid = @('Auto SMPS','Static SMPS','Dynamic SMPS','No SMPS') }
        } }
        Scheme = $SCHEME; Power = @{ $SCHEME = @{ ac = 2; dc = 2 } }
        Reg = @{
            $DOC = @{ DODownloadMode = 3 }
            "$TCPIP\$G" = @{ NameServer = '' }
            "$TCPIP6\$G" = @{ NameServer = '' }
        }
        Doh = @{
            '1.1.1.1' = @{ template = 'https://cloudflare-dns.com/dns-query'; fallback = $false; auto = $false }
            '1.0.0.1' = @{ template = 'https://cloudflare-dns.com/dns-query'; fallback = $false; auto = $false }
            '2606:4700:4700::1111' = @{ template = 'https://cloudflare-dns.com/dns-query'; fallback = $false; auto = $false }
            '8.8.8.8' = @{ template = 'https://dns.google/dns-query'; fallback = $false; auto = $false }
        }
        Ecn = 'enabled'; Rto = 300
        Effective = @('192.168.1.1'); Suffix = ''; Domain = $false; Captive = 'Microsoft Connect Test'
        DnsMs = @{ '192.168.1.1' = 180; '1.1.1.1' = 30; '8.8.8.8' = 45 }
        PingMs = @{ '192.168.1.1' = 4; '1.1.1.1' = 30 }
        Wlan = @(
            '', 'There is 1 interface on the system:', '',
            '    Name                   : Wi-Fi',
            '    Description            : Realtek 802.11ac NIC',
            "    GUID                   : $($G.Trim('{}'))",
            '    Band                   : 5 GHz',
            '    Channel                : 153',
            '    Radio type             : 802.11ax',
            '    Signal                 : 80% ', '', '  Hosted network status  : Not available')
    }
}

function Canon($o) {
    if ($o -is [System.Collections.IDictionary]) { '{' + (($o.Keys | Sort-Object | ForEach-Object { "$_=" + (Canon $o[$_]) }) -join ';') + '}' }
    elseif ($o -is [array]) { '[' + (($o | ForEach-Object { Canon $_ }) -join ',') + ']' }
    else { "$o" }
}
function Dump { Canon @{ Reg = $W.Reg; Power = $W.Power; Props = $W.Props; Doh = $W.Doh; Tcp = @{ e = $W.Ecn; r = $W.Rto } } }
function Said($pattern) { [bool](@($script:Out) -match $pattern).Count }
function Writes { @($W.Log | Where-Object { $_ -like 'write:*' }) }
function Run([string]$line, [string]$self = 'C:\fake\TurboWiFi.cmd') { $W.Exit = $null; Invoke-Main $line $self }
function Saved { if ($W.Reg.ContainsKey($STATE)) { @((ConvertFrom-Json $W.Reg[$STATE]['State']).entries) } else { @() } }
function Act([scriptblock]$s) { $script:HadFailure = $false; & $s }
function SetDns([string]$v4, [string]$v6) { $W.Reg["$TCPIP\$G"].NameServer = $v4; $W.Reg["$TCPIP6\$G"].NameServer = $v6 }

# ---------------------------------------------------------------- fakes
function Write-Host { param([Parameter(Position = 0)]$Object, [switch]$NoNewline, $ForegroundColor, $BackgroundColor) [void]$script:Out.Add("$Object") }
function Test-Elevated { $W.Elevated }
function Test-Interactive { $W.Interactive }
function Get-OsBuild { $W.Build }
function Read-Key { if ($W.Keys.Count) { $k = $W.Keys[0]; $W.Keys.RemoveAt(0); $k } else { 'Escape' } }
function Read-Answer($prompt) { [void]$W.Log.Add("ask:$prompt"); if ($W.Answers.Count) { $a = $W.Answers[0]; $W.Answers.RemoveAt(0); $a } else { '' } }
function Clear-Screen { }
function Start-Pause($ms) { }
function Exit-Script($code) { $W.Exit = $code }
function Start-Elevated($Path, $Arguments) { [void]$W.Log.Add("elevate:$Path|$Arguments"); $W.ElevateResult }
function Get-RegValue($Path, $Name) {
    if ($W.Reg.ContainsKey($Path) -and $W.Reg[$Path].ContainsKey($Name)) { [pscustomobject]@{ Exists = $true; Value = $W.Reg[$Path][$Name] } }
    else { [pscustomobject]@{ Exists = $false; Value = $null } }
}
function Set-RegValue($Path, $Name, $Value, $Kind) {
    if ($Path -eq $STATE -and $W.Fail['save']) { throw 'access denied' }
    if ($Path -eq $STATE -and $W.Fail['savedrop']) { return }
    if ($W.Fail["reg:$Name"]) { throw 'access denied' }
    if ($Path -ne $STATE) { [void]$W.Log.Add("write:reg:$Name") }
    if (-not $W.Reg.ContainsKey($Path)) { $W.Reg[$Path] = @{} }
    $W.Reg[$Path][$Name] = $Value
}
function Remove-RegValue($Path, $Name) { if ($Path -ne $STATE) { [void]$W.Log.Add("write:regdel:$Name") }; if ($W.Reg.ContainsKey($Path)) { $W.Reg[$Path].Remove($Name) } }
function Test-RegKey($Path) { $W.Reg.ContainsKey($Path) }
function Remove-RegKey($Path) { if ($W.Reg.ContainsKey($Path) -and $W.Reg[$Path].Count -eq 0) { $W.Reg.Remove($Path) } }
function Remove-RegTree($Path) { [void]$W.Log.Add("write:regtree:$Path"); $W.Reg.Remove($Path) }
function Invoke-Netsh([string[]]$a) {
    $line = $a -join ' '
    $out = @()
    if ($line -eq 'wlan show interfaces') { $out = $W.Wlan }
    elseif ($line -eq 'int tcp show global') { $out = @('Querying active state...', "ECN-Funktion                        : $($W.Ecn)", "Initial RTO                         : $($W.Rto)") }
    elseif ($line -match '^int tcp set global ecncapability=(\w+)$') { [void]$W.Log.Add("write:$line"); $W.Ecn = $(if ($Matches[1] -eq 'default') { 'disabled' } else { $Matches[1] }) }
    elseif ($line -match '^int tcp set global initialrto=(\d+)$') { [void]$W.Log.Add("write:$line"); $W.Rto = [int]$Matches[1] }
    else { throw "unexpected netsh $line" }
    [pscustomobject]@{ Code = 0; Out = $out }
}
function Invoke-PowerCfg([string[]]$a) {
    $out = @(); $code = 0
    switch ($a[0]) {
        '/getactivescheme' { $out = @("GUID des Energieschemas: $($W.Scheme)  (Ausbalanciert)") }
        '/qh' {
            if (-not $W.Power.ContainsKey($a[1])) { $code = 1 } else {
                $p = $W.Power[$a[1]]
                $out = @("GUID des Energieschemas: $($a[1])", "  GUID der Untergruppe: $($a[2])", "    GUID der Energieeinstellung: $($a[3])",
                    '      Index der moeglichen Einstellung: 000', '      Index der moeglichen Einstellung: 001',
                    ('    Index der aktuellen Wechselstromeinstellung: 0x{0:x8}' -f $p.ac), ('    Index der aktuellen Gleichstromeinstellung: 0x{0:x8}' -f $p.dc))
            }
        }
        { $_ -in '/setacvalueindex','/setdcvalueindex' } {
            if ($W.Fail['power']) { $code = 1 } else {
                [void]$W.Log.Add("write:power:$($a -join ' ')")
                $rail = $a[0].Substring(4, 2)
                $W.Power[$a[1]][$rail] = [int]$a[4]
            }
        }
        '/setactive' { [void]$W.Log.Add("setactive:$($a[1])") }
        default { throw "unexpected powercfg $($a -join ' ')" }
    }
    [pscustomobject]@{ Code = $code; Out = $out }
}
function Get-Adapters { $W.Adapters }
function Get-NetworkInterfaces { $W.Interfaces }
function Get-DefaultRoutes { $W.Routes }
function Get-AdapterProps($Name) {
    if (-not $W.Props.ContainsKey($Name)) { return }
    foreach ($kw in $W.Props[$Name].Keys) {
        $p = $W.Props[$Name][$kw]
        [pscustomobject]@{ RegistryKeyword = $kw; RegistryValue = @($p.Value); DisplayValue = $p.Valid[[array]::IndexOf($p.Regs, $p.Value)]; ValidDisplayValues = $p.Valid; ValidRegistryValues = $p.Regs }
    }
}
function Set-AdapterProp($Name, $Keyword, [string[]]$Value) {
    if ($W.Fail["prop:$Keyword"]) { throw 'driver rejected the value' }
    [void]$W.Log.Add("write:prop:$Keyword=$($Value[0])")
    if ($W.Fail["noop:$Keyword"]) { return }
    $W.Props[$Name][$Keyword].Value = $Value[0]
}
function Restart-Adapter($Name) { [void]$W.Log.Add("restart:$Name") }
function Get-DnsServers($ifIndex) { $W.Effective }
function Set-DnsServers($ifIndex, [string[]]$Servers) {
    [void]$W.Log.Add("write:dns:$($Servers -join ',')")
    $guid = @($W.Adapters | Where-Object { $_.ifIndex -eq $ifIndex })[0].InterfaceGuid
    $v4 = @($Servers | Where-Object { $_ -notmatch ':' }); $v6 = @($Servers | Where-Object { $_ -match ':' })
    if ($v4.Count) { $W.Reg["$TCPIP\$guid"].NameServer = $v4 -join ',' }
    if ($v6.Count) { $W.Reg["$TCPIP6\$guid"].NameServer = $v6 -join ',' }
}
function Reset-DnsServers($ifIndex) {
    [void]$W.Log.Add('write:dnsreset')
    $guid = @($W.Adapters | Where-Object { $_.ifIndex -eq $ifIndex })[0].InterfaceGuid
    $W.Reg["$TCPIP\$guid"].NameServer = ''; $W.Reg["$TCPIP6\$guid"].NameServer = ''
}
function Get-DnsSuffix($ifIndex) { $W.Suffix }
function Clear-DnsCache { }
function Measure-DnsQuery($Server, $Name) { if ($W.DnsMs.ContainsKey($Server)) { $W.DnsMs[$Server] } }
function Get-DohEntry($Ip) {
    if ($W.Doh.ContainsKey($Ip)) { $e = $W.Doh[$Ip]; [pscustomobject]@{ ServerAddress = $Ip; DohTemplate = $e.template; AllowFallbackToUdp = $e.fallback; AutoUpgrade = $e.auto } }
}
function Set-DohEntry($Ip, $Template, $Fallback, $Auto) { [void]$W.Log.Add("write:doh:$Ip"); $W.Doh[$Ip] = @{ template = $Template; fallback = [bool]$Fallback; auto = [bool]$Auto } }
function Add-DohEntry($Ip, $Template, $Fallback, $Auto) { Set-DohEntry $Ip $Template $Fallback $Auto }
function Remove-DohEntry($Ip) { [void]$W.Log.Add("write:dohdel:$Ip"); $W.Doh.Remove($Ip) }
function Get-TcpEcn { $W.Ecn }
function Test-DomainJoined { $W.Domain }
function Get-CaptiveText { $W.Captive }
function Start-Ping($Address) {
    if ($W.Fail["fault:$Address"]) { $s = New-Object 'System.Threading.Tasks.TaskCompletionSource[object]'; $s.SetException([Exception]'unreachable'); return $s.Task }
    if ($W.PingMs.ContainsKey($Address)) { [System.Threading.Tasks.Task]::FromResult([pscustomobject]@{ Status = 'Success'; RoundtripTime = $W.PingMs[$Address] }) }
    else { [System.Threading.Tasks.Task]::FromResult([pscustomobject]@{ Status = 'TimedOut'; RoundtripTime = 0 }) }
}
function Start-Download($Url) { [void]$W.Log.Add("download:$Url"); [pscustomobject]@{ Task = [System.Threading.Tasks.Task]::FromResult(1) } }
function Stop-Download($Download) { }

foreach ($w_ in $wrappers) {
    if ((Get-Item "function:$w_").ScriptBlock.ToString() -eq $real[$w_].ToString()) { "FAIL wrapper has no fake: $w_"; exit 1 }
}

# ---------------------------------------------------------------- arguments and launch
T 'unknown option touches nothing' {
    $before = Dump
    foreach ($bad in '--bogus', '--apply --undo', '/x', '--apply extra') {
        Run $bad
        Assert ($W.Exit -eq 2) "exit 2 for $bad, got $($W.Exit)"
    }
    Assert ($W.Log.Count -eq 0) "log: $($W.Log -join ';')"
    Assert ((Dump) -eq $before) 'world changed'
    Assert (Said 'Usage') 'usage printed'
}
T 'help never elevates' {
    $W.Elevated = $false
    Run '--help'
    Assert ($W.Exit -eq 0) 'exit 0'
    Assert ($W.Log.Count -eq 0) 'nothing touched'
}
T 'diagnose is read-only, never elevates' {
    $W.Elevated = $false; $before = Dump
    Run '--diagnose'
    Assert ($W.Exit -eq 0) "exit $($W.Exit): $($script:Out -join '|')"
    Assert ((Dump) -eq $before -and (Writes).Count -eq 0) 'changed'
    Assert (-not ($W.Log -match 'elevate')) 'elevated'
    Assert (Said 'Router\s+4 ms') 'router line'
    Assert (Said 'Internet\s+30 ms') 'internet line'
    Assert (Said 'DNS\s+180 ms.*Cloudflare 30 ms.*slow') 'dns line'
    Assert (Said '5 GHz.*ch 153.*80%') 'rf line'
    Assert (Said 'power saving is on') 'finding'
}
T 'non-interactive with no option never applies' {
    $W.Elevated = $false; $W.Interactive = $false; $before = Dump
    Run ''
    Assert ($W.Exit -eq 0 -and (Dump) -eq $before -and $W.Log.Count -eq 0) "exit $($W.Exit) log $($W.Log -join ';')"
    $W.Elevated = $true
    Run ''
    Assert ((Dump) -eq $before -and $W.Log.Count -eq 0) 'applied while elevated and non-interactive'
}
T 'iex never exits and never changes when not admin' {
    $W.Elevated = $false; $W.Interactive = $true; $before = Dump
    Invoke-Main '' ''
    Assert ($null -eq $W.Exit) 'called exit'
    Assert ((Dump) -eq $before -and (Writes).Count -eq 0 -and -not ($W.Log -match 'elevate')) 'changed or elevated'
    Assert (Said 'Administrator') 'says how to apply'
    Invoke-Main '' ''
    Assert ($null -eq $W.Exit) 'second run exit'
}
T 'iex ignores stale TWF_ARGS' {
    $W.Elevated = $true; $before = Dump
    Invoke-Main '--apply' ''
    Assert ((Dump) -eq $before -and $null -eq $W.Exit) 'applied or exited'
}
T 'elevation passes path and option, propagates exit code, no loop' {
    $W.Elevated = $false; $W.ElevateResult = 1
    Run '--apply' "C:\a b (1) & o'brien\TurboWiFi.cmd"
    Assert ($W.Exit -eq 1) 'exit propagated'
    Assert ($W.Log -contains "elevate:C:\a b (1) & o'brien\TurboWiFi.cmd|--apply --elevated") "log $($W.Log -join ';')"
    Assert ((Writes).Count -eq 0) 'wrote while not elevated'
    $W.Log.Clear(); Run '--apply --elevated'
    Assert (-not ($W.Log -match 'elevate') -and $W.Exit -eq 1 -and (Writes).Count -eq 0) 'relaunch loop or write'
}
T 'declined UAC is read-only' {
    $W.Elevated = $false; $W.ElevateResult = $null; $before = Dump
    Run '--undo'
    Assert ($W.Exit -eq 1 -and (Dump) -eq $before -and (Writes).Count -eq 0) 'exit/world'
    Assert (Said 'read-only') 'says so'
    $W.Interactive = $true; [void]$W.Keys.AddRange(@('A','D','U','Escape'))
    Run ''
    Assert ((Dump) -eq $before -and (Writes).Count -eq 0) 'menu changed something without admin'
}
T 'elevation command line quoting' {
    $c = Get-ElevationArgs "C:\a b (1) & o'brien\T.cmd" '--apply --elevated'
    Assert ($c -eq ('/s /c ""C:\a b (1) & o''brien\T.cmd" --apply --elevated"')) $c
}

# ---------------------------------------------------------------- apply and undo
T 'apply changes only what can help, then undo is identical' {
    $before = Dump
    Run '--apply'
    Assert ($W.Exit -eq 0) "exit $($W.Exit): $($script:Out -join '|')"
    Assert ($W.Power[$SCHEME].ac -eq 0 -and $W.Power[$SCHEME].dc -eq 2) 'power'
    Assert ($W.Props['Wi-Fi'].PreferBand.Value -eq '2') 'band 5G'
    Assert ($W.Props['Wi-Fi'].MIMOPowerSaveMode.Value -eq '3') 'No SMPS'
    Assert ($W.Reg[$DOP].DODownloadMode -eq 1) 'DO LAN only'
    Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '' -and -not ($W.Log -match 'write:dns|write:doh')) 'apply touched DNS'
    Assert (@($W.Log -match 'restart:').Count -eq 1 -and $W.Log -contains 'restart:Wi-Fi') 'one restart'
    $lastProp = -1; for ($i = 0; $i -lt $W.Log.Count; $i++) { if ($W.Log[$i] -like 'write:prop:*') { $lastProp = $i } }
    Assert ($W.Log.IndexOf('restart:Wi-Fi') -gt $lastProp) 'restart after driver writes'
    Assert (Said 'drop') 'warns about drop'
    Assert (Said 'no measurable change') 'before/after verdict'
    $W.Log.Clear(); Run '--undo'
    Assert ($W.Exit -eq 0) "undo exit: $($script:Out -join '|')"
    Assert ((Dump) -eq $before) "undo differs:`n$(Dump)`n$before"
    Assert (@($W.Log -match 'restart:').Count -eq 1) 'one restart on undo'
}
T 'second apply changes nothing and restarts nothing' {
    Run '--apply'; $W.Log.Clear(); Run '--apply'
    Assert ((Writes).Count -eq 0 -and -not ($W.Log -match 'restart')) "$($W.Log -join ';')"
    Assert (Said 'Nothing to change') 'message'
}
T 'two applies before one undo keep the first original' {
    $before = Dump
    Run '--apply'
    $W.Power[$SCHEME].ac = 1
    Run '--apply'
    Assert ($W.Power[$SCHEME].ac -eq 0) 'reapplied'
    Run '--undo'
    Assert ((Dump) -eq $before) 'original lost'
}
T 'power scheme switched: restore the saved plan only' {
    $before = Dump
    Run '--apply'
    $W.Power['aaaaaaaa-0000-0000-0000-000000000000'] = @{ ac = 3; dc = 3 }; $W.Scheme = 'aaaaaaaa-0000-0000-0000-000000000000'
    $W.Log.Clear(); Run '--undo'
    Assert ($W.Power[$SCHEME].ac -eq 2 -and $W.Power[$W.Scheme].ac -eq 3) 'wrong scheme'
    Assert (-not ($W.Log -match 'setactive')) 'activated a non-active scheme'
}
T 'adapter changed between apply and undo' {
    $before = Dump
    Run '--apply'
    $W.Adapters[2].Status = 'Disabled'
    $W.Adapters += (New-Adapter 'Wi-Fi 2' $G2 12 9 $false 'Up' 'USB Wi-Fi')
    Run '--undo'
    Assert ($W.Exit -eq 0 -and (Dump) -eq $before) "exit $($W.Exit): $($script:Out -join '|')"
}
T 'missing adapter keeps its entries and reports Failed' {
    Run '--apply'
    $kept = $W.Adapters
    $W.Adapters = @($kept | Where-Object { $_.Name -ne 'Wi-Fi' })
    Run '--undo'
    Assert ($W.Exit -eq 1 -and (Said 'Failed')) 'reports failure'
    Assert ($W.Power[$SCHEME].ac -eq 2 -and -not $W.Reg.ContainsKey($DOP)) 'others restored'
    $ids = @(Saved | ForEach-Object { $_.id } | Sort-Object)
    Assert (($ids -join ',') -eq 'band,mimo') "kept: $ids"
    $W.Adapters = $kept
    Run '--undo'
    Assert ($W.Exit -eq 0 -and $W.Props['Wi-Fi'].PreferBand.Value -eq '1' -and -not $W.Reg.ContainsKey($STATE)) 'later undo'
}
T 'failed write reports Failed, keeps state, exit 1, others still apply' {
    $W.Fail['prop:PreferBand'] = $true
    Run '--apply'
    Assert ($W.Exit -eq 1 -and (Said 'Failed.*driver rejected')) "exit $($W.Exit)"
    Assert ($W.Power[$SCHEME].ac -eq 0 -and $W.Props['Wi-Fi'].MIMOPowerSaveMode.Value -eq '3') 'others'
    Assert (@(Saved | Where-Object { $_.id -eq 'band' }).Count -eq 1) 'state kept'
    Run '--undo'
    Assert ($W.Exit -eq 0 -and -not $W.Reg.ContainsKey($STATE)) 'undo stuck on a setting that never changed'
}
T 'write that does not stick is Failed, not Applied' {
    $W.Fail['noop:PreferBand'] = $true
    Run '--apply'
    Assert ($W.Exit -eq 1 -and (Said 'Failed.*band')) "exit $($W.Exit): $($script:Out -join '|')"
    Assert (-not (Said 'Applied.*band')) 'claimed applied'
}
T 'save failure changes nothing' {
    foreach ($mode in 'save', 'savedrop') {
        New-World; $W.Fail[$mode] = $true; $before = Dump
        Run '--apply'
        Assert ($W.Exit -eq 1 -and (Dump) -eq $before -and (Writes).Count -eq 0 -and -not ($W.Log -match 'restart')) "$mode : exit $($W.Exit) $($W.Log -join ';')"
    }
}
T 'corrupt saved state is never overwritten' {
    $W.Reg[$STATE] = @{ State = '{not json' }; $before = Dump
    Run '--apply'
    Assert ($W.Exit -eq 1 -and (Dump) -eq $before) 'overwritten or changed'
    Run '--undo'
    Assert ($W.Exit -eq 1 -and (Dump) -eq $before) 'undo changed'
}
T 'undo with nothing saved' {
    $before = Dump; Run '--undo'
    Assert ($W.Exit -eq 0 -and (Dump) -eq $before -and (Said 'Nothing to undo')) 'x'
}

# ---------------------------------------------------------------- driver option rules
T '6 GHz and unrecognised band values are left alone' {
    foreach ($case in @(@('3', '4. 6G first'), @('2', '3. 5G first'), @('0', '1. Keine Praeferenz'), @('1', 'Auto'))) {
        New-World
        $b = $W.Props['Wi-Fi'].PreferBand; $b.Value = $case[0]
        $b.Valid[[array]::IndexOf($b.Regs, $case[0])] = $case[1]
        Run '--apply'
        Assert ($b.Value -eq $case[0]) "changed from $($case[1]) to $($b.Value)"
    }
}
T 'No Preference is left alone on a card that offers 6 GHz' {
    $b = $W.Props['Wi-Fi'].PreferBand; $b.Value = '0'
    Run '--apply'
    Assert ($b.Value -eq '0') "changed to $($b.Value)"
    New-World
    $b = $W.Props['Wi-Fi'].PreferBand; $b.Value = '0'
    $b.Regs = @('0','1','2'); $b.Valid = @('1. No Preference','2. 2.4G first','3. 5G first')
    Run '--apply'
    Assert ($b.Value -eq '2') "no 6G: stayed $($b.Value)"
}
T '2.4 GHz preference moves to 5 GHz' {
    $W.Props['Wi-Fi'].PreferBand.Value = '1'
    Run '--apply'
    Assert ($W.Props['Wi-Fi'].PreferBand.Value -eq '2') 'x'
    New-World
    $W.Props['Wi-Fi'].Remove('PreferBand')
    $W.Props['Wi-Fi'].RoamingPreferredBandType = @{ Value = '1'; Regs = @('0','1','2'); Valid = @('1. No Preference','2. Prefer 2.4GHz band','3. Prefer 5.2GHz band') }
    Run '--apply'
    Assert ($W.Props['Wi-Fi'].RoamingPreferredBandType.Value -eq '2') 'intel names'
}
T 'Dynamic SMPS and Auto are never chosen' {
    $m = $W.Props['Wi-Fi'].MIMOPowerSaveMode
    $m.Regs = @('0','1','2'); $m.Valid = @('Auto SMPS','Static SMPS','Dynamic SMPS')
    Run '--apply'
    Assert ($m.Value -eq '0') "chose $($m.Value)"
    New-World
    $m = $W.Props['Wi-Fi'].MIMOPowerSaveMode
    $m.Valid = @('1. Auto','2. Dynamic SMPS','3. Disabled','4. Enabled')
    Run '--apply'
    Assert ($m.Value -eq '2') 'numbered Disabled'
}
T 'only a physical Wi-Fi adapter, lowest-metric route wins' {
    Assert ((Get-WifiAdapter).Name -eq 'Wi-Fi') 'picked wrong'
    $W.Adapters += (New-Adapter 'Wi-Fi 2' $G2 12 9 $false 'Up' 'USB Wi-Fi')
    $W.Routes += [pscustomobject]@{ ifIndex = 12; NextHop = '10.0.0.1'; Metric = 10 }
    Assert ((Get-WifiAdapter).Name -eq 'Wi-Fi 2') 'metric'
}
T 'no Wi-Fi: no driver or power changes' {
    $W.Adapters[2].Status = 'Disconnected'
    Run '--apply'
    Assert ($W.Exit -eq 0 -and (Said 'No connected Wi-Fi')) "exit $($W.Exit)"
    Assert (-not ($W.Log -match 'prop:|power:|restart')) 'touched driver'
    Assert ($W.Reg[$DOP].DODownloadMode -eq 1) 'DO still applies'
}

# ---------------------------------------------------------------- Delivery Optimization and registry safety
T 'other values in the Delivery Optimization key survive' {
    $W.Reg[$DOP] = @{ DOMaxCacheAge = 5 }; $before = Dump
    Run '--apply'
    Assert ($W.Reg[$DOP].DOMaxCacheAge -eq 5 -and $W.Reg[$DOP].DODownloadMode -eq 1) 'apply'
    Run '--undo'
    Assert ((Dump) -eq $before) 'undo'
}
T 'existing policy value is restored, non-3 modes are left alone' {
    $W.Reg[$DOP] = @{ DODownloadMode = 3 }; $before = Dump
    Run '--apply'; Assert ($W.Reg[$DOP].DODownloadMode -eq 1) 'apply'
    Run '--undo'; Assert ((Dump) -eq $before) 'undo'
    New-World; $W.Reg[$DOP] = @{ DODownloadMode = 0 }
    Run '--apply'; Assert ($W.Reg[$DOP].DODownloadMode -eq 0) 'mode 0 changed'
}
T 'real Set-RegValue never recreates an existing key' {
    & {
        $script:newItem = 0
        function Test-Path { $true }
        function New-Item { $script:newItem++ }
        function New-ItemProperty { }
        function Set-ItemProperty { }
        & $real['Set-RegValue'] 'HKLM:\x' 'n' 1 'DWord'
    }
    Assert ($script:newItem -eq 0) 'New-Item called on an existing key'
}

# ---------------------------------------------------------------- DNS
T '[D] switches to the faster provider with DoH, undo restores automatic' {
    $before = Dump
    Act { Invoke-DnsSwitch }
    Assert (-not $script:HadFailure) "$($script:Out -join '|')"
    Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '1.1.1.1,1.0.0.1') 'v4'
    Assert ($W.Reg["$TCPIP6\$G"].NameServer -eq '2606:4700:4700::1111,2606:4700:4700::1001') 'v6'
    Assert ($W.Doh['1.1.1.1'].auto -and $W.Doh['1.1.1.1'].fallback -and $W.Doh['2606:4700:4700::1001'].auto -and -not $W.Doh['8.8.8.8'].auto) 'doh'
    Run '--undo'
    Assert ($W.Exit -eq 0 -and (Dump) -eq $before) "undo:`n$(Dump)`n$before"
}
T 'manual DNS in both families is restored exactly' {
    SetDns '9.9.9.9,149.112.112.112' '2620:fe::fe'; $before = Dump
    Act { Invoke-DnsSwitch }
    Run '--undo'
    Assert ((Dump) -eq $before) "undo:`n$(Dump)`n$before"
    New-World; SetDns '9.9.9.9' ''; $before = Dump
    Act { Invoke-DnsSwitch }; Run '--undo'
    Assert ((Dump) -eq $before) 'v4 only'
}
T 'Google chosen when faster; Windows 10 gets no DoH' {
    $W.DnsMs['1.1.1.1'] = 90; $W.DnsMs['8.8.8.8'] = 20; $W.Build = 19045
    Act { Invoke-DnsSwitch }
    Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '8.8.8.8,8.8.4.4') 'google'
    Assert (-not ($W.Log -match 'doh')) 'doh on win10'
}
T 'offer only when clearly faster' {
    function S($median, $lost) { [pscustomobject]@{ Median = $median; Lost = $lost } }
    Assert ($null -eq (Get-DnsOffer @{ current = (S 50 0); Cloudflare = (S 36 0); Google = (S 40 0) })) '70% rule'
    Assert ($null -eq (Get-DnsOffer @{ current = (S 25 0); Cloudflare = (S 10 0); Google = (S 9 0) })) '20 ms rule'
    Assert ($null -eq (Get-DnsOffer @{ current = (S 100 0); Cloudflare = (S 10 1); Google = (S 90 0) })) 'failures'
    Assert ($null -eq (Get-DnsOffer @{ current = (S $null 10); Cloudflare = (S 10 0); Google = (S 9 0) })) 'no current'
    Assert ((Get-DnsOffer @{ current = (S 100 0); Cloudflare = (S 30 0); Google = (S 25 0) }) -eq 'Google') 'fastest'
}
T 'DNS failures are counted, never timed' {
    $W.DnsMs.Remove('192.168.1.1')
    $b = Measure-DnsBench ([ordered]@{ current = '192.168.1.1'; Cloudflare = '1.1.1.1' })
    Assert ($null -eq $b.current.Median -and $b.current.Lost -eq 10 -and $b.Cloudflare.Lost -eq 0) 'x'
}
T 'VPN, domain, suffix and captive portal block DNS' {
    $cases = [ordered]@{
        tunnel  = { $W.Interfaces += [pscustomobject]@{ Id = 'v'; Type = 'Tunnel'; Description = 'x'; Status = 'Up' } }
        desc    = { $W.Interfaces += [pscustomobject]@{ Id = 'v'; Type = 'Ethernet'; Description = 'WireGuard Tunnel'; Status = 'Up' } }
        route   = { $W.Routes += [pscustomobject]@{ ifIndex = 55; NextHop = '10.8.0.1'; Metric = 5 } }
        domain  = { $W.Domain = $true }
        suffix  = { $W.Suffix = 'office.example.corp' }
        local   = { $W.Suffix = 'x.local' }
        captive = { $W.Captive = '<html>login</html>' }
        offline = { $W.Captive = $null }
    }
    foreach ($name in $cases.Keys) {
        New-World; & $cases[$name]; $before = Dump
        Act { Invoke-DnsSwitch }
        Assert ((Dump) -eq $before -and (Writes).Count -eq 0) "$name wrote"
        Assert (Said 'DNS left alone') "$name silent"
        $d = Get-Diagnosis
        Assert ($d.Block -and -not $d.Offer) "$name offered"
    }
    New-World
    Assert ($null -eq (Get-DnsBlock (Get-WifiAdapter))) 'false positive'
}

# ---------------------------------------------------------------- measurement and RF
T 'stats' {
    $s = Get-Stats @(10, 20, $null, 10, 40)
    Assert ($s.Median -eq 15 -and $s.P95 -eq 40 -and $s.Lost -eq 1 -and $s.Loss -eq 20) "$($s | Out-String)"
    Assert ([math]::Abs($s.Jitter - 50 / 3) -lt 0.01) "jitter $($s.Jitter)"
}
T 'all pings lost prints no number' {
    $W.PingMs = @{}
    $r = Measure-Latency @('1.1.1.1') 20
    Assert ($null -eq $r['1.1.1.1'].Median -and $r['1.1.1.1'].Loss -eq 100) 'median'
    $line = Format-Latency 'Internet' $r['1.1.1.1'] 80
    Assert ($line -match 'no reply' -and $line -notmatch '\d\s*ms') $line
    Run '--diagnose'
    Assert (Said 'Internet\s+no reply') 'screen'
}
T 'faulted ping tasks do not throw' {
    $W.Fail['fault:1.1.1.1'] = $true
    $r = Measure-Latency @('1.1.1.1', '192.168.1.1') 20
    Assert ($null -eq $r['1.1.1.1'].Median -and $r['192.168.1.1'].Median -eq 4) 'x'
}
T 'gateway 0.0.0.0 is skipped' {
    $W.Routes = @([pscustomobject]@{ ifIndex = 7; NextHop = '0.0.0.0'; Metric = 1 })
    Assert ($null -eq (Get-Gateway (Get-WifiAdapter))) 'x'
}
T 'change verdict needs to beat noise' {
    function S($m, $j) { [pscustomobject]@{ Median = $m; Jitter = $j } }
    Assert ((Get-Verdict (S 30 1) (S 35 1)) -eq 'no measurable change') 'within 20%'
    Assert ((Get-Verdict (S 30 15) (S 20 1)) -eq 'no measurable change') 'within jitter'
    Assert ((Get-Verdict (S 30 1) (S 20 1)) -eq 'faster') 'faster'
    Assert ((Get-Verdict (S 30 1) (S 40 1)) -eq 'slower') 'slower'
    Assert ((Get-Verdict (S $null 0) (S 20 1)) -eq 'not comparable') 'null'
}
T 'non-English netsh and powercfg output' {
    $W.Wlan = @('Es ist 1 Schnittstelle vorhanden:', '', '    Name              : WLAN', "    GUID              : $($G.Trim('{}').ToUpper())",
        '    Funktyp           : 802.11ac', '    Frequenzband      : 2,4 GHz', '    Kanal             : 11', ('    Signal            : 64' + [char]0xA0 + '%'), '')
    $rf = Get-RfInfo $G
    Assert ($rf.Radio -eq '802.11ac' -and $rf.Band -eq '2,4 GHz' -and $rf.Channel -eq '11' -and $rf.Signal -eq '64%') "$($rf | Out-String)"
    Assert ((Get-PowerIndex $SCHEME 'ac') -eq 2 -and (Get-PowerIndex $SCHEME 'dc') -eq 2) 'powercfg'
    Assert ((Get-ActiveScheme) -eq $SCHEME) 'scheme'
    Assert ((Get-RtoValue) -eq 300) 'rto'
}
T 'unreadable RF info says unavailable, never Wired' {
    $W.Wlan = @('Network shell commands need location permission to access WLAN information.')
    $rf = Get-RfInfo $G
    Assert ($rf.Signal -eq 'unavailable' -and $rf.Band -eq 'unavailable') 'x'
    Run '--diagnose'
    Assert ((Said 'unavailable') -and -not (Said 'Wired')) 'screen'
}
T 'load test asks first and reports' {
    Act { Invoke-LoadTest }
    Assert (-not ($W.Log -match 'download')) 'downloaded without consent'
    Assert (Said '50 MB') 'states size'
    [void]$W.Answers.Add('y'); Act { Invoke-LoadTest }
    Assert (($W.Log -match 'download:https://speed\.cloudflare\.com/__down\?bytes=50000000') -and (Said 'loaded')) 'ran'
}

# ---------------------------------------------------------------- menu
T 'double-click shows screen first and changes nothing until a key' {
    $W.Interactive = $true; $before = Dump
    Run ''
    Assert ((Dump) -eq $before -and (Writes).Count -eq 0) 'changed without a key'
    Assert (Said '\[A\] Apply 3|\[A\] Apply 4') "keys: $($script:Out -join '|')"
    Assert (Said '\[D\] Switch DNS') 'D'
    Assert (-not (Said '\[U\]') -and -not (Said '\[L\]')) 'U/L shown needlessly'
}
T 'menu: apply, DNS, undo round trip' {
    $W.Interactive = $true; $before = Dump
    [void]$W.Keys.AddRange(@('A', 'x', 'D', 'x', 'U', 'x', 'Escape'))
    Run ''
    Assert ($W.Exit -eq 0 -and (Dump) -eq $before) "exit $($W.Exit)`n$(Dump)`n$before"
    Assert (($W.Log -match 'write:dns:') -and ($W.Log -match 'write:prop:')) 'did both'
}

# ---------------------------------------------------------------- v1 leftovers
function New-V1World([string]$currentDns, [hashtable]$snapshot) {
    SetDns $currentDns ''
    $W.Reg[$SNAP] = $snapshot
    $W.Reg[$MM] = @{ NetworkThrottlingIndex = -1; SystemResponsiveness = 0 }
    $W.Reg[$DOP] = @{ DODownloadMode = 0 }
    $W.Power[$SCHEME] = @{ ac = 0; dc = 0 }
    $W.Doh['1.1.1.1'] = @{ template = 'https://cloudflare-dns.com/dns-query'; fallback = $true; auto = $true }
    $W.Doh['8.8.8.8'] = @{ template = 'https://dns.google/dns-query'; fallback = $true; auto = $true }
    $W.Ecn = 'enabled'; $W.Rto = 300
}
$v1Saved = @{ OriginalDns = '1.1.1.1,1.0.0.1,8.8.8.8'; OriginalEcn = 'enabled'; OriginalRto = '300'; OriginalDO = 0; OriginalNetThrottle = -1; OriginalSysResp = 0; OriginalPowerAc = 0; OriginalPowerDc = 0 }

T 'cleanup leaves a custom DNS alone and uses Windows defaults' {
    New-V1World '9.9.9.9' $v1Saved.Clone()
    [void]$W.Answers.Add('y')
    Act { Invoke-Cleanup }
    Assert (-not $script:HadFailure) "$($script:Out -join '|')"
    Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '9.9.9.9' -and -not ($W.Log -match 'write:dns')) 'custom DNS touched'
    Assert (Said 'DNS.*left') 'says so'
    Assert ($W.Reg[$MM].NetworkThrottlingIndex -eq 10 -and $W.Reg[$MM].SystemResponsiveness -eq 20) 'mm'
    Assert (-not $W.Reg[$DOP].ContainsKey('DODownloadMode')) 'DO'
    Assert ($W.Power[$SCHEME].ac -eq 0 -and $W.Power[$SCHEME].dc -eq 2) 'power'
    Assert (-not $W.Doh['1.1.1.1'].auto -and -not $W.Doh['8.8.8.8'].auto) 'doh'
    Assert ($W.Rto -eq 1000 -and ($W.Log -contains 'write:int tcp set global ecncapability=default')) 'tcp'
    Assert (-not $W.Reg.ContainsKey($SNAP)) 'snapshot kept'
}
T 'cleanup restores believable saved values' {
    New-V1World '1.1.1.1,1.0.0.1,8.8.8.8' @{ OriginalDns = '9.9.9.9,149.112.112.112'; OriginalEcn = 'disabled'; OriginalRto = '2000'; OriginalDO = 1; OriginalNetThrottle = 20; OriginalSysResp = 30; OriginalPowerAc = 1; OriginalPowerDc = 3 }
    [void]$W.Answers.Add('y'); Act { Invoke-Cleanup }
    Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '9.9.9.9,149.112.112.112') 'dns'
    Assert ($W.Ecn -eq 'disabled' -and $W.Rto -eq 2000 -and $W.Reg[$DOP].DODownloadMode -eq 1) 'tcp/do'
    Assert ($W.Reg[$MM].NetworkThrottlingIndex -eq 20 -and $W.Reg[$MM].SystemResponsiveness -eq 30) 'mm'
    Assert ($W.Power[$SCHEME].ac -eq 1 -and $W.Power[$SCHEME].dc -eq 3) 'power'
}
T 'cleanup rejects planted snapshot values' {
    New-V1World '1.1.1.1,1.0.0.1,8.8.8.8' @{ OriginalDns = '6.6.6.6 & calc'; OriginalEcn = 'x; calc'; OriginalRto = '99999'; OriginalDO = 'calc'; OriginalNetThrottle = 5000; OriginalSysResp = -5; OriginalPowerAc = 77; OriginalPowerDc = '1 & calc' }
    [void]$W.Answers.Add('y'); Act { Invoke-Cleanup }
    Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '') 'dns not automatic'
    Assert ($W.Rto -eq 1000 -and $W.Reg[$MM].NetworkThrottlingIndex -eq 10 -and $W.Reg[$MM].SystemResponsiveness -eq 20) 'defaults'
    Assert (($W.Power[$SCHEME].ac -eq 0) -and ($W.Power[$SCHEME].dc -eq 2)) 'power'
    Assert (-not ($W.Log -match 'calc')) 'planted text used'
}
T 'cleanup needs a yes, and keeps the snapshot after a failure' {
    New-V1World '9.9.9.9' $v1Saved.Clone(); $before = Dump
    Act { Invoke-Cleanup }
    Assert ((Dump) -eq $before -and (Writes).Count -eq 0) 'changed without consent'
    $W.Fail['reg:SystemResponsiveness'] = $true; [void]$W.Answers.Add('y')
    Act { Invoke-Cleanup }
    Assert ($script:HadFailure -and $W.Reg.ContainsKey($SNAP)) 'snapshot dropped'
}
T 'cleanup treats DHCP or private saved DNS as automatic' {
    foreach ($case in @(@('192.168.1.1', ''), @('203.0.113.5,203.0.113.6', '203.0.113.5 203.0.113.6'))) {
        New-World
        $s = $v1Saved.Clone(); $s.OriginalDns = $case[0]
        New-V1World '1.1.1.1,1.0.0.1,8.8.8.8' $s
        $W.Reg["$TCPIP\$G"].DhcpNameServer = $case[1]
        [void]$W.Answers.Add('y'); Act { Invoke-Cleanup }
        Assert ($W.Reg["$TCPIP\$G"].NameServer -eq '') "pinned $($W.Reg["$TCPIP\$G"].NameServer)"
    }
}
T 'undo restarts an adapter that is not connected' {
    Run '--apply'
    ($W.Adapters | Where-Object { $_.Name -eq 'Wi-Fi' }).Status = 'Disconnected'
    $W.Log.Clear()
    Run '--undo'
    Assert ($W.Log -contains 'restart:Wi-Fi') 'driver keeps the new values'
    Assert ($W.Exit -eq 0) "exit $($W.Exit): $($script:Out -join '|')"
}
T '[L] is offered only with an old snapshot' {
    $W.Interactive = $true; New-V1World '9.9.9.9' $v1Saved.Clone()
    Run ''
    Assert (Said '\[L\] Remove old TurboWiFi settings') 'x'
}

# ---------------------------------------------------------------- launcher (opt-in: runs the real .cmd with --help and a bogus option only)
$env:PATH = $savedPath
if ($Launcher) {
    $dir = Join-Path ([IO.Path]::GetTempPath()) ("twf-" + [guid]::NewGuid().ToString('N') + "\a b (1) & o'brien")
    [void][IO.Directory]::CreateDirectory($dir)
    $copy = Join-Path $dir 'TurboWiFi.cmd'
    [IO.File]::Copy($target, $copy)
    try {
        foreach ($case in @(@('--help', 0), @('--bogus', 2))) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = "$env:SystemRoot\System32\cmd.exe"
            $psi.Arguments = '/s /c ""' + $copy + '" ' + $case[0] + '"'
            $psi.UseShellExecute = $false; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $p.StandardInput.Close()
            $read = $p.StandardOutput.ReadToEndAsync()
            if (-not $p.WaitForExit(30000)) { $p.Kill(); "FAIL launcher $($case[0]): timeout"; $script:Fails++; continue }
            if ($p.ExitCode -ne $case[1] -or $read.Result -notmatch 'Usage') { "FAIL launcher $($case[0]): exit $($p.ExitCode) output $($read.Result)"; $script:Fails++ }
            else { $script:Passes++ }
        }
    } finally { [IO.Directory]::Delete((Split-Path $dir -Parent), $true) }
}

"$script:Passes passed, $script:Fails failed (PowerShell $($PSVersionTable.PSVersion))"
if ($script:Fails) { exit 1 }
exit 0
