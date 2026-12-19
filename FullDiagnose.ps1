<#
.SYNOPSIS
CSCA 现场故障诊断，内置 china1
功能：本机DNS优先，失败自动切换公共DNS；公网IP端口连通、HTTP、代理检查
#>
$ErrorActionPreference = "Continue"

function Write-Line {
    Write-Host ("-" * 62) -ForegroundColor DarkGray
}

# 判断私有 IPv4
function Test-IsPrivateIpv4 {
    param([string]$ip)
    $oct = $ip -split '\.' | ForEach-Object { [int]$_ }
    if ($oct[0] -eq 10) { return $true }
    if ($oct[0] -eq 172 -and $oct[1] -ge 16 -and $oct[1] -le 31) { return $true }
    if ($oct[0] -eq 192 -and $oct[1] -eq 168) { return $true }
    if ($oct[0] -eq 127) { return $true }
    return $false
}

# 单个 DNS 解析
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

    return [PSCustomObject]@{
        Success  = $ipv4List.Count -gt 0
        DnsUsed  = if ($DnsServer) { $DnsServer } else { "本机默认" }
        Ipv4List = $ipv4List
    }
}

# 端口 + HTTP 探测
function Test-IpAndPorts {
    param(
        [string]$HostName,
        [string[]]$PublicIpv4,
        [string[]]$Ports
    )
    if (-not $PublicIpv4 -or $PublicIpv4.Count -eq 0) {
        Write-Host "无公网IPv4可供测试。"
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
            if ($port -eq 443) {
                $proto = "https"
                $curlOpt = "-k"
            } else {
                $proto = "http"
                $curlOpt = ""
            }
            $targetUrl = $proto + "://" + $ip + ":" + $port + "/"
            $code = curl.exe $curlOpt -s -o NUL -w "%{http_code}" --connect-timeout 5 --max-time 10 -H "Host: $HostName" $targetUrl 2>$null
            Write-Host "    $proto 状态：$code"
        }
    }
}

# 域名诊断：本机优先，失败再试公共DNS
function Invoke-DomainDiagnose {
    param(
        [string]$HostName,
        [string[]]$Ports
    )
    Write-Host "`n========================================"
    Write-Host "域名：$HostName"
    Write-Host "========================================"

    $dnsCandidates = @($null, "1.1.1.1", "9.9.9.9", "208.67.222.222")
    $foundResult = $null

    foreach ($dns in $dnsCandidates) {
        Write-Host "尝试 DNS：$(if ($dns) { $dns } else { "本机默认" })"
        $r = Get-DnsResolveResult -HostName $HostName -DnsServer $dns
        if ($r.Success) {
            Write-Host "✅ 解析成功，停止后续DNS尝试" -ForegroundColor Green
            $foundResult = $r
            break
        }
        Write-Host "❌ 该DNS解析失败，继续下一个" -ForegroundColor DarkGray
    }

    if (-not $foundResult) {
        Write-Host "`n❌ 全部候选DNS均解析失败，判定DNS解析故障" -ForegroundColor Red
        return
    }

    $publicIpv4 = @()
    foreach ($ip in $foundResult.Ipv4List) {
        if (-not (Test-IsPrivateIpv4 $ip)) {
            $publicIpv4 += $ip
        }
    }
    Write-Host "拿到公网IPv4：$($publicIpv4 -join ', ')"
    Test-IpAndPorts -HostName $HostName -PublicIpv4 $publicIpv4 -Ports $Ports
}

# 本地自检：只保留代理检查
function Invoke-LocalSelfCheck {
    Write-Host "`n`n===== 本地自检（代理） =====" -ForegroundColor Cyan
    Write-Line
    Write-Host "[系统代理检测]" -ForegroundColor Yellow
    $winhttpProxy = netsh winhttp show proxy | Out-String
    Write-Host "WinHTTP 系统代理：`n$winhttpProxy"

    $webProxy = [System.Net.WebRequest]::GetSystemWebProxy()
    $testUri = [Uri]"http://ly.csca.cn"
    $proxyUrl = $webProxy.GetProxy($testUri)
    if ($proxyUrl -and $proxyUrl -ne $testUri) {
        Write-Host ".NET 命中代理：$proxyUrl" -ForegroundColor Red
    } else {
        Write-Host ".NET 无代理" -ForegroundColor Green
    }
    Write-Line
    Write-Host "判断参考：全部DNS失败=解析故障；解析成功但TCP/HTTP不通=链路/防火墙；存在代理可能干扰业务。"
}

# ========== 主流程，写死 china1 ==========
Invoke-DomainDiagnose -HostName "ly.csca.cn" -Ports @(80)
Invoke-DomainDiagnose -HostName "china1.csca.cn" -Ports @(443, 8000)
Invoke-LocalSelfCheck
