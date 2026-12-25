# Harness stage engine module — stage execution, hang/timeout monitoring, and process tree management.
# Depends on: harness-io.ps1 (Write-AtomicJson), harness-contracts.ps1 (Get-PacketScopePaths)
# Caller must provide: $RepoRoot, $LogDir, $TaskId, $StageConfig, $BusyCpuRate, $BusyIoBytesPerSec, $HardTimeoutMinutes, $HangWaitSeconds, $HardTimeoutProgressBytes
# Also depends on main dispatcher functions: Resolve-RepoPath, Write-Log, Get-TreeState, Write-StageState

function New-DispatchScript {
    param([string]$ToolCmd, [string]$LogFile, [string]$Suffix)
    $shPath = Join-Path ([System.IO.Path]::GetTempPath()) ("dispatch-$Suffix.sh")
    $bashRoot = $RepoRoot -replace '\\','/'
    # BH-BL-134: VSCode 세션에서 띄운 큐는 CLAUDE_CODE_ENTRYPOINT=claude-vscode를 물려받아, 헤드리스
    # claude의 훅(자동 /00 타이머·처리 대기 목록 지시)이 대화형 세션으로 오판한다. 지우면 CLI가 sdk-cli로 채운다.
    $body = "unset CLAUDE_CODE_ENTRYPOINT`ncd `"$bashRoot`" || exit 1`n$ToolCmd </dev/null > `"$LogFile`" 2>&1`n"
    [System.IO.File]::WriteAllText($shPath, $body, (New-Object System.Text.UTF8Encoding($false)))
    return $shPath
}

function Stop-ProcessTree {
    param([int]$ProcessId)
    & taskkill /PID $ProcessId /T /F 2>$null | Out-Null
}

function Get-RepeatedErrorObservation {
    param([string]$LogPath, [int]$MaxLines = 200, [int]$MinimumOccurrences = 3)

    $result = @{ Repeated = $false; Line = $null; Count = 0; SampledLines = 0 }
    if (-not (Test-Path -LiteralPath $LogPath)) { return $result }
    $lines = @(Get-Content -LiteralPath $LogPath -Tail $MaxLines -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and $_ -match '(?i)(error|exception|failed|fatal|오류|실패|예외)' })
    $result.SampledLines = $lines.Count
    if ($lines.Count -eq 0) { return $result }
    $mostFrequent = @($lines | Group-Object | Sort-Object Count -Descending | Select-Object -First 1)
    if ($mostFrequent.Count -eq 0) { return $result }
    $result.Line = $mostFrequent[0].Name
    $result.Count = $mostFrequent[0].Count
    $result.Repeated = $result.Count -ge $MinimumOccurrences
    return $result
}

function Get-ProcessTreeMetrics {
    param([int]$RootProcessId)

    $cpu = [TimeSpan]::Zero; [Int64]$io = 0; [Int64]$workingSet = 0; [int]$handleCount = 0
    $pids = @()
    $queryStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $processes = @(Get-CimInstance Win32_Process -ErrorAction Stop)
    } catch {
        $processes = @()
        $script:CimFailureCount++
        Write-Log "Win32_Process CIM 조회 실패 (누적 $($script:CimFailureCount)회): $($_.Exception.Message)" WARN
    } finally {
        $queryStopwatch.Stop()
    }
    $children = @{}
    $byId = @{}
    foreach ($process in $processes) {
        $byId[[int]$process.ProcessId] = $process
        $parent = [int]$process.ParentProcessId
        if (-not $children.ContainsKey($parent)) {
            $children[$parent] = New-Object 'System.Collections.Generic.List[object]'
        }
        [void]$children[$parent].Add($process)
    }
    $pending = New-Object 'System.Collections.Generic.Queue[int]'
    $seen = @{}
    $pending.Enqueue($RootProcessId)

    while ($pending.Count -gt 0) {
        $processId = $pending.Dequeue()
        if ($seen.ContainsKey($processId)) { continue }
        $seen[$processId] = $true
        $pids += $processId

        $procObj = $null
        try {
            $procObj = Get-Process -Id $processId -ErrorAction Stop
            $cpu += $procObj.TotalProcessorTime
            $workingSet += [Int64]$procObj.WorkingSet64
            $handleCount += [int]$procObj.HandleCount
        } catch { }
        if ($byId.ContainsKey($processId)) {
            $current = $byId[$processId]
            $read = if ($null -eq $current.ReadTransferCount) { 0 } else { [Int64]$current.ReadTransferCount }
            $write = if ($null -eq $current.WriteTransferCount) { 0 } else { [Int64]$current.WriteTransferCount }
            $io += $read + $write
            if (-not $procObj) {
                if ($current.WorkingSetSize) { $workingSet += [Int64]$current.WorkingSetSize }
                if ($current.HandleCount) { $handleCount += [int]$current.HandleCount }
            }
        }
        if ($children.ContainsKey($processId)) {
            foreach ($child in $children[$processId]) {
                $pending.Enqueue([int]$child.ProcessId)
            }
        }
    }
    return @{
        Cpu = $cpu
        Io = $io
        WorkingSet = $workingSet
        HandleCount = $handleCount
        ProcessIds = @($pids)
        ChildProcessIds = @($pids | Where-Object { $_ -ne $RootProcessId })
        QueryMs = $queryStopwatch.ElapsedMilliseconds
        CimFailures = $script:CimFailureCount
    }
}

function Test-GitOperationInFlight {
    param([string]$RepoRoot, [int[]]$ChildProcessIds)
    $indexLock = Join-Path $RepoRoot '.git\index.lock'
    if (Test-Path -LiteralPath $indexLock -PathType Leaf) { return $true }
    if ($ChildProcessIds -and $ChildProcessIds.Count -gt 0) {
        foreach ($childPid in $ChildProcessIds) {
            try {
                $childProc = Get-Process -Id $childPid -ErrorAction Stop
                if ($childProc.ProcessName -eq 'git') { return $true }
            } catch { }
        }
    }
    return $false
}

function Resolve-StageLimits {
    param([hashtable]$Config)

    $hangLimit = if ($Config.HangSeconds) { $Config.HangSeconds } else { $HangWaitSeconds }
    $hardLimit = if ($Config.HardTimeoutMinutes) { $Config.HardTimeoutMinutes } else { $HardTimeoutMinutes }
    $hardMax = $hardLimit * 3
    $extendStep = [Math]::Max(1, [Math]::Round($hardLimit / 3.0, 2))
    # 로그 무변화(hang)/하드 상한 감시 간격: 요청한 임계값보다 늦게 감지하지 않도록 제한한다.
    # 로그 파일이 아직 만들어지지 않은 경우도 무출력 상태이므로 0바이트로 취급한다.
    $interval = [Math]::Min(10, [Math]::Max(1, $hangLimit))
    return @{ HangLimit = $hangLimit; HardLimit = $hardLimit; HardMax = $hardMax; ExtendStep = $extendStep; Interval = $interval }
}

