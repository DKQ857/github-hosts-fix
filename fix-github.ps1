<#
.SYNOPSIS
    fix-github.ps1 - 只改 hosts 的 GitHub 访问修复工具（无代理、无 VPN、无穿透）

.DESCRIPTION
    1. 从可信列表 + 公共 DNS + 内置后备池收集 github.com 候选 IP；
    2. TCP 443 预筛 → 每个 IP 预热一次后实测 3 次打分（首次握手常因抖动失败，故预热）；
    3. 只要有任何 IP 成功过就落盘（挑成功率最高、同分取最快），全失败才判定「整域阻断窗口」；
    4. 备份 hosts → 只改 github.com 一行 → 刷新 DNS → 复验 5 次。

.PARAMETER DryRun
    只扫描与打印，不修改 hosts。

.PARAMETER Restore
    把最近一份 hosts.bak-* 还原回去，然后退出。

.PARAMETER TimeoutSec
    单个 IP 的握手超时秒数，默认 8。

.PARAMETER Tries
    每个 IP 的计分尝试次数，默认 3。

.PARAMETER ExtraIp
    额外加入候选的 IP（你有其它可信来源时使用）。

.EXAMPLE
    .\fix-github.ps1 -DryRun

.EXAMPLE
    .\fix-github.ps1

.EXAMPLE
    .\fix-github.ps1 -Restore

.NOTES
    需要管理员权限。仅修改 hosts 中 github.com 这一行。
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$Restore,
    [int]$TimeoutSec = 8,
    [int]$Tries = 3,
    [string]$ExtraIp
)

$ErrorActionPreference = 'Stop'
$HostsPath  = Join-Path $env:windir 'System32\drivers\etc\hosts'
$TrustedUrl = 'https://raw.hellogithub.com/hosts'
$Target     = 'github.com'

function Write-Step { param([string]$Text, [string]$Color = 'Cyan') Write-Host $Text -ForegroundColor $Color }

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-HostsIp {
    param([string]$Domain)
    $line = Select-String -Path $HostsPath -Pattern ('^\s*\d+\.\d+\.\d+\.\d+\s+' + [regex]::Escape($Domain) + '\s*$') |
            Select-Object -First 1
    if ($line) { return ($line.Line -split '\s+')[0] }
    return $null
}

function Set-HostsIp {
    param([string]$Domain, [string]$Ip)
    $text = [IO.File]::ReadAllText($HostsPath)
    $pattern = '(?m)^\s*\d+\.\d+\.\d+\.\d+[ \t]+' + [regex]::Escape($Domain) + '[ \t]*$'
    $newLine = $Ip + "`t" + $Domain
    if ([regex]::IsMatch($text, $pattern)) {
        $text = [regex]::Replace($text, $pattern, $newLine)
    } else {
        $text = $text.TrimEnd("`r", "`n") + "`r`n" + $newLine + "`r`n"
    }
    # 用无 BOM 的 UTF-8 写回：Windows 的 hosts 对 BOM 敏感
    [IO.File]::WriteAllText($HostsPath, $text, (New-Object Text.UTF8Encoding($false)))
}

function Test-Tcp {
    param([string]$Ip, [int]$TimeoutMs = 600)
    $client = New-Object Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($Ip, 443)
        if ($task.Wait($TimeoutMs) -and $client.Connected) { return $true }
        return $false
    } catch { return $false } finally { $client.Close() }
}

