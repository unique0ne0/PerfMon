# Harness contracts module — packet and TaskId pure contract functions.
# This module is self-contained and exposes pure contract functions only.

function Get-NormalizedTaskId {
    param([string]$TaskId)
    if ($null -eq $TaskId) { return '' }
    return ($TaskId -replace '[^A-Za-z0-9]', '').ToUpperInvariant()
}

# CFG096: 어댑터(실행 CLI)→소속 팀 매핑의 단일 정본. 대시보드(task-status.ps1)와 라우터 다음
# 단계 라벨(harness-ledger.ps1)이 같은 표를 공유한다 — UI 스크립트가 하네스 백엔드 함수를
# 참조하는 의존성 역전을 없애고, 매핑 중복 드리프트를 막는다.
# antigravity(agy)는 개발2팀(Gemini)의 실행 레이어다(WorldSaju WS001 실측: gemini-3.8-flash).
function Get-AdapterTeamMap {
    return @{
        opencode    = '개발1팀'
        codex       = 'QA팀'
        claude      = '기획팀'
        gemini      = '개발2팀'
        antigravity = '개발2팀'
    }
}

function Get-TeamByAdapter {
    param([string]$Adapter)
    if ([string]::IsNullOrWhiteSpace($Adapter)) { return $null }
    $map = Get-AdapterTeamMap
    $key = $Adapter.Trim().ToLowerInvariant()
    if ($map.ContainsKey($key)) { return $map[$key] }
    return $null
}

function Get-PlanningChallengeReviewStatus {
    param([string]$PacketPath)
    $result = [ordered]@{
        Present = $false
        Legacy = $true
        Decision = $null
        Ready = $true
        Reason = $null
    }
    if (-not $PacketPath -or -not (Test-Path -LiteralPath $PacketPath)) { return [pscustomobject]$result }

    $text = Get-Content -LiteralPath $PacketPath -Raw -Encoding UTF8
    $section = [regex]::Match($text, '(?ms)^##\s+Planning Challenge Review\s*$\r?\n(.*?)(?=^##\s+|\z)')
    if (-not $section.Success) { return [pscustomobject]$result }

    $result.Present = $true
    $result.Legacy = $false
    $decision = [regex]::Match($section.Groups[1].Value, '(?im)^-\s*Decision\s*:\s*`?([^`\r\n]+?)`?\s*$')
    if (-not $decision.Success) {
        $result.Ready = $false
        $result.Reason = 'planning_challenge_decision_missing'
        return [pscustomobject]$result
    }

    $result.Decision = $decision.Groups[1].Value.Trim().ToLowerInvariant()
    if ($result.Decision -eq 'not-required' -or $result.Decision -eq 'completed') { return [pscustomobject]$result }
    $result.Ready = $false
    $result.Reason = if ($result.Decision -eq 'requested') { 'planning_challenge_pending' } else { 'planning_challenge_decision_invalid' }
    return [pscustomobject]$result
}

function Get-PacketPipelineStatus {
    param([string]$PacketPath)
    $result = @{ Items = @(); FirstUnchecked = $null; HasPipelineStatus = $false }
    if (-not $PacketPath -or -not (Test-Path -LiteralPath $PacketPath)) { return $result }
    $inSection = $false
    foreach ($line in Get-Content -LiteralPath $PacketPath -Encoding UTF8) {
        if ($line -match '^##\s+Pipeline Status\s*$') { $inSection = $true; $result.HasPipelineStatus = $true; continue }
        if ($inSection -and $line -match '^##\s+') { break }
        if (-not $inSection -or $line -notmatch '^\s*-\s*\[([ xX])\]') { continue }
        $stageMatch = [regex]::Match($line, '[①②③④⑤]')
        if (-not $stageMatch.Success) { continue }
        $checked = $Matches[1] -match '[xX]'
        $item = @{ Index = '①②③④⑤'.IndexOf($stageMatch.Value) + 1; Label = $line.Trim(); Checked = $checked }
        $result.Items += $item
        if ($null -eq $result.FirstUnchecked -and -not $item.Checked) { $result.FirstUnchecked = $item }
    }
    return $result
}

# CFG141(R2): 단계 원장 한도·차단 마커 판정을 읽기 전용 순수 함수로 둔다. 디스패처의
# Test-StageDispatchAllowed와 큐 사전 검사가 함께 쓴다 — 큐는 파일을 쓰거나 지우지 않는다.
function Get-StageLedgerLimitStatus {
    param([string]$LogDirPath, [string]$TaskId, [string]$Stage)
    $result = [ordered]@{
        Blocked = $false
        Kind = $null
        Reason = $null
        MarkerReason = $null
        Signature = $null
        Count = 0
        Max = 0
    }
    if ([string]::IsNullOrWhiteSpace($LogDirPath) -or [string]::IsNullOrWhiteSpace($TaskId) -or [string]::IsNullOrWhiteSpace($Stage)) { return [pscustomobject]$result }
    $markerPath = Join-Path $LogDirPath ".dispatch-blocked-$TaskId-$Stage"
    if (Test-Path -LiteralPath $markerPath) {
        $markerText = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        $result.Blocked = $true
        $result.Kind = 'blocked-marker'
        $result.Reason = "차단 마커 존재 ($markerText)"
        return [pscustomobject]$result
    }
    $ledgerPath = Join-Path $LogDirPath "$TaskId-$Stage-ledger.json"
    if (-not (Test-Path -LiteralPath $ledgerPath)) { return [pscustomobject]$result }
    try {
        $ledger = Get-Content -LiteralPath $ledgerPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return [pscustomobject]$result
    }
    if ($null -eq $ledger -or $null -eq $ledger.attempts) { return [pscustomobject]$result }
    foreach ($prop in @($ledger.attempts.psobject.Properties)) {
        $sig = $prop.Name
        $entry = $prop.Value
        $fClass = [string]$entry.failureClass
        $cnt = [int]$entry.count
        $max = if ($fClass -eq 'deterministic') { 1 } else { 3 }
        if ($cnt -ge $max) {
            $result.Blocked = $true
            $result.Kind = 'ledger-limit'
            $result.Signature = $sig
            $result.Count = $cnt
            $result.Max = $max
            $result.MarkerReason = "시도 한도 도달 (${sig}: ${cnt}회 / 상한 ${max}회)"
            $result.Reason = "원장 시도 한도 도달 (${sig}: ${cnt} / ${max})"
            return [pscustomobject]$result
        }
    }
    return [pscustomobject]$result
}