function New-StageMonitorBaseline {
    param($Proc, [datetime]$StartedAt, [hashtable]$Limits)

    $deadline = $StartedAt.AddMinutes($Limits.HardLimit)
    $absoluteDeadline = $StartedAt.AddMinutes($Limits.HardMax)
    $lastSize = 0; $lastLogChangedAt = $StartedAt; $hangReported = $false
    # 연장 판정용 롤링 창 — $extendStep 마다 그 구간의 로그 증가량을 확정한다.
    $windowStartAt = $StartedAt; $windowStartSize = 0; $lastWindowGrowth = 0
    $idleStartedMetrics = Get-ProcessTreeMetrics -RootProcessId $Proc.Id
    $lastHeartbeatAt = $StartedAt; $lastHeartbeatSize = 0; $lastHeartbeatCpu = $idleStartedMetrics.Cpu
    return @{
        Deadline = $deadline; AbsoluteDeadline = $absoluteDeadline
        StartedAt = $StartedAt
        LastSize = $lastSize; LastLogChangedAt = $lastLogChangedAt; HangReported = $hangReported
        WindowStartAt = $windowStartAt; WindowStartSize = $windowStartSize; LastWindowGrowth = $lastWindowGrowth
        IdleStartedMetrics = $idleStartedMetrics
        LastHeartbeatAt = $lastHeartbeatAt; LastHeartbeatSize = $lastHeartbeatSize; LastHeartbeatCpu = $lastHeartbeatCpu
    }
}

function Advance-StageWindow {
    param([hashtable]$Monitor, [long]$LogSize, [double]$ExtendStep)

    if (((Get-Date) - $Monitor.WindowStartAt).TotalMinutes -ge $ExtendStep) {
        $Monitor.LastWindowGrowth = [math]::Max([long]0, [long]($LogSize - $Monitor.WindowStartSize))
        $Monitor.WindowStartAt = Get-Date; $Monitor.WindowStartSize = $LogSize
    }
}

function Write-StageHeartbeat {
    param([string]$Stage, [datetime]$StartedAt, [hashtable]$Monitor, [long]$LogSize, $CpuNow, $metricsNow)

    if (((Get-Date) - $Monitor.LastHeartbeatAt).TotalSeconds -lt 300) { return }
    $elapsed = [math]::Floor(((Get-Date) - $StartedAt).TotalMinutes)
    $logDelta = [math]::Max([long]0, [long]($LogSize - $Monitor.LastHeartbeatSize))
    $cpuDelta = [math]::Max([double]0, [math]::Round(($CpuNow - $Monitor.LastHeartbeatCpu).TotalSeconds, 2))
    Write-Log "진행중 [$Stage] 경과 ${elapsed}분 · 로그 +${logDelta}B · 트리 CPU +${cpuDelta}s · CIM $($metricsNow.QueryMs)ms · CIM 실패 $($metricsNow.CimFailures)회" INFO
    $Monitor.LastHeartbeatAt = Get-Date; $Monitor.LastHeartbeatSize = $LogSize; $Monitor.LastHeartbeatCpu = $CpuNow
}

function Test-StageArtifactFreshlyWritten {
    param([hashtable]$Config, [datetime]$Since)

    # CFG-BL-052: KillOnHang=$false 스테이지에서 "결론(findings/보고서/verdict)을 이미 새로 써놓고
    # 프로세스 종료만 느린 상태"를 "진짜 멈춘 상태"와 구분한다. 특정 스테이지 이름을 하드코딩하지
    # 않는다 — $Config에 값이 정의된 종결 산출물 키를 동적으로 순회해 모든 스테이지에 일반 적용한다.
    # 기준 시각($Since)은 로그가 마지막으로 갱신된 시각이므로, 그보다 훨씬 이전에 쓰인 오래된
    # 산출물은 "새로 쓰임"으로 오판되지 않는다.
    foreach ($key in @('FindingsFile', 'ReportFile', 'VerdictFile')) {
        if (-not $Config.ContainsKey($key)) { continue }
        $value = [string]$Config[$key]
        if ([string]::IsNullOrWhiteSpace($value)) { continue }
        $abs = Resolve-RepoPath $value
        try {
            if ((Get-Item -LiteralPath $abs -ErrorAction Stop).LastWriteTime -gt $Since) { return $true }
        } catch { }
    }
    return $false
}

