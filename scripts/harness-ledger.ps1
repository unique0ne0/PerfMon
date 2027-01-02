# Harness ledger module — stage attempt ledger, chain runtime tracking, and chain summary.
# Depends on: harness-io.ps1 (Write-AtomicJson)
# Caller must provide: $LogDir, $TaskId, $TaskLogPrefix
# Also depends on main dispatcher functions: Resolve-RepoPath, Write-Log

function Get-StageLedgerPath {
    param([string]$Stage)
    return (Resolve-RepoPath "$LogDir/$TaskId-$Stage-ledger.json")
}

function Read-StageLedger {
    param([string]$Stage)
    $path = Get-StageLedgerPath $Stage
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{ schemaVersion = 1; attempts = [pscustomobject]@{} } }
    try {
        $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $json.attempts) { $json | Add-Member -NotePropertyName attempts -NotePropertyValue ([pscustomobject]@{}) -Force }
        return $json
    } catch {
        return [pscustomobject]@{ schemaVersion = 1; attempts = [pscustomobject]@{} }
    }
}


function Write-StageLedger {
    param([string]$Stage, [object]$Ledger)
    $path = Get-StageLedgerPath $Stage
    Write-AtomicJson -Path $path -Value $Ledger -Depth 6
}


function Record-StageAttempt {
    param([string]$Stage, [string]$Signature, [string]$FailureClass)
    $ledger = Read-StageLedger -Stage $Stage
    $prior = $ledger.attempts.$Signature
    $count = if ($prior) { [int]$prior.count + 1 } else { 1 }
    $entry = [pscustomobject]@{ count = $count; failureClass = $FailureClass; lastObservedAt = [datetime]::UtcNow.ToString('o') }
    $ledger.attempts | Add-Member -NotePropertyName $Signature -NotePropertyValue $entry -Force
    Write-StageLedger -Stage $Stage -Ledger $ledger

    $maxAllowed = if ($FailureClass -eq 'deterministic') { 1 } else { 3 }
    if ($count -ge $maxAllowed) {
        Write-BlockedMarker -Stage $Stage -Reason "시도 한도 도달 (${Signature}: ${count}회 / 상한 ${maxAllowed}회)" -OwnerTaskId $TaskId -OwnerProcessId $PID
        return @{ Blocked = $true; Count = $count; MaxAllowed = $maxAllowed }
    }
    return @{ Blocked = $false; Count = $count; MaxAllowed = $maxAllowed }
}

# ── CFG065: 체인 단위 런타임 기록 ─────────────────────────────────────────
# 각 단계의 실제 모델(family·adapter·principal)을 덮어쓰이지 않는 곳에 남긴다.
# 기존 stage-state.json은 단계 진입 시 -Model $null로 초기화되고, 단계 원장은
# CFG027/CFG037 구조적 수정 시 초기화되므로 체인 단위 독립 기록을 신설한다.

function Get-ChainRuntimePath {
    return (Resolve-RepoPath "$LogDir/$TaskId-chain-runtime.json")
}


function Read-ChainRuntime {
    $path = Get-ChainRuntimePath
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ schemaVersion = 1; taskId = $TaskId; stages = [pscustomobject]@{} }
    }
    try {
        $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $json.stages) { $json | Add-Member -NotePropertyName stages -NotePropertyValue ([pscustomobject]@{}) -Force }
        return $json
    } catch {
        return [pscustomobject]@{ schemaVersion = 1; taskId = $TaskId; stages = [pscustomobject]@{} }
    }
}


function Write-ChainRuntime {
    param([object]$Runtime)
    $path = Get-ChainRuntimePath
    Write-AtomicJson -Path $path -Value $Runtime -Depth 6
}


