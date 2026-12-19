<# 
.SYNOPSIS
CSCA 网络自检 china17
修复：curl 时间带 s 无法转 double 的 bug
规则：拿到IP依次测试，第一个合格（全部端口200、总耗时<2s）就停止该域名剩余IP
#>
$ErrorActionPreference = "Continue"

function Write-Line {
    Write-Host ("-" * 62) -ForegroundColor DarkGray
}

function Test-IsPrivateIpv4 {
    param([string]$ip)
    $oct = $ip -split '\.' | ForEach-Object { [int]$_ }
    if ($oct[0] -eq 10) { return $true }
    if ($oct[0] -eq 172 -and $oct[1] -ge 16 -and $oct[1] -le 31) { return $true }
    if ($oct[0] -eq 192 -and $oct[1] -eq 168) { return $true }
    if ($oct[0] -eq 127) { return $true }
    return $false
}

function ResolveWithFallback {
    param([string]$HostName)
    $dnsList = @($null, "1.1.1.1", "9.9.9.9", "208.67.222.222")
    foreach ($dns in $dnsList) {
        $label = if ($dns) { $dns } else { "本机默认" }
        Write-Host "尝试 DNS：$label"
        if ($dns) {
            $raw = nslookup $HostName $dns 2>&1
        } else {
            $raw = nslookup $HostName 2>&1
        }
        $txt = $raw -join "`n"
        $ips = [regex]::Matches($txt, '\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b') | Select-Object -ExpandProperty Value | Select-Object -Unique
        $publicIps = $ips | Where-Object { -not (Test-IsPrivateIpv4 $_) }
        if ($publicIps.Count -gt 0) {
            Write-Host "✅ 解析成功，使用：$label" -ForegroundColor Green
            return $publicIps
        }
        Write-Host "❌ 当前 DNS 解析失败，继续下一个" -ForegroundColor DarkGray
    }
    Write-Host "❌ 全部 DNS 解析失败" -ForegroundColor Red
    return $null
}

function TestPortAndHttpStopOnFirstSuccess {
    param(
        [string]$HostName,
        [string[]]$IpList,
        [int[]]$Ports
    )
    foreach ($ip in $IpList) {
        Write-Host "`n—— 测试地址：$ip ——"
        $allOk = $true
        foreach ($port in $Ports) {
            $tcp = Test-NetConnection $ip -Port $port -WarningAction SilentlyContinue
            if (-not $tcp.TcpTestSucceeded) {
                Write-Host "[TCP] $ip :$port 不通"
                $allOk = $false
                break
            }
            Write-Host "[TCP] $ip :$port 连通"
            if ($port -eq 443) {
                $proto = "https"
                $curlOpt = "-k"
            } else {
                $proto = "http"
                $curlOpt = ""
            }
            $url = $proto + "://" + $ip + ":" + $port + "/"
            $ret = curl.exe $curlOpt -s -o NUL -w "%{http_code} %{time_total}s %{time_connect}s" --connect-timeout 5 --max-time 10 -H "Host: $HostName" $url 2>$null
            Write-Host "    $proto 结果：$ret"

            $parts = $ret -split '\s+'
            if ($parts.Count -lt 3) {
                Write-Host "    ⚠️ curl 返回格式异常" -ForegroundColor Yellow
                $allOk = $false
                break
            }
            $code = $parts[0]
            $strTotal = $parts[1] -replace 's$',''
            try {
                $timeTotal = [double]$strTotal
            } catch {
                Write-Host "    ⚠️ 时间转换失败" -ForegroundColor Yellow
                $allOk = $false
                break
            }

            if ($code -ne "200" -or $timeTotal -ge 2.0) {
                Write-Host "    ⚠️ 该地址不符合快速通过条件，继续尝试下一个IP" -ForegroundColor Yellow
                $allOk = $false
                break
            }
        }
        if ($allOk) {
            Write-Host "`n✅ 该地址全部端口测试合格，跳过剩余IP，进入下一项" -ForegroundColor Green
            return
        }
    }
    Write-Host "`n❌ 全部IP测试均未通过" -ForegroundColor Red
}

Write-Host "===== CSCA 网络自检 =====" -ForegroundColor Cyan
Write-Line

# [1] ly.csca.cn DNS 解析
Write-Host "[1] ly.csca.cn DNS 解析" -ForegroundColor Yellow
$lyIps = ResolveWithFallback "ly.csca.cn"
Write-Line

# [2] ly.csca.cn 端口、HTTP 测试
Write-Host "[2] ly.csca.cn 端口、HTTP 测试" -ForegroundColor Yellow
if ($lyIps) {
    TestPortAndHttpStopOnFirstSuccess -HostName "ly.csca.cn" -IpList $lyIps -Ports @(80)
} else {
    Write-Host "跳过：域名解析失败" -ForegroundColor Red
}
Write-Line

# [3] china17.csca.cn DNS 解析
Write-Host "[3] china17.csca.cn DNS 解析" -ForegroundColor Yellow
$nodeIps = ResolveWithFallback "china17.csca.cn"
Write-Line

# [4] china17.csca.cn 端口、HTTP 测试
Write-Host "[4] china17.csca.cn 端口、HTTP 测试" -ForegroundColor Yellow
if ($nodeIps) {
    TestPortAndHttpStopOnFirstSuccess -HostName "china17.csca.cn" -IpList $nodeIps -Ports @(443, 8000)
} else {
    Write-Host "跳过：域名解析失败" -ForegroundColor Red
}
Write-Line

# [5] 系统代理检测
Write-Host "[5] 系统代理检测" -ForegroundColor Yellow
$winhttp = netsh winhttp show proxy | Out-String
Write-Host "WinHTTP 代理设置：`n$winhttp"
$proxyObj = [System.Net.WebRequest]::GetSystemWebProxy()
$testUri = [Uri]"http://ly.csca.cn"
$proxyDest = $proxyObj.GetProxy($testUri)
if ($proxyDest -and $proxyDest -ne $testUri) {
    Write-Host ".NET 检测到代理命中：$proxyDest" -ForegroundColor Red
} else {
    Write-Host ".NET 无代理" -ForegroundColor Green
}
Write-Line

Write-Host "自检全部完成。"