# CFG099(CFG-BL-093): 시도 로그·보고서 문자열을 엄격 UTF-8로 정제하는 공통 헬퍼.
#  - 바이트 입력: 엄격 UTF-8 디코드 → 실패하면 끝부분 불완전 시퀀스를 최대 3바이트 잘라 재시도 →
#    그래도 실패하면 CP949로 디코드해 한글을 살린다(CP949는 원본 바이트 전체를 쓴다 — 꼬리를 자르면
#    마지막 한글 음절이 손상되므로 잘라낸 바이트로는 폴백하지 않는다).
#  - 문자열 입력: 이미 디코드된 값이므로 U+FFFD만 '?'로 치환한다.
#  - 마지막으로 남은 U+FFFD(엄격 UTF-8을 통과한 리터럴 EF BF BD 포함)를 '?'로 치환한다.
#  - 끝부분 불완전 멀티바이트는 WARN 없이 제거한다(로그가 중간에 끊긴 경우).
# 반환: @{ Text; Changed; Replacements; Source }. 디코드 예외는 던지지 않는다 — 보고서 생성 실패가
#       스테이지를 막지 않는 성질을 유지한다(호출자가 try/catch로 한 번 더 감싼다).
function ConvertTo-CleanUtf8Text {
    [CmdletBinding(DefaultParameterSetName = 'Bytes')]
    param(
        [Parameter(Mandatory = $true, ParameterSetName = 'Bytes', Position = 0)]
        [AllowEmptyCollection()][byte[]]$Bytes,
        [Parameter(Mandatory = $true, ParameterSetName = 'Text', Position = 0)]
        [AllowEmptyString()][string]$Text
    )

    $source = 'utf8'
    $trimmed = $false
    $decoded = $null
    if ($PSCmdlet.ParameterSetName -eq 'Bytes') {
        $work = $Bytes
        if ($null -eq $work) { $work = New-Object byte[] 0 }
        $strict = New-Object System.Text.UTF8Encoding($false, $true)
        if ($work.Length -eq 0) {
            $decoded = ''
        } else {
            try {
                $decoded = $strict.GetString($work)
            } catch {
                # 끝부분이 잘린 불완전 시퀀스(0~3바이트)일 수 있으므로 그만큼 잘라 재시도한다.
                $trail = 0
                $len0 = $work.Length
                for ($k = 1; $k -le [Math]::Min(3, $len0); $k++) {
                    $b = $work[$len0 - $k]
                    if ($b -lt 0x80) { break }
                    if ($b -ge 0xC0) {
                        if ($b -ge 0xF0) { $need = 4 } elseif ($b -ge 0xE0) { $need = 3 } else { $need = 2 }
                        if ($need -gt $k) { $trail = $k }
                        break
                    }
                }
                if ($trail -gt 0) {
                    $remain = $len0 - $trail
                    $sliced = if ($remain -le 0) { New-Object byte[] 0 } else { [byte[]]($work[0..($remain - 1)]) }
                    try {
                        $decoded = $strict.GetString($sliced)
                        $trimmed = $true
                    } catch {
                        $decoded = $null
                    }
                }
                if ($null -eq $decoded) {
                    # CP949 폴백: 콘솔이 CP949로 뱉은 한글을 되살린다.
                    $decoded = [System.Text.Encoding]::GetEncoding(949).GetString($work)
                    $source = 'cp949'
                }
            }
        }
    } else {
        $decoded = $Text
        if ($null -eq $decoded) { $decoded = '' }
        $source = 'text'
    }

    $replacements = 0
    foreach ($ch in $decoded.ToCharArray()) { if ($ch -eq [char]0xFFFD) { $replacements++ } }
    $raw = if ($replacements -gt 0) { $decoded.Replace([char]0xFFFD, [char]0x3F) } else { $decoded }

    return [pscustomobject]@{
        Text = $raw
        Changed = ($source -eq 'cp949' -or $replacements -gt 0 -or $trimmed)
        Replacements = $replacements
        Source = $source
    }
}

# CFG091(CFG-BL-070): 어댑터 불문 ReportFile 생산을 위해 시도 로그에서 최종 응답 텍스트를 뽑는다.
#  - antigravity(agy, stream-json): 마지막 result 이벤트의 result.response
#  - claude(stream-json): 마지막 result 이벤트의 result
#  - opencode·gemini(stdout=응답): 시도 로그 원문
# 구조 포맷이 없는 어댑터는 로그 전체를 그대로 쓴다. 추출 실패 시 $null을 돌려주고 호출자가
# ReportFile을 만들지 않는다(보고서는 부가 산출물이므로 스테이지를 막지 않는다).
# CFG099(CFG-BL-093): 로그를 바이트로 읽어 엄격 UTF-8로 정제한 뒤 쓴다. CP949 콘솔 출력이 U+FFFD로
# 굳어 보고서에 들어가 verify의 'Briefs encoding integrity'가 오탐 FAIL하던 문제를 막는다.
function Get-AttemptFinalResponse {
    param([string]$Adapter, [string]$AttemptLogAbs)
    if ([string]::IsNullOrWhiteSpace($AttemptLogAbs) -or -not (Test-Path -LiteralPath $AttemptLogAbs)) { return $null }
    $clean = $null
    try {
        $clean = ConvertTo-CleanUtf8Text -Bytes ([System.IO.File]::ReadAllBytes($AttemptLogAbs))
    } catch {
        Write-Log "⚠️ 시도 로그 읽기 실패($AttemptLogAbs): $($_.Exception.Message)" WARN
        return $null
    }
    if ($clean.Source -eq 'cp949' -or $clean.Replacements -gt 0) {
        Write-Log "[$Adapter] 시도 로그 인코딩 정제($($clean.Source), U+FFFD 치환 $($clean.Replacements)건): $AttemptLogAbs" WARN
    }
    if ($Adapter -eq 'antigravity' -or $Adapter -eq 'claude') {
        # 구조 포맷(stream-json)이면 마지막 result 이벤트의 응답 필드를 뽑는다.
        # BOM 없는 로그는 -Encoding UTF8을 명시하지 않으면 PS 5.1이 ANSI로 읽어 한글이 깨진다.
        $text = $clean.Text
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        $lines = @($text -split "`r?`n")
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $line = $lines[$i]
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $event = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            $eventName = [string](@($event.event, $event.type) | Where-Object { $_ } | Select-Object -First 1)
            if ($eventName -ne 'result') { continue }
            if ($event.result -ne $null -and $event.result.PSObject.Properties.Name -contains 'response' -and -not [string]::IsNullOrWhiteSpace([string]$event.result.response)) {
                $response = [string]$event.result.response
            } elseif ($Adapter -eq 'antigravity') {
                $response = [string]$event.result.response
            } else {
                $response = [string]$event.result
            }
            if (-not [string]::IsNullOrWhiteSpace($response)) { return $response }
        }
        # result 이벤트를 찾지 못하면 $null이다(hang 후 프로세스 트리 정리·부분 로그). 로그 원문은
        # stream-json 이벤트 수만 줄이라 보고서로 쓸모가 없고, 실로그(CFG091 QA)에는 agent_response
        # 스텝에 텍스트 본문조차 없어 마지막 응답 복원도 불가능하다 — 호출자가 대체 보고서를 만든다
        # (CFG-BL-073).
        return $null
    }
    # opencode·gemini는 stdout 전체가 응답이다.
    return $clean.Text
}