function Get-RecordedImplTeams {
    param($Entry)
    if (-not $Entry) { return }
    $teams = @($Entry.contributingTeams | Where-Object { $_ })
    if ($teams.Count) { return $teams }
    if ($Entry.team) { return [string]$Entry.team }
    # CFG139 이전 런타임에는 principal 또는 adapter만 남는다.
    foreach ($identity in @($Entry.principal, $Entry.adapter)) {
        switch ($identity) {
            'gemini' { return 'gemini' }
            'antigravity' { return 'gemini' }
            'codex' { return 'codex' }
            'opencode-go' { return 'opencode' }
            'opencode-free' { return 'opencode-free' }
            'opencode' { return 'opencode' }
        }
    }
}

function Reset-ChainRuntime {
    $runtime = [pscustomobject]@{ schemaVersion = 1; taskId = $TaskId; stages = [pscustomobject]@{} }
    Write-ChainRuntime -Runtime $runtime
    Write-Log "체인 런타임 초기화 (TaskId: $TaskId)" INFO
}


function Record-ChainRuntime {
    param([string]$Stage, [string]$Model, [string]$Status, [string]$Reason, [string]$ProfileName, [string]$Adapter, [string]$Team, [string[]]$ContributingTeams, [object]$ImplModelFallback = $null)
    # PowerShell 변수명은 대소문자를 구분하지 않는다 — 아래 `$adapter = ''` 초기화가 파라미터
    # `$Adapter`를 그대로 덮어쓰므로, 폴백에 쓰기 전에 다른 이름으로 값을 보존한다.
    $adapterHint = [string]$Adapter
    $runtime = Read-ChainRuntime
    $family = ''; $adapter = ''; $principal = ''
    $catalog = $null
    if ($script:ProfileConfig -and $script:ProfileConfig.modelCatalog -and $Model) {
        $catalog = $script:ProfileConfig.modelCatalog.$Model
    } elseif ($Model) {
        try {
            $cfgPath = Join-Path $PSScriptRoot 'model-profiles.json'
            if (Test-Path -LiteralPath $cfgPath) {
                $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($cfg.modelCatalog) { $catalog = $cfg.modelCatalog.$Model }
            }
        } catch { }
    }
    if ($catalog) {
        $family = [string]$catalog.family
        $principal = [string]$catalog.principal
        if ($catalog.adapter) { $adapter = [string]$catalog.adapter }
    }
    # CFG079: 호출자가 슬롯 어댑터를 직접 주면 catalog 부재(adapter 빈 값)와 무관하게 채운다 —
    # qa/integration 모델(gpt-5.6-terra, sonnet 등)은 modelCatalog에 없어 adapter가 빠지던 결함.
    if (-not $adapter -and $adapterHint) { $adapter = $adapterHint }
    if (-not $principal -and $adapterHint) { $principal = $adapterHint }
    # Planning is not spawned by this dispatcher, so its identity comes from the
    # packet's Runtime Role Binding rather than modelCatalog's route slots.
    if ($ProfileName -and $script:ProfileConfig -and $script:ProfileConfig.profiles) {
        $profile = $script:ProfileConfig.profiles.$ProfileName
        if ($profile) {
            if (-not $Model) { $Model = [string]$profile.model }
            if (-not $family) { $family = [string]$profile.family }
            if (-not $adapter) { $adapter = [string]$profile.adapter }
            if (-not $principal) { $principal = [string]$profile.adapter }
        }
    }
    $existingImplTeams = @()
    $existingImplModels = @()
    $historyIncomplete = $false
    if ($Stage -eq 'impl') {
        $existingImplTeams = @(Get-RecordedImplTeams -Entry $runtime.stages.impl)
        if ($runtime.stages.impl) {
            $historyIncomplete = [bool]$runtime.stages.impl.contributionHistoryIncomplete -or -not $runtime.stages.impl.contributingModels
        }
        if ($null -ne $runtime.stages.impl -and $runtime.stages.impl.PSObject.Properties['contributingModels'] -and $null -ne $runtime.stages.impl.contributingModels) {
            $existingImplModels = @($runtime.stages.impl.contributingModels | Where-Object { $null -ne $_ })
        }
    }
    $allContributingTeams = @()
    foreach ($t in @($existingImplTeams + @($ContributingTeams))) {
        if (-not [string]::IsNullOrWhiteSpace([string]$t) -and $allContributingTeams -notcontains [string]$t) { $allContributingTeams += [string]$t }
    }
    if ($Stage -eq 'impl' -and -not [string]::IsNullOrWhiteSpace($Team) -and $allContributingTeams -notcontains $Team) { $allContributingTeams += $Team }
    # CFG142 R1: 구현 시도 모델·계열을 누적한다 — 마지막 기록이 앞 기록을 덮지 않는다.
    $allContributingModels = @()
    foreach ($em in @($existingImplModels)) {
        $emModel = ''; $emFamily = ''; $emTeam = ''
        if ($em -is [string]) { $emModel = [string]$em }
        elseif ($em -is [System.Collections.IDictionary]) {
            if ($em.Contains('model')) { $emModel = [string]$em['model'] }
            if ($em.Contains('family')) { $emFamily = [string]$em['family'] }
            if ($em.Contains('team')) { $emTeam = [string]$em['team'] }
        } else {
            if ($em.PSObject.Properties['model']) { $emModel = [string]$em.model }
            if ($em.PSObject.Properties['family']) { $emFamily = [string]$em.family }
            if ($em.PSObject.Properties['team']) { $emTeam = [string]$em.team }
        }
        if (-not [string]::IsNullOrWhiteSpace($emModel)) {
            $allContributingModels += [pscustomobject]@{ model = $emModel; family = $emFamily; team = $emTeam }
        }
    }
    if ($Stage -eq 'impl' -and -not [string]::IsNullOrWhiteSpace($Model)) {
        $modelTeam = [string]$Team
        if ([string]::IsNullOrWhiteSpace($modelTeam)) {
            if ($principal) { $modelTeam = $principal }
            elseif ($adapter) { $modelTeam = $adapter }
        }
        $merged = $false
        for ($mi = 0; $mi -lt $allContributingModels.Count; $mi++) {
            if ([string]$allContributingModels[$mi].model -eq $Model) {
                $keepFamily = $allContributingModels[$mi].family
                if ([string]::IsNullOrWhiteSpace($keepFamily)) { $keepFamily = $family }
                $keepTeam = $allContributingModels[$mi].team
                if ([string]::IsNullOrWhiteSpace($keepTeam)) { $keepTeam = $modelTeam }
                $allContributingModels[$mi] = [pscustomobject]@{ model = $Model; family = $keepFamily; team = $keepTeam }
                $merged = $true
                break
            }
        }
        if (-not $merged) {
            $allContributingModels += [pscustomobject]@{ model = $Model; family = $family; team = $modelTeam }
        }
    }

    $entry = [pscustomobject]@{
        stage = $Stage
        model = $Model
        family = $family
        adapter = $adapter
        principal = $principal
        team = $Team
        status = $Status
        reason = $Reason
        recordedAt = [datetime]::UtcNow.ToString('o')
        contributingTeams = @($allContributingTeams)
    }
    if ($Stage -eq 'impl') {
        # CFG140(R3): 팀 안 유료→무료 모델 교체 내역. 구현을 다시 실행하면 새 결과로 덮는다(null 포함).
        $entry | Add-Member -NotePropertyName 'implModelFallback' -NotePropertyValue $ImplModelFallback -Force
        if ($historyIncomplete) { $entry | Add-Member -NotePropertyName contributionHistoryIncomplete -NotePropertyValue $true -Force }
        $entry | Add-Member -NotePropertyName 'contributingModels' -NotePropertyValue @($allContributingModels) -Force
    }
    $runtime.stages | Add-Member -NotePropertyName $Stage -NotePropertyValue $entry -Force
    Write-ChainRuntime -Runtime $runtime
    Write-Log "체인 런타임 기록: [$Stage] model=$Model family=$family status=$Status" INFO
}