# CFG141(P7/R7): 한도·차단 마커로 막혔을 때 안내할 초기화 명령. 마커 본문이 아니라 반환 사유·
# 큐 검사 출력에만 붙인다(마커 본문에 넣으면 대시보드·로그에 중복 출력된다).
function Get-StageLedgerResetCommand {
    param([string]$TaskId, [string]$Stage)
    return "powershell -File scripts\dispatch-with-hang-detect.ps1 -TaskId $TaskId -Stage $Stage -ResetStageLedger -ResetReason `"...`""
}

# CFG141(R3): -Chain과 큐가 같은 규칙으로 시작 단계를 구한다 — 패킷 Pipeline Status의 첫 미완료
# 단계(②③→impl, ④→qa, ⑤→integration)를 기준으로, 그보다 앞선 단계에 해소되지 않은 실패 마커
# (.dispatch-failed-<TaskId>-<stage>)가 있으면 가장 앞선 단계로 되감는다. 판정 불가면 $null.
function Resolve-PipelineStartStage {
    param([object]$PipelineStatus, [string]$LogDirPath, [string]$TaskId)
    $allStages = @('impl', 'qa', 'integration')
    $effectiveStage = $null
    if ($null -ne $PipelineStatus -and $PipelineStatus.HasPipelineStatus -and $null -ne $PipelineStatus.FirstUnchecked) {
        switch ([int]$PipelineStatus.FirstUnchecked.Index) {
            { $_ -in @(2, 3) } { $effectiveStage = 'impl' }
            4 { $effectiveStage = 'qa' }
            5 { $effectiveStage = 'integration' }
        }
    }
    $effectiveIndex = if ($null -ne $effectiveStage) { [array]::IndexOf($allStages, $effectiveStage) } else { -1 }
    if (-not [string]::IsNullOrWhiteSpace($LogDirPath) -and -not [string]::IsNullOrWhiteSpace($TaskId)) {
        for ($i = 0; $i -lt $allStages.Count; $i++) {
            if ($effectiveIndex -ge 0 -and $i -ge $effectiveIndex) { break }
            $markerPath = Join-Path $LogDirPath ".dispatch-failed-$TaskId-$($allStages[$i])"
            if (Test-Path -LiteralPath $markerPath) { return $allStages[$i] }
        }
    }
    return $effectiveStage
}

# CFG136(R3): 패킷의 `## Access Readiness` 섹션에서 ⑤ Integration push 허용 정책을 판정한다.
#  - `- Auto Push: false`(또는 true)가 명시되면 그 값이 최우선이다.
#  - 명시 필드가 없을 때만 같은 섹션의 `Approval Required:` 줄이 비어있지 않은 "없음|none|n/a|불필요"
#    가 아니면서 push/푸시를 포함하면 `Auto Push: false`로 간주한다(하위 호환 — CS084 형태).
#  - 그 외에는 기본값 true(기본 자동 push).
function Get-PacketAutoPushPolicy {
    param([string]$PacketPath)
    $result = [ordered]@{
        AutoPush = $true
        Source = 'default'
        Explicit = $false
        ApprovalRequiresPush = $false
        Reason = $null
    }
    if ([string]::IsNullOrWhiteSpace($PacketPath) -or -not (Test-Path -LiteralPath $PacketPath)) { return [pscustomobject]$result }
    $text = Get-Content -LiteralPath $PacketPath -Raw -Encoding UTF8
    $sectionMatch = [regex]::Match($text, '(?ms)^##\s+Access Readiness\s*$\r?\n(.*?)(?=^##\s+|\z)')
    if (-not $sectionMatch.Success) { return [pscustomobject]$result }
    $sectionText = $sectionMatch.Groups[1].Value

    $autoMatch = [regex]::Match($sectionText, '(?im)^-\s*Auto\s+Push\s*:\s*`?([^`\r\n]+?)`?\s*$')
    if ($autoMatch.Success) {
        $value = $autoMatch.Groups[1].Value.Trim().Trim('`').ToLowerInvariant()
        if ($value -eq 'false' -or $value -eq 'true') {
            $result.Explicit = $true
            $result.Source = 'field'
            $result.AutoPush = ($value -eq 'true')
            $result.Reason = "Auto Push: $value"
            return [pscustomobject]$result
        }
    }

    $approvalMatch = [regex]::Match($sectionText, '(?im)^-\s*Approval\s+Required\s*:\s*(.+?)\s*$')
    if ($approvalMatch.Success) {
        $approvalText = $approvalMatch.Groups[1].Value.Trim().Trim('`')
        $isNoApproval = $approvalText -match '^(?:없음|none|n/a|불필요)(?:\s|$|\(|（|:|：|,|-|—|/|\.)'
        if (-not $isNoApproval -and $approvalText -match '(?i)push|푸시') {
            $result.AutoPush = $false
            $result.Source = 'approval-required'
            $result.ApprovalRequiresPush = $true
            $result.Reason = $approvalText
            return [pscustomobject]$result
        }
    }

    return [pscustomobject]$result
}

function Get-IntegrationPushProhibitionInstruction {
    return '커밋까지만 수행하고 원격 push 금지 — 현재 저장소뿐 아니라 패킷이 다루는 외부/공개 저장소 및 sync-configs.ps1 -PushTargets도 금지, 완료 정리 (7) 원격 push 생략 후 verdict=''pass'' 기록'
}

# CFG139 P5/R6: 패킷 `## Access Readiness`의 `- 민감 변경: 예|아니오`를 읽는다.
function Get-PacketSensitiveChangePolicy {
    param([string]$PacketPath)
    $result = [ordered]@{ Sensitive = 'unknown'; Value = $null; Present = $false }
    if ([string]::IsNullOrWhiteSpace($PacketPath) -or -not (Test-Path -LiteralPath $PacketPath)) { return [pscustomobject]$result }
    $text = Get-Content -LiteralPath $PacketPath -Raw -Encoding UTF8
    $sectionMatch = [regex]::Match($text, '(?ms)^##\s+Access Readiness\s*$\r?\n(.*?)(?=^##\s+|\z)')
    if (-not $sectionMatch.Success) { return [pscustomobject]$result }
    $sectionText = $sectionMatch.Groups[1].Value
    $fields = [regex]::Matches($sectionText, '(?m)^-[ \t]*민감[ \t]*변경[ \t]*:[ \t]*([^\r\n]*)')
    if ($fields.Count -ne 1) { return [pscustomobject]$result }
    $match = $fields[0]
    $value = $match.Groups[1].Value.Trim().Trim('`')
    $result.Present = $true
    $result.Value = $value
    if ($value -eq '아니오') { $result.Sensitive = 'no' }
    elseif ($value -eq '예' -or $value -eq 'yes' -or $value -eq 'true') { $result.Sensitive = 'yes' }
    else { $result.Sensitive = 'unknown' }
    return [pscustomobject]$result
}

# CFG139 P5/R6: QA가 생략됐고 민감 변경이 '아니오'가 아니면(누락 포함) push를 금지한다.
function Test-QuotaSkipSensitivePushRestriction {
    param([string]$PacketPath, [bool]$QaSkipped)
    if (-not $QaSkipped) { return $false }
    $policy = Get-PacketSensitiveChangePolicy -PacketPath $PacketPath
    return ($policy.Sensitive -ne 'no')
}

function Get-SensitiveChangePushProhibitionInstruction {
    return 'QA 생략 — 쿼터 소진 및 민감 변경: 커밋까지만 수행하고 원격 push 전에 사용자 확인을 받는다 — 원격 push 금지, 완료 보고에 QA 생략 사유를 따로 기록'
}

# CFG142 R5: Go 대체 QA(같은 팀 모델이 QA) 근거 파일 logs/<TaskId>-qa-same-team.json.
function Test-SameTeamQaEvidence {
    param(
        [string]$TaskId,
        [string]$LogDir
    )
    $result = [ordered]@{
        Present = $false
        Valid = $false
        SameTeamQa = $false
        CycleMismatch = $false
        ForcePushRestriction = $false
        FilePath = $null
        Evidence = $null
        Reason = $null
    }
    if ([string]::IsNullOrWhiteSpace($TaskId) -or [string]::IsNullOrWhiteSpace($LogDir)) {
        $result.Reason = 'missing taskId or logDir'
        return [pscustomobject]$result
    }
    if (-not [IO.Path]::IsPathRooted($LogDir) -and (Get-Command Resolve-RepoPath -ErrorAction SilentlyContinue)) { $LogDir = Resolve-RepoPath $LogDir }
    $path = Join-Path $LogDir "$TaskId-qa-same-team.json"
    $result.FilePath = $path
    if (-not (Test-Path -LiteralPath $path)) {
        $result.Reason = 'missing'
        return [pscustomobject]$result
    }
    $result.Present = $true
    $ev = $null
    try { $ev = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop } catch { $ev = $null }
    if ($null -eq $ev -or -not $ev.PSObject.Properties['schemaVersion'] -or [string]$ev.schemaVersion -ne '1' -or [string]$ev.taskId -ne $TaskId -or [string]$ev.stage -ne 'qa') {
        $result.Reason = 'invalid schema'
        return [pscustomobject]$result
    }
    $cycle = 0
    try { $cycle = [int]$ev.qaCycle } catch { $cycle = 0 }
    if ($cycle -le 0 -or [string]::IsNullOrWhiteSpace([string]$ev.reviewModel)) {
        $result.Reason = 'missing fields'
        return [pscustomobject]$result
    }
    $result.Valid = $true
    $result.Evidence = $ev
    $implTeams = @()
    if ($ev.PSObject.Properties['implTeams'] -and $null -ne $ev.implTeams) {
        foreach ($itRaw in @($ev.implTeams)) {
            $it = ([string]$itRaw).Trim().ToLowerInvariant()
            if ($it -eq 'opencode-go' -or $it -eq 'opencode-free' -or $it -eq 'opencode' -or $it -eq 'antigravity' -or $it -eq 'gemini') {
                if ($it -eq 'opencode-go' -or $it -eq 'opencode-free' -or $it -eq 'opencode') { $it = 'opencode' }
                elseif ($it -eq 'antigravity' -or $it -eq 'gemini') { $it = 'gemini' }
            }
            if (-not [string]::IsNullOrWhiteSpace($it) -and $implTeams -notcontains $it) { $implTeams += $it }
        }
    }
    if ($implTeams.Count -eq 0) {
        # 구현 팀을 알 수 없으면 안전한 쪽(같은 팀으로 간주)으로 본다.
        $result.SameTeamQa = $true
    } else {
        $result.SameTeamQa = ($implTeams -contains 'opencode')
    }
    $verdictPath = Join-Path $LogDir "$TaskId-qa-verdict.json"
    $verdictCycle = 0
    $verdictOk = $false
    if (Test-Path -LiteralPath $verdictPath) {
        try {
            $verdict = Get-Content -LiteralPath $verdictPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $verdict -and $verdict.PSObject.Properties['cycle']) {
                $verdictCycle = [int]$verdict.cycle
                if ($verdictCycle -gt 0) { $verdictOk = $true }
            }
        } catch { $verdictOk = $false }
    }
    if (-not $verdictOk -or $verdictCycle -ne $cycle) { $result.CycleMismatch = $true }
    $result.ForcePushRestriction = $result.CycleMismatch
    if (-not $result.CycleMismatch) { $result.Reason = 'ok' }
    return [pscustomobject]$result
}