function Test-Tls {
    # 用真实 HTTPS 请求（把该 IP 绑到域名上，SNI 仍为目标域名）判断现在是否可用。
    # 用系统自带 curl.exe：它的 TLS 栈与浏览器一致，且能用 --resolve 精确指定 IP。
    param([string]$Ip, [string]$HostName, [int]$TimeoutMs = 8000)
    $sec = [int][math]::Ceiling($TimeoutMs / 1000)
    $out = & curl.exe -4 -s -o NUL -A 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' `
           -w '%{http_code}' --resolve "${HostName}:443:$Ip" `
           --connect-timeout $sec --max-time $sec "https://$HostName/" 2>$null
    return (($out -join '') -eq '200')
}

function Measure-Ip {
    param([string]$Ip, [int]$Tries = 3, [int]$TimeoutMs = 8000)
    $null = Test-Tls $Ip $Target $TimeoutMs    # 预热一次，不计分
    $ok = 0; $best = [double]::MaxValue
    foreach ($k in 1..$Tries) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $good = Test-Tls $Ip $Target $TimeoutMs
        $sw.Stop()
        if ($good) {
            $ok++
            if ($sw.Elapsed.TotalMilliseconds -lt $best) { $best = $sw.Elapsed.TotalMilliseconds }
        }
    }
    [pscustomobject]@{ Ip = $Ip; Ok = $ok; Best = $best }
}

function Get-TrustedIps {
    param([string]$Url, [string]$Domain)
    $result = @()
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $raw = (New-Object Net.WebClient).DownloadString($Url)
        foreach ($l in ($raw -split "`r?`n")) {
            if ($l -match ('^\s*(\d+\.\d+\.\d+\.\d+)\s+' + [regex]::Escape($Domain) + '\s*$')) {
                $result += $Matches[1]
            }
        }
    } catch { }
    return $result
}

function Resolve-PublicDns {
    param([string]$Domain)
    $result = @()
    foreach ($srv in @('8.8.8.8', '223.5.5.5', '1.1.1.1')) {
        try {
            $ans = Resolve-DnsName $Domain -Type A -Server $srv -ErrorAction Stop |
                   Where-Object { $_.IPAddress } | ForEach-Object { $_.IPAddress }
            $result += $ans
        } catch { }
    }
    return $result
}

# ---------------------------------------------------------------- 主流程
Write-Step '=== fix-github.ps1：只改 hosts 的 GitHub 修复 ==='

if ($Restore) {
    $baks = Get-ChildItem (Split-Path $HostsPath) -Filter 'hosts.bak-*' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
    if (-not $baks) { Write-Step '没有找到任何 hosts.bak-* 备份。' 'Yellow'; return }
    $latest = $baks[0]
    if (-not (Test-Admin)) { Write-Step '还原 hosts 需要管理员权限，请用管理员身份重开。' 'Red'; return }
    Copy-Item $latest.FullName $HostsPath -Force
    & ipconfig /flushdns | Out-Null
    Write-Step ('已还原：' + $latest.Name + ' -> hosts') 'Green'
    return
}

if (-not (Test-Admin) -and -not $DryRun) {
    Write-Step '修改 hosts 需要管理员权限，请右键「以管理员身份运行」PowerShell 后重试（或用 -DryRun 只看结果）。' 'Red'
    return
}

if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
    Write-Step '缺少 curl.exe（Windows 10 1803+ 自带）。请先升级系统或安装 curl 后重试。' 'Red'
    return
}

$current = Get-HostsIp $Target
Write-Step ('当前 hosts：' + $(if ($current) { "$current  $Target" } else { '（没有 github.com 条目）' }))

$probe = 0
foreach ($k in 1..2) { if (Test-Tls $current $Target ($TimeoutSec * 1000)) { $probe++ } }
if ($probe -ge 1) {
    Write-Step ("已经可用（当前 IP 2 次中成功 $probe 次），无需修改。") 'Green'
    Write-Step '如果浏览器仍打不开，请在页面里按 Ctrl+F5 强制刷新，或清理该站点缓存。' 'DarkGray'
    return
}
Write-Step '当前 IP 不可用，开始收集候选 ...'

$cands = @()
$cands += Get-TrustedIps $TrustedUrl $Target
$cands += Resolve-PublicDns $Target
$cands += @(
    '20.247.166.64', '57.155.223.240', '20.205.243.166', '20.6.7.17',
    '20.200.245.247', '20.233.83.145', '20.29.134.23', '20.199.39.232',
    '20.248.137.48', '140.82.112.3', '140.82.113.3', '140.82.114.3',
    '20.169.109.160', '20.207.73.82', '4.237.22.38'
)
if ($ExtraIp) { $cands += $ExtraIp }
$cands = $cands | Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' } | Select-Object -Unique
Write-Step ("候选 IP：$($cands.Count) 个（可信列表 + 公共 DNS + 内置后备）")

$alive = @()
foreach ($ip in $cands) { if (Test-Tcp $ip 600) { $alive += $ip } }
Write-Step ("TCP 443 可达：$($alive.Count) / $($cands.Count)")
if ($alive.Count -eq 0) {
    Write-Step '所有候选连 443 端口都打不开，当前网络到 GitHub 完全不通。' 'Red'
    Write-Step '建议：稍后重试，或改用 README 里的合规替代通道。' 'Yellow'
    return
}

$best = $null
foreach ($ip in $alive) {
    $m = Measure-Ip $ip $Tries ($TimeoutSec * 1000)
    if ($m.Ok -gt 0) {
        Write-Step ("  {0,-16} 握手成功 {1}/{2}（最快 {3} ms）" -f $ip, $m.Ok, $Tries, [int]$m.Best) 'Green'
        if (-not $best -or $m.Ok -gt $best.Ok -or ($m.Ok -eq $best.Ok -and $m.Best -lt $best.Best)) { $best = $m }
    } else {
        Write-Step ("  {0,-16} 全部失败" -f $ip) 'DarkGray'
    }
}

if (-not $best) {
    Write-Step ''
    Write-Step '结论：整域阻断窗口 —— 端口能连，但按域名（SNI）的 TLS 握手被丢弃。' 'Red'
    Write-Step '这种情况 hosts 换任何 IP 都无效，本脚本不会瞎改。可用的合规替代：' 'Yellow'
    Write-Step '  · 取仓库源码：https://codeload.github.com/<owner>/<repo>/zip/refs/heads/<branch>'
    Write-Step '  · 取单个文件：https://api.github.com/repos/<owner>/<repo>/contents/<path>'
    Write-Step '  · 浏览仓库页：https://gitcode.com  或  https://gitee.com'
    Write-Step '  · 单文件加速：在原链接前加 https://ghproxy.net/'
    Write-Step '稍后窗口过去即可自动恢复，可再跑一次本脚本。' 'DarkGray'
    return
}

Write-Step ''
Write-Step ("最优：$($best.Ip)（$($best.Ok)/$Tries 成功，最快 $([int]$best.Best) ms）")
if ($DryRun) {
    Write-Step 'DryRun 模式：未修改 hosts。去掉 -DryRun 即执行修复。' 'Yellow'
    return
}

$bak = Join-Path (Split-Path $HostsPath) ('hosts.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
Copy-Item $HostsPath $bak -Force
Set-HostsIp $Target $best.Ip
& ipconfig /flushdns | Out-Null
Write-Step ("已写入 hosts，备份：" + (Split-Path $bak -Leaf)) 'Green'

$pass = 0
foreach ($i in 1..5) {
    if (Test-Tls (Get-HostsIp $Target) $Target ($TimeoutSec * 1000)) { $pass++ }
}
Write-Step ("复验：$pass / 5 次握手成功")
if ($pass -ge 3) {
    Write-Step '搞定。浏览器里请按 Ctrl+F5 强制刷新。' 'Green'
} elseif ($pass -ge 1) {
    Write-Step '间歇可用：浏览器多刷两次或 Ctrl+F5，稍后重跑本脚本会再优化。' 'Yellow'
} else {
    Write-Step '刚写入又抖动了，请立即重跑一次（会重新挑 IP）。' 'Yellow'
}
Write-Step ('回滚命令：.\fix-github.ps1 -Restore   （备份 ' + (Split-Path $bak -Leaf) + '）') 'DarkGray'