function Test-ChainAdjacency {
    param([string]$Stage)
    $predecessorMap = @{ 'impl' = 'planning'; 'qa' = 'impl'; 'integration' = 'qa' }
    if (-not $predecessorMap.ContainsKey($Stage)) {
        return @{ Allowed = $true }
    }
    $predecessor = $predecessorMap[$Stage]
    $runtime = Read-ChainRuntime
    $preEntry = $runtime.stages.$predecessor
    if (-not $preEntry) {
        return @{ Allowed = $true }
    }
    $preFamily = [string]$preEntry.family
    $preModel = [string]$preEntry.model
    $preStatus = [string]$preEntry.status
    if ($preStatus -eq 'manual' -or $preModel -eq 'human' -or $preModel -eq 'unknown' -or -not $preModel) {
        return @{ Allowed = $true }
    }
    if (-not $preFamily -or $preFamily -eq 'unknown') {
        return @{ Allowed = $true }
    }
    $currentFamily = ''
    $currentModel = ''
    if ($Stage -eq 'impl' -and $script:PipelineRouting) {
        $implModels = @($script:PipelineRouting.ImplementationModels)
        if ($implModels.Count -gt 0) {
            $firstModel = $implModels[0]
            $currentModel = $firstModel
            if ($script:ProfileConfig -and $script:ProfileConfig.modelCatalog -and $script:ProfileConfig.modelCatalog.$firstModel) {
                $currentFamily = [string]$script:ProfileConfig.modelCatalog.$firstModel.family
            }
        }
    } else {
        $currentStageCfg = $null
        if ($StageConfig) { $currentStageCfg = $StageConfig[$Stage] }
        if ($currentStageCfg) {
            $models = @()
            if ($currentStageCfg.ModelChain) { $models = @($currentStageCfg.ModelChain) }
            elseif ($currentStageCfg.ModelFallback) { $models = @($currentStageCfg.ModelFallback) }
            elseif ($currentStageCfg.Model) { $models = @($currentStageCfg.Model) }
            if ($models.Count -gt 0) {
                $currentModel = $models[0]
                $cat = $null
                if ($script:ProfileConfig -and $script:ProfileConfig.modelCatalog) { $cat = $script:ProfileConfig.modelCatalog.$currentModel }
                if ($cat) { $currentFamily = [string]$cat.family }
            }
        }
    }
    if (-not $currentFamily -or $currentFamily -eq 'unknown') {
        return @{ Allowed = $true }
    }
    if ($preFamily -eq $currentFamily) {
        return @{
            Allowed = $false
            Predecessor = $predecessor
            PredecessorModel = $preModel
            PredecessorFamily = $preFamily
            CurrentFamily = $currentFamily
            CurrentModel = $currentModel
        }
    }
    return @{ Allowed = $true }
}