function Set-SameTeamQaEvidence {
    param(
        [string]$TaskId,
        [string]$LogDir,
        [int]$QaCycle,
        [string]$ReviewModel,
        [string[]]$ImplTeams = @(),
        [object[]]$ImplModels = @(),
        [DateTime]$RecordedAt = (Get-Date)
    )
    if ([string]::IsNullOrWhiteSpace($TaskId) -or [string]::IsNullOrWhiteSpace($LogDir) -or $QaCycle -le 0 -or [string]::IsNullOrWhiteSpace($ReviewModel)) { return $null }
    $rel = "$LogDir/$TaskId-qa-same-team.json"
    $abs = $rel
    if (-not [IO.Path]::IsPathRooted($rel) -and (Get-Command Resolve-RepoPath -ErrorAction SilentlyContinue)) { $abs = Resolve-RepoPath $rel }
    $parent = Split-Path -Parent $abs
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    $safeModels = @()
    foreach ($m in @($ImplModels)) {
        if ($null -eq $m) { continue }
        if ($m -is [string]) { $safeModels += [pscustomobject]@{ model = [string]$m; family = ''; team = '' } }
        elseif ($m -is [System.Collections.IDictionary]) { $safeModels += [pscustomobject]@{ model = [string]$m['model']; family = [string]$m['family']; team = [string]$m['team'] } }
        else {
            $modelName = ''; $modelFamily = ''; $modelTeam = ''
            if ($m.PSObject.Properties['model']) { $modelName = [string]$m.model }
            if ($m.PSObject.Properties['family']) { $modelFamily = [string]$m.family }
            if ($m.PSObject.Properties['team']) { $modelTeam = [string]$m.team }
            $safeModels += [pscustomobject]@{ model = $modelName; family = $modelFamily; team = $modelTeam }
        }
    }
    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        stage = 'qa'
        qaCycle = $QaCycle
        reviewModel = [string]$ReviewModel
        implTeams = @($ImplTeams | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        implModels = @($safeModels)
        recordedAt = $RecordedAt.ToUniversalTime().ToString('o')
    }
    if (Get-Command Write-AtomicJson -ErrorAction SilentlyContinue) {
        Write-AtomicJson -Path $abs -Value $value -Depth 6
    } else {
        [System.IO.File]::WriteAllText($abs, ($value | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    }
    return $abs
}

function Test-SameTeamQaSensitivePushRestriction {
    param([string]$PacketPath, [bool]$SameTeamQa)
    if (-not $SameTeamQa) { return $false }
    $policy = Get-PacketSensitiveChangePolicy -PacketPath $PacketPath
    return ($policy.Sensitive -ne 'no')
}

function Get-SameTeamQaPushProhibitionInstruction {
    return '같은 팀 모델이 QA 및 민감 변경: 커밋까지만 수행하고 원격 push 전에 사용자 확인을 받는다 — 원격 push 금지, 완료 보고에 같은 팀 모델이 QA였음을 따로 기록'
}

function Get-GoReviewReviewProfileNames {
    param([object]$ProfileConfig, [object[]]$ReviewModels)
    $names = @()
    if ($null -eq $ProfileConfig -or -not $ProfileConfig.PSObject.Properties['profiles'] -or $null -eq $ProfileConfig.profiles) { return $names }
    foreach ($rm in @($ReviewModels)) {
        $m = [string]$rm
        if ([string]::IsNullOrWhiteSpace($m)) { continue }
        $found = $null
        foreach ($p in @($ProfileConfig.profiles.PSObject.Properties)) {
            if ($p.Name -like 'opencode-go-review-*' -and [string]$p.Value.model -eq $m -and [string]$p.Value.adapter -eq 'opencode') { $found = $p.Name; break }
        }
        if ($found -and $names -notcontains $found) { $names += $found }
    }
    return $names
}

function Get-ChainRuntimeImplEntry {
    $entry = $null
    if (-not (Get-Command Read-ChainRuntime -ErrorAction SilentlyContinue)) { return $entry }
    try {
        $runtime = Read-ChainRuntime
        if ($null -ne $runtime -and $null -ne $runtime.stages -and $null -ne $runtime.stages.impl) { $entry = $runtime.stages.impl }
    } catch { $entry = $null }
    return $entry
}

# CFG136(R4): Auto Push: false 패킷이면 Integration 프롬프트에 push 금지 지시를 멱등하게 주입한다.
# 호출자가 DefaultPrompt를 쓴 경우와 명시 -Prompt를 준 경우 모두 최종 basePrompt에 적용된다.
function Add-PushProhibitionNotice {
    param(
        [AllowEmptyString()][string]$Prompt,
        [string]$PacketPath
    )
    if ([string]::IsNullOrWhiteSpace($PacketPath) -or -not (Test-Path -LiteralPath $PacketPath)) { return $Prompt }
    $policy = Get-PacketAutoPushPolicy -PacketPath $PacketPath
    if ($policy.AutoPush -ne $false) { return $Prompt }
    $instruction = Get-IntegrationPushProhibitionInstruction
    if (-not [string]::IsNullOrEmpty($Prompt) -and $Prompt.IndexOf($instruction, [System.StringComparison]::Ordinal) -ge 0) { return $Prompt }
    $notice = "[push 금지] $instruction"
    if ([string]::IsNullOrEmpty($Prompt)) { return $notice }
    return ($Prompt + "`n" + $notice)
}

function Get-RuntimeRoleBinding {
    param([string]$PacketPath)
    $result = [ordered]@{
        Present = $false
        Valid = $false
        Legacy = $true
        PlanningProfile = $null
        PlanningAdapter = $null
        QaProfile = $null
        QaAdapter = $null
        IntegrationProfile = $null
        IntegrationAdapter = $null
        ImplementationRoute = $null
        RoleContentionAck = $null
        FixedRoles = $null
        Error = $null
    }
    if (-not $PacketPath -or -not (Test-Path -LiteralPath $PacketPath)) { return [pscustomobject]$result }
    $text = Get-Content -LiteralPath $PacketPath -Raw -Encoding UTF8

    # CFG066 Done When 4: ## Runtime Role Binding 섹션으로 스코프 한정
    # Get-PacketPipelineStatus와 동일 패턴 — Amendments·예시 블록·인용문 매치를 방지한다.
    $sectionMatch = [regex]::Match($text, '(?ms)^##\s+Runtime Role Binding\s*$\r?\n(.*?)(?=^##\s+|\z)')
    if (-not $sectionMatch.Success) { return [pscustomobject]$result }
    $sectionText = $sectionMatch.Groups[1].Value

    $profileMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+Planning\s+Profile|actual\s+planning\s+profile)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $adapterMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+Planning\s+Adapter|actual\s+planning\s+adapter)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $qaProfileMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+QA\s+Profile|actual\s+qa\s+profile)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $qaAdapterMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+QA\s+Adapter|actual\s+qa\s+adapter)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $integrationProfileMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+Integration\s+Profile|actual\s+integration\s+profile)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $integrationAdapterMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+Integration\s+Adapter|actual\s+integration\s+adapter)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $implRouteMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Actual\s+Implementation\s+Route|actual\s+implementation\s+route)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $ackMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:Role\s+Contention\s+Ack|role\s+contention\s+ack)\s*:\s*`?([^`\r\n]+)`?\s*$')
    $legacyMatch = [regex]::Match($sectionText, '(?im)^-\s*legacy\s+packet\s*:\s*`?(true|false)`?\s*$')
    $fixedMatch = [regex]::Match($sectionText, '(?im)^-\s*(?:사용자\s*고정|User\s+Fixed)\s*:\s*`?([^`\r\n]+)`?\s*$')

    $result.Present = $profileMatch.Success -or $adapterMatch.Success -or $qaProfileMatch.Success -or $qaAdapterMatch.Success -or $integrationProfileMatch.Success -or $integrationAdapterMatch.Success -or $implRouteMatch.Success -or $ackMatch.Success -or $legacyMatch.Success -or $fixedMatch.Success

    # CFG066 Done When 3: 필드가 하나라도 있으면 레거시가 아니다(명시적 선언이 있으면 따름).
    # 하나라도 있는데 쌍이 안 맞거나 필드가 빠지면 Valid=false + 비어 있지 않은 Error.
    if ($legacyMatch.Success) {
        $result.Legacy = $legacyMatch.Groups[1].Value -eq 'true'
    } else {
        $result.Legacy = -not $result.Present
    }

    if ($ackMatch.Success) { $result.RoleContentionAck = $ackMatch.Groups[1].Value.Trim() }

    # Planning pair check
    if (-not ($profileMatch.Success -and $adapterMatch.Success)) {
        if ($result.Present) { $result.Error = 'Runtime Role Binding must contain both actual planning profile and adapter.' }
        return [pscustomobject]$result
    }

    # QA pair check
    if ($qaProfileMatch.Success -ne $qaAdapterMatch.Success) {
        $result.Error = 'Runtime Role Binding must contain both actual QA profile and adapter when specified.'
        return [pscustomobject]$result
    }

    # Integration pair check
    if ($integrationProfileMatch.Success -ne $integrationAdapterMatch.Success) {
        $result.Error = 'Runtime Role Binding must contain both actual Integration profile and adapter when specified.'
        return [pscustomobject]$result
    }

    $result.PlanningProfile = $profileMatch.Groups[1].Value.Trim()
    $result.PlanningAdapter = $adapterMatch.Groups[1].Value.Trim()
    if ($qaProfileMatch.Success) {
        $result.QaProfile = $qaProfileMatch.Groups[1].Value.Trim()
        $result.QaAdapter = $qaAdapterMatch.Groups[1].Value.Trim()
    }
    if ($integrationProfileMatch.Success) {
        $result.IntegrationProfile = $integrationProfileMatch.Groups[1].Value.Trim()
        $result.IntegrationAdapter = $integrationAdapterMatch.Groups[1].Value.Trim()
    }
    if ($implRouteMatch.Success) {
        $result.ImplementationRoute = $implRouteMatch.Groups[1].Value.Trim()
    }
    if ($fixedMatch.Success) {
        $fixedRaw = $fixedMatch.Groups[1].Value.Trim()
        $fixedRoles = @()
        foreach ($token in @($fixedRaw -split '[,，\s]+')) {
            $roleName = ([string]$token).Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($roleName)) { continue }
            if ($roleName -notin @('planning', 'planning_review', 'impl', 'qa', 'integration')) {
                $result.Error = "Unknown fixed role in Runtime Role Binding: $token"
                $result.Valid = $false
                return [pscustomobject]$result
            }
            if ($fixedRoles -notcontains $roleName) { $fixedRoles += $roleName }
        }
        $result.FixedRoles = $fixedRoles
    } else {
        $result.FixedRoles = @()
    }
    $result.Valid = $true
    return [pscustomobject]$result
}

