param(
    [Parameter(Mandatory=$true)][string]$TaskId,
    [string]$DriverProfile,
    [int]$HardTimeoutMinutes = 120,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
if ($TaskId -notmatch '^(?:[A-Z][A-Z0-9]*)?[0-9]{3}$') { throw ('Invalid TaskId [' + $TaskId + ']. Expected NNN or PREFIXNNN without separators.') }
$repoRoot = Split-Path -Parent $PSScriptRoot
# Deployed copies live in <repo>\scripts; the canonical source lives in
# <repo>\global\harness. Supporting the latter makes its dry-run a safe smoke check.
if (-not (Test-Path (Join-Path $repoRoot 'scripts\verify.ps1'))) { $repoRoot = Split-Path -Parent $repoRoot }
$logs = Join-Path $repoRoot '.agents\briefs\logs'
$packet = @(Get-ChildItem -Path (Join-Path $repoRoot '.agents\briefs\packets') -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue)
if ($packet.Count -ne 1) { throw "Expected exactly one active packet for $TaskId; found $($packet.Count)." }
if ($HardTimeoutMinutes -lt 1 -or $HardTimeoutMinutes -gt 120) { throw 'HardTimeoutMinutes must be between 1 and 120.' }

$HarnessIoModule = Join-Path $PSScriptRoot 'harness-io.ps1'
if (-not (Test-Path -LiteralPath $HarnessIoModule)) {
    $HarnessIoModule = Join-Path $repoRoot 'global\harness\harness-io.ps1'
}
if (-not (Test-Path -LiteralPath $HarnessIoModule)) {
    throw "Required harness I/O module not found: $HarnessIoModule"
}
. $HarnessIoModule

# CFG078: 체인 완료 판정 Reducer가 QA verdict를 검증할 때 harness-verdict.ps1의 기존
# Validate-QaVerdict(CFG066 anti-fabrication·fail-closed 로직)를 재사용한다 — verdict JSON을
# 자체 재파싱하지 않는다. 이 모듈은 로드 시 함수 정의만 하며, Validate-QaVerdict는
# -SkipWorktreeFingerprint를 주면 디스패처 컨텍스트($StageConfig/Resolve-RepoPath/Write-Log/
# Get-TreeState)에 전혀 의존하지 않으므로 이 런처에서 안전하게 호출할 수 있다.
$HarnessVerdictModule = Join-Path $PSScriptRoot 'harness-verdict.ps1'
if (-not (Test-Path -LiteralPath $HarnessVerdictModule)) {
    $HarnessVerdictModule = Join-Path $repoRoot 'global\harness\harness-verdict.ps1'
}
if (-not (Test-Path -LiteralPath $HarnessVerdictModule)) {
    throw "Required harness verdict module not found: $HarnessVerdictModule"
}
. $HarnessVerdictModule

function Write-OrchestrationEscalation {
    param([string]$ReasonCode, [string]$Summary, [string[]]$EvidencePaths, [object[]]$Attempts, [string]$DecisionNeeded)
    $path = Join-Path $logs "$TaskId-orchestration-escalation.json"
    Write-AtomicJson -Path $path -Value ([ordered]@{ schemaVersion = 1; taskId = $TaskId; driverCycleId = $driverCycleId; state = 'judgment_required'; reasonCode = $ReasonCode; summary = $Summary; evidencePaths = @($EvidencePaths); attempts = @($Attempts); decisionNeeded = $DecisionNeeded; stoppedAt = [datetime]::UtcNow.ToString('o') })
    return $path
}

function Write-StartingStageState {
    param([string]$Model = $null)
    $path = Join-Path $logs "$TaskId-stage-state.json"
    Write-HarnessStageState -Path $path -TaskId $TaskId -Stage 'unknown' -Cycle $driverCycleId -State 'starting' -ProcessId $PID -EvidencePaths @($logPath) -Reason 'hidden host launcher started' -Model $Model -Owner 'host'
}


# CFG078: 체인 완료 판정 Reducer. 세 소스 — (a) stage-state.json(프로세스 수명주기),
# (b) QA verdict(도메인 판정 — harness-verdict.ps1의 기존 Validate-QaVerdict로 검증·재사용),
# (c) orchestration-escalation.json(judgment_required 등 상위 예외) — 를 종합해 disposition을
# 반환한다. 오케스트레이터 세션 식별은 chain-summary.json의 driverCycleId(GUID)로만 하며,
# stage-state.json의 cycle(정수형 단계 사이클)은 식별자로 쓰지 않는다(Finding 2 불변 조건).
# 라우터/패킷 체크박스(Get-PacketPipelineStatus)·ledger/chain-runtime 쓰기 함수는 입력에 넣지 않는다.
function Get-ChainDispositionState {
    param(
        [Parameter(Mandatory=$true)][string]$TaskId,
        [Parameter(Mandatory=$true)][string]$DriverCycleId,
        [Parameter(Mandatory=$true)][string]$LogsDir,
        [string]$ChainSummaryPath
    )
    $result = [ordered]@{
        Disposition = 'inconclusive'
        StageState = $null
        QaVerdict = $null
        QaVerdictPresent = $false
        QaVerdictValue = $null
        QaVerdictSynthetic = $false
        QaVerdictValid = $false
        QaVerdictOverridePresent = $false
        QaVerdictOverrideValid = $false
        QaVerdictReasons = @()
        QaVerdictReadError = $null
        Escalation = $null
        ChainSummary = $null
        Reason = 'no_data'
    }
    $stageStatePath = Join-Path $LogsDir "$TaskId-stage-state.json"
    if (Test-Path -LiteralPath $stageStatePath) {
        try { $result.StageState = Get-Content -LiteralPath $stageStatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    $verdictPath = Join-Path $LogsDir "$TaskId-qa-verdict.json"
    $qaQuotaSkip = $null
    if (Get-Command Test-QaQuotaSkipEvidence -ErrorAction SilentlyContinue) {
        $qaQuotaSkip = Test-QaQuotaSkipEvidence -TaskId $TaskId -LogDir $LogsDir
    }
    if ($null -ne $qaQuotaSkip -and $qaQuotaSkip.Valid) {
        # CFG139 R5: QA 생략 두 근거가 있으면 낡은 qa-verdict.json보다 우선한다.
        $result.QaVerdictPresent = $false
        $result.QaVerdict = @{ verdict = 'skipped_quota'; reason = 'QA 생략 — 쿼터 소진' }
        $result.QaVerdictValue = 'skipped_quota'
        $result.QaVerdictValid = $true
    } else {
    $result.QaVerdictPresent = Test-Path -LiteralPath $verdictPath
    if ($result.QaVerdictPresent) {
        try {
            $verdictObj = Get-Content -LiteralPath $verdictPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $result.QaVerdict = $verdictObj
            $result.QaVerdictValue = [string]$verdictObj.verdict
            $result.QaVerdictSynthetic = [bool]$verdictObj.synthetic
            # ExpectedCycle은 verdict 자신이 기록한 QA cycle을 쓴다. stage-state.json의 cycle은
            # 오케스트레이터 세션 식별자가 아니므로(정수형 단계 사이클) 여기서도 참조하지 않는다.
            $selfCycle = 0
            if ($verdictObj.PSObject.Properties.Name -contains 'cycle') { [void][int]::TryParse([string]$verdictObj.cycle, [ref]$selfCycle) }
            $validation = Validate-QaVerdict -VerdictObj $verdictObj -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $selfCycle -SkipWorktreeFingerprint
            $result.QaVerdictValid = [bool]$validation.Valid
            if (-not $validation.Valid) { $result.QaVerdictReasons = @($validation.Reasons) }
            # CFG134(R6f): userOverride가 있는 blocked verdict는 non_success로 판정하지 않는다.
            # 감사 파일($LogsDir/$TaskId-qa-override.json)과 cycle·reason 일치까지 확인한다(R2b).
            if ($verdictObj.PSObject.Properties.Name -contains 'userOverride' -and $null -ne $verdictObj.userOverride) {
                $result.QaVerdictOverridePresent = $true
                $overrideState = Test-QaUserOverrideValid -VerdictObj $verdictObj -ExpectedTaskId $TaskId -LogsDir $LogsDir
                $result.QaVerdictOverrideValid = [bool]$overrideState.Valid
            }
        } catch {
            # 파일은 있는데 파싱·검증할 수 없으면 성공으로 넘기지 않는다(fail-closed).
            $result.QaVerdictReadError = $_.Exception.Message
        }
    }
    }
    $escalationPath = Join-Path $LogsDir "$TaskId-orchestration-escalation.json"
    if (Test-Path -LiteralPath $escalationPath) {
        try { $result.Escalation = Get-Content -LiteralPath $escalationPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { }
    }
    $chainSummaryReadError = $null
    if ($ChainSummaryPath -and (Test-Path -LiteralPath $ChainSummaryPath)) {
        try { $result.ChainSummary = Get-Content -LiteralPath $ChainSummaryPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { $chainSummaryReadError = $_.Exception.Message }
    }
    # An explicit judgment-required escalation is authoritative even when the
    # coordinator timed out before it could write a chain summary (or wrote a
    # non-completed one).  Checking it after the summary would hide exactly the
    # operator decision the escalation was created to request.
    if ($result.Escalation -and [string]$result.Escalation.state -eq 'judgment_required') {
        $result.Disposition = 'escalation_required'
        $result.Reason = "judgment_required:$($result.Escalation.reasonCode)"
        return [pscustomobject]$result
    }
    if ($null -eq $result.ChainSummary) {
        $result.Disposition = 'inconclusive'
        $result.Reason = $(if ($chainSummaryReadError) { 'chain_summary_invalid' } else { 'chain_summary_missing' })
        return [pscustomobject]$result
    }
    if ($result.ChainSummary.taskId -ne $TaskId -or $result.ChainSummary.driverCycleId -ne $DriverCycleId) {
        $result.Disposition = 'inconclusive'
        $result.Reason = 'chain_summary_identity_mismatch'
        return [pscustomobject]$result
    }
    if ([string]$result.ChainSummary.state -ne 'completed') {
        $result.Disposition = 'inconclusive'
        $result.Reason = "chain_summary_$($result.ChainSummary.state)"
        # CFG141: 실패 요약이 있으면 최종 escalation은 로그보다 요약 사유를 우선한다.
        $lastStage = @($result.ChainSummary.stages)[-1]
        if ($result.ChainSummary.state -eq 'failed' -and $lastStage -and
            [string]$lastStage.failureReason -match '^로그인 만료 — 다시 로그인 필요') {
            $result.Reason = 'authentication'
        }
        return [pscustomobject]$result
    }
    $qaBlockedOverridden = $false
    if ($result.QaVerdictPresent) {
        if ($result.QaVerdictReadError) {
            $result.Disposition = 'non_success'
            $result.Reason = 'qa_verdict_unreadable'
            return [pscustomobject]$result
        }
        if ($result.QaVerdictSynthetic -and $result.QaVerdictValue -eq 'pass') {
            $result.Disposition = 'non_success'
            $result.Reason = 'qa_verdict_synthetic_pass'
            return [pscustomobject]$result
        }
        if (-not $result.QaVerdictValid) {
            $result.Disposition = 'non_success'
            $result.Reason = 'qa_verdict_invalid'
            return [pscustomobject]$result
        }
        if ($result.QaVerdictValue -ne 'pass') {
            # CFG134(R6f): 사용자 결정으로 해제된(userOverride 유효, 비합성) blocked는 non_success가 아니다.
            # 단, StageState 검사를 건너뛰지 않고 아래로 통과시켜 ⑤ 실패 등 stage_state 이상을 놓치지 않는다.
            if ($result.QaVerdictOverridePresent -and $result.QaVerdictOverrideValid -and $result.QaVerdictValue -eq 'blocked' -and -not $result.QaVerdictSynthetic) {
                $qaBlockedOverridden = $true
            } else {
                $result.Disposition = 'non_success'
                $result.Reason = "qa_verdict_$($result.QaVerdictValue)"
                return [pscustomobject]$result
            }
        }
    }
    if ($null -ne $result.StageState -and [string]$result.StageState.state -ne 'completed') {
        $result.Disposition = 'non_success'
        $result.Reason = "stage_state_$($result.StageState.state)"
        return [pscustomobject]$result
    }
    $result.Disposition = 'success'
    $result.Reason = if ($qaBlockedOverridden) { 'qa_verdict_blocked_user_override' } else { 'all_sources_agree' }
    return [pscustomobject]$result
}

function Get-DriverFailureReason {
    param([string]$LogPath)
    $disposition = Get-ChainDispositionState -TaskId $TaskId -DriverCycleId $driverCycleId -LogsDir $logs -ChainSummaryPath (Join-Path $logs "$TaskId-chain-summary.json")
    if ($disposition.Disposition -eq 'escalation_required') { return 'judgment_required' }
    if ($disposition.Disposition -eq 'non_success') {
        if ($disposition.QaVerdictReadError) { return 'qa_verdict_unreadable' }
        if ($disposition.QaVerdictSynthetic -and $disposition.QaVerdictValue -eq 'pass') { return 'qa_synthetic_pass' }
        $isValidBlockedOverride = ($disposition.QaVerdictOverridePresent -and $disposition.QaVerdictOverrideValid -and $disposition.QaVerdictValue -eq 'blocked' -and -not $disposition.QaVerdictSynthetic)
        if ($disposition.QaVerdictValue -and $disposition.QaVerdictValue -ne 'pass' -and -not $isValidBlockedOverride) { return "qa_$($disposition.QaVerdictValue)" }
        if ($disposition.QaVerdictPresent -and -not $disposition.QaVerdictValid) { return 'qa_verdict_invalid' }
        if ($disposition.Reason -like 'stage_state_*') { return $disposition.Reason }
    }
    $approvalSummary = Join-Path $logs "$TaskId-chain-summary.json"
    if (Test-Path -LiteralPath $approvalSummary) {
        try {
            $chain = Get-Content -LiteralPath $approvalSummary -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($chain.state -eq 'approval_required') { return 'approval_required' }
        } catch { }
    }
    if (-not (Test-Path $LogPath)) { return 'driver_failed' }
    $text = Get-Content -LiteralPath $LogPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if ($text -match 'authentication|unauthorized|login required|로그인 만료|다시 로그인 필요') { return 'authentication' }
    if ($text -match 'quota|rate limit|insufficient balance|payment required') { return 'quota' }
    if ($text -match 'unavailable|model not found|provider.*error|connection refused') { return 'provider_unavailable' }
    return 'driver_failed'
}

function Get-PendingApprovalEvidence {
    $pending = @()
    foreach ($path in @(Get-ChildItem -LiteralPath $logs -Filter "$TaskId-*-cycle*-approval.json" -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })) {
        try {
            $record = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($record.taskId -eq $TaskId -and $record.status -eq 'pending' -and $record.approval_required) { $pending += $path }
        } catch { }
    }
    return @($pending)
}

function Stop-DriverProcessTree {
    param([int]$ProcessId)
    & taskkill.exe /PID $ProcessId /T /F 2>$null | Out-Null
    if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) { Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue }
}

function Test-CompletedChainSummary {
    param([string]$Path)
    $disposition = Get-ChainDispositionState -TaskId $TaskId -DriverCycleId $driverCycleId -LogsDir $logs -ChainSummaryPath $Path
    return @{ Valid = ($disposition.Disposition -eq 'success'); Reason = $(if ($disposition.Disposition -eq 'success') { $null } else { $disposition.Reason }) }
}

function Get-PacketSectionText {
    param([string]$Path, [string]$Heading)
    $text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $match = [regex]::Match($text, '(?ms)^##\s+' + [regex]::Escape($Heading) + '\s*$\r?\n(.*?)(?=^##\s+|\z)')
    if ($match.Success) { return $match.Groups[1].Value }
    return ''
}

function Get-DeclaredPublishScope {
    param([string]$PacketPath)
    $section = Get-PacketSectionText -Path $PacketPath -Heading 'Declared Scope'
    if ([string]::IsNullOrWhiteSpace($section)) { return @() }
    return @($section -split "`r?`n" | ForEach-Object {
        $match = [regex]::Match($_, '^\s*-\s+`([^`]+)`\s*$')
        if ($match.Success) { $match.Groups[1].Value.Trim().Replace('\', '/') }
    } | Where-Object { $_ })
}

function Build-CoordinatorContext {
    param([string]$PacketPath, [string]$TaskId, [string]$LogsDir)

    # Get git status (naturally small — current working-tree delta only)
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $gitStatus = & git -C $repoRoot status --short 2>$null | Out-String
        $gitDiffStat = & git -C $repoRoot diff --stat 2>$null | Out-String
    } finally {
        $ErrorActionPreference = $prevEAP
    }

    # Extract declared scope
    $declaredScope = Get-DeclaredPublishScope -PacketPath $PacketPath

    # The coordinator agent has its own file-read tools and the prompt template
    # already tells it to open chain-summary/orchestration-log/qa-verdict itself
    # (fixed paths under LogsDir, keyed by TaskId). Inlining their full content
    # here — plus the entire packet file and 100 log lines — used to balloon this
    # context to tens of KB per dispatch (CFG029's own "context waste" finding),
    # and pushed the rendered prompt past Windows' ~32K CreateProcess command-line
    # limit when passed to `agy --print`, causing agy.exe invocation to fail
    # silently. Pass pointers only; the agent reads what it needs on demand.
    $context = [ordered]@{
        taskId = $TaskId
        packetPath = $PacketPath
        declaredScope = $declaredScope
        logsDir = $LogsDir
        gitStatus = $gitStatus
        gitDiffStat = $gitDiffStat
        repoRoot = $repoRoot
    }

    # Explicit -InputObject (not piped) avoids ConvertTo-Json enumerating the
    # OrderedDictionary as a pipeline sequence; Depth 3 is ample headroom for
    # this flat object and bounds worst-case serialization cost. Observed
    # once in practice: piped + Depth 10 let a live orchestrate-packet.ps1
    # run for CFG029 balloon to 8.6GB RSS and spin one core for 20+ minutes
    # inside this call, with an isolated repro on identical input completing
    # in milliseconds — state-dependent, not reproduced on demand.
    return ConvertTo-Json -InputObject $context -Depth 3 -Compress
}

function Build-CoordinatorPrompt {
    param([string]$TemplatePath, [string]$ContextJson, [string]$TaskId, [string]$RepoRoot)

    $template = Get-Content -LiteralPath $TemplatePath -Raw -Encoding UTF8

    # Replace placeholders
    $prompt = $template -replace '\{\{CONTEXT\}\}', $ContextJson
    $prompt = $prompt -replace '\{\{TASK_ID\}\}', $TaskId
    $prompt = $prompt -replace '\{\{REPO_ROOT\}\}', $RepoRoot

    return $prompt
}

# Load model profile config for orchestration profile resolution
$ProfileModule = Join-Path $repoRoot 'global\harness\model-profile.ps1'
$ProfileConfigPath = Join-Path $repoRoot 'global\harness\model-profiles.json'
. $ProfileModule

# CFG046 QA-003: 어댑터별 실행 전제를 검증한다. 없으면 사유와 함께 즉시 실패한다 — "조용한
# 승인 대기"는 이 패킷이 없애려는 대상이다. antigravity는 프로젝트 매핑(Resolve-AntigravityProjectId)
# 을 여기서 확인해 $script:CoordinatorProjectId에 캐시한다.
function Assert-CoordinatorReady {
    param([ValidateSet('claude','codex','opencode','gemini','antigravity')][string]$Adapter, [string]$ProfileName, [string]$RepositoryRoot)
    switch ($Adapter) {
        'antigravity' {
            if (-not (Get-Command 'agy' -ErrorAction SilentlyContinue)) { throw "Coordinator preflight failed: agy CLI not found on PATH (driver profile '$ProfileName', adapter 'antigravity'). Install agy or add its bin directory to PATH." }
            $script:CoordinatorProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepositoryRoot
        }
        'claude' {
            if (-not (Get-Command 'claude' -ErrorAction SilentlyContinue)) { throw "Coordinator preflight failed: claude CLI not found on PATH (driver profile '$ProfileName', adapter 'claude'). Install the Claude Code CLI or add it to PATH." }
        }
        'codex' {
            if (-not (Get-Command 'codex' -ErrorAction SilentlyContinue)) { throw "Coordinator preflight failed: codex CLI not found on PATH (driver profile '$ProfileName', adapter 'codex'). Install the Codex CLI or add it to PATH." }
        }
        'opencode' {
            if (-not (Get-Command 'opencode' -ErrorAction SilentlyContinue)) { throw "Coordinator preflight failed: opencode CLI not found on PATH (driver profile '$ProfileName', adapter 'opencode'). Install the opencode CLI or add it to PATH." }
        }
        'gemini' {
            if (-not (Get-Command 'gemini' -ErrorAction SilentlyContinue)) { throw "Coordinator preflight failed: gemini CLI not found on PATH (driver profile '$ProfileName', adapter 'gemini')." }
        }
    }
}

# CFG046 QA-002/R11/R14 / CFG054: 오케스트레이션 실행 커맨드를 argv 단위로 만든다(단일 근원).
# 플래그 테이블의 정본은 model-profile.ps1 의 Get-AdapterInvocationArgv 이며, 이 함수는 이를 그대로 반환한다.
# '<PROMPT>'는 러너가 프롬프트 텍스트로 치환하는 센티널이다(A2#2 — 프롬프트는 반드시 단일 인자).
function ConvertTo-CoordinatorArgv {
    param([ValidateSet('claude','codex','opencode','gemini','antigravity')][string]$Adapter, [string]$Model, [string]$ReportFile, [string]$ProjectId, [string]$PrintTimeout = '25m')
    return Get-AdapterInvocationArgv -Adapter $Adapter -Model $Model -ReportFile $ReportFile -ProjectId $ProjectId -PrintTimeout $PrintTimeout
}

function Get-CoordinatorExecutable {
    param([ValidateSet('claude','codex','opencode','gemini','antigravity')][string]$Adapter)
    return Get-AdapterExecutable -Adapter $Adapter
}

$existingEscalation = Join-Path $logs "$TaskId-orchestration-escalation.json"
if (Test-Path $existingEscalation) { throw "Existing escalation blocks automatic restart: $existingEscalation" }
$driverCycleId = [guid]::NewGuid().ToString('N')
$summaryPath = Join-Path $logs "$TaskId-chain-summary.json"
if (-not $DryRun -and (Test-Path -LiteralPath $summaryPath)) { Remove-Item -LiteralPath $summaryPath -Force }
$logPath = Join-Path $logs "$TaskId-orchestration.log"
$attempts = @()

# Coordinator: 오케스트레이션 프로필(roles.orchestration 또는 -DriverProfile)의 adapter가
# 파이프라인을 직접 모니터링하고 제어합니다. orchestrate-packet.ps1은 컨텍스트를 구성하고
# 그 CLI를 호출한 후 결과를 해석합니다. coordinator 에이전트가 부르는 드라이버는
# dispatch-with-hang-detect.ps1이며, 어댑터별 커맨드는 ConvertTo-CoordinatorArgv가 argv 단위로
# 만들고(플래그 순서는 model-profile.ps1 Build-AntigravityCommand의 단일 문자열 빌더와 동일),
# 어댑터별 실행 전제는 Assert-CoordinatorReady가 사유와 함께 fail-fast로 검증한다(QA-002/QA-003).

Write-Host "driver task=$TaskId driverCycleId=$driverCycleId deadline=${HardTimeoutMinutes}m"

$script:ProfileConfig = Read-ModelProfileConfig -CentralPath $ProfileConfigPath -LocalPath (Join-Path $repoRoot 'model-profiles.local.json')

# Resolve the orchestration profile — explicit -DriverProfile wins, else roles.orchestration.
$orchProfile = $null
$orchProfileName = ''
if ($DriverProfile) {
    $orchProfile = $script:ProfileConfig.profiles.$DriverProfile
    if ($null -eq $orchProfile) { throw "Unknown driver profile: $DriverProfile" }
    $orchProfileName = $DriverProfile
} elseif ($script:ProfileConfig.roles.orchestration -and $script:ProfileConfig.profiles.($script:ProfileConfig.roles.orchestration)) {
    $orchProfile = $script:ProfileConfig.profiles.($script:ProfileConfig.roles.orchestration)
    $orchProfileName = [string]$script:ProfileConfig.roles.orchestration
} else {
    throw 'No orchestration profile configured (roles.orchestration) and no -DriverProfile supplied.'
}
$orchAdapter = [string]$orchProfile.adapter
$orchModel = [string]$orchProfile.model

Write-Host "$orchAdapter-coordinator task=$TaskId driverCycleId=$driverCycleId deadline=${HardTimeoutMinutes}m profile=$orchProfileName"

if ($DryRun) {
    # QA-002/R5: DryRun은 실제 실행에 쓰는 argv(ConvertTo-CoordinatorArgv)를 그대로 보여준다.
    # R11/R14: antigravity는 항상 --project·--dangerously-skip-permissions·--print를 가진다.
    $dryArgv = ConvertTo-CoordinatorArgv -Adapter $orchAdapter -Model $orchModel -ReportFile '<report>.md' -ProjectId '<project-id>' -PrintTimeout "${HardTimeoutMinutes}m"
    Write-Host "[DryRun] direct-dispatch task=$TaskId $orchAdapter coordinator execution omitted"
    Write-Host "[DryRun] Would build context from packet: $($packet[0].FullName)"
    Write-Host "[DryRun] Would render prompt from template: gy-orchestrator-prompt.md"
    Write-Host "[DryRun] Would invoke: $(Get-CoordinatorExecutable -Adapter $orchAdapter) $(($dryArgv -join ' ') -replace '<PROMPT>', "'<prompt>'")"
    exit 0
}

# Build coordinator context
$contextJson = Build-CoordinatorContext -PacketPath $packet[0].FullName -TaskId $TaskId -LogsDir $logs

# Render prompt from template
$templatePath = Join-Path $PSScriptRoot 'gy-orchestrator-prompt.md'
if (-not (Test-Path $templatePath)) { throw "Coordinator prompt template not found: $templatePath" }
$prompt = Build-CoordinatorPrompt -TemplatePath $templatePath -ContextJson $contextJson -TaskId $TaskId -RepoRoot $repoRoot

# QA-003: 어댑터별 실행 전제를 fail-fast로 검증한다. antigravity는 프로젝트 매핑을 여기서
# 확인한다(부재 시 'No Antigravity project maps repository ...' throw). 다른 어댑터도 조용히
# 매달리지 않고 CLI 부재 사유로 즉시 실패한다.
Assert-CoordinatorReady -Adapter $orchAdapter -ProfileName $orchProfileName -RepositoryRoot $repoRoot

# QA-002: 어댑터별 argv를 만든다. '<PROMPT>'는 러너가 프롬프트로 치환하는 센티널이고, codex는
# 결과 리포팅 파일 경로를 별도로 받는다.
$coordinatorReportFile = Join-Path $logs "$TaskId-orchestration-report.md"
$coordinatorArgv = ConvertTo-CoordinatorArgv -Adapter $orchAdapter -Model $orchModel -ProjectId $script:CoordinatorProjectId -ReportFile $coordinatorReportFile -PrintTimeout "${HardTimeoutMinutes}m"
$coordinatorArgvLiteral = ($coordinatorArgv | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ', '
$coordinatorExecutable = Get-CoordinatorExecutable -Adapter $orchAdapter

Write-StartingStageState -Model $orchModel


$runner = Join-Path ([IO.Path]::GetTempPath()) ("orchestrate-$driverCycleId.ps1")
$promptFile = Join-Path ([IO.Path]::GetTempPath()) ("orchestrate-$driverCycleId-prompt.txt")
try {
    # The coordinator prompt is NEVER handed to PowerShell's own `&` native-command
    # invocation. PowerShell 5.1's argument-to-command-line marshalling
    # corrupts a long string once it contains many embedded double-quote
    # characters (the JSON coordinator context is full of "key":"value"
    # pairs) — reproduced live twice: once with the prompt embedded as
    # source text, once passed as a runtime variable to the CLI via `&`;
    # both fragmented into 62 argv entries, one of them literally "M" (from
    # a git-status " M " marker), which agy rejected as "unexpected
    # argument \"M\"" (CFG-BL-031). `ProcessStartInfo.ArgumentList` (which
    # does its own correct per-element escaping) is unavailable on this
    # .NET Framework build, so the runner instead escapes every argument
    # itself using the documented CommandLineToArgvW quoting algorithm and
    # invokes agy via System.Diagnostics.Process with a pre-escaped
    # .Arguments string, bypassing PowerShell's marshalling entirely.
    # Verified via a harmless echo-args stand-in before wiring this in:
    # a 2052-char, 104-quote synthetic prompt (with an embedded " M "
    # marker) arrived as exactly one argv token, unfragmented. Bare
    # `--print` with no value is separately invalid: agy 1.1.18 hardened
    # --print to require an explicit value ("a valueless prompt flag
    # swallowing the next flag as its prompt ... is now an error").
    [IO.File]::WriteAllText($promptFile, $prompt, (New-Object Text.UTF8Encoding($true)))
    $runnerText = @"
`$env:ORCHESTRATION_DRIVER_CYCLE_ID = '$driverCycleId'
`$env:CLAUDE_CODE_ENTRYPOINT = `$null  # BH-BL-134: New-DispatchScript와 같은 이유
Set-Location -LiteralPath '$($repoRoot.Replace("'", "''"))'
`$promptText = [IO.File]::ReadAllText('$($promptFile.Replace("'", "''"))', [Text.Encoding]::UTF8)
function ConvertTo-EscapedArgument {
    param([string]`$Arg)
    if (`$Arg.Length -gt 0 -and `$Arg -notmatch '[\s"]') { return `$Arg }
    `$sb = New-Object Text.StringBuilder
    [void]`$sb.Append('"')
    `$len = `$Arg.Length
    `$i = 0
    while (`$true) {
        `$backslashes = 0
        while (`$i -lt `$len -and `$Arg[`$i] -eq '\') { `$backslashes++; `$i++ }
        if (`$i -eq `$len) {
            [void]`$sb.Append('\', (`$backslashes * 2))
            break
        } elseif (`$Arg[`$i] -eq '"') {
            [void]`$sb.Append('\', (`$backslashes * 2 + 1))
            [void]`$sb.Append('"')
            `$i++
        } else {
            [void]`$sb.Append('\', `$backslashes)
            [void]`$sb.Append(`$Arg[`$i])
            `$i++
        }
    }
    [void]`$sb.Append('"')
    return `$sb.ToString()
}
`$argTokens = @($coordinatorArgvLiteral)
`$resolvedTokens = foreach (`$t in `$argTokens) { if (`$t -eq '<PROMPT>') { `$promptText } else { `$t } }
`$commandLine = (`$resolvedTokens | ForEach-Object { ConvertTo-EscapedArgument `$_ }) -join ' '
`$psi = New-Object System.Diagnostics.ProcessStartInfo
`$psi.FileName = '$coordinatorExecutable'
`$psi.Arguments = `$commandLine
`$psi.UseShellExecute = `$false
`$proc = [System.Diagnostics.Process]::Start(`$psi)
`$proc.WaitForExit()
exit `$proc.ExitCode
"@
    [IO.File]::WriteAllText($runner, $runnerText, (New-Object Text.UTF8Encoding($true)))

    $process = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $runner) -PassThru -RedirectStandardOutput $logPath -RedirectStandardError "$logPath.err"
    $null = $process.Handle

    if (-not $process.WaitForExit($HardTimeoutMinutes * 60 * 1000)) {
        Stop-DriverProcessTree -ProcessId $process.Id
        $path = Write-OrchestrationEscalation -ReasonCode 'chain_timeout' -Summary "The $orchAdapter coordinator exceeded its ${HardTimeoutMinutes}m deadline." -EvidencePaths @($logPath) -Attempts $attempts -DecisionNeeded 'Inspect the orchestration log and chain summary before an explicit fresh restart.'
        Write-Host "Escalation: $path"; exit 1
    }

    $attempts += @{ mode = "$orchAdapter-coordinator"; exitCode = $process.ExitCode }
    $summaryCheck = Test-CompletedChainSummary -Path $summaryPath
    $pendingState = $null
    if (Test-Path -LiteralPath $summaryPath) {
        try { $pendingState = [string](Get-Content -LiteralPath $summaryPath -Raw -Encoding UTF8 | ConvertFrom-Json).state } catch { $pendingState = $null }
    }
    if ($pendingState -eq 'final_pending') {
        # CFG139 P6/R4: 최종 대기는 재시도 대상이 아니며 에스컬레이션 파일을 만들지 않는다.
        Write-Host "FinalPending: $summaryPath"
        exit 1
    }

    if ($process.ExitCode -eq 0 -and $summaryCheck.Valid) {
        Write-Host "Completed: $summaryPath"
        exit 0
    }

    $reason = Get-DriverFailureReason -LogPath $logPath
    $approvalEvidence = if ($reason -eq 'approval_required') { @(Get-PendingApprovalEvidence) } else { @() }
    $decisionNeeded = if ($reason -eq 'approval_required') { 'Inspect the exact target, arrange approval outside the headless process, then start one explicit fresh direct stage dispatch (new cycle).' } else { 'Inspect the chain summary and evidence before an explicit fresh restart.' }
    $path = Write-OrchestrationEscalation -ReasonCode $(if ($summaryCheck.Valid) { $reason } else { $summaryCheck.Reason }) -Summary "$orchAdapter coordinator exited $($process.ExitCode)." -EvidencePaths @(@($summaryPath, $logPath) + @($approvalEvidence)) -Attempts $attempts -DecisionNeeded $decisionNeeded
    Write-Host "Escalation: $path"; exit 1
} finally { if (Test-Path $runner) { Remove-Item $runner -Force }; if (Test-Path $promptFile) { Remove-Item $promptFile -Force } }