function Write-ChainBlockedMarker {
    param([string]$Reason, [string]$PredecessorStage, [string]$PredecessorModel, [string]$CurrentStage, [string]$CurrentModel, [string[]]$RecoverySteps)
    $path = Resolve-RepoPath "$LogDir/$TaskId-blocked.json"
    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        timestamp = [datetime]::UtcNow.ToString('o')
        reason = $Reason
        stages = [ordered]@{
            predecessor = [ordered]@{ stage = $PredecessorStage; model = $PredecessorModel }
            current = [ordered]@{ stage = $CurrentStage; model = $CurrentModel }
        }
        recoverySteps = @($RecoverySteps)
    }
    Write-AtomicJson -Path $path -Value $value -Depth 6
    Write-Log "중단 마커 기록: $path" WARN
}

# CFG079: 단계 완료 시 라우터 행의 "다음 단계"·갱신일 칸을 하네스가 직접 갱신한다.
# 라우터 행 갱신을 에이전트 기탁에 두면 갱신이 늦어지거나 누락되고, 대시보드의 Owner 칸이
# 오래된 산문("다음: ⑤(기획팀)")을 그대로 보여준다. 하네스는 단계 성공(verify 통과)을
# 기계적으로 확정하므로 그 시점의 다음 단계·담당을 SSOT에서 파생해 쓴다.
# 원칙: 자기 작업 행만 고친다(타 작업 행 변조는 Test-ProtocolPollution이 이미 차단).
# 갱신 칸 외의 다른 칸(상태·Blocked by 등)은 절대 손대지 않는다 — 상태 전환 권한은 기획팀에 남는다.

