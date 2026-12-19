<#
.SYNOPSIS
CSCA 统一网络诊断工具
功能：多DNS解析对照、公网IPv4去重筛选、TCP端口连通、HTTP/HTTPS状态检测、本地代理/端口/配置自检
.PARAMETER ExamNode
考点节点名称，例如 china1，自动解析 china1.csca.cn
.PARAMETER DnsList
用来对照测试的 DNS 服务器列表，默认：本机默认、1.1.1.1、9.9.9.9、208.67.222.222
.EXAMPLE
.\CSCA-Diagnose.ps1 -ExamNode china1
#>
param(
    [string]$ExamNode = "",
    [string[]]$DnsList = @($null, "1.1.1.1", "9.9.9.9", "208.67.222.222")
)

$ErrorActionPreference = "Continue"

function Write-Line {
    Write-Host ("-" * 62) -ForegroundColor DarkGray
}

# 判断是否为私有 IPv4
function Test-IsPrivateIpv4 {
    param([string]$ip)
    $oct = $ip -split '\.' | ForEach-Object { [int]$_ }
    if ($oct[0] -eq 10) { return $true }
    if ($oct[0] -eq 172 -and $oct[1] -ge 16 -and $oct[1] -le 31) { return $true }
    if ($oct[0] -eq 192 -and $oct[1] -eq 168) { return $true }
    if ($oct[0] -eq 127) { return $true }
    return $false
}

# 单个 DNS 解析，返回 IPv4 / IPv6
function Get-DnsResolveResult {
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
        Raw      = $raw
        DnsUsed  = if ($DnsServer) { $DnsServer } else { "本机默认" }
        Ipv4List = $ipv4List
        Ipv6List = $ipv6List
    }
}

# 统一端口 + HTTP 探测入口
function Test-IpAndPorts {
    param(
        [string]$HostName,
        [string[]]$PublicIpv4,
        [string[]]$Ports
    )
    if (-not $PublicIpv4 -or $PublicIpv4.Count -eq 0) {
        Write-Host "没有待测试的公网 IPv4。"
        return
    }

    foreach ($ip in $PublicIpv4) {
        Write-Host "`n--- 测试地址：$ip ---"
        foreach ($port in $Ports) {
            $tcp = Test-NetConnection $ip -Port $port -WarningAction SilentlyContinue
            if (-not $tcp.TcpTestSucceeded) {
                Write-Host "[TCP] $ip :$port 不通"
                continue
            }
            Write-Host "[TCP] $ip :$port 连通"

            # 统一构造 curl，区分 http / https
            if ($port -eq 443) {
                $proto = "https"
                $curlOpt = "-k"
            } else {
                $proto = "http"
                $curlOpt = ""
            }
            # 修复：${ip} 隔离变量
            $targetUrl = "$proto://${ip}:$port/"
            $code = curl.exe $curlOpt -s -o NUL -w "%{http_code}" `
                --connect-timeout 5 --max-time 10 `
                -H "Host: $HostName" $targetUrl 2>$null
            Write-Host "    $proto 状态：$code"
        }
    }
}

# 一个域名完整流程：多DNS解析汇总 + 过滤IP + 批量探测
function Invoke-DomainDiagnose {
    param(
        [string]$HostName,
        [string[]]$Ports,
        [string[]]$DnsServerAddresses
    )
    Write-Host "`n========================================"
    Write-Host "域名：$HostName"
    Write-Host "========================================"

    $allResolve = @()
    $allIpv4 = @()
    foreach ($dns in $DnsList) {
        $r = Get-DnsResolveResult -HostName $HostName -DnsServer $dns
        $allResolve += $r
        $allIpv4 += $r.Ipv4List
        Write-Host "`n--- 使用 DNS：$($r.DnsUsed) 原始 nslookup ---"
        $r.Raw | ForEach-Object { Write-Host $_ }
    }

    # 去重 + 分类过滤
    $candidateIp = $allIpv4 | Select-Object -Unique
    $publicIpv4 = @()
    $privateIpv4 = @()
    $dnsSelfIp = @()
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

    Write-Host "`n【汇总地址】"
    if ($dnsSelfIp.Count -gt 0) {
        Write-Host "DNS 服务器自身地址（排除）：$($dnsSelfIp -join ', ')"
    }
    if ($privateIpv4.Count -gt 0) {
        Write-Host "私有/内网 IPv4（跳过测试）：$($privateIpv4 -join ', ')"
    }
    Write-Host "公网 IPv4（待测试，去重并集）：$($publicIpv4 -join ', ')"

    Test-IpAndPorts -HostName $HostName -PublicIpv4 $publicIpv4 -Ports $Ports
}

# 本地自检模块（代理、本地端口、配置文件）
function Invoke-LocalSelfCheck {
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
    & curl.exe -s -o NUL -w "  HTTP %{http_code}  总耗时 %{time_total}s  连接 %{time_connect}s`n" --max-time 12 "http://$Web"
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

# ========== 主流程 ==========
$dnsServerIps = $DnsList | Where-Object { $_ -ne $null }

# 固定域名 ly.csca.cn 测试端口 80
Invoke-DomainDiagnose -HostName "ly.csca.cn" -Ports @(80) -DnsServerAddresses $dnsServerIps

# 节点域名（可选）
if ($ExamNode -ne "") {
    $nodeDomain = "$ExamNode.csca.cn"
    Invoke-DomainDiagnose -HostName $nodeDomain -Ports @(443, 8000) -DnsServerAddresses $dnsServerIps
} else {
    Write-Host "`n未传入节点名称，跳过 xxx.csca.cn 深度检查。示例参数：-ExamNode china1"
}

# 本地自检
Invoke-LocalSelfCheck