# CFG119(BL-114): Scope 경로 표기 정규화 — 백슬래시→슬래시, 앞뒤 공백·따옴표·백틱 제거,
# `./` 접두 제거, 끝 `/`(디렉터리 접두)와 끝 `/*`(하위 전체) 제거. 매칭 판정은 대소문자 무시.
# CFG141(P8/R8): 끝의 `/**`·`/*` 글롭을 반복해서 떼어 디렉터리로 본다(`dir/**/*` → `dir`).
# `**`·`*`·`/**` 단독은 저장소 전체를 뜻하므로 현행대로 두고, `/*` 단독은 현행대로 빈 문자열이 된다.
function ConvertTo-CommitScopePath {
    param([string]$ScopePath)
    if ([string]::IsNullOrWhiteSpace($ScopePath)) { return '' }
    $p = $ScopePath.Trim().Trim(' ', '"', "'", [char]96)
    $p = $p -replace '\\', '/'
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    $p = $p.TrimEnd('/')
    while ($true) {
        if ($p.EndsWith('/**')) {
            if ($p.Length -le 3) { break }
            $p = $p.Substring(0, $p.Length - 3).TrimEnd('/')
        } elseif ($p.EndsWith('/*')) {
            $p = $p.Substring(0, $p.Length - 2).TrimEnd('/')
        } else {
            break
        }
    }
    return $p.Trim()
}

# CFG119(BL-114): 정규화된 저장소 상대 경로가 Scope paths 안에 드는지 판정하는 공용 헬퍼.
# 디렉터리 접두사(끝 `/`)·`/*` 글롭·대소문자·`./` 표기를 모두 흡수한다. Get-IntegrationCommitExclusions
# · Get-ScopeDriftWarnings · Get-IntegrationCommitScopeClassification이 공유한다.
function Test-CommitScopePathMatch {
    param([string]$NormalizedPath, [string[]]$ScopePaths)
    if ([string]::IsNullOrWhiteSpace($NormalizedPath) -or $null -eq $ScopePaths) { return $false }
    $p = ($NormalizedPath -replace '\\', '/').Trim('/').ToLowerInvariant()
    if ([string]::IsNullOrEmpty($p)) { return $false }
    foreach ($sp in $ScopePaths) {
        $s = (ConvertTo-CommitScopePath -ScopePath $sp).ToLowerInvariant()
        if ([string]::IsNullOrEmpty($s)) { continue }
        if ($p -eq $s -or $p.StartsWith("$s/") -or $s.StartsWith("$p/")) { return $true }
    }
    return $false
}

# CFG119(BL-114): `git status --porcelain` 한 줄에서 저장소 상대 경로를 뽑아 정규화한다. rename은
# `old -> new`로 오므로 새 경로를 쓴다. 호출부가 `--untracked-files=all`을 주면 미추적 디렉터리
# 접약(`?? dir/`)이 파일 단위로 전개된다(끝 `/`는 방어적으로 제거).
function ConvertFrom-GitStatusPorcelainLine {
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line) -or $Line.Length -le 3) { return $null }
    $path = $Line.Substring(3).Trim()
    if ($path -match ' -> ') { $path = @($path -split ' -> ')[-1].Trim() }
    $path = $path.Trim('"') -replace '\\', '/'
    $path = $path.TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    return $path
}

function Get-PacketScopePaths {
    # CFG119(BL-114): `## Scope Map` 섹션 안의 `- Scope paths:` 줄만 읽는다. 종전에는 파일 전체의
    # 첫 `- Scope paths:` 줄을 읽어, 앞쪽 Amendments·배경 인용에 같은 형식의 가짜 줄이 있으면
    # 오독했다(원인 B 후보). Get-RuntimeRoleBinding과 같은 섹션 한정 방식이다.
    param([string]$PacketPath)
    if (-not $PacketPath -or -not (Test-Path -LiteralPath $PacketPath)) { return $null }
    $text = Get-Content -LiteralPath $PacketPath -Raw -Encoding UTF8
    $section = [regex]::Match($text, '(?ms)^##\s+Scope Map\s*$\r?\n(.*?)(?=^##\s+|\z)')
    if (-not $section.Success) { return $null }
    $line = [regex]::Match($section.Groups[1].Value, '(?m)^\s*-\s*Scope paths:\s*(.+)$')
    if (-not $line.Success) { return $null }
    $paths = @()
    $regex = [regex]'`([^`]+)`'
    foreach ($m in $regex.Matches($line.Groups[1].Value)) {
        $norm = ConvertTo-CommitScopePath -ScopePath $m.Groups[1].Value
        if (-not [string]::IsNullOrEmpty($norm)) { $paths += $norm }
    }
    if ($paths.Count -eq 0) { return $null }
    return $paths
}

# CFG107: ⑤ Integration 완료 커밋의 범위는 패킷 Scope paths + 하네스 정상 산출물로 한정한다.
# 정상 산출물(라우터·패킷·history.md·archive 이동분)을 코드와 프롬프트가 공유하는 단일 목록으로 둔다.
# 경로는 저장소 상대이며 '/'로 끝나는 항목은 디렉터리 접두사로 취급한다. 패킷은 이 작업 것만
# 허용한다(다른 세션의 패킷 변경을 이 커밋에 끌어들이지 않기 위함).
function Get-HarnessCommitAllowedArtifacts {
    param([string]$TaskId)
    $artifacts = @(
        '.agents/briefs/handoff-log.md'
        '.agents/briefs/archive/'
        'history.md'
    )
    if (-not [string]::IsNullOrWhiteSpace($TaskId)) {
        $artifacts += ".agents/briefs/packets/${TaskId}-"
    }
    return $artifacts
}

# CFG107: 정규화된 저장소 상대 경로가 정상 산출물 허용 목록에 드는지 판정한다.
function Test-HarnessCommitArtifactPath {
    param([string]$NormalizedPath, [string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($NormalizedPath)) { return $false }
    $norm = $NormalizedPath -replace '\\', '/'
    foreach ($artifact in (Get-HarnessCommitAllowedArtifacts -TaskId $TaskId)) {
        if ($artifact.EndsWith('/') -or $artifact.EndsWith('-')) {
            if ($norm.StartsWith($artifact)) { return $true }
        } elseif ($norm -eq $artifact) {
            return $true
        }
    }
    return $false
}

# CFG107: ⑤ 착수 시점의 작업 트리(`git status --porcelain`)를 패킷 Scope paths·정상 산출물
# 허용 목록과 대조해 "이번 커밋에서 제외할 파일"을 계산한다. 스냅샷 diff가 아니라 현재 작업
# 트리 기준이다 — 다른 세션이 남긴 미커밋 변경(예: 출처 불명 README.md)을 그대로 드러낸다.
# CFG119: 매칭은 공용 헬퍼(Test-CommitScopePathMatch)로 통일하고, 미추적 디렉터리를 파일
# 단위로 전개한다(--untracked-files=all). 이 함수는 string[] 반환·시그니처를 유지한다(CFG107
# 테스트 호환). ⑤ 실사용 경로는 Get-IntegrationCommitScopeNotice가 대체한다.
function Get-IntegrationCommitExclusions {
    param([string]$PacketPath, [string]$RepoRoot, [string]$TaskId, [string]$ScopeListFilePath = '')
    $exclusions = @()
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return $exclusions }
    if ([string]::IsNullOrWhiteSpace($TaskId) -and $PacketPath) {
        $leaf = Split-Path -Leaf $PacketPath
        $m = [regex]::Match($leaf, '^([A-Za-z0-9]+)-')
        if ($m.Success) { $TaskId = $m.Groups[1].Value }
    }
    $scopePaths = @()
    if ($PacketPath -and (Test-Path -LiteralPath $PacketPath)) {
        $scopePaths = @(Get-PacketScopePaths -PacketPath $PacketPath)
    }
    $scopeListNorm = if ([string]::IsNullOrWhiteSpace($ScopeListFilePath)) { '' } else { ConvertTo-CommitScopePath -ScopePath $ScopeListFilePath }
    $lines = @()
    # CFG119: 경로 목록은 가능하면 CFG117의 공용 창구(Invoke-GitPathList)로 받는다. 이 모듈은
    # self-contained 순수 모듈이라 헬퍼가 없을 수 있으므로(harness-contracts.ps1만 로드) 그때는
    # 직접 git을 호출하되 -c core.quotepath=false + UTF-8 콘솔 인코딩으로 한글 경로를 보존한다.
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if (Get-Command Invoke-GitPathList -ErrorAction SilentlyContinue) {
            $lines = @(Invoke-GitPathList -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain', '--untracked-files=all'))
        } else {
            $prevEnc = $null; $switchedEnc = $false
            try {
                try { $prevEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false); $switchedEnc = $true } catch { }
                $lines = @(& git -C $RepoRoot -c core.quotepath=false status --porcelain --untracked-files=all 2>$null)
            } finally {
                if ($switchedEnc) { try { [Console]::OutputEncoding = $prevEnc } catch { } }
            }
        }
    } catch {
        return $exclusions
    } finally {
        $ErrorActionPreference = $prevEap
    }
    foreach ($line in $lines) {
        $path = ConvertFrom-GitStatusPorcelainLine -Line $line
        if ($null -eq $path) { continue }
        if ($scopeListNorm -and $path -eq $scopeListNorm) { continue }
        if (Test-HarnessCommitArtifactPath -NormalizedPath $path -TaskId $TaskId) { continue }
        if (Test-CommitScopePathMatch -NormalizedPath $path -ScopePaths $scopePaths) { continue }
        $exclusions += $path
    }
    return @($exclusions | Sort-Object -Unique)
}