function Get-RouterNextStageLabel {
    param([string]$Stage, [string]$Adapter)
    # CFG096: 라벨의 담당팀은 고정 문자열이 아니라 해석된 어댑터에서 유도한다
    # (예: opencode→개발1팀, antigravity/gemini→개발2팀). 어댑터가 없거나 매핑에 없으면
    # 기존 고정 문구로 폴백해 회귀를 막는다.
    $team = $null
    if ($Adapter -and (Get-Command Get-TeamByAdapter -ErrorAction SilentlyContinue)) {
        $team = Get-TeamByAdapter -Adapter $Adapter
    }
    switch ($Stage) {
        'impl'        { if ($team) { return "③ 자체 리뷰($team)" } else { return '③ 자체 리뷰(개발1팀)' } }
        'qa'          { if ($team) { return "⑤ 최종 리뷰 및 Integration($team)" } else { return '⑤ 최종 리뷰 및 Integration(기획팀)' } }
        'integration' { return $null }
    }
    return $null
}

# CFG096: 완료 단계 뒤 라벨의 담당팀을 정할 어댑터를 해석한다. 우선순위는
# 실제 실행 어댑터(chain-runtime.json) > 정적 라우팅(PipelineRouting/StageConfig) > $null(고정 문구 폴백).
# 라벨이 가리키는 담당 단계: impl 완료→③(구현팀), qa 완료→⑤(Integration팀).
function Resolve-RouterLabelAdapter {
    param([string]$Stage)
    $ownerStage = switch ($Stage) { 'impl' { 'impl' } 'qa' { 'integration' } default { $null } }
    if (-not $ownerStage) { return $null }
    # 1) 실제 실행 어댑터 — 같은 단계가 이미 돌았으면 그 기록이 가장 정확하다.
    try {
        if (Get-Command Read-ChainRuntime -ErrorAction SilentlyContinue) {
            $runtime = Read-ChainRuntime
            $entry = $runtime.stages.$ownerStage
            if ($entry -and [string]$entry.adapter) { return [string]$entry.adapter }
        }
    } catch { }
    # 2) 정적 라우팅 — 아직 실행 전인 다음 단계(예: qa 완료 시 integration)에서 사용.
    if ($ownerStage -eq 'impl') {
        if ($script:PipelineRouting -and $script:PipelineRouting.ImplementationAdapter) { return [string]$script:PipelineRouting.ImplementationAdapter }
        if ($StageConfig -and $StageConfig['impl'] -and $StageConfig['impl'].Adapter) { return [string]$StageConfig['impl'].Adapter }
    } else {
        if ($script:PipelineRouting -and $script:PipelineRouting.IntegrationProfile -and $script:PipelineRouting.IntegrationProfile.Adapter) { return [string]$script:PipelineRouting.IntegrationProfile.Adapter }
        if ($StageConfig -and $StageConfig['integration'] -and $StageConfig['integration'].Adapter) { return [string]$StageConfig['integration'].Adapter }
    }
    return $null
}

