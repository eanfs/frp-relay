#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ServerAddr = "",
    [int]$ServerPort = 7000,
    [string]$Token = "",
    [string]$InternalHost = "",
    [int]$SshPort = 22,
    [string]$SshUser = "",
    [int]$StcpBindPort = 60022,
    [string]$ProxyUser = "relay",
    [string]$ProxyName = "ssh-gw",
    [string]$StcpSecret = "",
    [string]$AdminPassword = "",
    [switch]$SkipConnectivityCheck
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
. (Join-Path $Root "network.ps1")

function Read-SecretText {
    param([string]$Prompt)
    $sec = Read-Host -AsSecureString $Prompt
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function New-RandomHex {
    param([int]$ByteCount)
    $buf = New-Object byte[] $ByteCount
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($buf)
    } finally {
        $rng.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $buf) {
        [void]$sb.Append($b.ToString("x2"))
    }
    return $sb.ToString()
}

function ConvertTo-TomlString {
    param([string]$Value)
    if ($null -eq $Value) { return "" }
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function Test-TcpPort {
    param(
        [string]$ComputerName,
        [int]$Port,
        [int]$TimeoutMs = 4000
    )
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($ComputerName, $Port, $null, $null)
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            try {
                $client.EndConnect($iar)
                return $true
            } catch {
                return $false
            }
        }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Render-Template {
    param(
        [string]$TemplatePath,
        [hashtable]$Values
    )
    $text = [IO.File]::ReadAllText($TemplatePath)
    foreach ($key in $Values.Keys) {
        $text = $text.Replace("{{" + $key + "}}", [string]$Values[$key])
    }
    return $text
}

function Write-Utf8NoBom {
    param(
        [string]$Path,
        [string]$Content
    )
    $enc = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($Path, $Content, $enc)
}

if ([string]::IsNullOrWhiteSpace($ServerAddr) -or $ServerAddr -eq "frps.example.com") {
    Write-Host "请输入 frps 公网地址（IP 或域名，例如 203.0.113.10）"
    $ServerAddr = Read-Host "frps 地址"
}
if ([string]::IsNullOrWhiteSpace($ServerAddr)) {
    throw "frps 地址不能为空"
}

if ([string]::IsNullOrWhiteSpace($Token) -and $env:FRP_TOKEN) {
    $Token = $env:FRP_TOKEN
}
if ([string]::IsNullOrWhiteSpace($Token)) {
    $Token = Read-SecretText "请输入 frps auth.token"
}
if ([string]::IsNullOrWhiteSpace($Token)) {
    throw "token 不能为空"
}

if ([string]::IsNullOrWhiteSpace($InternalHost)) {
    Write-Host "本机物理网卡（内网服务器通常位于有线网段）："
    $localAdapters = @(Get-RelayAdapters)
    if ($localAdapters.Count -eq 0) {
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' } |
            ForEach-Object { Write-Host ("  {0}  {1}" -f $_.IPAddress, $_.InterfaceAlias) }
    } else {
        foreach ($a in $localAdapters) {
            $ipText = "无 IPv4"
            if (@($a.IPv4).Count -gt 0) { $ipText = @($a.IPv4) -join ", " }
            Write-Host ("  [{0}] {1}  {2}" -f (Get-RelayKindLabel $a.Kind), $a.Name, $ipText)
        }
    }
    $InternalHost = Read-Host "请输入内网服务器 IP"
}
if ([string]::IsNullOrWhiteSpace($InternalHost)) {
    throw "内网服务器 IP 不能为空"
}

if ([string]::IsNullOrWhiteSpace($SshUser)) {
    $SshUser = Read-Host "请输入内网 SSH 用户（直接回车默认 root）"
    if ([string]::IsNullOrWhiteSpace($SshUser)) {
        $SshUser = "root"
    }
}

if ([string]::IsNullOrWhiteSpace($ProxyUser)) {
    $ProxyUser = "relay"
}
if ([string]::IsNullOrWhiteSpace($ProxyName)) {
    $ProxyName = "ssh-gw"
}
if ([string]::IsNullOrWhiteSpace($StcpSecret)) {
    $StcpSecret = New-RandomHex 24
}
if ([string]::IsNullOrWhiteSpace($AdminPassword)) {
    $AdminPassword = New-RandomHex 16
}

if ($StcpBindPort -lt 1 -or $StcpBindPort -gt 65535) {
    throw "STCP 本地端口无效: $StcpBindPort"
}

$plan = Get-RelayNetworkPlan -FrpsHost $ServerAddr -FrpsPort $ServerPort -InternalHost $InternalHost -SshPort $SshPort -SkipConnectivityCheck:$SkipConnectivityCheck
Write-RelayNetworkPlan -Plan $plan -Header
if (@($plan.Problems).Count -gt 0) {
    throw ("网卡检测未通过：" + (@($plan.Problems) -join "；"))
}
if (@($plan.Fixes).Count -gt 0) {
    Write-Host ""
    Write-Host "如需要，可运行 netcheck.cmd -Fix 自动添加临时路由。" -ForegroundColor Yellow
}
Write-Host ""

$frpcPath = Join-Path $Root "frpc.exe"
if (-not (Test-Path $frpcPath)) {
    Write-Warning "当前目录没有 frpc.exe；请先运行 download-frpc.ps1 或从其他机器拷贝。"
}

$templateDir = Join-Path $Root "templates"
$templatePath = Join-Path $templateDir "frpc.toml.tpl"
$visitorTemplatePath = Join-Path $templateDir "visitor.toml.tpl"
if (-not (Test-Path $templatePath)) { throw "缺少模板: $templatePath" }
if (-not (Test-Path $visitorTemplatePath)) { throw "缺少模板: $visitorTemplatePath" }

$values = @{
    SERVER_ADDR    = ConvertTo-TomlString $ServerAddr
    SERVER_PORT    = $ServerPort
    TOKEN          = ConvertTo-TomlString $Token
    INTERNAL_HOST  = ConvertTo-TomlString $InternalHost
    SSH_PORT       = $SshPort
    STCP_BIND_PORT = $StcpBindPort
    PROXY_USER     = ConvertTo-TomlString $ProxyUser
    PROXY_NAME     = ConvertTo-TomlString $ProxyName
    STCP_SECRET    = ConvertTo-TomlString $StcpSecret
    ADMIN_PASSWORD = ConvertTo-TomlString $AdminPassword
}

$frpcToml = Join-Path $Root "frpc.toml"
Write-Utf8NoBom $frpcToml (Render-Template $templatePath $values)

$visitorDir = Join-Path $Root "visitor"
if (-not (Test-Path $visitorDir)) {
    New-Item -ItemType Directory -Path $visitorDir | Out-Null
}
$visitorToml = Join-Path $visitorDir "visitor.toml"
Write-Utf8NoBom $visitorToml (Render-Template $visitorTemplatePath $values)

if (Test-Path $frpcPath) {
    try {
        Copy-Item $frpcPath (Join-Path $visitorDir "frpc.exe") -Force
    } catch {
        Write-Warning "复制 frpc.exe 到 visitor 目录失败（可能正在运行）：$($_.Exception.Message)"
    }
}

$wifiName = ""
if (@($plan.Wifi).Count -gt 0) { $wifiName = [string]$plan.Wifi[0].Name }
$ethName = ""
if (@($plan.Ethernet).Count -gt 0) { $ethName = [string]$plan.Ethernet[0].Name }
$frpsIf = ""
if ($plan.Frps.Route) { $frpsIf = [string]$plan.Frps.Route.InterfaceAlias }
$internalIf = ""
if ($plan.Internal.Route) { $internalIf = [string]$plan.Internal.Route.InterfaceAlias }

$meta = [ordered]@{
    serverAddr        = $ServerAddr
    serverPort        = $ServerPort
    sshUser           = $SshUser
    internalHost      = $InternalHost
    sshPort           = $SshPort
    stcpBindPort      = $StcpBindPort
    proxyUser         = $ProxyUser
    proxyName         = $ProxyName
    wifiInterface     = $wifiName
    ethernetInterface = $ethName
    frpsInterface     = $frpsIf
    internalInterface = $internalIf
    topologyOk        = [bool]$plan.TopologyOk
    detectedAt        = (Get-Date).ToString("s")
}
Write-Utf8NoBom (Join-Path $Root "relay-meta.json") ($meta | ConvertTo-Json)

$info = @"
frp 中转启动信息
====================
frps 控制地址 : ${ServerAddr}:${ServerPort}
公网 SSH      : 启动后随机选择一个未使用端口（每次不同）
TCP 连接命令  : 运行 start-relay.cmd 后查看窗口，或运行 status.cmd
转发目标      : ${SshUser}@${InternalHost}:${SshPort}
STCP 备用     : 在环境B运行 visitor\start-visitor.cmd 后执行
                ssh -p ${StcpBindPort} ${SshUser}@127.0.0.1
====================
"@
Write-Utf8NoBom (Join-Path $Root "connection-info.txt") $info

$visitorInfo = @"
STCP 连接方式
====================
1. 先运行本目录下的 start-visitor.cmd
2. 再执行: ssh -p ${StcpBindPort} ${SshUser}@127.0.0.1
====================
"@
Write-Utf8NoBom (Join-Path $visitorDir "connection-info.txt") $visitorInfo

Write-Host ""
Write-Host "配置已生成：" -ForegroundColor Green
Write-Host "  $frpcToml"
Write-Host "  $visitorToml"
Write-Host "  $(Join-Path $Root 'connection-info.txt')"
Write-Host "  $(Join-Path $Root 'relay-meta.json')"
Write-Host ""
Write-Host "公网 TCP 端口：每次启动随机选择（占用会自动重试）" -ForegroundColor Cyan
Write-Host "启动后查看 start-relay.cmd 窗口，或运行 status.cmd 获取当前 ssh 命令"
Write-Host ""
Write-Host "下一步：双击 start-relay.cmd" -ForegroundColor Yellow