# CFG-BL-073: stream-json 어댑터가 최종 응답 이벤트 없이 끝났을 때(hang 후 정리 등) 쓰는 대체 보고서.
# 에이전트 응답 본문은 로그에 없으므로 복원하지 않고, 존재하는 사실만 적는다 — 안내문 + VerdictFile이
# 있으면 verdict·doneWhen 집계·findings 요약. verdict 파싱 실패는 안내문만 남기고 스테이지를 막지 않는다.
function New-StageReportFallback {
    param([string]$Stage, [hashtable]$Config, [string]$AttemptLog)
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add("# [$Stage] 대체 보고서 (하네스 생성)")
    $out.Add('')
    $out.Add("어댑터가 최종 응답 이벤트를 남기기 전에 종료되어 에이전트의 보고서 본문이 없다(시도 로그: ``$AttemptLog``). 아래는 같은 시도가 남긴 산출물에서 하네스가 요약한 내용이다.")
    $verdictRel = if ($Config.ContainsKey('VerdictFile')) { [string]$Config.VerdictFile } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($verdictRel)) {
        $verdictAbs = Resolve-RepoPath $verdictRel
        try {
            $v = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $out.Add('')
            $out.Add("## Verdict: $([string]$v.verdict) (``$verdictRel``)")
            if ($v.PSObject.Properties.Name -contains 'reason' -and -not [string]::IsNullOrWhiteSpace([string]$v.reason)) { $out.Add("- reason: $([string]$v.reason)") }
            $dw = @($v.doneWhen)
            if ($dw.Count -gt 0) {
                $sat = @($dw | Where-Object { $_.satisfied -eq $true }).Count
                $out.Add("- doneWhen: $sat/$($dw.Count) satisfied")
                foreach ($item in @($dw | Where-Object { $_.satisfied -ne $true })) { $out.Add("  - 미충족: $([string]$item.item) $([string]$item.evidence)") }
            }
            $findings = @($v.findings)
            $out.Add("- findings: $($findings.Count)건")
            foreach ($f in $findings) {
                $desc = [string]$f.description
                if ($desc.Length -gt 300) { $desc = $desc.Substring(0, 300) + '…' }
                $out.Add("  - $([string]$f.id) [$([string]$f.severity)] $desc")
            }
        } catch {
            $out.Add('')
            $out.Add("verdict 파일을 요약하지 못했다(``$verdictRel``): $($_.Exception.Message)")
        }
    }
    # CFG099(CFG-BL-093): verdict 요약에 섞인 U+FFFD도 보고서로 나가기 전에 정제한다.
    return (ConvertTo-CleanUtf8Text -Text ($out -join "`n")).Text
}