function Update-RouterRowAfterStage {
    param([string]$Stage, [string]$PacketPath, [string]$Adapter)
    if (-not (Test-Path -LiteralPath (Resolve-RepoPath '.agents/briefs/handoff-log.md'))) { return $false }
    # CFG096: 호출자가 해석된 어댑터를 넘기지 않으면 여기서 해석한다(직접 호출·레거시 호출 호환).
    if (-not $Adapter) { $Adapter = Resolve-RouterLabelAdapter -Stage $Stage }
    $next = Get-RouterNextStageLabel -Stage $Stage -Adapter $Adapter
    if (-not $next) { return $false }
    $routerPath = Resolve-RepoPath '.agents/briefs/handoff-log.md'
    $lines = @(Get-Content -LiteralPath $routerPath -Encoding UTF8)
    # CFG126: 열 위치는 표 헤더 이름으로 잡는다(blogger: `| TaskId | 상태 | 다음 단계 | 담당 |
    # Blocked by | 갱신 | 요약 |`). 헤더를 못 찾을 때만 기존 휴리스틱으로 폴백한다.
    $routerColumns = Get-RouterTableColumns -Lines $lines
    $changed = $false
    $normSelf = Get-NormalizedTaskId -TaskId $TaskId
    $stamp = [datetime]::Now.ToString('yyyy-MM-dd')
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^\s*\|') { continue }
        $cells = @($lines[$i].Trim().Trim('|').Split('|') | ForEach-Object { $_.Trim() })
        if ($cells.Count -lt 3) { continue }
        if ((Get-NormalizedTaskId -TaskId $cells[0]) -ne $normSelf) { continue }
        # "다음 단계" 칸(3번째 이후)과 갱신 칸(마지막)을 찾는다 — 7컬럼/6컬럼 방언 모두 지원.
        # 헤더를 찾았으면 헤더가 가리키는 칸만 쓴다(없는 열은 건드리지 않는다). 헤더를 못 찾았을
        # 때만 예전 휴리스틱으로 폴백한다 — 열 순서가 다른 저장소에서 요약 칸을 덮어쓰지 않기 위함.
        if ($routerColumns) {
            if (-not $routerColumns.ContainsKey('NextStage')) { continue }
            $stageIdx = [int]$routerColumns['NextStage']
        } else {
            $stageIdx = -1
            for ($c = 2; $c -lt $cells.Count; $c++) {
                if ($cells[$c] -match '다음\s*:|다음 단계') { $stageIdx = $c; break }
            }
            if ($stageIdx -lt 0) { $stageIdx = 3 }
        }
        if ($stageIdx -lt 0 -or $stageIdx -ge $cells.Count) { continue }
        $newStage = "작업 $TaskId $Stage 단계 완료 — 다음: $next"
        if ($cells[$stageIdx] -eq $newStage) { return $false }
        $cells[$stageIdx] = $newStage
        # 갱신 칸은 헤더의 '갱신'/'갱신일' 열, 헤더가 없으면 마지막 칸이다. 기존 이력이 날짜
        # 뒤에 붙어 있으면 이력은 보존하고 날짜 접두사만 교체한다. 빈 셀도 이번 갱신일로 채운다.
        if ($routerColumns) {
            $lastIdx = if ($routerColumns.ContainsKey('Updated')) { [int]$routerColumns['Updated'] } else { -1 }
        } else {
            $lastIdx = $cells.Count - 1
        }
        if ($lastIdx -ge 0 -and $lastIdx -lt $cells.Count -and $lastIdx -ne $stageIdx) {
            $priorUpdated = [string]$cells[$lastIdx]
            if ($priorUpdated -match '^\d{4}-\d{2}-\d{2}(.*)$') {
                $cells[$lastIdx] = $stamp + $Matches[1]
            } else {
                $cells[$lastIdx] = $stamp
            }
        }
        $lines[$i] = '| ' + ($cells -join ' | ') + ' |'
        $changed = $true
        break
    }
    if ($changed) {
        [System.IO.File]::WriteAllLines($routerPath, $lines, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log "✅ 라우터 행 자동 갱신 [$TaskId] — $newStage" SUCCESS
    }
    return $changed
}

#endregion 승인·continuation·시도 판정·스테이지 원장
#region 원장 게이트·패킷·라우터 파싱·관측
# CFG037: QA 단계가 완료된 후 qa-verdict.json이 없으면 하네스가 직접 기록한다.
# QA 모델이 프롬프트 지시를 따르지 않거나 크래시·hang으로 파일 작성 전에 종료되면
# "verdict=fail"이 영원히 기록되지 않아 대시보드가 실제 QA 실패를 숨기는 결함이 있었다
# (실측: 34개 qa-verdict.json 전부 pass, fail 0건).

