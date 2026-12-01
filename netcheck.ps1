#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ServerAddr = '',
    [int]$ServerPort = 0,
    [string]$InternalHost = '',
    [int]$SshPort = 0,
    [switch]$SkipConnectivityCheck,
    [switch]$Fix,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
. (Join-Path $Root 'network.ps1')

function Get-TomlString {
    param([string]$Text, [string]$Key)
    $pattern = '(?m)^\s*' + [regex]::Escape($Key) + '\s*=\s*"([^"]*)"'
    $m = [regex]::Match($Text, $pattern)
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

function Get-TomlNumber {
    param([string]$Text, [string]$Key)
    $pattern = '(?m)^\s*' + [regex]::Escape($Key) + '\s*=\s*(\d+)'
    $m = [regex]::Match($Text, $pattern)
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return $null
}

$tomlPath = Join-Path $Root 'frpc.toml'
$metaPath = Join-Path $Root 'relay-meta.json'

if (Test-Path $tomlPath) {
    $text = [IO.File]::ReadAllText($tomlPath)
    if ([string]::IsNullOrWhiteSpace($ServerAddr)) { $ServerAddr = Get-TomlString $text 'serverAddr' }
    if ($ServerPort -le 0) {
        $n = Get-TomlNumber $text 'serverPort'
        if ($n) { $ServerPort = $n }
    }
    if ([string]::IsNullOrWhiteSpace($InternalHost)) { $InternalHost = Get-TomlString $text 'localIP' }
    if ($SshPort -le 0) {
        $n = Get-TomlNumber $text 'localPort'
        if ($n) { $SshPort = $n }
    }
}
if (Test-Path $metaPath) {
    try {
        $meta = ConvertFrom-Json ([IO.File]::ReadAllText($metaPath, [Text.Encoding]::UTF8))
        if ([string]::IsNullOrWhiteSpace($ServerAddr) -and $meta.serverAddr) { $ServerAddr = [string]$meta.serverAddr }
        if ([string]::IsNullOrWhiteSpace($InternalHost) -and $meta.internalHost) { $InternalHost = [string]$meta.internalHost }
        if ($SshPort -le 0 -and $meta.sshPort) { $SshPort = [int]$meta.sshPort }
    } catch { }
}
if ($ServerPort -le 0) { $ServerPort = 7000 }
if ($SshPort -le 0) { $SshPort = 22 }

if ([string]::IsNullOrWhiteSpace($ServerAddr) -or [string]::IsNullOrWhiteSpace($InternalHost)) {
    Write-Host '缺少 frps 或内网服务器地址：请先运行 setup-relay.cmd，或用 -ServerAddr / -InternalHost 指定。' -ForegroundColor Red
    exit 2
}

$plan = Get-RelayNetworkPlan -FrpsHost $ServerAddr -FrpsPort $ServerPort -InternalHost $InternalHost -SshPort $SshPort -SkipConnectivityCheck:$SkipConnectivityCheck

if ($Json) {
    $plan | ConvertTo-Json -Depth 6
    if (@($plan.Problems).Count -gt 0) { exit 1 }
    exit 0
}

Write-RelayNetworkPlan -Plan $plan -Header
Write-Host ''

if ($Fix) {
    if (@($plan.Fixes).Count -eq 0) {
        Write-Host '没有需要修复的路由。' -ForegroundColor Green
    } elseif (-not (Test-RelayAdministrator)) {
        Write-Host '添加路由需要管理员权限：请右键以管理员身份运行 PowerShell，再执行 netcheck.ps1 -Fix。' -ForegroundColor Red
        exit 1
    } else {
        $allOk = $true
        foreach ($f in $plan.Fixes) {
            if (-not (Invoke-RelayRouteFix $f)) { $allOk = $false }
        }
        if ($allOk) {
            Write-Host ''
            Write-Host '修复完成，重新检测：' -ForegroundColor Cyan
            $plan = Get-RelayNetworkPlan -FrpsHost $ServerAddr -FrpsPort $ServerPort -InternalHost $InternalHost -SshPort $SshPort -SkipConnectivityCheck:$SkipConnectivityCheck
            Write-RelayNetworkPlan -Plan $plan
        }
    }
}

if (@($plan.Problems).Count -gt 0) { exit 1 }
exit 0