# CFG091(CFG-BL-070): 시도 종료 후 어댑터 불문 $Config.ReportFile을 생성한다. codex는 argv의
# `-o $ReportFile`이 이미 최종 응답을 쓰므로 하네스가 덮어쓰지 않는다. 그 외 어댑터는 시도 로그에서
# 최종 응답을 추출해 ReportFile에 쓴다. 어떤 실패도 스테이지를 막지 않는다(보고서는 부가 산출물).
# CFG099(CFG-BL-093): 쓰기 직전 문자열에서 U+FFFD를 한 번 더 제거한다. codex `-o` 보고서는 하네스가
# 쓰지 않으므로, 시도 종료 후 파일 바이트를 재검사해 정제가 필요할 때만 제자리에서 다시 쓴다.
function Write-StageReportFromAttempt {
    param([string]$Stage, [hashtable]$Config, [string]$AttemptLog)
    if ($null -eq $Config -or -not $Config.ContainsKey('ReportFile')) { return }
    $reportRel = [string]$Config.ReportFile
    if ([string]::IsNullOrWhiteSpace($reportRel)) { return }
    $adapter = if ($Config.ContainsKey('Adapter')) { [string]$Config.Adapter } else { '' }
    $reportAbs = Resolve-RepoPath $reportRel
    if ($adapter -eq 'codex') {
        # codex는 argv `-o`가 보고서를 쓰므로 하네스가 내용을 대체하지 않는다. 다만 콘솔 출력이
        # CP949로 깨져 U+FFFD가 섞였을 수 있으니 바이트를 재검사해 정제가 필요할 때만 다시 쓴다
        # (깨끗하면 바이트 무변경 — 기존 계약 보존).
        if (Test-Path -LiteralPath $reportAbs) {
            try {
                $clean = ConvertTo-CleanUtf8Text -Bytes ([System.IO.File]::ReadAllBytes($reportAbs))
                if ($clean.Changed) {
                    [System.IO.File]::WriteAllText($reportAbs, $clean.Text, (New-Object System.Text.UTF8Encoding($false)))
                    if ($clean.Source -eq 'cp949' -or $clean.Replacements -gt 0) {
                        Write-Log "[$Stage] codex ReportFile 인코딩 정제($($clean.Source), U+FFFD 치환 $($clean.Replacements)건) — $reportRel" WARN
                    }
                }
            } catch {
                Write-Log "⚠️ [$Stage] codex ReportFile 정제 실패($reportRel): $($_.Exception.Message)" WARN
            }
        }
        return
    }
    $attemptAbs = Resolve-RepoPath $AttemptLog
    $response = Get-AttemptFinalResponse -Adapter $adapter -AttemptLogAbs $attemptAbs
    if ([string]::IsNullOrWhiteSpace($response) -and $adapter -in @('antigravity', 'claude') -and (Test-Path -LiteralPath $attemptAbs)) {
        $response = New-StageReportFallback -Stage $Stage -Config $Config -AttemptLog $AttemptLog
        Write-Log "[$Stage] 최종 응답 이벤트 없음 — verdict 요약으로 ReportFile을 대체합니다($AttemptLog)" WARN
    }
    if ([string]::IsNullOrWhiteSpace($response)) {
        Write-Log "⚠️ [$Stage] 시도 로그에서 최종 응답을 추출하지 못했습니다($AttemptLog) — ReportFile을 생성하지 않습니다" WARN
        return
    }
    try {
        $writeClean = ConvertTo-CleanUtf8Text -Text $response
        if ($writeClean.Source -eq 'cp949' -or $writeClean.Replacements -gt 0) {
            Write-Log "[$Stage] ReportFile 인코딩 정제($($writeClean.Source), U+FFFD 치환 $($writeClean.Replacements)건) — $reportRel" WARN
        }
        [System.IO.File]::WriteAllText($reportAbs, $writeClean.Text, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log "[$Stage] ReportFile 생성($adapter 어댑터 → $reportRel)" INFO
    } catch {
        Write-Log "⚠️ [$Stage] ReportFile 쓰기 실패($reportRel): $($_.Exception.Message)" WARN
    }
}

# CFG090: 작업 트리에서 .agents/briefs/ 밖에 있으면서 기준 시각(verdict 수정 시각)보다 늦게
# 수정된 파일 목록을 돌려준다. QA가 verdict를 쓴 뒤 소스를 더 고치다 끊긴 상태를 하네스가
# 봉인하지 않도록 하는 Done When 1 (iv)의 유일한 외부 입력이다. git 호출은 CFG-BL-019 교훈대로
# EAP를 Continue로 낮췄다가 복원한다(2>$null만으로는 PS 5.1 + Stop에서 native stderr가 죽인다).
function Get-ChangedFilesNewerThan {
    param([string]$RepoRoot, [datetime]$ThresholdUtc)

    $late = @()
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return $late }
    $porcelain = @()
    $gitOk = $false
    Push-Location $RepoRoot
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $porcelain = @(Invoke-GitPathList -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain'))
            $gitOk = ($LASTEXITCODE -eq 0)
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } catch {
        $gitOk = $false
    } finally {
        Pop-Location
    }
    if (-not $gitOk) { return $late }
    foreach ($line in $porcelain) {
        if ([string]::IsNullOrWhiteSpace($line) -or $line.Length -le 3) { continue }
        $rel = $line.Substring(3).Trim('"')
        if ($rel -match '\s->\s') { $rel = ($rel -split '\s->\s')[-1].Trim('"') }
        $rel = $rel.Replace('\','/')
        # Pipeline Status·라우터·로그 갱신은 verdict 뒤에 오는 정상 동작이라 제외한다.
        if ($rel -like '.agents/briefs/*') { continue }
        $abs = Join-Path $RepoRoot ($rel -replace '/','\')
        try {
            if ((Get-Item -LiteralPath $abs -ErrorAction Stop).LastWriteTimeUtc -gt $ThresholdUtc) { $late += $rel }
        } catch { }
    }
    return $late
}

# CFG090 Done When 1: "이번 attempt에서 QA 종결 산출물이 완결됐는가"를 판정하는 순수 판정 함수.
# 파일을 쓰거나 봉인하지 않는다. 기준 시각(-Since)은 로그 마지막 변경 시각이 아니라 이번 attempt
# 시작 시각이어야 한다 — 에이전트는 verdict를 쓴 뒤 최종 보고를 로그에 찍으므로 로그 기준이면
# 오판한다. 시각 비교는 반드시 LastWriteTimeUtc와 UTC로 정규화한 시작 시각으로 한다(PS 5.1은
# Local/UTC Kind를 무시하고 Ticks만 비교하므로 그대로 비교하면 9시간 어긋난다).
function Test-QaTerminalArtifactsComplete {
    # -InFlight: 프로세스가 아직 살아 있는 hang 감시 중 호출. 비codex 보고서는 attempt 종료 후
    # 하네스가 쓰므로 이 시점에는 존재할 수 없다 — (iii)을 codex에만 요구한다.
    param([datetime]$Since, [switch]$InFlight)

    $reasons = @()
    $qaConfig = $null
    if ($StageConfig -and $StageConfig.ContainsKey('qa')) { $qaConfig = $StageConfig['qa'] }
    if ($null -eq $qaConfig) { return @{ Complete = $false; Reasons = @('qa stage config is not available') } }
    $verdictRel = [string]$qaConfig.VerdictFile
    if ([string]::IsNullOrWhiteSpace($verdictRel)) { return @{ Complete = $false; Reasons = @('qa VerdictFile is not configured') } }

    $verdictAbs = Resolve-RepoPath $verdictRel
    $verdictItem = $null
    try { $verdictItem = Get-Item -LiteralPath $verdictAbs -ErrorAction Stop } catch { }
    if ($null -eq $verdictItem) { return @{ Complete = $false; Reasons = @("verdict file missing: $verdictRel") } }
    $sinceUtc = $Since.ToUniversalTime()
    if ($verdictItem.LastWriteTimeUtc -le $sinceUtc) { $reasons += 'verdict was not written during this attempt' }

    $verdictObj = $null
    try { $verdictObj = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { $reasons += "verdict JSON parse failed: $($_.Exception.Message)" }
    if ($null -ne $verdictObj) {
        if ([bool]$verdictObj.synthetic -eq $true) { $reasons += 'verdict is synthetic' }
        if ([string]$verdictObj.taskId -ne $TaskId) { $reasons += "verdict taskId mismatch: $($verdictObj.taskId)" }
        if ([string]::IsNullOrWhiteSpace([string]$verdictObj.verdict)) { $reasons += 'verdict value is empty' }
    }

    # (iii) ReportFile은 codex는 argv의 `-o`가, 그 외 어댑터는 하네스의
    # Write-StageReportFromAttempt(시도 로그 최종 응답 추출)가 생산한다(CFG091/CFG-BL-070).
    # 두 경로 모두 "이번 attempt에서 보고서가 새로 쓰였는가"를 검사 대상으로 삼는다.
    # 단, -InFlight(hang 감시)에서는 하네스 생산 보고서가 아직 없으므로 codex에만 요구한다.
    $reportRel = [string]$qaConfig.ReportFile
    $adapter = if ($qaConfig.ContainsKey('Adapter')) { [string]$qaConfig.Adapter } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($reportRel) -and (-not $InFlight -or $adapter -eq 'codex')) {
        $reportAbs = Resolve-RepoPath $reportRel
        $reportItem = $null
        try { $reportItem = Get-Item -LiteralPath $reportAbs -ErrorAction Stop } catch { }
        if ($null -eq $reportItem) { $reasons += "report file missing: $reportRel" }
        elseif ($reportItem.LastWriteTimeUtc -le $sinceUtc) { $reasons += 'report file was not written during this attempt' }
    }

    # (iv) verdict보다 늦게 수정된 .agents/briefs/ 밖 변경 파일이 있으면 완결로 인정하지 않는다.
    $latePaths = @(Get-ChangedFilesNewerThan -RepoRoot $RepoRoot -ThresholdUtc $verdictItem.LastWriteTimeUtc)
    if ($latePaths.Count -gt 0) { $reasons += "files outside .agents/briefs modified after the verdict: $($latePaths -join ', ')" }

    return @{ Complete = ($reasons.Count -eq 0); Reasons = $reasons }
}

function Test-StageHangProgress {
    param([string]$Stage, [hashtable]$Monitor, $metricsNow, [double]$noChange, [double]$noChangeText, [hashtable]$Config)

    $idleCpuDelta = [math]::Max([double]0, [math]::Round(($metricsNow.Cpu - $Monitor.IdleStartedMetrics.Cpu).TotalSeconds, 2))
    $idleIoDelta = [math]::Max([long]0, [long]($metricsNow.Io - $Monitor.IdleStartedMetrics.Io))
    $ratePct = [math]::Round(($idleCpuDelta / $noChange) * 100, 1)
    $ioRate = [math]::Round($idleIoDelta / $noChange, 0)
    $thresholdPct = [math]::Round($BusyCpuRate * 100, 1)
    $decision = @{ Action = 'wait' }
    if (($idleCpuDelta / $noChange) -ge $BusyCpuRate) {
        # CS-022의 의도(조용히 계산 중인 에이전트를 죽이지 않는다)는 여기서 그대로 유지된다.
        Write-Log "[$Stage] 로그 무변화 ${noChangeText}초지만 트리 CPU +${idleCpuDelta}s(코어 ${ratePct}%) — 계산 중으로 보고 계속 대기" INFO
        $Monitor.LastLogChangedAt = Get-Date; $Monitor.IdleStartedMetrics = $metricsNow; $Monitor.HangReported = $false
    } elseif (($idleIoDelta / $noChange) -ge $BusyIoBytesPerSec) {
        Write-Log "[$Stage] 로그 무변화 ${noChangeText}초지만 트리 I/O +${idleIoDelta}B(${ioRate}B/s) — I/O 작업 중으로 보고 계속 대기" INFO
        $Monitor.LastLogChangedAt = Get-Date; $Monitor.IdleStartedMetrics = $metricsNow; $Monitor.HangReported = $false
    } elseif ($Config.KillOnHang) {
        # CFG090(CFG-BL-064): KillOnHang=$true 스테이지라도 VerdictFile을 정의한 단계(QA)는
        # "결론을 이미 다 쓴 뒤 종료만 지연"과 "진짜 멈춤"을 구분한다. Done When 1이 true면
        # kill-hang 대신 complete-after-artifacts를 반환해 resume 재디스패치를 건너뛴다.
        # 스테이지 이름을 하드코딩하지 않는다 — VerdictFile 정의 여부로 일반화한다.
        $terminal = $null
        if ($Config.ContainsKey('VerdictFile') -and -not [string]::IsNullOrWhiteSpace([string]$Config.VerdictFile)) {
            $terminal = Test-QaTerminalArtifactsComplete -Since $Monitor.StartedAt -InFlight
        }
        if ($terminal -and $terminal.Complete) {
            $decision = @{ Action = 'complete-after-artifacts' }
        } else {
            Write-Log "⚠️ hang 감지 [$Stage] — 로그 무변화 ${noChangeText}초, 그 구간 트리 CPU +${idleCpuDelta}s(코어 ${ratePct}% < 임계 ${thresholdPct}%); 프로세스 트리 종료" WARN
            $decision = @{ Action = 'kill-hang' }
        }
    } elseif (-not $Monitor.HangReported) {
        # CFG031 3분법: KillOnHang=$false 스테이지에서 git 진행 중이면 대기, 아니면 즉시 종료.
        # 특정 스테이지 이름을 하드코딩하지 않는다 — $Config.KillOnHang=$false인 모든 스테이지에 일반 적용.
        $gitInFlight = Test-GitOperationInFlight -RepoRoot $RepoRoot -ChildProcessIds $metricsNow.ChildProcessIds
        $wsMb = [math]::Round($metricsNow.WorkingSet / 1MB, 1)
        $handles = $metricsNow.HandleCount
        $childPids = if ($metricsNow.ChildProcessIds -and $metricsNow.ChildProcessIds.Count -gt 0) {
            $metricsNow.ChildProcessIds -join ', '
        } else {
            '없음'
        }
        if ($gitInFlight) {
            Write-Log "⚠️ hang 후보 [$Stage] — 로그 무변화 ${noChangeText}초, 그 구간 트리 CPU +${idleCpuDelta}s(코어 ${ratePct}% < 임계 ${thresholdPct}%); 점유 자원: WS ${wsMb}MB, 핸들 ${handles}개, 자식 PID: [$childPids]; git 작업 중이라 하드 상한까지 대기" WARN
            $Monitor.HangReported = $true
        } elseif (Test-StageArtifactFreshlyWritten -Config $Config -Since $Monitor.LastLogChangedAt) {
            Write-Log "⚠️ hang 후보 [$Stage] — 로그 무변화 ${noChangeText}초, 그 구간 트리 CPU +${idleCpuDelta}s(코어 ${ratePct}% < 임계 ${thresholdPct}%); 점유 자원: WS ${wsMb}MB, 핸들 ${handles}개, 자식 PID: [$childPids]; 종결 산출물이 이미 새로 쓰여 종료 지연으로 보고 하드 상한까지 대기" WARN
            $Monitor.HangReported = $true
        } else {
            Write-Log "⚠️ hang 감지 [$Stage] — 로그 무변화 ${noChangeText}초, 그 구간 트리 CPU +${idleCpuDelta}s(코어 ${ratePct}% < 임계 ${thresholdPct}%); 진행 중인 git 커밋/푸시 없음(index.lock 없음, git 자식 프로세스 없음), 종결 산출물도 새로 쓰이지 않음 — 프로세스 트리 종료" WARN
            $decision = @{ Action = 'kill-git' }
        }
    }
    return $decision
}

function Test-StageDeadlineElapsed {
    param([string]$Stage, [hashtable]$Monitor, [long]$LogSize, [hashtable]$Limits, [string]$logAbs, [datetime]$StartedAt, $CpuNow)

    if ((Get-Date) -le $Monitor.Deadline) { return @{ Action = 'continue' } }
    # 창 경계 직후에 상한이 걸려 진행 중인 프로세스가 "이번 창은 아직 0B"라는 이유로 죽는 일을 막는다.
    $growth = [math]::Max($Monitor.LastWindowGrowth, [math]::Max([long]0, [long]($LogSize - $Monitor.WindowStartSize)))
    if ($growth -ge $HardTimeoutProgressBytes -and $Monitor.Deadline -lt $Monitor.AbsoluteDeadline) {
        $repeatedError = Get-RepeatedErrorObservation -LogPath $logAbs
        if ($repeatedError.Repeated) {
            Write-Log "⚠️ 반복 오류 관찰 [$Stage] — 최근 $($repeatedError.SampledLines)개 오류 줄 중 같은 문구 $($repeatedError.Count)회: $($repeatedError.Line) (경고 전용; 하드 상한 연장·종료 정책은 유지)" WARN
        }
        $Monitor.Deadline = $Monitor.Deadline.AddMinutes($Limits.ExtendStep)
        if ($Monitor.Deadline -gt $Monitor.AbsoluteDeadline) { $Monitor.Deadline = $Monitor.AbsoluteDeadline }
        $remain = [math]::Round(($Monitor.AbsoluteDeadline - (Get-Date)).TotalMinutes, 1)
        Write-Log "⏳ 하드 상한 연장 [$Stage] — 최근 $($Limits.ExtendStep)분 로그 +${growth}B(진행 중), 절대 상한($($Limits.HardMax)분)까지 ${remain}분 남음" WARN
        return @{ Action = 'continue' }
    }
    if ($Monitor.Deadline -ge $Monitor.AbsoluteDeadline) { $why = "절대 상한 $($Limits.HardMax)분 도달" }
    else { $why = "최근 $($Limits.ExtendStep)분 로그 +${growth}B < ${HardTimeoutProgressBytes}B(정체)" }
    $spent = [math]::Round(((Get-Date) - $StartedAt).TotalMinutes, 1)
    return @{ Action = 'die'; Message = "⛔ 하드 상한 초과 [$Stage] — $why; 경과 ${spent}분, 로그 ${LogSize} B, 트리 CPU +$([math]::Round($CpuNow.TotalSeconds, 2))s; 프로세스 트리 종료" }
}

# CFG077 (CFG-BL-047): 에이전트 단계 종료 직후 하네스가 호출하는 post-hoc verify
# 게이트의 스퓨리어스 FAIL을 막는다. $proc.WaitForExit()는 직계 자식(에이전트 셸)만
# 기다린다 — 에이전트가 자기 턴 안에서 스폰한 손자 프로세스(테스트 러너·브라우저·
# python 등)는 부모가 종료돼도 잠시 살아남아, 하네스가 그 직후 곧바로 verify.ps1을
# 호출하면 파일 핸들·포트·CPU를 놓고 경합해 게이트가 일시 실패할 수 있다(CFG-BL-047
# 관측 기반 가설 — 격리 재현 스크립트로는 확정 실패). 여기서는 루트 종료 시점의 자손
# PID 집합을 캡처해 그들이 완전히 정리될 때까지 짧은 상한(기본 5초) 안에서 기다린다 —
# 비차단 완화이며, 정리되지 않아도 파이프라인을 멈추지 않고 진행한다(진짜 실패는
# Invoke-VerifyGate의 재시도 후에도 여전히 잡힌다).
function Wait-AgentTreeDrained {
    param([int]$RootProcessId, [string]$Stage, [int]$MaxWaitMs = 5000)
    $capture = Get-ProcessTreeMetrics -RootProcessId $RootProcessId
    $lingering = @($capture.ChildProcessIds | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    if ($lingering.Count -eq 0) { return }
    Write-Log "⏳ [$Stage] 에이전트 종료 후 잔존 자식 프로세스 $($lingering.Count)개 정리 대기 (PID: $($lingering -join ','))..." INFO
    $deadline = [DateTime]::UtcNow.AddMilliseconds($MaxWaitMs)
    $pending = @($lingering)
    while ($pending.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
        $stillAlive = @($pending | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
        if ($stillAlive.Count -eq 0) { break }
        $pending = $stillAlive
        Start-Sleep -Milliseconds 200
    }
    $remaining = @($pending | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    if ($remaining.Count -gt 0) {
        Write-Log "⚠️ [$Stage] 잔존 자식 프로세스 $($remaining.Count)개가 상한 내 정리되지 않음 (PID: $($remaining -join ',')) — 경계 후 진행 (비차단)" WARN
    } else {
        Write-Log "✅ [$Stage] 잔존 자식 프로세스 트리 정리 확인" SUCCESS
    }
}

# CFG087(063): 워처 heartbeat 갱신은 순수 관측이다 — 상태 파일이 일시적으로 잠겨 쓰기에
# 실패해도 그 실패로 디스패처가 죽으면 안 된다. 실패는 WARN만 남기고 계속 진행한다.
# 반면 단계 시작·완료·실패 같은 전이 기록은 지금처럼 실패를 상위로 전파한다
# (상태 전이 유실을 조용히 넘기지 않는다). 이 비치명성은 heartbeat 한 지점에만 한정한다.
function Write-StageHeartbeatState {
    param([string]$Stage, [int]$Cycle, [int]$ProcessId, [string]$LogRel, [string]$Model)
    try {
        Write-StageState -Stage $Stage -Cycle $Cycle -State 'running' -ProcessId $ProcessId -EvidencePaths @($LogRel) -Reason 'watcher heartbeat' -Model $Model
    } catch {
        Write-Log "⚠️ [$Stage] heartbeat 상태 기록 실패(무시하고 계속): $($_.Exception.Message)" WARN
    }
}

function Invoke-StageProcess {
    param([string]$Stage, [hashtable]$Config, [string]$ToolCmd, [int]$Cycle, [ref]$ExitCode, [ref]$ElapsedSeconds, [string]$Model)

    $logRel = $Config.LogFile
    $logAbs = Resolve-RepoPath $logRel
    $limits = Resolve-StageLimits -Config $Config
    $hangLimit = $limits.HangLimit

    # 자식 셸 스크립트를 만든 뒤 숨김 창으로 기동한다. -WindowStyle Hidden과 -NoNewWindow는
    # Windows PowerShell 5.1에서 같은 Start-Process에 함께 줄 수 없으므로, 별도 hidden child로
    # 시작해야 콘솔도 노출하지 않고 parameter-set 예외도 피한다.
    $shPath = New-DispatchScript -ToolCmd $ToolCmd -LogFile $logRel -Suffix ([guid]::NewGuid().ToString("N"))
    $startedAt = $null
    # hang·하드 상한으로 "정책상" 끊은 경우를 표시한다. taskkill은 종료를 요청만 하므로 직후
    # $proc.HasExited가 아직 $false일 수 있어, 생존 여부로 중단을 판정하면 정상 종료 경로에서
    # 중단 로그가 뜨고 이미 죽은(재활용됐을 수도 있는) PID를 한 번 더 죽이게 된다.
    $policyKilled = $false
    $proc = $null
    try {
        $startedAt = Get-Date
        $proc = Start-Process -FilePath $script:BashExe -WindowStyle Hidden -ArgumentList @($shPath) -PassThru
        $script:ActiveChildProcessId = $proc.Id; $script:ActiveChildStage = $Stage
        Write-StageState -Stage $Stage -Cycle $Cycle -State 'running' -ProcessId $proc.Id -EvidencePaths @($logRel) -Reason 'child process started' -Model $Model
        # Windows PowerShell 5.1은 Start-Process -PassThru의 Process 핸들을 미리 캐시하지 않으면
        # 종료 뒤 ExitCode가 $null로 남을 수 있다. 여기서 Handle을 한 번 읽어 캐시한다.
        $null = $proc.Handle
        Write-Log "진행 시작 [$Stage] (PID: $($proc.Id), 명령: $ToolCmd) — 실시간: Get-Content $logRel -Wait" INFO

        # 로그 무변화(hang) 감지 + 하드 상한 + 프로세스 종료 대기: 단일 루프로 전 구간 감시.
        $monitor = New-StageMonitorBaseline -Proc $proc -StartedAt $startedAt -Limits $limits
        while (-not $proc.HasExited) {
            Start-Sleep -Seconds $limits.Interval
            # 대기 중 정상 종료된 무출력 프로세스를 hang 임계 도달로 오판하지 않는다.
            # 특히 종료 시점이 임계 직전이면 이 재확인 없이 아래 noChange가 임계에 닿아
            # 이미 끝난 정상 프로세스를 'hang'으로 반환할 수 있다.
            $proc.Refresh()
            if ($proc.HasExited) { break }
            Write-StageHeartbeatState -Stage $Stage -Cycle $Cycle -ProcessId $proc.Id -LogRel $logRel -Model $Model
            $sz = if (Test-Path $logAbs) { (Get-Item $logAbs).Length } else { 0 }
            $logChanged = $sz -ne $monitor.LastSize
            if ($logChanged) { $monitor.LastLogChangedAt = Get-Date; $monitor.LastSize = $sz; $monitor.HangReported = $false }
            $noChange = [math]::Max([double]0, ((Get-Date) - $monitor.LastLogChangedAt).TotalSeconds)
            # 아래에서 $noChange를 증가율의 '분모'로 그대로 쓰므로 값 자체를 반올림하지 않는다.
            # 사람이 읽는 로그 문구에만 반올림한 별도 변수를 쓴다.
            $noChangeText = [math]::Round($noChange)

            # 자식 에이전트/도구를 포함한 트리 CPU. 무변화 구간의 '증가율'로 hang을 판정하므로,
            # 기준점(IdleStartedMetrics)은 로그가 변한 시점에만 리셋한다 — CPU 변화로도 리셋하면
            # 아래 계산이 늘 직전 한 틱만 보게 되어 판정이 무의미해진다.
            $metricsNow = Get-ProcessTreeMetrics -RootProcessId $proc.Id
            if ($logChanged) { $monitor.IdleStartedMetrics = $metricsNow }

            Advance-StageWindow -Monitor $monitor -LogSize $sz -ExtendStep $limits.ExtendStep
            Write-StageHeartbeat -Stage $Stage -StartedAt $startedAt -Monitor $monitor -LogSize $sz -CpuNow $metricsNow.Cpu -metricsNow $metricsNow

            if ($noChange -ge $hangLimit) {
                $hangDecision = Test-StageHangProgress -Stage $Stage -Monitor $monitor -metricsNow $metricsNow -noChange $noChange -noChangeText $noChangeText -Config $Config
                if ($hangDecision.Action -eq 'kill-hang') {
                    Stop-ProcessTree $proc.Id
                    $policyKilled = $true
                    Write-Log "강제 종료 [$Stage] (PID: $($proc.Id), 경과 $([math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1))초)" WARN
                    return 'hang'
                }
                if ($hangDecision.Action -eq 'complete-after-artifacts') {
                    # CFG090(CFG-BL-064): verdict·보고서가 이미 완결됐고 그 뒤 소스 변경도 없다.
                    # 프로세스 트리만 정리하고 정상 완료로 분류한다(resume 재시도 생략).
                    Stop-ProcessTree $proc.Id
                    $policyKilled = $true
                    Write-Log "✅ [$Stage] 종결 산출물 완결 확인 — 종료 지연으로 보고 프로세스 트리 정리 후 정상 완료 처리(resume 생략)" WARN
                    return 'complete-after-artifacts'
                }
                if ($hangDecision.Action -eq 'kill-git') {
                    Stop-ProcessTree $proc.Id
                    $policyKilled = $true
                    Write-Log "강제 종료 [$Stage] (PID: $($proc.Id), 경과 $([math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1))초)" WARN
                    return 'hang'
                }
            }

            $deadlineDecision = Test-StageDeadlineElapsed -Stage $Stage -Monitor $monitor -LogSize $sz -Limits $limits -logAbs $logAbs -StartedAt $startedAt -CpuNow $metricsNow.Cpu
            if ($deadlineDecision.Action -eq 'die') {
                Write-Log $deadlineDecision.Message ERROR
                Stop-ProcessTree $proc.Id
                $policyKilled = $true
                Write-Log "강제 종료 [$Stage] (PID: $($proc.Id), 경과 $([math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1))초)" ERROR
                return 'timeout'
            }
        }

        $proc.WaitForExit()
        $ExitCode.Value = $proc.ExitCode
        Write-Log "진행 완료 [$Stage] (PID: $($proc.Id), Exit Code: $($proc.ExitCode), 경과 $([math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1))초)" INFO
        # CFG077 (CFG-BL-047): 정상 종료 뒤에도 잔존할 수 있는 손자 프로세스가 post-hoc
        # verify 게이트와 경합하지 않도록, 루트 종료 시점의 자손 트리가 완전히 정리될
        # 때까지 짧은 상한 안에서 대기한다(비차단·경계 확정).
        Wait-AgentTreeDrained -RootProcessId $proc.Id -Stage $Stage
        return 'ok'
    } finally {
        if ($null -ne $startedAt) {
            $ElapsedSeconds.Value = [math]::Round(((Get-Date) - $startedAt).TotalSeconds, 1)
        }
        # Ctrl+C(파이프라인 중단)는 이 finally를 **동기적으로** 먼저 실행한다. 비동기 이벤트
        # 액션(Invoke-DispatcherCleanup)은 그 뒤에야 큐에서 돌기 때문에, 여기서 추적 변수를
        # 그냥 비우면 정리 함수가 항상 $null을 보고 아무것도 못 한다 — 모델 자식 프로세스가
        # 살아남아 다음 디스패치와 같은 저장소를 동시에 쓴다(§3.9가 막으려던 바로 그 상태).
        # 자식이 아직 살아 있다는 건 정상 종료가 아니라는 뜻이므로, 여기서 직접 끊는다.
        # 정리 함수 쪽 경로도 그대로 두어, finally가 돌지 않는 경우에도 한쪽은 반드시 걸린다
        # (양쪽 다 $script:CleanupStarted / HasExited로 중복 실행을 막는다).
        if ($proc -and -not $policyKilled -and -not $proc.HasExited) {
            if ($Stage -eq 'integration') {
                Write-Log "⚠️ 디스패처 중단 — integration PID $($proc.Id)는 커밋/푸시 단계라 자동 종료하지 않는다." WARN
            } else {
                Stop-ProcessTree $proc.Id
                Write-Log "디스패처 중단 — 자식 프로세스 트리 종료 PID $($proc.Id)" WARN
            }
        }
        Remove-Item $shPath -ErrorAction SilentlyContinue
        $script:ActiveChildProcessId = $null; $script:ActiveChildStage = $null
    }
}