# CFG119(BL-114): ⑤ 커밋 범위 밖 변경을 세 갈래로 분류한다. 종전에는 "②~④ 중 파이프라인이 바꾼
# Scope 밖 파일"과 "시작 전부터 더티였던 무관 파일"을 구분하지 못해 필요한 파일이 커밋에서 빠졌다.
#  (a) Exclusions = ② 착수 시점에 이미 더티였고 기준선 대비 내용 해시도 그대로인 Scope 밖 파일(무관한 선행 변경).
#  (b) Drift      = ② 착수 시점에는 없었는데(또는 깨끗했는데) 파이프라인이 바꾼 Scope 밖 파일 — 제외로 취급하지 않는다.
#  (c) Overlaps   = ② 착수 시점에 더티였고 기준선 대비 내용 해시가 바뀐 Scope 밖 파일(선행+파이프라인 혼재) — 자동 커밋 금지.
# 기준선($Baseline)이 $null이면 이탈 여부를 판단할 수 없으므로 전부 (a)로 보수 처리하고
# BaselineMissing=$true로 알린다(조용히 커밋에서 빠지는 경로를 만들지 않는다 — fail-safe).
function Get-IntegrationCommitScopeClassification {
    param(
        [string]$PacketPath,
        [string]$TaskId,
        [string[]]$StatusLines,
        [hashtable]$Baseline,
        [hashtable]$CurrentHashes,
        [string]$ScopeListFilePath = ''
    )
    $exclusions = New-Object System.Collections.Generic.List[string]
    $drift = New-Object System.Collections.Generic.List[string]
    $overlaps = New-Object System.Collections.Generic.List[string]
    $scopePaths = @()
    if ($PacketPath -and (Test-Path -LiteralPath $PacketPath)) {
        $scopePaths = @(Get-PacketScopePaths -PacketPath $PacketPath)
    }
    $scopeListNorm = if ([string]::IsNullOrWhiteSpace($ScopeListFilePath)) { '' } else { ConvertTo-CommitScopePath -ScopePath $ScopeListFilePath }
    $baselineMissing = ($null -eq $Baseline)
    foreach ($line in @($StatusLines)) {
        $path = ConvertFrom-GitStatusPorcelainLine -Line $line
        if ($null -eq $path) { continue }
        if ($scopeListNorm -and $path -eq $scopeListNorm) { continue }
        if (Test-HarnessCommitArtifactPath -NormalizedPath $path -TaskId $TaskId) { continue }
        if (Test-CommitScopePathMatch -NormalizedPath $path -ScopePaths $scopePaths) { continue }
        if ($baselineMissing) { $exclusions.Add($path); continue }
        if ($Baseline.ContainsKey($path)) {
            $baseHash = $Baseline[$path]
            $curHash = $null
            if ($CurrentHashes -and $CurrentHashes.ContainsKey($path)) { $curHash = $CurrentHashes[$path] }
            if ($baseHash -eq $curHash) { $exclusions.Add($path) } else { $overlaps.Add($path) }
        } else {
            $drift.Add($path)
        }
    }
    return [pscustomobject]@{
        Exclusions = @($exclusions | Sort-Object -Unique)
        Drift = @($drift | Sort-Object -Unique)
        Overlaps = @($overlaps | Sort-Object -Unique)
        BaselineMissing = $baselineMissing
    }
}

# CFG138: UTF-8 바이트 길이 — 순수 헬퍼(파일·git I/O 없음). 목록 위임 기준과 어댑터 명령
# 인자 상한 판정이 같은 계산을 공유한다.
function Get-Utf8ByteLength {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text -or $Text.Length -eq 0) { return 0 }
    return [System.Text.Encoding]::UTF8.GetByteCount($Text)
}

