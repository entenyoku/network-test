<#
.SYNOPSIS
CSCA完整网络诊断工具：多DNS解析 + TCP端口探测 + HTTP状态 + 代理与本地配置检查
.PARAMETER ExamNode
考点节点名称，例如 china1，会自动解析 china1.csca.cn
.EXAMPLE
.\CSCA-FullDiagnose.ps1 -ExamNode china1
#>
param(
    [string]$ExamNode = "",
    [string[]]$DnsList = @($null, "1.1.1.1", "9.9.9.9", "208.67.222.222")
)

$ErrorActionPreference = "Continue"

function Write-Line { Write-Host ("-" * 62) -ForegroundColor DarkGray }

function Test-IsPrivateIpv4 {
    param([string]$ip)
    $oct = $ip -split '\.' | ForEach-Object { [int]$_ }
    if ($oct[0] -eq 10) { return $true }
    if ($oct[0] -eq 172 -and $oct[1] -ge 16 -and $oct[1] -le 31) { return $true }
    if ($oct[0] -eq 192 -and $oct[1] -eq 168) { return $true }
    if ($oct[0] -eq 127) { return $true }
    return $false
}

function Get-NslookupResult {
    param(
        [string]$HostName,
        [string]$DnsServer = $null
    )
    if ($DnsServer) {
        $raw = nslookup $HostName $DnsServer 2>&1
    } else {
        $raw = nslookup $HostName 2>&1
    }
    $text = $raw -join "`n"
    $ipv4List = [regex]::Matches($text, '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b') |
        Select-Object -ExpandProperty Value | Select-Object -Unique
    $ipv6List = [regex]::Matches($text, '\b[0-9a-fA-F:]{5,40}\b') |
        Where-Object { $_.Value -match ':' -and $_.Value -notmatch '\.' } |
        Select-Object -ExpandProperty Value | Select-Object -Unique
    return [PSCustomObject]@{
        Raw        = $raw
        DnsUsed    = if ($DnsServer) { $DnsServer } else { "本机默认" }
        Ipv4List   = $ipv4List
        Ipv6List   = $ipv6List
    }
}

function Test-HostAddresses {
    param(
        [string]$HostName,
        [string[]]$AllIpv4,
        [string[]]$Ports,
        [string[]]$DnsServerAddresses
    )
    Write-Host "`n【汇总地址】"
    $candidateIp = $AllIpv4 | Select-Object -Unique
    $publicIpv4  = @()
    $privateIpv4  = @()
    $dnsSelfIp    = @()
    foreach ($ip in $candidateIp) {
        if ($DnsServerAddresses -contains $ip) {
            $dnsSelfIp += $ip
            continue
        }
        if (Test-IsPrivateIpv4 $ip) {
            $privateIpv4 += $ip
        } else {
            $publicIpv4 += $ip
        }
    }
    if ($dnsSelfIp.Count -gt 0) {
        Write-Host "DNS 服务器自身地址（排除）：$($dnsSelfIp -join ', ')"
    }
    if ($privateIpv4.Count -gt 0) {
        Write-Host "私有/内网 IPv4（跳过测试）：$($privateIpv4 -join ', ')"
    }
    Write-Host "公网 IPv4（待测试，去重并集）：$($publicIpv4 -join ', ')"
    if ($publicIpv4.Count -eq 0) {
        Write-Host "没有可测试的公网 IPv4 地址。"
        return
    }
    foreach ($ip in $publicIpv4) {
        Write-Host "`n--- 测试地址：$ip ---"
        foreach ($port in $Ports) {
            $tcp = Test-NetConnection $ip -Port $port -WarningAction SilentlyContinue
            if (-not $tcp.TcpTestSucceeded) {
                Write-Host "[TCP] $ip :$port 不通"
                continue
            }
            Write-Host "[TCP] $ip :$port 连通"
            if ($port -eq 80) {
                $code = curl.exe -s -o NUL -w "%{http_code}" `
                    --connect-timeout 5 --max-time 10 `
                    -H "Host: $HostName" "http://$ip/" 2>$null
                Write-Host "    HTTP 状态：$code"
            } elseif ($port -eq 443) {
                $code = curl.exe -k -s -o NUL -w "%{http_code}" `
                    --connect-timeout 5 --max-time 10 `
                    -H "Host: $HostName" "https://$ip/" 2>$null
                Write-Host "    HTTPS 状态：$code"
            } elseif ($port -eq 8000) {
                $httpCode = curl.exe -s -o NUL -w "%{http_code}" `
                    --connect-timeout 5 --max-time 10 `
                    -H "Host: $HostName" "http://$ip`:$port/" 2>$null
                $httpsCode = curl.exe -k -s -o NUL -w "%{http_code}" `
                    --connect-timeout 5 --max-time 10 `
                    -H "Host: $HostName" "https://$ip`:$port/" 2>$null
                Write-Host "    HTTP 状态：$httpCode"
                Write-Host "    HTTPS 状态：$httpsCode"
            }
        }
    }
}

