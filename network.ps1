#Requires -Version 5.1
# network.ps1 - 网卡检测与路由规划（供 setup-relay / start-relay / status / netcheck dot-source）
# 默认拓扑：Wi-Fi 出外网（frps），有线以太网进内网（内网服务器）

$script:RelayVirtualPattern = 'Hyper-V|VMware|VirtualBox|TAP-|WSL|Loopback|vEthernet|Pseudo|Bluetooth|Npcap|WinPcap|Tunnel|VPN|Tailscale|ZeroTier'
$script:RelayWifiPattern = 'Wireless|Wi-Fi|WiFi|WLAN|802\.11|MediaTek Wi-Fi|Qualcomm.*Wireless|RTL8852|RTL8822|AX2\d{3}|AX1\d{3}'
$script:RelayEthPattern = 'Ethernet|以太网|Gigabit|GbE|2\.5G|10G|Realtek PCIe|Intel\(R\) Ethernet|I219|I225|I226'

function Get-RelayKindLabel {
    param([string]$Kind)
    if ($Kind -eq 'WiFi') { return 'Wi-Fi' }
    if ($Kind -eq 'Ethernet') { return '有线' }
    return '其他'
}

function Get-RelayAdapters {
    $list = @()
    $raw = @()
    try {
        $raw = @(Get-NetAdapter -Physical -ErrorAction Stop)
    } catch {
        try { $raw = @(Get-NetAdapter -ErrorAction Stop) } catch { return @() }
    }
    foreach ($a in $raw) {
        if ($a.Virtual -eq $true) { continue }
        if ($a.InterfaceDescription -match $script:RelayVirtualPattern) { continue }
        $ips = @()
        try {
            $ips = @(Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                Where-Object { $_.IPAddress -notlike '169.254.*' } |
                ForEach-Object { [string]$_.IPAddress })
        } catch { }
        $kind = 'Other'
        if ($a.PhysicalMediaType -match '802\.11' -or $a.InterfaceDescription -match $script:RelayWifiPattern) {
            $kind = 'WiFi'
        } elseif ($a.PhysicalMediaType -match '802\.3' -or $a.InterfaceDescription -match $script:RelayEthPattern) {
            $kind = 'Ethernet'
        }
        $gateway = $null
        try {
            $r = Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($r) { $gateway = [string]$r.NextHop }
        } catch { }
        $list += [pscustomobject]@{
            Name = [string]$a.Name
            Description = [string]$a.InterfaceDescription
            IfIndex = [int]$a.ifIndex
            Kind = $kind
            Status = [string]$a.Status
            IPv4 = $ips
            Gateway = $gateway
            HasDefaultRoute = ($null -ne $gateway)
        }
    }
    return $list
}

function Resolve-RelayIPv4 {
    param([string]$Target)
    if ([string]::IsNullOrWhiteSpace($Target)) { return $null }
    $parsed = $null
    if ([System.Net.IPAddress]::TryParse($Target, [ref]$parsed)) {
        if ($parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) { return $Target }
        return $null
    }
    try {
        $addrs = @([System.Net.Dns]::GetHostAddresses($Target) | Where-Object {
            $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork
        })
        if ($addrs.Count -gt 0) { return [string]$addrs[0].IPAddressToString }
    } catch { }
    return $null
}

function Get-RelayRouteFor {
    param([string]$RemoteIPv4)
    if ([string]::IsNullOrWhiteSpace($RemoteIPv4)) { return $null }
    try {
        $r = @(Find-NetRoute -RemoteIPAddress $RemoteIPv4 -ErrorAction Stop) | Select-Object -First 1
        if (-not $r) { return $null }
        return [pscustomobject]@{
            RemoteIPv4 = $RemoteIPv4
            IfIndex = [int]$r.InterfaceIndex
            InterfaceAlias = [string]$r.InterfaceAlias
            SourceAddress = [string]$r.IPAddress
            NextHop = [string]$r.NextHop
            DestinationPrefix = [string]$r.DestinationPrefix
        }
    } catch { return $null }
}