# CFG138: 세 분류 경로 목록(E·D·O)을 각각 ', '로 이은 UTF-8 바이트 합산. 위임 기준(4,096B) 판정용.
function Measure-IntegrationCommitScopeListBytes {
    param([string[]]$Exclusions = @(), [string[]]$Drift = @(), [string[]]$Overlaps = @())
    $total = 0
    $exclusionItems = @($Exclusions | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($exclusionItems.Count -gt 0) { $total += Get-Utf8ByteLength -Text ($exclusionItems -join ', ') }
    $driftItems = @($Drift | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($driftItems.Count -gt 0) { $total += Get-Utf8ByteLength -Text ($driftItems -join ', ') }
    $overlapItems = @($Overlaps | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($overlapItems.Count -gt 0) { $total += Get-Utf8ByteLength -Text ($overlapItems -join ', ') }
    return $total
}

# CFG138: 목록 앞 N건 축약 — 항목 수 상한과 UTF-8 바이트 상한을 모두 지키고 경로 단위로만 끊는다.
function Get-IntegrationCommitScopeListPreview {
    param([string[]]$Paths, [int]$MaxItems = 10, [int]$MaxBytes = 1024)
    $picked = New-Object System.Collections.Generic.List[string]
    $used = 0
    foreach ($p in @($Paths)) {
        if ([string]::IsNullOrEmpty($p)) { continue }
        if ($picked.Count -ge $MaxItems) { break }
        $sep = if ($picked.Count -gt 0) { ', ' } else { '' }
        $addBytes = Get-Utf8ByteLength -Text ($sep + $p)
        if ($used + $addBytes -gt $MaxBytes) { break }
        $picked.Add($p)
        $used += $addBytes
    }
    return ($picked -join ', ')
}

# CFG138: 목록 파일에 기록할 전체 목록(분류별 구획, 경로 1줄 1개). 순수 렌더링 — 파일 쓰기는 호출자.
function Format-IntegrationCommitScopeListFile {
    param([string]$TaskId, [string[]]$Exclusions = @(), [string[]]$Drift = @(), [string[]]$Overlaps = @())
    $sb = New-Object System.Text.StringBuilder
    $null = $sb.AppendLine("# Integration 커밋 범위 목록 — $TaskId")
    $null = $sb.AppendLine('')
    $sections = @(
        @{ Title = '선행 변경으로 이미 더티였던 Scope 밖 파일 (무관한 변경 — 커밋 금지)'; Items = @($Exclusions) },
        @{ Title = 'Scope 이탈 변경 (② 착수 이후 파이프라인이 Scope 밖에서 바꾼 파일)'; Items = @($Drift) },
        @{ Title = '선행 더티 + 추가 수정 겹침 (선행 변경과 파이프라인 변경이 섞임 — 자동 커밋 금지)'; Items = @($Overlaps) }
    )
    foreach ($sec in $sections) {
        $items = @($sec.Items | Where-Object { -not [string]::IsNullOrEmpty($_) })
        $null = $sb.AppendLine("## $($sec.Title) — $($items.Count)건")
        foreach ($item in $items) { $null = $sb.AppendLine("- $item") }
        $null = $sb.AppendLine('')
    }
    return $sb.ToString()
}

# CFG138: 위임 모드에서 프롬프트에 넣는 분류별 요약 — 건수, 앞 10건(분류별 1,024B 경로 단위 컷),
# 목록 파일 경로, 필독 지시. 쓰기 실패 시에는 존재하지 않는 파일을 가리키지 않고 건수·앞 10건만 남긴다.
function Get-IntegrationCommitScopeDelegatedSummary {
    param([string[]]$Paths, [string]$ScopeListFilePath, [int]$MaxItems = 10, [int]$MaxBytes = 1024, [switch]$WriteFailed)
    $items = @($Paths | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($items.Count -eq 0) { return '0건' }
    $preview = Get-IntegrationCommitScopeListPreview -Paths $items -MaxItems $MaxItems -MaxBytes $MaxBytes
    if ($WriteFailed) { return "$($items.Count)건 — 앞 ${MaxItems}건: $preview." }
    return "$($items.Count)건 — 앞 ${MaxItems}건: $preview. 전체 목록 파일: $ScopeListFilePath — 커밋 전에 이 파일을 반드시 읽어라."
}

# CFG138: 레거시 폴백(목록 파일 미사용)용 제외 목록 축약 — 4,096B 초과 시 앞 10건(1,024B)과
# 기록 실패 확인 문구만 적용한다.
function Format-IntegrationCommitExclusionList {
    param([string[]]$Exclusions, [int]$MaxItems = 10, [int]$MaxBytes = 1024)
    $items = @($Exclusions | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($items.Count -eq 0) { return '없음' }
    $joined = $items -join ', '
    if ((Get-Utf8ByteLength -Text $joined) -le 4096) { return $joined }
    $preview = Get-IntegrationCommitScopeListPreview -Paths $items -MaxItems $MaxItems -MaxBytes $MaxBytes
    return "$($items.Count)건 — 앞 ${MaxItems}건: $preview. 전체 목록 기록 실패 — 목록에 없는 Scope 밖 변경은 커밋하지 말고 ``git status --porcelain --untracked-files=all``로 확인해 보고"
}

# CFG119(BL-114): ⑤ Integration 프롬프트에 주입할 커밋 범위 안내 문구를 만든다. 순수 함수다 —
# git 호출·파일 I/O 없이 인자(StatusLines·Baseline·CurrentHashes)만으로 동작한다(호출자가 git/파일
# 목록을 모아 넘긴다). 종전 도입부의 "그 밖의 변경 파일은 커밋하지 마" 단독 금지는 (a)/(b)/(c)
# 규칙과 정면 충돌하므로 쓰지 않고, 이탈·겹침 목록이 있을 때만 해당 지시 문구를 덧붙인다.
# CFG138(R5): 선택 파라미터 -ScopeListFilePath가 있고 세 분류 목록 합산이 4,096B를 넘으면 전체
# 목록은 호출자가 기록한 파일로 위임하고 프롬프트에는 건수·앞 10건·경로·필독 지시만 넣는다.
# 파라미터가 없으면 현행 동작(전체 목록 나열)이다.
function Get-IntegrationCommitScopeNotice {
    param(
        [string]$PacketPath,
        [string]$TaskId,
        [string[]]$StatusLines,
        [hashtable]$Baseline,
        [hashtable]$CurrentHashes,
        [string]$ScopeListFilePath = '',
        [switch]$ScopeListWriteFailed
    )
    $cls = Get-IntegrationCommitScopeClassification -PacketPath $PacketPath -TaskId $TaskId -StatusLines $StatusLines -Baseline $Baseline -CurrentHashes $CurrentHashes -ScopeListFilePath $ScopeListFilePath
    $notice = ' [커밋 범위] 패킷 Scope paths와 아래 정상 산출물만 커밋해.'
    $allowed = @(Get-HarnessCommitAllowedArtifacts -TaskId $TaskId)
    $notice += " 정상 산출물 허용 목록: $($allowed -join ', ')."
    $delegate = $false
    if (-not [string]::IsNullOrWhiteSpace($ScopeListFilePath)) {
        $delegate = (Measure-IntegrationCommitScopeListBytes -Exclusions $cls.Exclusions -Drift $cls.Drift -Overlaps $cls.Overlaps) -gt 4096
    }
    if ($delegate) {
        if ($cls.Exclusions.Count -gt 0) {
            $notice += " 선행 변경으로 이미 더티였던 Scope 밖 파일(무관한 변경 — 커밋 금지): $(Get-IntegrationCommitScopeDelegatedSummary -Paths $cls.Exclusions -ScopeListFilePath $ScopeListFilePath -WriteFailed:$ScopeListWriteFailed)."
        }
        if ($cls.Drift.Count -gt 0) {
            $notice += " Scope 이탈 변경(② 착수 이후 파이프라인이 Scope 밖에서 바꾼 파일): $(Get-IntegrationCommitScopeDelegatedSummary -Paths $cls.Drift -ScopeListFilePath $ScopeListFilePath -WriteFailed:$ScopeListWriteFailed) 각 파일이 커밋 대상 파일이 import/참조하는 파일이면 함께 커밋하고, 참조하지 않으면 커밋하지 말고 경로를 최종 보고에 남겨. 참조 여부를 판단할 수 없으면 커밋하지 말고 중단·보고해."
        }
        if ($cls.Overlaps.Count -gt 0) {
            $notice += " 선행 더티 + 추가 수정 겹침(선행 변경과 파이프라인 변경이 섞임 — 자동 커밋 금지): $(Get-IntegrationCommitScopeDelegatedSummary -Paths $cls.Overlaps -ScopeListFilePath $ScopeListFilePath -WriteFailed:$ScopeListWriteFailed) 커밋하지 말고 중단·보고해."
        }
        if ($ScopeListWriteFailed) {
            $notice += ' 전체 목록 기록 실패 — 목록에 없는 Scope 밖 변경은 커밋하지 말고 `git status --porcelain --untracked-files=all`로 확인해 보고.'
        }
    } else {
        if ($cls.Exclusions.Count -gt 0) {
            $notice += " 선행 변경으로 이미 더티였던 Scope 밖 파일(무관한 변경 — 커밋 금지): $($cls.Exclusions -join ', ')."
        }
        if ($cls.Drift.Count -gt 0) {
            $notice += " Scope 이탈 변경(② 착수 이후 파이프라인이 Scope 밖에서 바꾼 파일): $($cls.Drift -join ', ') — 각 파일이 커밋 대상 파일이 import/참조하는 파일이면 함께 커밋하고, 참조하지 않으면 커밋하지 말고 경로를 최종 보고에 남겨. 참조 여부를 판단할 수 없으면 커밋하지 말고 중단·보고해."
        }
        if ($cls.Overlaps.Count -gt 0) {
            $notice += " 선행 더티 + 추가 수정 겹침(선행 변경과 파이프라인 변경이 섞임 — 자동 커밋 금지): $($cls.Overlaps -join ', ') — 커밋하지 말고 중단·보고해."
        }
        if ($ScopeListWriteFailed) {
            $notice += ' 전체 목록 기록 실패 — 목록에 없는 Scope 밖 변경은 커밋하지 말고 `git status --porcelain --untracked-files=all`로 확인해 보고.'
        }
    }
    if ($cls.BaselineMissing) {
        $notice += ' 기준선 없음 — 이탈 여부를 판단할 수 없으니 Scope 밖 변경은 커밋 전 반드시 보고해.'
    }
    return $notice
}

# ── CFG142: Go 잔량 조회·리뷰 대체 판정 ─────────────────────────────────────

function Get-GoQuotaCachePath {
    # 기존 쿼터 캐시(claude-quota.json·agy-quota.json)와 같은 위치에 둔다.
    param([string]$Path)
    if (-not [string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
    if ([string]::IsNullOrWhiteSpace($userHome)) { return $null }
    return (Join-Path $userHome '.agents\harness\logs\go-quota.json')
}

function ConvertTo-GoReviewNumber {
    param([object]$Value)
    if ($null -eq $Value) { return $null }
    $text = $null
    if ($Value -is [string]) { $text = $Value }
    else {
        try { $text = [System.Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
    }
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $parsed = 0.0
    if (-not [double]::TryParse($text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) { return $null }
    if ([double]::IsNaN($parsed) -or [double]::IsInfinity($parsed)) { return $null }
    return $parsed
}

function ConvertTo-GoReviewDateTime {
    param([object]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTime]) { return ([DateTime]$Value).ToUniversalTime() }
    $text = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $parsed = [DateTime]::MinValue
    if (-not [DateTime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { return $null }
    return $parsed.ToUniversalTime()
}

function ConvertFrom-GoUsageResponse {
    # 응답: { usage: { rolling|weekly|monthly: { status, percent, resetsAt } } }
    # percent는 사용률(0~100)이다. 잔량 = 100 - percent. 키·원문은 남기지 않는다.
    param([object]$Response, [DateTime]$ObservedAt = (Get-Date))
    if ($null -eq $Response) { return $null }
    if (-not $Response.PSObject.Properties['usage']) { return $null }
    $usage = $Response.usage
    if ($null -eq $usage) { return $null }
    $windows = [ordered]@{}
    foreach ($name in @('rolling', 'weekly', 'monthly')) {
        if (-not $usage.PSObject.Properties[$name]) { return $null }
        $w = $usage.$name
        if ($null -eq $w) { return $null }
        if (-not $w.PSObject.Properties['status'] -or -not $w.PSObject.Properties['percent'] -or -not $w.PSObject.Properties['resetsAt']) { return $null }
        $status = ([string]$w.status).Trim().ToLowerInvariant()
        if ($status -ne 'ok') { return $null }
        $percent = ConvertTo-GoReviewNumber -Value $w.percent
        if ($null -eq $percent -or $percent -lt 0 -or $percent -gt 100) { return $null }
        $resetsUtc = ConvertTo-GoReviewDateTime -Value $w.resetsAt
        if ($null -eq $resetsUtc) { return $null }
        $remaining = 100.0 - $percent
        if ($remaining -lt 0) { $remaining = 0.0 }
        if ($remaining -gt 100) { $remaining = 100.0 }
        $windows[$name] = [pscustomobject]@{
            remainingPercent = $remaining
            resetsAt = $resetsUtc.ToString('o')
        }
    }
    return [pscustomobject]@{
        schemaVersion = 1
        observedAt = $ObservedAt.ToUniversalTime().ToString('o')
        windows = [pscustomobject]@{
            rolling = $windows['rolling']
            weekly = $windows['weekly']
            monthly = $windows['monthly']
        }
    }
}

function Read-GoQuotaCache {
    param([string]$Path, [object]$Policy, [DateTime]$Now = (Get-Date))
    $result = [ordered]@{ Valid = $false; Reason = $null; Snapshot = $null }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        $result.Reason = 'missing-cache'
        return [pscustomobject]$result
    }
    $json = $null
    try { $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop } catch { $json = $null }
    if ($null -eq $json -or -not $json.PSObject.Properties['schemaVersion'] -or [string]$json.schemaVersion -ne '1' -or -not $json.PSObject.Properties['windows']) {
        $result.Reason = 'invalid-cache'
        return [pscustomobject]$result
    }
    $observedUtc = ConvertTo-GoReviewDateTime -Value $json.observedAt
    if ($null -eq $observedUtc) { $result.Reason = 'invalid-cache'; return [pscustomobject]$result }
    $maxAge = 10.0
    if ($null -ne $Policy -and $Policy.PSObject.Properties['telemetryMaxAgeMinutes']) {
        $parsedMax = ConvertTo-GoReviewNumber -Value $Policy.telemetryMaxAgeMinutes
        if ($null -ne $parsedMax -and $parsedMax -gt 0) { $maxAge = $parsedMax }
    }
    $ageMinutes = ($Now.ToUniversalTime() - $observedUtc).TotalMinutes
    if ($ageMinutes -gt $maxAge) { $result.Reason = 'cache-expired'; return [pscustomobject]$result }
    if ($ageMinutes -lt -5) { $result.Reason = 'invalid-cache'; return [pscustomobject]$result }
    $windows = [ordered]@{}
    foreach ($name in @('rolling', 'weekly', 'monthly')) {
        $w = $null
        if ($json.windows.PSObject.Properties[$name]) { $w = $json.windows.$name }
        if ($null -eq $w) { $result.Reason = 'invalid-cache'; return [pscustomobject]$result }
        if (-not $w.PSObject.Properties['remainingPercent'] -or -not $w.PSObject.Properties['resetsAt']) { $result.Reason = 'invalid-cache'; return [pscustomobject]$result }
        $rem = ConvertTo-GoReviewNumber -Value $w.remainingPercent
        if ($null -eq $rem -or $rem -lt 0 -or $rem -gt 100) { $result.Reason = 'invalid-cache'; return [pscustomobject]$result }
        $resetsUtc = ConvertTo-GoReviewDateTime -Value $w.resetsAt
        if ($null -eq $resetsUtc) { $result.Reason = 'invalid-cache'; return [pscustomobject]$result }
        $windows[$name] = [pscustomobject]@{ remainingPercent = $rem; resetsAt = $resetsUtc.ToString('o') }
    }
    $result.Snapshot = [pscustomobject]@{
        schemaVersion = 1
        observedAt = $observedUtc.ToString('o')
        windows = [pscustomobject]@{
            rolling = $windows['rolling']
            weekly = $windows['weekly']
            monthly = $windows['monthly']
        }
    }
    $result.Valid = $true
    $result.Reason = 'ok'
    return [pscustomobject]$result
}

function Update-GoQuotaTelemetry {
    # Go 사용량 조회(GET https://opencode.ai/inference/go/v1/usage). 10초 제한·재시도 없음.
    # 키는 헤더로만 보내고 명령줄·로그·캐시·예외 문구에 남기지 않는다.
    param(
        [string]$CachePath,
        [object]$Policy = $null,
        [DateTime]$Now = (Get-Date),
        [scriptblock]$Invoker = $null,
        [string]$AuthPath = $null
    )
    if ([string]::IsNullOrWhiteSpace($CachePath)) { $CachePath = Get-GoQuotaCachePath }
    if ([string]::IsNullOrWhiteSpace($CachePath)) { return $null }
    $key = ''
    try {
        if ([string]::IsNullOrWhiteSpace($AuthPath)) {
            $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
            if (-not [string]::IsNullOrWhiteSpace($userHome)) { $AuthPath = Join-Path $userHome '.local\share\opencode\auth.json' }
        }
        if (-not [string]::IsNullOrWhiteSpace($AuthPath) -and (Test-Path -LiteralPath $AuthPath)) {
            $auth = Get-Content -LiteralPath $AuthPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($null -ne $auth -and $auth.PSObject.Properties['opencode-go'] -and $null -ne $auth.'opencode-go'.key) {
                $key = [string]$auth.'opencode-go'.key
            }
        }
    } catch { $key = '' }
    if ([string]::IsNullOrWhiteSpace($key)) { return $null }
    $uri = 'https://opencode.ai/inference/go/v1/usage'
    $headers = @{ Authorization = "Bearer $key" }
    $timeoutMs = 10000
    $content = $null
    try {
        if ($null -ne $Invoker) {
            $content = [string](& $Invoker $uri $headers $timeoutMs)
        } else {
            $request = [System.Net.HttpWebRequest]::Create($uri)
            $request.Method = 'GET'
            $request.Timeout = $timeoutMs
            $request.ReadWriteTimeout = $timeoutMs
            $request.Accept = 'application/json'
            $request.Headers.Add('Authorization', "Bearer $key")
            $response = $request.GetResponse()
            try {
                $stream = $response.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
                try { $content = $reader.ReadToEnd() } finally { $reader.Dispose() }
            } finally { $response.Close() }
        }
    } catch {
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) {
            $statusText = 'network-error'
            try { if ($_.Exception.Response -and $_.Exception.Response.StatusCode) { $statusText = "http-$([int]$_.Exception.Response.StatusCode)" } } catch { }
            Write-Log "Go 사용량 조회 실패(${statusText}) — 대체 리뷰를 생략합니다" WARN
        }
        return $null
    }
    $parsed = $null
    try { $parsed = $content | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
    if ($null -eq $parsed) { return $null }
    $snapshot = ConvertFrom-GoUsageResponse -Response $parsed -ObservedAt $Now
    if ($null -eq $snapshot) { return $null }
    try {
        $parent = Split-Path -Parent $CachePath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        if (Get-Command Write-AtomicJson -ErrorAction SilentlyContinue) {
            Write-AtomicJson -Path $CachePath -Value $snapshot -Depth 6
        } else {
            [System.IO.File]::WriteAllText($CachePath, ($snapshot | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        }
    } catch { }
    return $snapshot
}

function Get-GoQuotaAssessment {
    param(
        [object]$Policy,
        [string]$CachePath,
        [DateTime]$Now = (Get-Date),
        [switch]$AllowQuery,
        [scriptblock]$Invoker = $null,
        [string]$AuthPath = $null
    )
    $result = [ordered]@{ Eligible = $false; Reason = $null; Snapshot = $null; MinRemainingPercent = 10 }
    if ($null -eq $Policy -or -not $Policy.PSObject.Properties['enabled'] -or $Policy.enabled -ne $true) {
        $result.Reason = 'disabled'
        return [pscustomobject]$result
    }
    $minRemaining = 10.0
    if ($Policy.PSObject.Properties['minRemainingPercent']) {
        $parsedMin = ConvertTo-GoReviewNumber -Value $Policy.minRemainingPercent
        if ($null -ne $parsedMin) { $minRemaining = $parsedMin }
    }
    $result.MinRemainingPercent = $minRemaining
    if ([string]::IsNullOrWhiteSpace($CachePath)) { $CachePath = Get-GoQuotaCachePath }
    $cache = Read-GoQuotaCache -Path $CachePath -Policy $Policy -Now $Now
    if (-not $cache.Valid -and $AllowQuery) {
        $null = Update-GoQuotaTelemetry -CachePath $CachePath -Policy $Policy -Now $Now -Invoker $Invoker -AuthPath $AuthPath
        $cache = Read-GoQuotaCache -Path $CachePath -Policy $Policy -Now $Now
    }
    if (-not $cache.Valid) {
        $result.Reason = $cache.Reason
        return [pscustomobject]$result
    }
    $snapshot = $cache.Snapshot
    foreach ($name in @('rolling', 'weekly', 'monthly')) {
        $rem = ConvertTo-GoReviewNumber -Value $snapshot.windows.$name.remainingPercent
        if ($null -eq $rem -or $rem -le $minRemaining) {
            $result.Reason = "window-$name"
            return [pscustomobject]$result
        }
    }
    $result.Eligible = $true
    $result.Reason = 'ok'
    $result.Snapshot = $snapshot
    return [pscustomobject]$result
}

function ConvertTo-GoReviewTeamKey {
    param([object]$Team)
    $text = ([string]$Team).Trim().ToLowerInvariant()
    switch ($text) {
        'opencode-go' { return 'opencode' }
        'opencode-free' { return 'opencode' }
        'opencode' { return 'opencode' }
        'antigravity' { return 'gemini' }
        'gemini' { return 'gemini' }
        'codex' { return 'codex' }
        'claude' { return 'claude' }
    }
    return $text
}

function Get-GoReviewContributingFamilies {
    # R1: chain-runtime stages.impl의 contributingModels 누적을 검증해 실제 기여 계열을 돌려준다.
    # 항목이 없거나 팀 누적과 맞지 않거나 계열을 알 수 없으면 Known=$false(호출부는 라우트 전체 제외).
    param([object]$ProfileConfig, [object]$RuntimeImplEntry)
    $result = [ordered]@{ Known = $false; Families = @(); Teams = @(); Models = @() }
    if ($null -eq $RuntimeImplEntry -or $RuntimeImplEntry.contributionHistoryIncomplete) { return [pscustomobject]$result }
    $contribTeamsRaw = @()
    if ($RuntimeImplEntry.PSObject.Properties['contributingTeams'] -and $null -ne $RuntimeImplEntry.contributingTeams) {
        $contribTeamsRaw = @($RuntimeImplEntry.contributingTeams)
    }
    $contribTeams = @()
    foreach ($t in $contribTeamsRaw) {
        $tk = ConvertTo-GoReviewTeamKey -Team $t
        if (-not [string]::IsNullOrWhiteSpace($tk) -and $contribTeams -notcontains $tk) { $contribTeams += $tk }
    }
    $modelsRaw = @()
    if ($RuntimeImplEntry.PSObject.Properties['contributingModels'] -and $null -ne $RuntimeImplEntry.contributingModels) {
        $modelsRaw = @($RuntimeImplEntry.contributingModels)
    }
    if ($modelsRaw.Count -eq 0 -or $contribTeams.Count -eq 0) { return [pscustomobject]$result }
    $families = @()
    $derivedTeams = @()
    $modelList = @()
    foreach ($item in $modelsRaw) {
        $mName = ''
        $mFamily = ''
        $mTeam = ''
        if ($item -is [string]) {
            $mName = [string]$item
        } elseif ($item -is [System.Collections.IDictionary]) {
            if ($item.Contains('model')) { $mName = [string]$item['model'] }
            if ($item.Contains('family')) { $mFamily = [string]$item['family'] }
            if ($item.Contains('team')) { $mTeam = [string]$item['team'] }
        } else {
            if ($item.PSObject.Properties['model']) { $mName = [string]$item.model }
            if ($item.PSObject.Properties['family']) { $mFamily = [string]$item.family }
            if ($item.PSObject.Properties['team']) { $mTeam = [string]$item.team }
        }
        if ([string]::IsNullOrWhiteSpace($mName)) { return [pscustomobject]$result }
        $meta = $null
        if ($null -ne $ProfileConfig -and $ProfileConfig.PSObject.Properties['modelCatalog'] -and $null -ne $ProfileConfig.modelCatalog) {
            $meta = $ProfileConfig.modelCatalog.$mName
        }
        if ($null -eq $meta -or ($mFamily -and $mFamily -ne $meta.family) -or
            ($mTeam -and (ConvertTo-GoReviewTeamKey $mTeam) -ne (ConvertTo-GoReviewTeamKey $meta.principal))) { return [pscustomobject]$result }
        if ([string]::IsNullOrWhiteSpace($mFamily) -and $null -ne $meta) { $mFamily = [string]$meta.family }
        $mFamily = $mFamily.Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($mFamily) -or $mFamily -eq 'unknown') { return [pscustomobject]$result }
        $teamKey = ''
        if (-not [string]::IsNullOrWhiteSpace($mTeam)) { $teamKey = ConvertTo-GoReviewTeamKey -Team $mTeam }
        elseif ($null -ne $meta -and $meta.PSObject.Properties['principal']) { $teamKey = ConvertTo-GoReviewTeamKey -Team ([string]$meta.principal) }
        if ([string]::IsNullOrWhiteSpace($teamKey)) { return [pscustomobject]$result }
        if ($derivedTeams -notcontains $teamKey) { $derivedTeams += $teamKey }
        if ($families -notcontains $mFamily) { $families += $mFamily }
        $modelList += [pscustomobject]@{ model = $mName; family = $mFamily; team = $teamKey }
    }
    if ($derivedTeams.Count -ne $contribTeams.Count) { return [pscustomobject]$result }
    foreach ($dt in $derivedTeams) { if ($contribTeams -notcontains $dt) { return [pscustomobject]$result } }
    if ($families.Count -eq 0) { return [pscustomobject]$result }
    $result.Known = $true
    $result.Families = @($families)
    $result.Teams = @($contribTeams)
    $result.Models = @($modelList)
    return [pscustomobject]$result
}

function Get-GoReviewDecision {
    # CFG142 R3: Go 대체 판정의 단일 함수. 캐시가 유효하면 다시 조회하지 않는다.
    # AllowQuery가 켜지고 캐시가 없거나 만료됐을 때만 실제 조회한다(호출부가 생략 확정 직후에만 켠다).
    param(
        [object]$Policy,
        [object]$ProfileConfig,
        [hashtable]$TeamStates = @{},
        [object]$RuntimeImplEntry = $null,
        [string[]]$RouteModels = @(),
        [bool]$ClaudeProxied = $false,
        [string]$CachePath,
        [DateTime]$Now = (Get-Date),
        [switch]$AllowQuery,
        [scriptblock]$Invoker = $null,
        [string]$AuthPath = $null,
        [switch]$UseFirstImplForQa
    )
    $result = [ordered]@{
        Eligible = $false
        Reason = $null
        PlanningReviewModel = $null
        QaModel = $null
        QaModels = @()
        FamiliesKnown = $false
        ContributingFamilies = @()
        ImplRouteFamilies = @()
    }
    if ($null -eq $Policy -or -not $Policy.PSObject.Properties['enabled'] -or $Policy.enabled -ne $true) {
        $result.Reason = 'disabled'
        return [pscustomobject]$result
    }
    if ($null -eq $ProfileConfig -or -not $ProfileConfig.PSObject.Properties['modelCatalog'] -or -not $ProfileConfig.PSObject.Properties['profiles']) {
        $result.Reason = 'no-profile-config'
        return [pscustomobject]$result
    }
    if ($null -ne $TeamStates -and $TeamStates.ContainsKey('opencode-go')) {
        $goState = ([string]$TeamStates['opencode-go']).Trim().ToLowerInvariant()
        if ($goState -eq 'out') {
            $result.Reason = 'go-out'
            return [pscustomobject]$result
        }
    }
    $assessment = Get-GoQuotaAssessment -Policy $Policy -CachePath $CachePath -Now $Now -AllowQuery:$AllowQuery -Invoker $Invoker -AuthPath $AuthPath
    if (-not $assessment.Eligible) {
        $result.Reason = "go-quota:$($assessment.Reason)"
        return [pscustomobject]$result
    }
    $models = @()
    if ($Policy.PSObject.Properties['models'] -and $null -ne $Policy.models) {
        $models = @($Policy.models | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if ($models.Count -eq 0) {
        $result.Reason = 'no-models'
        return [pscustomobject]$result
    }
    $reviewProfileForModel = {
        param([string]$ModelName)
        foreach ($p in @($ProfileConfig.profiles.PSObject.Properties)) {
            if ($p.Name -like 'opencode-go-review-*' -and $ModelName -like 'opencode-go/*' -and
                [string]$p.Value.model -eq $ModelName -and [string]$p.Value.adapter -eq 'opencode' -and
                $p.Value.family -eq $ProfileConfig.modelCatalog.$ModelName.family -and -not $p.Value.fallbackProfiles) { return $p.Name }
        }
        return $null
    }
    $familyForModel = {
        param([string]$ModelName)
        $meta = $ProfileConfig.modelCatalog.$ModelName
        if ($null -eq $meta) { return '' }
        return ([string]$meta.family).Trim().ToLowerInvariant()
    }
    $routeFamilies = @()
    $firstImplFamily = ''
    $routeIndex = 0
    foreach ($rm in @($RouteModels)) {
        $mf = & $familyForModel ([string]$rm)
        if ([string]::IsNullOrWhiteSpace($mf) -or $mf -eq 'unknown') { $routeIndex++; continue }
        if ($routeIndex -eq 0) { $firstImplFamily = $mf }
        if ($routeFamilies -notcontains $mf) { $routeFamilies += $mf }
        $routeIndex++
    }
    if ([string]::IsNullOrWhiteSpace($firstImplFamily) -and @($RouteModels).Count -gt 0) {
        $firstImplFamily = & $familyForModel ([string]@($RouteModels)[0])
    }
    $result.ImplRouteFamilies = @($routeFamilies)

    # planning_review: 구현 전이므로 구현 첫 모델(deepseek)과 다른 첫 후보.
    $planningExcluded = @()
    if (-not [string]::IsNullOrWhiteSpace($firstImplFamily) -and $firstImplFamily -ne 'unknown') { $planningExcluded += $firstImplFamily }
    if ($ClaudeProxied) { $planningExcluded += 'glm' }
    foreach ($m in $models) {
        if ($null -eq (& $reviewProfileForModel $m)) { continue }
        $fam = & $familyForModel $m
        if ([string]::IsNullOrWhiteSpace($fam) -or $fam -eq 'unknown') { continue }
        if ($planningExcluded -contains $fam) { continue }
        $result.PlanningReviewModel = $m
        break
    }

    # QA: 실제 기여 모델 계열 제외. 모르면 라우트 전체 계열 제외(안전한 쪽).
    $famInfo = Get-GoReviewContributingFamilies -ProfileConfig $ProfileConfig -RuntimeImplEntry $RuntimeImplEntry
    $result.FamiliesKnown = [bool]$famInfo.Known
    $result.ContributingFamilies = @($famInfo.Families)
    $qaExcluded = @()
    if ($UseFirstImplForQa) {
        if (-not [string]::IsNullOrWhiteSpace($firstImplFamily) -and $firstImplFamily -ne 'unknown') { $qaExcluded += $firstImplFamily }
    } elseif ($famInfo.Known) {
        $qaExcluded = @($famInfo.Families)
    } else {
        # D3: a missing history cannot prove that a team change never occurred.
        $qaExcluded = @($routeFamilies)
        $models = @()
    }
    if ($ClaudeProxied) { $qaExcluded += 'glm' }
    $qaModels = @()
    foreach ($m in $models) {
        if ($null -eq (& $reviewProfileForModel $m)) { continue }
        $fam = & $familyForModel $m
        if ([string]::IsNullOrWhiteSpace($fam) -or $fam -eq 'unknown') { continue }
        if ($qaExcluded -contains $fam) { continue }
        $qaModels += $m
    }
    $result.QaModels = @($qaModels)
    if ($qaModels.Count -gt 0) { $result.QaModel = [string]$qaModels[0] }
    if ([string]::IsNullOrWhiteSpace([string]$result.PlanningReviewModel) -and [string]::IsNullOrWhiteSpace([string]$result.QaModel)) {
        $result.Eligible = $false
        $result.Reason = 'no-remaining-model'
        return [pscustomobject]$result
    }
    $result.Eligible = $true
    $result.Reason = 'ok'
    return [pscustomobject]$result
}