function RunOneDomain {
    param(
        [string]$HostName,
        [string[]]$Ports,
        [string[]]$DnsServerAddresses
    )
    Write-Host "`n========================================"
    Write-Host "域名：$HostName"
    Write-Host "========================================"
    $allResults = @()
    $allIpv4 = @()
    foreach ($dns in $DnsList) {
        $r = Get-NslookupResult -HostName $HostName -DnsServer $dns
        $allResults += $r
        $allIpv4 += $r.Ipv4List
        Write-Host "`n--- 使用 DNS：$($r.DnsUsed) 原始 nslookup ---"
        $r.Raw | ForEach-Object { Write-Host $_ }
    }
    Test-HostAddresses -HostName $HostName -AllIpv4 $allIpv4 -Ports $Ports -DnsServerAddresses $DnsServerAddresses
}

function Run‑SimpleSelfCheck {
    Write-Host "`n`n===== 简易自检模块（代理、本地端口、配置文件） =====" -ForegroundColor Cyan
    $Web = "ly.csca.cn"
    Write-Line
    Write-Host "[1/6] DNS 解析 $Web" -ForegroundColor Yellow
    try {
        Resolve-DnsName $Web -ErrorAction Stop | Select-Object Name, Type, IPAddress | Format-Table -AutoSize
    } catch {
        Write-Host "  DNS 解析失败：$($_.Exception.Message)" -ForegroundColor Red
    }
    Write-Line
    Write-Host "[2/6] 网页端口 tcp/80" -ForegroundColor Yellow
    $r = Test-NetConnection -ComputerName $Web -Port 80 -WarningAction SilentlyContinue
    Write-Host "  TcpTestSucceeded = $($r.TcpTestSucceeded)  RemoteAddress = $($r.RemoteAddress)"
    Write-Line
    Write-Host "[3/6] HTTP 响应" -ForegroundColor Yellow
    & curl.exe -s -o NUL -w "  HTTP %{http_code}  总耗时 %{time_total}s  连接 %{time_connect}s\n" --max-time 12 "http://$Web"
    Write-Line
    Write-Host "[4/6] 本地进程巡检端口 127.0.0.1:6000" -ForegroundColor Yellow
    $l = Test-NetConnection -ComputerName 127.0.0.1 -Port 6000 -WarningAction SilentlyContinue
    Write-Host "  6000 端口 = $($l.TcpTestSucceeded) （考试客户端运行才应为 True）"
    Write-Line
    Write-Host "[5/6] 系统代理与环境变量" -ForegroundColor Yellow
    netsh winhttp show proxy
    Get-ChildItem Env: | Where-Object { $_.Name -match 'proxy' } | Format-Table Name, Value -AutoSize
    Write-Line
    Write-Host "[6/6] 读取本地配置文件（当前工作目录）" -ForegroundColor Yellow
    Write-Host "  --- CSCATestSoftware.ini ---"
    Get-Content .\CSCATestSoftware.ini -ErrorAction SilentlyContinue
    Write-Host "`n  --- ksCtrlSvc.ini ---"
    Get-Content .\ksCtrlSvc.ini -ErrorAction SilentlyContinue
    Write-Host "`n  --- ProcessChecker.json ---"
    Get-Content .\ProcessChecker.json -ErrorAction SilentlyContinue
    Write-Line
    Write-Host "提示：DNS失败检查DNS/hosts；tcp80失败检查防火墙；HTTP异常检查代理；6000=False代表巡检服务未启动" -ForegroundColor Cyan
}

# ========== 主程序入口 ==========
$dnsServerIps = $DnsList | Where-Object { $_ -ne $null }

# 多DNS+端口深度测试
RunOneDomain -HostName "ly.csca.cn" -Ports @(80) -DnsServerAddresses $dnsServerIps
if ($ExamNode -ne "") {
    $nodeDomain = "$ExamNode.csca.cn"
    RunOneDomain -HostName $nodeDomain -Ports @(443, 8000) -DnsServerAddresses $dnsServerIps
} else {
    Write-Host "`n未传入节点名称，跳过xxx.csca.cn深度检查。示例参数：-ExamNode china1"
}

# 运行简易自检（代理、本地端口、ini/json）
Run‑SimpleSelfCheck
