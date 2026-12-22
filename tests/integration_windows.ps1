# Windows 集成测试：用真实 windows_exporter 验证 prom-textfile 产出的 .prom 能被 textfile collector 正确读取。
#   源 exporter : 127.0.0.1:19183，cpu / os collector，作为被拉取的目标
#   宿 exporter : 127.0.0.1:19182，只开 textfile collector，读取 prom-textfile 的输出
# 用法: powershell -File tests/integration_windows.ps1   （环境变量 WINDOWS_EXPORTER_VERSION 指定版本，默认 0.32.2）
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Ver = if ($env:WINDOWS_EXPORTER_VERSION) { $env:WINDOWS_EXPORTER_VERSION } else { '0.32.2' }
$Root = Split-Path -Parent $PSScriptRoot
$Script = Join-Path $Root 'prom-textfile.py'
$Python = if ($env:PYTHON) { $env:PYTHON } else { 'python' }
$Work = Join-Path ([IO.Path]::GetTempPath()) ('prom-textfile-it-' + [guid]::NewGuid().ToString('N'))
$Procs = @()

function Fail($msg) { throw "FAIL: $msg" }

function Wait-Up($url) {
    for ($i = 0; $i -lt 100; $i++) {
        try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 $url | Out-Null; return } catch { Start-Sleep -Milliseconds 200 }
    }
    Fail "$url not up"
}