function Find-RelayAdapterByIfIndex {
    param([object[]]$Adapters, [int]$IfIndex)
    foreach ($a in $Adapters) { if ($a.IfIndex -eq $IfIndex) { return $a } }
    return $null
}

function Test-RelayTcp {
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 4000)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $client = $null
    $ok = $false
    $err = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($Target, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            try { $client.EndConnect($iar); $ok = $true } catch { $err = $_.Exception.Message }
        } else {
            $err = '超时'
        }
    } catch {
        $err = $_.Exception.Message
    } finally {
        if ($client) { try { $client.Close() } catch { } }
        $sw.Stop()
    }
    return [pscustomobject]@{ Ok = $ok; ElapsedMs = [int]$sw.ElapsedMilliseconds; Error = $err }
}

function Get-RelayNetworkPlan {
    param(
        [string]$FrpsHost,
        [int]$FrpsPort = 7000,
        [string]$InternalHost,
        [int]$SshPort = 22,
        [switch]$SkipConnectivityCheck
    )
    $adapters = @(Get-RelayAdapters)
    $wifi = @($adapters | Where-Object { $_.Kind -eq 'WiFi' })
    $eth = @($adapters | Where-Object { $_.Kind -eq 'Ethernet' })
    $wifiUp = @($wifi | Where-Object { $_.Status -eq 'Up' -and @($_.IPv4).Count -gt 0 })
    $ethUp = @($eth | Where-Object { $_.Status -eq 'Up' -and @($_.IPv4).Count -gt 0 })

    $problems = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $fixes = New-Object System.Collections.ArrayList

    if ($wifiUp.Count -eq 0) { [void]$warnings.Add('未检测到已连接且有 IPv4 的 Wi-Fi 网卡（默认应由 Wi-Fi 访问外网）') }
    if ($ethUp.Count -eq 0) { [void]$warnings.Add('未检测到已连接且有 IPv4 的有线网卡（默认应由有线访问内网）') }

    $frpsIp = $null
    $internalIp = $null
    if (-not [string]::IsNullOrWhiteSpace($FrpsHost)) { $frpsIp = Resolve-RelayIPv4 $FrpsHost }
    if (-not [string]::IsNullOrWhiteSpace($InternalHost)) { $internalIp = Resolve-RelayIPv4 $InternalHost }

    $frpsRoute = Get-RelayRouteFor $frpsIp
    $internalRoute = Get-RelayRouteFor $internalIp
    $frpsAdapter = $null
    $internalAdapter = $null
    if ($frpsRoute) { $frpsAdapter = Find-RelayAdapterByIfIndex $adapters $frpsRoute.IfIndex }
    if ($internalRoute) { $internalAdapter = Find-RelayAdapterByIfIndex $adapters $internalRoute.IfIndex }
    $frpsKind = 'Unknown'
    $internalKind = 'Unknown'
    if ($frpsAdapter) { $frpsKind = $frpsAdapter.Kind }
    if ($internalAdapter) { $internalKind = $internalAdapter.Kind }

    if ([string]::IsNullOrWhiteSpace($FrpsHost)) {
        [void]$problems.Add('未提供 frps 地址')
    } elseif (-not $frpsIp) {
        [void]$problems.Add(('无法解析 frps 地址: ' + $FrpsHost))
    } elseif ($frpsKind -eq 'Ethernet') {
        [void]$warnings.Add(('外网目标 ' + $frpsIp + ' 当前经有线网卡 ' + $frpsAdapter.Name + ' 出站，不是 Wi-Fi'))
        $gw = $wifiUp | Where-Object { $_.HasDefaultRoute } | Select-Object -First 1
        if ($gw) { [void]$fixes.Add(('route add ' + $frpsIp + ' mask 255.255.255.255 ' + $gw.Gateway + ' if ' + $gw.IfIndex + ' metric 1')) }
    } elseif ($frpsKind -eq 'Unknown' -and $frpsRoute) {
        [void]$warnings.Add(('外网目标 ' + $frpsIp + ' 的出口 ' + $frpsRoute.InterfaceAlias + ' 不是物理 Wi-Fi/有线网卡'))
    }

    if ([string]::IsNullOrWhiteSpace($InternalHost)) {
        [void]$problems.Add('未提供内网服务器地址')
    } elseif (-not $internalIp) {
        [void]$problems.Add(('无法解析内网服务器地址: ' + $InternalHost))
    } elseif ($internalKind -eq 'WiFi') {
        [void]$warnings.Add(('内网目标 ' + $internalIp + ' 当前经 Wi-Fi 网卡 ' + $internalAdapter.Name + ' 出站，不是有线网卡'))
        $gw = $ethUp | Where-Object { $_.HasDefaultRoute } | Select-Object -First 1
        if ($gw) { [void]$fixes.Add(('route add ' + $internalIp + ' mask 255.255.255.255 ' + $gw.Gateway + ' if ' + $gw.IfIndex + ' metric 1')) }
    } elseif ($internalKind -eq 'Unknown' -and $internalRoute) {
        [void]$warnings.Add(('内网目标 ' + $internalIp + ' 的出口 ' + $internalRoute.InterfaceAlias + ' 不是物理网卡'))
    }

    $frpsTest = $null
    $internalTest = $null
    if (-not $SkipConnectivityCheck) {
        if ($frpsIp) {
            $frpsTest = Test-RelayTcp -Target $frpsIp -Port $FrpsPort -TimeoutMs 5000
            if (-not $frpsTest.Ok) { [void]$problems.Add(('连接 frps ' + $frpsIp + ':' + $FrpsPort + ' 失败：' + $frpsTest.Error)) }
        }
        if ($internalIp) {
            $internalTest = Test-RelayTcp -Target $internalIp -Port $SshPort -TimeoutMs 5000
            if (-not $internalTest.Ok) { [void]$warnings.Add(('连接内网 ' + $internalIp + ':' + $SshPort + ' 失败：' + $internalTest.Error)) }
        }
    }

    $topologyOk = ($frpsKind -eq 'WiFi' -and $internalKind -eq 'Ethernet')
    return [pscustomobject]@{
        Adapters = $adapters
        Wifi = $wifi
        Ethernet = $eth
        TopologyOk = $topologyOk
        Frps = [pscustomobject]@{ Label = 'frps'; Host = $FrpsHost; IPv4 = $frpsIp; Port = $FrpsPort; Route = $frpsRoute; Adapter = $frpsAdapter; Kind = $frpsKind; Test = $frpsTest }
        Internal = [pscustomobject]@{ Label = '内网服务器'; Host = $InternalHost; IPv4 = $internalIp; Port = $SshPort; Route = $internalRoute; Adapter = $internalAdapter; Kind = $internalKind; Test = $internalTest }
        Problems = @($problems)
        Warnings = @($warnings)
        Fixes = @($fixes)
    }
}