function Reset-StageLedger {
    param([string]$Stage, [string]$Reason)
    $prior = Read-StageLedger -Stage $Stage
    $priorCount = @($prior.attempts.psobject.Properties).Count
    $empty = [pscustomobject]@{ schemaVersion = 1; attempts = [pscustomobject]@{} }
    Write-StageLedger -Stage $Stage -Ledger $empty
    Clear-BlockedMarker -Stage $Stage
    $auditPath = Resolve-RepoPath "$LogDir/$TaskId-$Stage-ledger-resets.log"
    $safeReason = ($Reason -replace '\|', '/').Trim()
    $line = "[$([datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))] cleared $priorCount attempt(s), blocked marker 해제 — $safeReason"
    try {
        [System.IO.File]::AppendAllText($auditPath, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        # 감사 로그 기록 실패가 초기화 자체를 막지 않는다 — 초기화는 이미 완료됐다.
    }
    Write-Log "🔄 [$Stage] 원장 초기화 완료 (기존 $priorCount건 삭제, 차단 마커 해제) — $safeReason" SUCCESS
}


function Write-ChainSummary {
    param(
        [ValidateSet('completed','blocked','failed','approval_required','judgment_required','final_pending')][string]$State,
        [object[]]$Stages,
        [string[]]$Warnings,
        [datetime]$StartedAt,
        [object]$PipelineBefore,
        [object]$PipelineAfter,
        [object]$TreeBefore,
        [object]$TreeAfter,
        [object]$QaVerdict,
        # CFG131: integration verdict 요약(선택). 기존 호출부는 이 인자를 넘기지 않아도 된다.
        [object]$IntegrationVerdict,
        # CFG139: 쿼터 소진 팀 전환 내역(stage/from/to/reason).
        [object[]]$TeamReassignments,
        # CFG121: reason(선택) — 프리플라이트 verify 실패 등 단계 시작 전 중단 사유 문자열.
        # localOverrides(추가 필드, 없으면 빈 배열) — model-profiles.local.json 오버레이 적용 내역.
        [string]$Reason,
        [string[]]$LocalOverrides,
        # CFG140(R3/P3): 팀 안 유료→무료 모델 교체 내역(선택, 기본 $null). 해당 없으면 null.
        [object]$ImplModelFallback = $null
    )
    $summaryPath = Resolve-RepoPath "$LogDir/$TaskId-chain-summary.json"
    $parent = Split-Path -Parent $summaryPath
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        driverCycleId = $env:ORCHESTRATION_DRIVER_CYCLE_ID
        state = $State
        startedAt = $StartedAt.ToUniversalTime().ToString('o')
        completedAt = [datetime]::UtcNow.ToString('o')
        elapsedSeconds = [math]::Round(((Get-Date) - $StartedAt).TotalSeconds, 1)
        stages = @($Stages)
        qaVerdict = $QaVerdict
        integrationVerdict = $IntegrationVerdict
        pipelineStatus = @{ before = $PipelineBefore; after = $PipelineAfter }
        tree = @{ before = $TreeBefore; after = $TreeAfter; changedFileCount = if ($TreeAfter -and $TreeAfter.Dirty) { @(($TreeAfter.Dirty -split "`r?`n") | Where-Object { $_ }).Count } else { 0 }; fingerprintComparable = [bool]($TreeBefore -and $TreeAfter -and $TreeBefore.FingerprintOk -and $TreeAfter.FingerprintOk) }
        warnings = @($Warnings)
        localOverrides = @($LocalOverrides)
        runtimeRoleBinding = $script:RuntimeRoleBinding
        teamReassignments = @($TeamReassignments)
        implModelFallback = $ImplModelFallback
        logDirectory = $LogDir
    }
    if (-not [string]::IsNullOrWhiteSpace($Reason)) { $value.reason = [string]$Reason }
    Write-AtomicJson -Path $summaryPath -Value $value -Depth 8
    return $summaryPath
}

# 락을 잡고 한 단계를 실행한다. 락 획득 실패 시 디스패치 자체를 하지 않는다 —
# Dispatch-Stage 안에서 잡으면 QA의 "이전 verdict 삭제"가 먼저 돌아, 차단된 실행이
# 정상 실행 중인 QA의 판정 파일을 지워버린다.