function Get-Scrape {
    (Invoke-WebRequest -UseBasicParsing http://127.0.0.1:19182/metrics).Content -split "`n"
}

function Assert-Match($lines, $pattern, $msg) {
    if (-not ($lines | Where-Object { $_ -match $pattern })) { Fail $msg }
}

function Check-Scrape {
    $lines = Get-Scrape
    # windows_exporter 没有 scrape_error 指标：textfile 读取出错时 collector_success 为 0，出错的文件没有 mtime
    $ok = $lines | Where-Object { $_ -match '^windows_exporter_collector_success\{collector="textfile"\} ' }
    if ($ok -ne 'windows_exporter_collector_success{collector="textfile"} 1') {
        Fail "textfile collector failed: $ok`n$(($lines | Where-Object { $_ -match 'textfile' }) -join "`n")"
    }
    foreach ($f in Get-ChildItem "$Work\textfile" -Filter '*.prom') {
        Assert-Match $lines ('^windows_textfile_mtime_seconds\{file="' + [regex]::Escape($f.Name) + '"') "no mtime for $($f.Name)"
    }
    Assert-Match $lines '^prom_textfile_job_up\{[^}]*prom_cronjob_name="win"[^}]*\} 1$' 'job_up for win != 1'
    Assert-Match $lines '^prom_textfile_job_up\{[^}]*prom_cronjob_name="down"[^}]*\} 0$' 'job_up for down != 0'
    # exporter 输出时 label 按名字排序；0.30 起指标名为 windows_cpu_time_seconds_total，之前为 windows_cpu_time_total
    Assert-Match $lines '^windows_cpu_time(_seconds)?_total\{[^}]*env="it",exported_mode="idle",host="主机",mode="custom"' `
        ("custom labels / exported_mode missing on windows_cpu_time_seconds_total, got:`n" + `
         (($lines | Where-Object { $_ -match '^windows_cpu_' } | Select-Object -First 3) -join "`n"))
    $n = @($lines | Where-Object { $_ -match 'prom_cronjob_name="win"' }).Count
    if ($n -lt 20) { Fail "only $n relabeled windows metrics" }
    Write-Host "ok: $n relabeled windows metrics"
    return $lines
}

New-Item -ItemType Directory -Path $Work, "$Work\textfile", "$Work\conf", "$Work\state", "$Work\buffer" | Out-Null
try {
    # 下载并校验 windows_exporter
    $Exe = "windows_exporter-$Ver-amd64.exe"
    $Base = "https://github.com/prometheus-community/windows_exporter/releases/download/v$Ver"
    Invoke-WebRequest -UseBasicParsing "$Base/$Exe" -OutFile "$Work\$Exe"
    Invoke-WebRequest -UseBasicParsing "$Base/sha256sums.txt" -OutFile "$Work\sha256sums.txt"
    $want = ((Get-Content "$Work\sha256sums.txt" | Where-Object { $_ -match " \*?$([regex]::Escape($Exe))$" }) -split '\s+')[0]
    $got = (Get-FileHash -Algorithm SHA256 "$Work\$Exe").Hash
    if (-not $want -or $want -ne $got.ToLower()) { Fail "sha256 mismatch for ${Exe}: want $want got $got" }
    Write-Output "${Exe}: OK"

    $Procs += Start-Process -PassThru -WindowStyle Hidden "$Work\$Exe" -ArgumentList `
        '--web.listen-address=127.0.0.1:19183', '--collectors.enabled=cpu,os'
    $Procs += Start-Process -PassThru -WindowStyle Hidden "$Work\$Exe" -ArgumentList `
        '--web.listen-address=127.0.0.1:19182', '--collectors.enabled=textfile', "--collector.textfile.directories=$Work\textfile"
    Wait-Up http://127.0.0.1:19183/metrics
    Wait-Up http://127.0.0.1:19182/metrics

    # 配置文件 utf-8 无 BOM，含中文 label；mode 与 windows_cpu_time_seconds_total 自带的 mode 冲突，原值应改名为 exported_mode
    $conf = @"
[DEFAULT]
labels : env=it,host=主机

[win]
name : win
url : http://127.0.0.1:19183/metrics
interval : 1
labels : mode=custom

[down]
name : down
url : http://127.0.0.1:1/metrics
interval : 1
"@
    [IO.File]::WriteAllText("$Work\conf\it.ini", $conf, (New-Object Text.UTF8Encoding $false))

    Write-Output '== cron mode'
    & $Python $Script -c "$Work\conf" -p "$Work\textfile" -s "$Work\state" -b "$Work\buffer"
    if ($LASTEXITCODE -ne 0) { Fail "cron mode exit code $LASTEXITCODE" }
    if (Get-ChildItem "$Work\textfile" -Filter '*.tmp') { Fail 'tmp file left' }
    foreach ($f in Get-ChildItem "$Work\textfile" -Filter '*.prom') {
        if ([IO.File]::ReadAllText($f.FullName).Contains("`r")) { Fail "$($f.Name) has CRLF" }
    }
    Check-Scrape | Out-Null
    # 第二次运行：exporter 可能正在读目标文件，替换要能成功
    & $Python $Script -c "$Work\conf" -p "$Work\textfile" -s "$Work\state" -b "$Work\buffer"
    if ($LASTEXITCODE -ne 0) { Fail "second cron run exit code $LASTEXITCODE" }
    $lines = Check-Scrape
    Assert-Match $lines '^prom_textfile_job_count\{[^}]*prom_cronjob_name="win"[^}]*\} 2$' 'cron job_count != 2'

    Write-Output '== daemon mode'
    Remove-Item "$Work\textfile\*"
    $daemon = Start-Process -PassThru -WindowStyle Hidden $Python -ArgumentList `
        "`"$Script`"", '-c', "`"$Work\conf`"", '-p', "`"$Work\textfile`"", '-s', "`"$Work\state`"", '-b', "`"$Work\buffer`"", '--daemon'
    $Procs += $daemon
    Start-Sleep -Seconds 6
    if ($daemon.HasExited) { Fail "daemon exited with $($daemon.ExitCode)" }
    $lines = Check-Scrape
    $count = ($lines | Where-Object { $_ -match '^prom_textfile_job_count\{[^}]*prom_cronjob_name="win"' }) -replace '.* ', ''
    if ([int]$count -lt 2) { Fail "daemon job_count=$count, expected >= 2" }

    Write-Output 'windows integration OK'
}
finally {
    foreach ($p in $Procs) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
    Start-Sleep -Milliseconds 500
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}