function Write-RelayNetworkPlan {
    param([object]$Plan, [switch]$Header)
    $frpsRoute = $null
    $internalRoute = $null
    if ($Plan.Frps) { $frpsRoute = $Plan.Frps.Route }
    if ($Plan.Internal) { $internalRoute = $Plan.Internal.Route }

    if ($Header) {
        Write-Host '网卡角色检测' -ForegroundColor Cyan
        Write-Host '===================='
    }
    $adapters = @($Plan.Adapters)
    if ($adapters.Count -eq 0) {
        Write-Host '  未检测到物理网卡（可能不在 Windows 或权限不足）' -ForegroundColor Yellow
    }
    foreach ($a in $adapters) {
        $role = ''
        if ($frpsRoute -and $a.IfIndex -eq $frpsRoute.IfIndex) { $role = '外网出口' }
        if ($internalRoute -and $a.IfIndex -eq $internalRoute.IfIndex) {
            if ($role) { $role = $role + ' / ' }
            $role = $role + '内网出口'
        }
        if (-not $role) { $role = '未使用' }
        $ipText = '无 IPv4'
        if (@($a.IPv4).Count -gt 0) { $ipText = @($a.IPv4) -join ', ' }
        $gwText = ''
        if ($a.Gateway) { $gwText = '网关 ' + $a.Gateway }
        $mark = ''
        if ($a.Status -ne 'Up') { $mark = ' [未连接]' }
        Write-Host ('  [{0}] {1}  {2} {3}  -> {4}{5}' -f (Get-RelayKindLabel $a.Kind), $a.Name, $ipText, $gwText, $role, $mark)
    }

    Write-Host ''
    Write-Host '目标走向' -ForegroundColor Cyan
    foreach ($t in @($Plan.Frps, $Plan.Internal)) {
        if (-not $t) { continue }
        if (-not $t.IPv4) {
            Write-Host ('  ' + $t.Label + ': ' + $t.Host + ' -> 无法解析') -ForegroundColor Red
            continue
        }
        $via = '未知接口'
        if ($t.Route) { $via = $t.Route.InterfaceAlias }
        $kindText = Get-RelayKindLabel $t.Kind
        $line = '  ' + $t.Label + ': ' + $t.IPv4 + ':' + $t.Port + '  经 ' + $via + ' (' + $kindText + ')'
        if ($t.Test) {
            if ($t.Test.Ok) {
                Write-Host ($line + '  可达 ' + $t.Test.ElapsedMs + ' ms') -ForegroundColor Green
            } else {
                Write-Host ($line + '  不可达: ' + $t.Test.Error) -ForegroundColor Red
            }
        } else {
            Write-Host $line
        }
    }

    if (@($Plan.Problems).Count -gt 0) {
        Write-Host ''
        Write-Host '问题:' -ForegroundColor Red
        foreach ($p in $Plan.Problems) { Write-Host ('  - ' + $p) -ForegroundColor Red }
    }
    if (@($Plan.Warnings).Count -gt 0) {
        Write-Host ''
        Write-Host '提示:' -ForegroundColor Yellow
        foreach ($w in $Plan.Warnings) { Write-Host ('  - ' + $w) -ForegroundColor Yellow }
    }
    if (@($Plan.Fixes).Count -gt 0) {
        Write-Host ''
        Write-Host '修复建议（管理员 PowerShell 执行，或运行 netcheck.cmd -Fix）:' -ForegroundColor Yellow
        foreach ($f in $Plan.Fixes) { Write-Host ('  ' + $f) }
    }
    if ($Plan.TopologyOk) {
        Write-Host ''
        Write-Host '结论: Wi-Fi -> 外网、有线 -> 内网，符合默认拓扑' -ForegroundColor Green
    }
}

function Test-RelayAdministrator {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object Security.Principal.WindowsPrincipal($id)
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Invoke-RelayRouteFix {
    param([string]$CommandLine)
    $pattern = '^route add ([0-9]{1,3}\.){3}[0-9]{1,3} mask 255\.255\.255\.255 ([0-9]{1,3}\.){3}[0-9]{1,3} if \d+( metric \d+)?$'
    if ($CommandLine -notmatch $pattern) {
        Write-Host ('跳过非预期命令: ' + $CommandLine) -ForegroundColor Yellow
        return $false
    }
    Write-Host ('执行: ' + $CommandLine) -ForegroundColor Cyan
    $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $CommandLine -NoNewWindow -Wait -PassThru
    if ($p.ExitCode -eq 0) {
        Write-Host '  已添加临时路由（重启后失效）' -ForegroundColor Green
        return $true
    }
    Write-Host ('  失败，退出码 ' + $p.ExitCode) -ForegroundColor Red
    return $false
}