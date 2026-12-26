# Harness verdict module — QA verdict validation, pipeline stage tracking, and synthetic verdict generation.
# Depends on: harness-io.ps1 (Write-AtomicJson, Write-AtomicRMW)
# Caller must provide: $LogDir, $TaskId, $TaskLogPrefix
# Also depends on main dispatcher functions: Resolve-RepoPath, Write-Log

# CFG139 P5/R5: QA 생략의 두 근거(패킷 ④ 체크+`QA 생략 — 쿼터 소진`, logs/<TaskId>-qa-skip.json)를
# 확인하는 공용 함수. 체인 ⑤·단독 ⑤·Set-CompletedStageApprovalsSuperseded·Get-ChainDispositionState가
# qa-verdict.json보다 먼저 사용한다. 둘 중 하나만 있으면 Valid=$false(fail-closed).
function Test-QaQuotaSkipEvidence {
    param(
        [string]$TaskId,
        [string]$LogDir,
        [string]$PacketPath
    )
    $result = [ordered]@{
        Valid = $false
        SkipFile = $false
        FilePresent = $false
        PacketMarker = $false
        PacketPath = $PacketPath
        SkipFilePath = $null
        Reason = $null
    }
    if ([string]::IsNullOrWhiteSpace($TaskId) -or [string]::IsNullOrWhiteSpace($LogDir)) {
        $result.Reason = 'missing taskId or logDir'
        return [pscustomobject]$result
    }
    $resolvedPacket = $PacketPath
    if ([string]::IsNullOrWhiteSpace($resolvedPacket)) {
        $briefsDir = Split-Path -Parent $LogDir
        if (-not [string]::IsNullOrWhiteSpace($briefsDir)) {
            foreach ($sub in @('packets', 'archive')) {
                $dir = Join-Path $briefsDir $sub
                if (Test-Path -LiteralPath $dir) {
                    $found = @(Get-ChildItem -LiteralPath $dir -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue | Select-Object -First 1)
                    if ($found.Count -gt 0) { $resolvedPacket = $found[0].FullName; break }
                }
            }
        }
    }
    $result.PacketPath = $resolvedPacket
    if (-not [string]::IsNullOrWhiteSpace($resolvedPacket) -and (Test-Path -LiteralPath $resolvedPacket)) {
        try {
            $text = Get-Content -LiteralPath $resolvedPacket -Raw -Encoding UTF8
            $sectionMatch = [regex]::Match($text, '(?ms)^##\s+Pipeline Status\s*$\r?\n(.*?)(?=^##\s+|\z)')
            if ($sectionMatch.Success) {
                $section = $sectionMatch.Groups[1].Value
                if ($section -match '(?m)^\s*-\s*\[[xX]\][^\r\n]*④[^\r\n]*QA\s*생략\s*—\s*쿼터\s*소진') {
                    $result.PacketMarker = $true
                }
            }
        } catch { }
    }
    $skipPath = Join-Path $LogDir "$TaskId-qa-skip.json"
    $result.SkipFilePath = $skipPath
    if (Test-Path -LiteralPath $skipPath) {
        $result.FilePresent = $true
        try {
            $skipJson = Get-Content -LiteralPath $skipPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
            if ($skipJson -is [pscustomobject] -and $skipJson.schemaVersion -eq 1 -and [string]$skipJson.taskId -eq $TaskId -and $skipJson.stage -eq 'qa' -and $skipJson.verdict -eq 'skipped_quota') {
                $result.SkipFile = $true
            }
        } catch { $result.SkipFile = $false }
    }
    $result.Valid = ($result.SkipFile -and $result.PacketMarker)
    if (-not $result.Valid) {
        if (-not $result.SkipFile -and -not $result.PacketMarker) { $result.Reason = 'missing both skip file and packet marker' }
        elseif (-not $result.SkipFile) { $result.Reason = 'missing skip file' }
        else { $result.Reason = 'missing packet marker' }
    }
    return [pscustomobject]$result
}

function Clear-QaQuotaSkipFailureMarker {
    param([string]$TaskId, [string]$LogDir)
    if ([string]::IsNullOrWhiteSpace($TaskId) -or [string]::IsNullOrWhiteSpace($LogDir)) { return }
    $marker = Join-Path $LogDir ".dispatch-failed-$TaskId-qa"
    if (Test-Path -LiteralPath $marker) {
        Remove-Item -LiteralPath $marker -Force -ErrorAction SilentlyContinue
    }
}

function Write-SyntheticQaVerdict {
    param([string]$Stage, [object]$Result, [int]$CycleNumber)
    if ($Stage -ne 'qa') { return }
    $verdictRel = $StageConfig['qa'].VerdictFile
    $verdictAbs = Resolve-RepoPath $verdictRel
    if (Test-Path -LiteralPath $verdictAbs) { return }
    # CFG066 Done When 2: fail-open → fail-closed. verify 종료 코드만으로 pass를 합성하지 않는다.
    # QA 모델이 실제로 검토하지 않아도 pass가 만들어지는 결함을 차단한다.
    # CFG037/CFG038의 합성 원장·QA 무판단 집계 계약은 보존한다(synthetic/syntheticReason/findingsUnmeasured 필드 유지).
    $verdictValue = 'blocked'
    $reasonText = 'QA stage completed but no verdict file was written by the model'
    if ($Result.Success) {
        $reasonText = 'QA stage succeeded (verify passed) but model did not write verdict file — synthetic blocked recorded by harness (fail-closed: no actual QA judgment)'
    } elseif ($Result.FailureReason) {
        $reasonText = [string]$Result.FailureReason
    }
    $value = [ordered]@{
        schemaVersion = 2
        taskId = $TaskId
        stage = 'qa'
        cycle = $CycleNumber
        verdict = $verdictValue
        reason = $reasonText
        doneWhen = @()
        findings = @()
        # CFG038: 합성 pass는 findings:[] 로 "무결함"으로 오독될 수 있으므로, 집계기가
        # "결함 없음"과 "모델이 기록하지 않음"을 구분하도록 측정 불가 플래그를 남긴다.
        findingsUnmeasured = $true
        synthetic = $true
        syntheticReason = 'model did not write qa-verdict.json; harness recorded outcome'
        observedAt = [datetime]::UtcNow.ToString('o')
    }
    Write-AtomicJson -Path $verdictAbs -Value $value -Depth 6
    Write-Log "⚠️ [qa] 합성 qa-verdict 기록: verdict=$verdictValue ($reasonText)" WARN
}

# CFG037: 모든 QA 라운드에서 qa-ledger.json이 작성되도록 한다.
# 기존 Record-StageAttempt는 실패만 기록하므로, 성공 라운드에서는 ledger가 작성되지 않았다
# (실측: 589개 로그 중 qa-ledger.json 2개뿐). 이 함수가 성공·실패 모두에서 ledger를 보장한다.

function Ensure-QaLedger {
    param([string]$Stage, [object]$Result)
    if ($Stage -ne 'qa') { return }
    $ledger = Read-StageLedger -Stage 'qa'
    $hasEntries = @($ledger.attempts.psobject.Properties).Count -gt 0
    if (-not $hasEntries) {
        $outcome = if ($Result.Success) { 'ok' } else { 'qa_failed' }
        $sig = "success:qa:$outcome"
        $rec = Record-StageAttempt -Stage 'qa' -Signature $sig -FailureClass 'transient'
    }
}

# CFG027: 구조적 원인 수정을 확인한 뒤 원장을 감사 가능하게 초기화하는 유일한 공식 경로.
# 이전에는 CFG025 QA 원장을 Write 툴로 직접 덮어쓰는 수동 워크어라운드가 두 번 반복됐다 —
# 사유 없는 초기화를 막기 위해 -ResetReason을 필수로 요구하고 초기화 이력을 별도 로그에 남긴다.

function Set-CompletedStageApprovalsSuperseded {
    param([object]$PipelineStatus, [string]$Evidence)
    if ($null -eq $PipelineStatus -or -not $PipelineStatus.HasPipelineStatus) { return @() }
    $logDirAbs = Resolve-RepoPath $LogDir
    if (-not (Test-Path -LiteralPath $logDirAbs)) { return @() }
    $updated = @()
    foreach ($recordFile in @(Get-ChildItem -LiteralPath $logDirAbs -Filter "$TaskId-*-cycle*-approval.json" -File -ErrorAction SilentlyContinue)) {
        try {
            $record = Get-Content -LiteralPath $recordFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($record.status -ne 'pending') { continue }
            $indexes = Get-StagePipelineIndexes -Stage ([string]$record.stage)
            if ($indexes.Count -eq 0) { continue }
            $stageItems = @($PipelineStatus.Items | Where-Object { $indexes -contains $_.Index })
            if ($stageItems.Count -eq 0 -or @($stageItems | Where-Object { -not $_.Checked }).Count -gt 0) { continue }
            # QA completion has an independent durable gate. A mistakenly checked packet alone
            # must never suppress a genuine approval request.
            if ($record.stage -eq 'qa' -and -not (Test-QaVerdict -QaDispatchedAt $null)) {
                $skipEvidence = Test-QaQuotaSkipEvidence -TaskId $TaskId -LogDir $LogDir -PacketPath ([string]$Evidence)
                if (-not $skipEvidence.Valid) { continue }
            }
            $record.status = 'superseded'
            $record | Add-Member -NotePropertyName supersededAt -NotePropertyValue ([datetime]::UtcNow.ToString('o')) -Force
            $record | Add-Member -NotePropertyName supersededReason -NotePropertyValue 'packet stage completed; durable pipeline state outranks the pending runtime artifact' -Force
            $record | Add-Member -NotePropertyName supersededByEvidence -NotePropertyValue $Evidence -Force
            Write-AtomicJson -Path $recordFile.FullName -Value $record -Depth 8
            $updated += $recordFile.FullName
            Write-Log "✅ [$TaskId/$($record.stage)] 완료된 패킷 단계의 pending 승인 기록을 superseded 처리: $($recordFile.Name)" SUCCESS
        } catch {
            Write-Log "승인 기록 supersede 실패($($recordFile.FullName)): $($_.Exception.Message)" WARN
        }
    }
    return $updated
}


function Test-RequestedPipelineStage {
    param([string]$Stage, [string]$PacketPath)
    $status = Get-PacketPipelineStatus -PacketPath $PacketPath
    if (-not $status.HasPipelineStatus -or $status.Items.Count -eq 0) { return }
    $expected = Get-StagePipelineIndexes -Stage $Stage
    if ($null -eq $status.FirstUnchecked) {
        Write-Log "⚠️ [$Stage] 패킷 상태 경고 — 이미 완료된 단계를 재실행합니다" WARN
        return
    }
    if ($expected -contains $status.FirstUnchecked.Index) { return }
    $requested = @($status.Items | Where-Object { $expected -contains $_.Index } | Select-Object -First 1)
    if ($requested.Count -gt 0 -and $requested[0].Checked) {
        Write-Log "⚠️ [$Stage] 패킷 상태 경고 — 이미 완료된 단계를 재실행합니다: $($requested[0].Label)" WARN
    } else {
        Write-Log "⚠️ [$Stage] 패킷 상태 경고 — 선행 단계 $($status.FirstUnchecked.Index) 미완료: $($status.FirstUnchecked.Label)" WARN
    }
}


function Test-PipelineStageUpdated {
    param([string]$Stage, [string]$PacketPath)
    $status = Get-PacketPipelineStatus -PacketPath $PacketPath
    if (-not $status.HasPipelineStatus -or $status.Items.Count -eq 0) { return }
    $expected = Get-StagePipelineIndexes -Stage $Stage
    $unchecked = @($status.Items | Where-Object { $expected -contains $_.Index -and -not $_.Checked })
    if ($unchecked.Count -eq 0) { return }
    $labels = ($unchecked | ForEach-Object { $_.Label }) -join '; '
    Write-Log "⚠️ [$Stage] 성공했지만 패킷 Pipeline Status가 갱신되지 않았습니다 — 하네스가 대신 체크합니다: $labels" WARN
    # CFG027: 구현 에이전트가 체크박스 갱신을 누락해도 파이프라인이 실구현 상태와 어긋나지 않도록,
    # 하네스가 이미 확보한 "단계 성공(verify.ps1 통과)" 근거로 대신 체크한다 — WARN만 남기고 방치하지 않는다.
    $indexes = @($unchecked | ForEach-Object { [int]$_.Index })
    $updated = Set-PacketCheckboxes -PacketPath $PacketPath -Indexes $indexes -Annotation "(자동 갱신 — 하네스가 $Stage 단계 성공 확인 후 대신 체크, 구현 에이전트 누락분)"
    # CFG038: ④(QA)를 하네스가 대신 체크했으면 'QA 판단 없음'을 verdict에 남긴다 — QA가 아무
    # 판단도 쓰지 않아도 pass와 구분되도록(실측 CFG028·CFG032·CFG035).
    if ($Stage -eq 'qa') { Set-QaVerdictStageHarnessFlag -CheckedIndexes $indexes }
    if ($updated) { Write-Log "✅ [$Stage] Pipeline Status 자동 갱신 완료" SUCCESS }
}

# CFG038: 하네스가 ④(QA) 체크박스를 대신 체크한 경우, verdict에 stageCheckedByHarness=true 를 남긴다.
# verdict가 있으면 그 안에, 없으면 별도 상태 파일(.agents/briefs/logs/$TaskId-qa-stage-checked.json)에 기록한다.

function Set-QaVerdictStageHarnessFlag {
    param([int[]]$CheckedIndexes)
    if (4 -notin $CheckedIndexes) { return }
    $verdictRel = $StageConfig['qa'].VerdictFile
    $verdictAbs = Resolve-RepoPath $verdictRel
    if (Test-Path -LiteralPath $verdictAbs) {
        try {
            Write-AtomicRMW -Path $verdictAbs -Transform {
                param($obj)
                if ($null -eq $obj) { $obj = [ordered]@{} }
                $obj | Add-Member -NotePropertyName stageCheckedByHarness -NotePropertyValue $true -Force
                return $obj
            } -Depth 8
            Write-Log "⚠️ [qa] verdict에 stageCheckedByHarness=true 기록 — 하네스가 ④를 대신 체크했습니다" WARN
        } catch {
            Write-Log "[qa] stageCheckedByHarness 기록 실패($verdictAbs): $($_.Exception.Message)" WARN
        }
    } else {
        $stateAbs = Resolve-RepoPath "$LogDir/$TaskId-qa-stage-checked.json"
        $state = [ordered]@{ schemaVersion = 1; taskId = $TaskId; stage = 'qa'; stageCheckedByHarness = $true; checkedAt = [datetime]::UtcNow.ToString('o') }
        Write-AtomicJson -Path $stateAbs -Value $state -Depth 4
        Write-Log "⚠️ [qa] verdict 부재 — 별도 상태 파일에 stageCheckedByHarness=true 기록" WARN
    }
}

# CFG026: 착수 컨텍스트 바이트 수 측정. 모델이 실제로 로드하는 문서(전역 CLAUDE.md, 프로젝트
# CLAUDE.md, 라우터, 패킷 전문, Required Reading)와 DefaultPrompt의 합산 바이트를 잰다.
# 측정 자체가 컨텍스트를 늘리지 않도록, 이미 존재하는 파일의 크기만 읽는다.

function Repair-QaVerdictStageCycle {
    param([string]$VerdictPath, [object]$VerdictObj, [int]$ExpectedCycle)
    $actualStage = 'qa'
    $actualCycle = $null
    if ($ExpectedCycle -ge 0) {
        $actualCycle = $ExpectedCycle
    } else {
        $statePath = Resolve-RepoPath "$LogDir/$TaskId-stage-state.json"
        try {
            if (Test-Path -LiteralPath $statePath) {
                $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ([string]$state.stage -eq 'qa') {
                    $parsedCycle = 0
                    if ([int]::TryParse([string]$state.cycle, [ref]$parsedCycle)) {
                        $actualCycle = $parsedCycle
                    }
                }
            }
        } catch { }
    }
    # verdict는 Set-QaVerdictStageHarnessFlag/treeHash 봉인 경로와 공유된다. 호출자가
    # 읽어 온 $VerdictObj를 다시 쓰면 그 사이 추가된 필드를 잃을 수 있으므로, 파일 안의
    # 최신 객체를 같은 path RMW mutex 아래에서 보정한다.
    $changed = $false
    $script:cfg073RepairChanged = $false
    Write-AtomicRMW -Path $VerdictPath -Transform {
        param($current)
        if ($null -eq $current) { return $null }
        $currentStage = if ($current.PSObject.Properties.Name -contains 'stage') { [string]$current.stage } else { $null }
        if ($currentStage -ne $actualStage) {
            $current | Add-Member -NotePropertyName 'stage' -NotePropertyValue $actualStage -Force
            $script:cfg073RepairChanged = $true
        }
        if ($null -ne $actualCycle) {
            $currentCycle = $null
            if ($current.PSObject.Properties.Name -contains 'cycle') {
                $parsedCurrent = 0
                if ([int]::TryParse([string]$current.cycle, [ref]$parsedCurrent)) { $currentCycle = $parsedCurrent }
            }
            if ($null -eq $currentCycle -or $currentCycle -ne $actualCycle) {
                $current | Add-Member -NotePropertyName 'cycle' -NotePropertyValue $actualCycle -Force
                $script:cfg073RepairChanged = $true
            }
        }
        return $current
    } -Depth 8
    $changed = [bool]$script:cfg073RepairChanged
    Remove-Variable -Name cfg073RepairChanged -Scope Script -ErrorAction SilentlyContinue
    if ($changed) {
        Write-Log "✅ QA verdict stage/cycle 자동 보정 (stage=$actualStage, cycle=$actualCycle)" INFO
    }
    return $changed
}

# CFG077: taskId 자동 보정 — Validate-QaVerdict 호출 이전, Repair-QaVerdictStageCycle 직후.
# taskId가 없으면 디스패처가 이미 알고 있는 실제 값으로 채운다. taskId가 존재하지만 값이
# 다르면 보정하지 않는다(명백히 잘못된 값은 fail-closed로 거부 — CFG066 원칙 유지).

function Repair-QaVerdictTaskId {
    param([string]$VerdictPath, [string]$ExpectedTaskId)
    if ([string]::IsNullOrWhiteSpace($ExpectedTaskId)) { return $false }
    $currentObj = $null
    try {
        $currentObj = Get-Content -LiteralPath $VerdictPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return $false
    }
    if ($null -eq $currentObj) { return $false }
    $hasTaskId = $currentObj.PSObject.Properties.Name -contains 'taskId'
    if ($hasTaskId) { return $false }
    $script:cfg077RepairTaskIdChanged = $false
    Write-AtomicRMW -Path $VerdictPath -Transform {
        param($current)
        if ($null -eq $current) { return $null }
        if ($current.PSObject.Properties.Name -contains 'taskId') { return $current }
        $current | Add-Member -NotePropertyName 'taskId' -NotePropertyValue $ExpectedTaskId -Force
        $script:cfg077RepairTaskIdChanged = $true
        return $current
    } -Depth 8
    $changed = [bool]$script:cfg077RepairTaskIdChanged
    Remove-Variable -Name cfg077RepairTaskIdChanged -Scope Script -ErrorAction SilentlyContinue
    if ($changed) {
        Write-Log "✅ QA verdict taskId 자동 보정 (taskId=$ExpectedTaskId)" INFO
    }
    return $changed
}

# CFG066 Done When 1: QA 판정 심층 검증. Test-QaVerdict가 파일 존재·시각만 보던 것을
# doneWhen 모순·taskId/stage/cycle 일치·스키마 허용 목록·satisfied boolean·필수 ID 누락·중복·
# Git 지문·{verdict:"pass"}만으로 된 산출물 거부까지 확장한다.

function Validate-QaVerdict {
    param([object]$VerdictObj, [string]$ExpectedTaskId, [string]$ExpectedStage, [int]$ExpectedCycle, [switch]$SkipWorktreeFingerprint, [object]$PrecomputedTreeState = $null)
    $reasons = @()
    if ($null -eq $VerdictObj) { return @{ Valid = $false; Reasons = @('verdict object is null') } }

    # 스키마 버전 허용 목록
    $allowedSchemas = @(2, 3)
    $schemaVal = 0
    $hasSchema = $false
    if ($VerdictObj.PSObject.Properties.Name -contains 'schemaVersion') {
        $hasSchema = [int]::TryParse([string]$VerdictObj.schemaVersion, [ref]$schemaVal)
    }
    if (-not $hasSchema -or $allowedSchemas -notcontains $schemaVal) {
        $reasons += "schemaVersion missing or not in allowed list ($($allowedSchemas -join ','))"
    }

    # {verdict:"pass"}만 있는 산출물 거부 — doneWhen·findings 등 필수 필드 없이 verdict alone은 인정하지 않는다.
    $propNames = @($VerdictObj.PSObject.Properties.Name)
    if ($propNames.Count -le 1 -and $propNames -contains 'verdict') {
        $reasons += 'verdict-only output is not accepted; doneWhen and findings fields are required'
    }

    # taskId·stage·cycle 일치
    if ($VerdictObj.PSObject.Properties.Name -contains 'taskId') {
        if ([string]$VerdictObj.taskId -ne $ExpectedTaskId) {
            $reasons += "taskId mismatch: expected=$ExpectedTaskId actual=$($VerdictObj.taskId)"
        }
    } else {
        $reasons += 'taskId field missing'
    }
    if ($VerdictObj.PSObject.Properties.Name -contains 'stage') {
        if ([string]$VerdictObj.stage -ne $ExpectedStage) {
            $reasons += "stage mismatch: expected=$ExpectedStage actual=$($VerdictObj.stage)"
        }
    } else {
        $reasons += 'stage field missing'
    }
    if ($VerdictObj.PSObject.Properties.Name -contains 'cycle') {
        $verdictCycle = 0
        if (-not [int]::TryParse([string]$VerdictObj.cycle, [ref]$verdictCycle) -or $verdictCycle -ne $ExpectedCycle) {
            $reasons += "cycle mismatch: expected=$ExpectedCycle actual=$($VerdictObj.cycle)"
        }
    } else {
        $reasons += 'cycle field missing'
    }

    # doneWhen 검사: satisfied가 boolean이 아닌 값 거부, 하나라도 false면 verdict=pass 차단
    $seenItems = @{}
    if ($VerdictObj.PSObject.Properties.Name -contains 'doneWhen') {
        $doneWhenArr = @($VerdictObj.doneWhen)
        foreach ($dw in $doneWhenArr) {
            $itemId = $null
            if ($null -eq $dw) {
                $reasons += 'doneWhen contains null item'
                continue
            }
            if ($dw.PSObject.Properties.Name -contains 'item') { $itemId = [string]$dw.item }
            if ([string]::IsNullOrWhiteSpace($itemId)) { $reasons += 'doneWhen item field missing or empty' }
            if ($itemId -and $seenItems.ContainsKey($itemId)) {
                $reasons += "duplicate doneWhen item: $itemId"
            }
            if ($itemId) { $seenItems[$itemId] = $true }
            if ($dw.PSObject.Properties.Name -contains 'satisfied') {
                $satVal = $dw.satisfied
                if ($satVal -isnot [bool]) {
                    $reasons += "doneWhen.satisfied is not boolean for item=$itemId (value=$satVal, type=$($satVal.GetType().Name))"
                } elseif ($satVal -eq $false -and [string]$VerdictObj.verdict -eq 'pass') {
                    $reasons += "contradiction: verdict=pass but doneWhen.satisfied=false for item=$itemId"
                }
            } else {
                $reasons += "doneWhen.satisfied field missing for item=$itemId"
            }
        }
    } else {
        $reasons += 'doneWhen field missing'
    }

    # findings 필수 ID 누락·중복 검사
    if ($VerdictObj.PSObject.Properties.Name -contains 'findings') {
        $findingsArr = @($VerdictObj.findings)
        $seenIds = @{}
        foreach ($f in $findingsArr) {
            if ($f.PSObject.Properties.Name -contains 'id') {
                $fid = [string]$f.id
                if ($seenIds.ContainsKey($fid)) {
                    $reasons += "duplicate finding id: $fid"
                }
                $seenIds[$fid] = $true
            } else {
                $reasons += 'finding missing required id field'
            }
        }
    } else {
        $reasons += 'findings field missing'
    }

    # QA가 검토한 작업 트리 지문을 반드시 묶는다. HEAD만 비교하면 같은 커밋에서
    # uncommitted 변경 후 오래된 pass가 재사용될 수 있으므로 Get-TreeState의 내용 지문을 쓴다.
    # CFG078: 체인 완료 판정(Get-ChainDispositionState)처럼 QA 시점 이후 Integration이 작업 트리를
    # 커밋해 지문이 당연히 달라지는 소비자는 -SkipWorktreeFingerprint로 이 최신성 검사만 건너뛴다.
    # 판정 내용의 무결성(schema·taskId·stage·cycle·doneWhen·findings)은 그대로 검증한다.
    if (-not $SkipWorktreeFingerprint) {
        if ($VerdictObj.PSObject.Properties.Name -notcontains 'treeHash' -or [string]::IsNullOrWhiteSpace([string]$VerdictObj.treeHash)) {
            $reasons += 'treeHash field missing'
        } else {
            # CFG-BL-055: 방금 봉인한 값과 비교할 때는 그 봉인에 쓴 지문을 그대로 재사용한다.
            # 여기서 Get-TreeState를 다시 부르면, 봉인~검증 사이에 하네스 자신의 로그·체크박스
            # 기록만으로도 지문이 바뀌어 최초 봉인 시점부터 항상 mismatch가 뜨는 경쟁 조건이 된다.
            $treeState = if ($null -ne $PrecomputedTreeState) { $PrecomputedTreeState } else { Get-TreeState }
            if ($null -eq $treeState -or -not $treeState.FingerprintOk) {
                $reasons += 'current worktree fingerprint could not be computed'
            } elseif ([string]$VerdictObj.treeHash -ne [string]$treeState.Fingerprint) {
                $reasons += "treeHash mismatch: verdict=$($VerdictObj.treeHash) current=$($treeState.Fingerprint)"
            }
        }
    }

    return @{ Valid = ($reasons.Count -eq 0); Reasons = $reasons }
}

# ④ QA verdict 게이트: 이번 실행에서 새로 쓴 verdict가 pass일 때만 ⑤ 진행.
# CFG066: Validate-QaVerdict로 판정 내용의 모순·일치성까지 검증한다.

# CFG131: Integration 성공 판정 게이트 — 순수 함수(전역 상태·로그 없이 경로만 입력).
# verify 통과만으로 ⑤를 성공 처리하면, Integration이 blocked를 선언해도 하네스가 ⑤ 체크·아카이브·
# 완료 커밋을 진행한다(SOMT SM001/SM005 재현). 이번 attempt에서 새로 쓴 verdict의 verdict='pass'가
# 완료 정리의 필요 조건이다. 판정 순서: missing → stale → parse/verdict(스펙 P2).
# P3: verdict=pass라도 이번 attempt에서 갱신된 findings의 high/critical(RESOLVED/OBSERVED,
# fixedInQa=false)은 차단하지 않고 WARN만 남긴다 — Integration이 직접 고친 결함도 findings에 남기 때문.
# 반환: @{ Pass; Reason; Warnings }
function Test-IntegrationVerdictGate {
    param(
        [string]$VerdictPath,
        [string]$FindingsPath,
        [datetime]$StartedAt
    )
    $warnings = @()
    if ([string]::IsNullOrWhiteSpace($VerdictPath) -or -not (Test-Path -LiteralPath $VerdictPath)) {
        return @{ Pass = $false; Reason = "missing: integration verdict file not found ($VerdictPath)"; Warnings = $warnings }
    }
    $verdictItem = $null
    try { $verdictItem = Get-Item -LiteralPath $VerdictPath -ErrorAction Stop } catch {
        return @{ Pass = $false; Reason = "missing: integration verdict unreadable ($VerdictPath): $($_.Exception.Message)"; Warnings = $warnings }
    }
    # R1: 신선도는 성공 attempt의 시작 시각을 UTC로 비교한다(LastWriteTime Kind 혼용 9시간 오차 방지).
    if ($StartedAt -ne [datetime]::MinValue) {
        $writtenUtc = $verdictItem.LastWriteTimeUtc
        $startedUtc = $StartedAt.ToUniversalTime()
        if ($writtenUtc -lt $startedUtc) {
            return @{ Pass = $false; Reason = "stale: integration verdict is older than attempt start ($($writtenUtc.ToString('o')) < $($startedUtc.ToString('o')))"; Warnings = $warnings }
        }
    }
    $verdictObj = $null
    try {
        $verdictObj = Get-Content -LiteralPath $VerdictPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return @{ Pass = $false; Reason = "invalid: integration verdict JSON unreadable: $($_.Exception.Message)"; Warnings = $warnings }
    }
    if ($null -eq $verdictObj -or $verdictObj -isnot [pscustomobject] -or ($verdictObj.PSObject.Properties.Name -notcontains 'verdict')) {
        return @{ Pass = $false; Reason = 'invalid: integration verdict JSON is empty or missing verdict field'; Warnings = $warnings }
    }
    $verdictValue = [string]$verdictObj.verdict
    $reasonText = [string]$verdictObj.reason
    if ($verdictValue -ne 'pass') {
        $detail = if ([string]::IsNullOrWhiteSpace($reasonText)) { '' } else { ": $reasonText" }
        return @{ Pass = $false; Reason = "blocked: verdict=$verdictValue$detail"; Warnings = $warnings }
    }
    # P3 보조 근거 — findings 파일도 이번 attempt에서 갱신된 것만 본다.
    if (-not [string]::IsNullOrWhiteSpace($FindingsPath) -and (Test-Path -LiteralPath $FindingsPath)) {
        try {
            $findingsItem = Get-Item -LiteralPath $FindingsPath -ErrorAction Stop
            $findingsFresh = $true
            if ($StartedAt -ne [datetime]::MinValue) { $findingsFresh = $findingsItem.LastWriteTimeUtc -ge $StartedAt.ToUniversalTime() }
            if ($findingsFresh) {
                $findingsObj = Get-Content -LiteralPath $FindingsPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                $ids = @()
                foreach ($f in @($findingsObj.findings)) {
                    if ($null -eq $f) { continue }
                    $sev = ([string]$f.severity).Trim().ToLowerInvariant()
                    $tier = ([string]$f.confidenceTier).Trim().ToUpperInvariant()
                    if (($sev -ne 'high' -and $sev -ne 'critical') -or ($tier -ne 'RESOLVED' -and $tier -ne 'OBSERVED')) { continue }
                    $fixedInQa = $false
                    if ($f.fixedInQa -is [bool]) { $fixedInQa = [bool]$f.fixedInQa }
                    else { $fixedInQa = ((([string]$f.fixedInQa).Trim()).ToLowerInvariant() -eq 'true') }
                    if (-not $fixedInQa) {
                        $fid = ([string]$f.id).Trim()
                        if ([string]::IsNullOrWhiteSpace($fid)) { $fid = '(no-id)' }
                        $ids += $fid
                    }
                }
                if ($ids.Count -gt 0) {
                    $warnings += "⚠️ Integration이 수정했는지 확인 필요: $($ids -join ', ')"
                }
            }
        } catch { }
    }
    return @{ Pass = $true; Reason = 'pass'; Warnings = $warnings }
}

# CFG134(P3/R4): 자기 패킷(auto-heal 허용 대상) 판정. 세 조건을 모두 만족해야 한다:
#  (a) 파일명 첫 토큰(($name -split '-')[0])의 Get-NormalizedTaskId가 기대 TaskId와 정확히 일치
#      (StartsWith 금지 — CFG1과 CFG10 구분), (b) .agents/briefs/packets/ 바로 아래(archive·하위
#      디렉터리 제외), (c) 실제 존재하는 파일(삭제 D 제외).
function Test-QaSelfPacketPath {
    param([string]$TaskId, [string]$ChangedPath)
    if ([string]::IsNullOrWhiteSpace($TaskId) -or [string]::IsNullOrWhiteSpace($ChangedPath)) { return $false }
    $norm = [string]$ChangedPath -replace '\\', '/'
    $prefix = '.agents/briefs/packets/'
    if (-not $norm.StartsWith($prefix)) { return $false }
    $name = $norm.Substring($prefix.Length)
    if ($name -match '/') { return $false }
    if (-not $name.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase) -or ($name -notlike '*-*.md')) { return $false }
    $prefixToken = ($name -split '-')[0]
    if ((Get-NormalizedTaskId -TaskId $prefixToken) -ne (Get-NormalizedTaskId -TaskId $TaskId)) { return $false }
    $abs = Resolve-RepoPath $norm
    if ([string]::IsNullOrWhiteSpace($abs) -or -not (Test-Path -LiteralPath $abs -PathType Leaf)) { return $false }
    return $true
}

# CFG134(R4c): 자기 패킷의 제어 지문 — Get-RuntimeRoleBinding·Get-PacketScopePaths·
# Get-PacketGateTier 결과를 정렬·직렬화한 SHA256. 패킷을 찾지 못하면 $null을 돌려주고
# 호출부는 자기 패킷 변경 허용을 거부한다(fail-closed).
function Get-QaPacketControlFingerprint {
    param([string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($TaskId)) { return $null }
    $norm = Get-NormalizedTaskId -TaskId $TaskId
    $packetDir = Resolve-RepoPath '.agents/briefs/packets'
    if ([string]::IsNullOrWhiteSpace($packetDir) -or -not (Test-Path -LiteralPath $packetDir)) { return $null }
    $packet = $null
    foreach ($f in @(Get-ChildItem -LiteralPath $packetDir -File -Filter '*.md' -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $prefixToken = ($f.BaseName -split '-')[0]
        if ((Get-NormalizedTaskId -TaskId $prefixToken) -eq $norm) { $packet = $f; break }
    }
    if ($null -eq $packet) { return $null }
    $parts = New-Object System.Collections.Generic.List[string]
    try {
        $binding = Get-RuntimeRoleBinding -PacketPath $packet.FullName
        if ($null -ne $binding) {
            foreach ($p in @($binding.PSObject.Properties)) {
                if ($null -ne $p.Value -and -not [string]::IsNullOrEmpty([string]$p.Value)) {
                    $parts.Add("binding:$($p.Name)=$($p.Value)")
                }
            }
        }
    } catch { return $null }
    try {
        $scope = Get-PacketScopePaths -PacketPath $packet.FullName
        if ($null -ne $scope) {
            $scopeSorted = (@($scope) | Sort-Object) -join '|'
            $parts.Add('scope:' + $scopeSorted)
        }
    } catch { return $null }
    try {
        $tier = Get-PacketGateTier -PacketPath $packet.FullName
        $parts.Add("gateTier:$tier")
    } catch { return $null }
    if ($parts.Count -eq 0) { return $null }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '')
    } finally { $sha.Dispose() }
}

function Test-QaVerdict {
    param([object]$QaDispatchedAt, [int]$ExpectedCycle = -1, [string]$SealReason, $AbnormalExitCode)
    $rel = $StageConfig['qa'].VerdictFile
    $vf = Resolve-RepoPath $rel
    if (-not (Test-Path $vf)) {
        Write-Log "⚠️ QA verdict 파일 없음($rel) — 안전상 ⑤ 중단" ERROR
        return $false
    }
    # 디스패치 이후에 쓰인 파일만 인정 — 이전 실행이 남긴 pass의 재사용을 막는다.
    if ($null -ne $QaDispatchedAt) {
        $written = (Get-Item $vf).LastWriteTime
        if ($written -lt $QaDispatchedAt) {
            Write-Log "⚠️ QA verdict가 이번 실행 이전 것($written < $QaDispatchedAt) — 이번 QA는 판정을 남기지 않았다. 안전상 ⑤ 중단" ERROR
            return $false
        }
    }
    $verdictObj = $null
    try {
        $verdictObj = Get-Content $vf -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "⚠️ QA verdict JSON 파싱 실패 — 안전상 ⑤ 중단" ERROR
        return $false
    }
    # CFG073: stage/cycle 자동 보정 — Validate-QaVerdict 호출 이전, treeHash 봉인 이전.
    # 이 두 필드만 수정하며, 다른 필드(taskId·schemaVersion·findings 등)는 절대 건드리지 않는다.
    Repair-QaVerdictStageCycle -VerdictPath $vf -VerdictObj $verdictObj -ExpectedCycle $ExpectedCycle | Out-Null
    # CFG077: taskId 자동 보정 — 누락만 채운다. 존재하지만 값이 다르면 보정하지 않는다(fail-closed).
    Repair-QaVerdictTaskId -VerdictPath $vf -ExpectedTaskId $TaskId | Out-Null
    $verdictObj = Get-Content -LiteralPath $vf -Raw -Encoding UTF8 | ConvertFrom-Json
    $verdictValue = [string]$verdictObj.verdict

    # CFG134(R2a): 방금 끝난 QA 직후($QaDispatchedAt 있음) 봉인 경로에서 verdict에 userOverride가
    # 이미 있으면 에이전트가 심어 둔 것이다 — QA 실행 중에는 사람 액션이 있을 수 없으므로
    # fail-closed로 차단한다. 봉인 계열 필드를 어떤 것도 쓰지 않고 즉시 중단한다.
    $overrideAccepted = $false
    if ($verdictObj.PSObject.Properties.Name -contains 'userOverride' -and $null -ne $verdictObj.userOverride) {
        if ($null -ne $QaDispatchedAt) {
            Write-Log '⚠️ 신규 QA verdict에 userOverride가 이미 있습니다 — QA 실행 중에는 사람 해제 액션이 있을 수 없으므로 fail-closed 차단' ERROR
            return $false
        }
    }

    # 현 QA 실행이 막 끝났을 때에만 하네스가 실제 작업 트리 지문을 봉인한다.
    # 기존 산출물(Integration 단독 실행 등)은 절대 보완하지 않아, 오래된 pass를 새 상태에 재사용할 수 없다.
    # CFG082(CFG-BL-054): 봉인 대상은 pass에 한정하지 않는다. Validate-QaVerdict는 verdict 값과 무관하게
    # treeHash를 요구하므로 blocked 등 다른 판정도 봉인해야 심층 검증이 "treeHash field missing"으로
    # 추가 실패하지 않고, blocked 판정 시점의 실제 작업 트리 상태가 남아 stale 여부를 구조적으로
    # 판별할 수 있다. 봉인은 메타데이터 보강일 뿐 verdict 판정 내용은 바꾸지 않는다.
    # CFG-BL-055: 이번 호출에서 직접 봉인했다면 그 스냅샷을 아래 Validate-QaVerdict에 그대로
    # 넘겨, 봉인과 검증이 서로 다른 시점의 Get-TreeState를 비교하는 경쟁 조건을 없앤다.
    # CFG086(CFG-BL-061): 봉인은 하네스 소유다. 이번 QA 실행이 막 끝난 직후(-QaDispatchedAt 제공 +
    # 위 신선도 검사 통과)라면, QA 에이전트가 verdict에 스스로 써 넣은 treeHash가 있어도 항상 현재
    # 작업 트리 지문으로 덮어쓴다. 에이전트가 쓴 값은 하네스가 검증할 근거가 없고, 그 값을 그대로
    # 믿으면 에이전트가 treeHash를 쓴 뒤 추적 파일을 더 고친 경우 ⑤ 직전 mismatch로 체인이 멈춘다.
    # $QaDispatchedAt -eq $null(⑤ preflight, 단독 조회) 경로는 절대 봉인하지 않는다 — 오래된 verdict에
    # 새 지문을 씌우는 우회로를 만들지 않는 것이 핵심 불변 조건이다.
    $sealedTreeState = $null
    if ($null -ne $QaDispatchedAt) {
        $treeState = Get-TreeState
        if ($treeState -and $treeState.FingerprintOk) {
            # CFG134(R4a): 봉인 시 HEAD 커밋과 자기 패킷 제어 지문을 함께 기록한다 — auto-heal이
            # 자기 패킷 변경을 허용하기 위한 두 근거(R4b/c). 제어 지문은 패킷을 찾지 못하면 생략한다.
            $sealHeadCommit = [string]$treeState.Head
            $sealControlHash = Get-QaPacketControlFingerprint -TaskId $TaskId
            # 다른 하네스 경로(Set-QaVerdictStageHarnessFlag 등)가 verdict를 동시에 보강할 수
            # 있으므로, treeHash 봉인도 반드시 동일한 path 단위 RMW mutex 안에서 수행한다.
            # 여기서 일반 원자 쓰기를 쓰면, 이미 읽어 둔 $verdictObj가 동시 갱신 필드를 덮어쓸 수 있다.
            $script:cfg086AgentTreeHash = $null
            Write-AtomicRMW -Path $vf -Transform {
                param($current)
                if ($null -eq $current) { return $null }
                $fingerprint = [string]$treeState.Fingerprint
                $changed = $false
                $hadTreeHash = ($current.PSObject.Properties.Name -contains 'treeHash' -and -not [string]::IsNullOrWhiteSpace([string]$current.treeHash))
                # 이미 하네스 지문과 같은 값이면 treeHash는 그대로 둔다(no-op). 없거나 다른 값이면 덮어쓴다.
                if (-not ($hadTreeHash -and [string]$current.treeHash -eq $fingerprint)) {
                    if ($hadTreeHash) {
                        # 에이전트가 써 넣은 원래 값을 감사용으로 보존한다.
                        $current | Add-Member -NotePropertyName agentTreeHash -NotePropertyValue ([string]$current.treeHash) -Force
                        $script:cfg086AgentTreeHash = [string]$current.treeHash
                    }
                    $current | Add-Member -NotePropertyName treeHash -NotePropertyValue $fingerprint -Force
                    # CFG134(R4a): treeHash를 실제로 쓸 때만 headCommit·packetControlHash를 함께 기록한다.
                    # treeHash가 이미 일치하는 no-op 봉인(CFG086 (e) 계약)은 어떤 바이트도 쓰지 않는다.
                    if (-not [string]::IsNullOrWhiteSpace($sealHeadCommit) -and [string]$current.headCommit -ne $sealHeadCommit) {
                        $current | Add-Member -NotePropertyName headCommit -NotePropertyValue $sealHeadCommit -Force
                    }
                    if (-not [string]::IsNullOrWhiteSpace($sealControlHash) -and [string]$current.packetControlHash -ne $sealControlHash) {
                        $current | Add-Member -NotePropertyName packetControlHash -NotePropertyValue $sealControlHash -Force
                    }
                    $changed = $true
                }
                # CFG090 Done When 3: 비정상 종료 뒤 인정된 완결은 봉인 사유와 원래 종료 코드를
                # 같은 RMW 안에서 남긴다. 판정 내용(verdict·findings·doneWhen·reason)은 건드리지 않는다.
                if (-not [string]::IsNullOrWhiteSpace($SealReason)) {
                    if ([string]$current.sealReason -ne $SealReason) {
                        $current | Add-Member -NotePropertyName sealReason -NotePropertyValue $SealReason -Force
                        $changed = $true
                    }
                }
                if ($null -ne $AbnormalExitCode) {
                    if ([string]$current.abnormalExitCode -ne ([string]$AbnormalExitCode)) {
                        $current | Add-Member -NotePropertyName abnormalExitCode -NotePropertyValue $AbnormalExitCode -Force
                        $changed = $true
                    }
                }
                if (-not $changed) { return $null }
                return $current
            } -Depth 8
            $replacedAgentTreeHash = [string]$script:cfg086AgentTreeHash
            Remove-Variable -Name cfg086AgentTreeHash -Scope Script -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($replacedAgentTreeHash)) {
                $agentPreview = $replacedAgentTreeHash.Substring(0, [Math]::Min(12, $replacedAgentTreeHash.Length))
                $fingerprintText = [string]$treeState.Fingerprint
                $sealedPreview = $fingerprintText.Substring(0, [Math]::Min(12, $fingerprintText.Length))
                Write-Log "QA 에이전트가 써 넣은 treeHash($agentPreview…)를 하네스 지문($sealedPreview…)으로 교체 — 봉인은 하네스 소유" WARN
            }
            # RMW 중 병행 보강된 필드까지 반영한 실제 파일을 이후 verdict 검증에 사용한다.
            $verdictObj = Get-Content -LiteralPath $vf -Raw -Encoding UTF8 | ConvertFrom-Json
            $verdictValue = [string]$verdictObj.verdict
            # 실제로 봉인된 값이 우리가 방금 계산한 스냅샷과 같을 때만 재사용한다 — 동시에 다른
            # 경로가 먼저 봉인했다면 그 값은 우리 $treeState와 다를 수 있으므로
            # Validate-QaVerdict가 다시 신선하게 계산하도록 둔다.
            if ([string]$verdictObj.treeHash -eq [string]$treeState.Fingerprint) {
                $sealedTreeState = $treeState
            }
        }
    }

    if ($ExpectedCycle -lt 0) {
        # 호출자가 방금 실행한 QA cycle을 모르는 일반 조회(예: Set-CompletedStageApprovalsSuperseded,
        # 통합 전 게이트)다. stage-state.json이 아직 'qa'를 가리키면 그 cycle을 신뢰하되, 파이프라인이
        # 이미 다음 단계로 넘어갔거나 상태 파일이 없어 외부 근거가 없으면 verdict 자신이 기록한 cycle을
        # 신뢰한다 — 무관한 단계로 전환됐다는 이유만으로 진짜 pass를 fail-closed 시키지 않는다.
        # cycle 필드 자체가 없는 verdict는 Validate-QaVerdict가 별도로 거부한다.
        $statePath = Resolve-RepoPath "$LogDir/$TaskId-stage-state.json"
        $stateCycle = -1
        try {
            $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $parsedStateCycle = 0
            if ([string]$state.stage -eq 'qa' -and [int]::TryParse([string]$state.cycle, [ref]$parsedStateCycle)) {
                $stateCycle = $parsedStateCycle
            }
        } catch { }
        if ($stateCycle -ge 0) {
            $ExpectedCycle = $stateCycle
        } else {
            $selfCycle = 0
            if ($verdictObj.PSObject.Properties.Name -contains 'cycle' -and [int]::TryParse([string]$verdictObj.cycle, [ref]$selfCycle)) {
                $ExpectedCycle = $selfCycle
            } else {
                Write-Log "⚠️ QA verdict의 기대 cycle을 읽을 수 없음 — 안전상 ⑤ 중단" ERROR
                return $false
            }
        }
    }

    # CFG066: 합성 pass 차단 — synthetic=true이면 실제 QA 판정이 아니다.
    if ([bool]$verdictObj.synthetic -eq $true -and $verdictValue -eq 'pass') {
        Write-Log "⚠️ QA verdict가 합성(synthetic=true)인데 pass — 실제 QA 판정 없으므로 ⑤ 중단" ERROR
        return $false
    }

    # CFG134(P4c/R2b): 확정된 $ExpectedCycle 기준으로 userOverride를 검증한다 — 감사 파일 부재·불일치·
    # synthetic·비-blocked verdict의 userOverride는 auto-heal 진입 전에 즉시 fail-closed 차단한다.
    if ($null -eq $QaDispatchedAt -and $verdictObj.PSObject.Properties.Name -contains 'userOverride' -and $null -ne $verdictObj.userOverride) {
        $overrideState = Test-QaUserOverrideValid -VerdictObj $verdictObj -ExpectedTaskId $TaskId -ExpectedCycle $ExpectedCycle -LogsDir $LogDir
        if (-not $overrideState.Valid) {
            Write-Log "⚠️ QA verdict userOverride 검증 실패($($overrideState.Reason)) — 안전상 ⑤ 중단" ERROR
            return $false
        }
        if ($verdictValue -eq 'blocked') {
            $overrideAccepted = $true
        }
    }

    # CFG066 Done When 1: 심층 검증
    $validation = Validate-QaVerdict -VerdictObj $verdictObj -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $ExpectedCycle -PrecomputedTreeState $sealedTreeState
    $autoHealed = $false
    if (-not $validation.Valid) {
        # CFG085(CFG-BL-059): 실패 사유가 정확히 treeHash mismatch 1건뿐일 때만, 그리고 실제 변경 파일이
        # 허용목록(하네스 자신의 라우터 자동 갱신)의 부분집합일 때만 그 자리에서 좁게 자동 재봉인한다.
        # 다른 사유가 하나라도 섞여 있으면 이 분기에 절대 들어가지 않는다.
        $autoHealReasons = @($validation.Reasons)
        if ($autoHealReasons.Count -eq 1 -and $autoHealReasons[0] -match '^treeHash mismatch:') {
            $healed = $false
            try {
                $healed = [bool](Invoke-QaVerdictScopedAutoHeal -VerdictPath $vf -ExpectedTaskId $TaskId -ExpectedCycle $ExpectedCycle)
            } catch {
                Write-Log "⚠️ QA verdict 자동 재봉인 중 예외 — 정규 fail-closed 경로로 폴백: $($_.Exception.Message)" WARN
                $healed = $false
            }
            if ($healed) {
                Clear-FailureMarker -Stage 'qa'
                $revalidatedObj = $null
                try { $revalidatedObj = Get-Content -LiteralPath $vf -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $revalidatedObj = $null }
                $revalidation = Validate-QaVerdict -VerdictObj $revalidatedObj -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $ExpectedCycle
                if ($revalidation.Valid) {
                    $verdictObj = $revalidatedObj
                    $verdictValue = [string]$revalidatedObj.verdict
                    $autoHealed = $true
                } else {
                    $validation = $revalidation
                }
            }
        }
        if (-not $autoHealed) {
            foreach ($r in $validation.Reasons) { Write-Log "⚠️ QA verdict 검증 실패: $r" ERROR }
            Write-Log "⚠️ QA verdict 심층 검증 실패($($validation.Reasons.Count)건) — 안전상 ⑤ 중단" ERROR
            # CFG086(CFG-BL-061): 재봉인 명령은 -Stage qa와 -Reason을 함께 줘야 실행된다. ⑤ 중단
            # 메시지가 이 조합을 안내하지 않아 1회 재호출이 필요했던 부수 증상을 없앤다.
            if (@($validation.Reasons) -match '^treeHash mismatch:') {
                Write-Log "💡 QA verdict treeHash 불일치 — 재봉인 명령: dispatch-with-hang-detect.ps1 -TaskId $TaskId -Stage qa -ResealQaVerdict -Reason `"<사유>`"" WARN
            }
            return $false
        }
    }

    if ($verdictValue -eq 'pass') { Write-Log "✅ QA verdict=pass → ⑤ 진행" SUCCESS; return $true }
    # CFG134(P4c/R6e): 사용자 해제가 인정된 blocked는 pass와 동등하게 ⑤를 진행시킨다.
    if ($overrideAccepted) {
        Write-Log "사용자 결정으로 QA blocked 해제: $($verdictObj.userOverride.reason)" WARN
        Write-Log "✅ QA verdict=blocked — 사용자 결정으로 해제($($verdictObj.userOverride.reason)) → ⑤ 진행" SUCCESS
        return $true
    }
    Write-Log "❌ QA verdict=$verdictValue → ⑤ 진행 중단 (QA 보고: $($StageConfig['qa'].ReportFile))" ERROR
    return $false
}

# CFG085(CFG-BL-059): ④→⑤ 전환 중 하네스 자신의 라우터 자동 갱신(Update-RouterRowAfterStage)만으로
# verdict의 treeHash가 어긋날 때, 그 좁은 경우에 한해 그 자리에서 자동 재봉인한다. 실제 변조나
# 허용목록 밖 드리프트는 지금과 동일하게 fail-closed로 차단한다. Invoke-QaVerdictReseal(수동)과
# 동일한 전제(기존 treeHash 존재 + treeHash 이외 무결성 통과)를 요구하며 판정 내용 필드는 건드리지 않는다.
# 반환값: $true(치유 성공 또는 이미 일치·no-op) / $false(치유 불가 — 호출자는 기존 fail-closed 경로 진행).

function Invoke-QaVerdictScopedAutoHeal {
    param([string]$VerdictPath, [string]$ExpectedTaskId, [int]$ExpectedCycle)
    if ([string]::IsNullOrWhiteSpace($VerdictPath) -or -not (Test-Path -LiteralPath $VerdictPath)) { return $false }
    if ([string]::IsNullOrWhiteSpace($ExpectedTaskId)) { return $false }

    # (1) 레포 루트의 실제 uncommitted 변경 목록을 확인한다 — 추측이 아니라 코드가 강제한다.
    #     Get-TreeState의 파싱 관례(4번째 문자부터, 따옴표 제거, 백슬래시→슬래시)와 동일하게 처리한다.
    $porcelain = @()
    $changedPaths = @()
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
    if (-not $gitOk) { return $false }
    foreach ($line in $porcelain) {
        if ([string]::IsNullOrWhiteSpace($line) -or $line.Length -le 3) { continue }
        $changedPaths += $line.Substring(3).Trim('"').Replace('\','/')
    }

    # (2) 변경이 전혀 없으면(설명되는 diff가 없는 원인 불명 드리프트) 자동 치유하지 않는다.
    if ($changedPaths.Count -eq 0) { return $false }

    # (3) 허용목록(하네스 자신의 라우터 자동 갱신 경로 + CFG134(R4) 자기 패킷) 밖 변경이 하나라도
    #     섞이면 무조건 거부한다. 자기 패킷은 뒤에서 headCommit·packetControlHash 조건을 추가로 검증한다.
    $script:QaVerdictAutoHealAllowlist = @('.agents/briefs/handoff-log.md')
    $selfPacketChanges = @()
    foreach ($changedPath in $changedPaths) {
        if ($script:QaVerdictAutoHealAllowlist -contains $changedPath) { continue }
        if (Test-QaSelfPacketPath -TaskId $ExpectedTaskId -ChangedPath $changedPath) {
            $selfPacketChanges += $changedPath
            continue
        }
        # CFG134(R4b): 타 패킷·소스·삭제된 자기 패킷 등 허용목록 밖 변경은 그대로 거부한다.
        return $false
    }

    # (4) 현재 지문을 계산한다.
    $treeState = Get-TreeState
    if ($null -eq $treeState -or -not $treeState.FingerprintOk -or [string]::IsNullOrWhiteSpace([string]$treeState.Fingerprint)) {
        return $false
    }
    $newTreeHash = [string]$treeState.Fingerprint

    # (5) verdict를 다시 읽어 기존 treeHash 존재(최초 봉인 우회 차단)와 이미 일치(경합 해소)를 확인한다.
    $verdictObj = $null
    try {
        $verdictObj = Get-Content -LiteralPath $VerdictPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return $false
    }
    if ($null -eq $verdictObj) { return $false }
    if ($verdictObj.PSObject.Properties.Name -notcontains 'treeHash' -or [string]::IsNullOrWhiteSpace([string]$verdictObj.treeHash)) {
        return $false
    }
    $previousTreeHash = [string]$verdictObj.treeHash
    if ($previousTreeHash -eq $newTreeHash) { return $true }

    # CFG134(R4b/c): 자기 패킷이 변경 경로에 있으면 HEAD 이동·제어 지문 변경을 확인한다.
    #  - headCommit: 봉인 시점 HEAD. 없거나 현재 HEAD와 다르면(사람 커밋 등 HEAD 이동) 거부 —
    #    HEAD 이동을 auto-heal로 은폐하지 않는다(R4a).
    #  - packetControlHash: 봉인 시점 제어 지문(Runtime Role Binding·Scope paths·게이트 등급).
    #    없거나 현재와 다르면 거부 — 자기 패킷의 제어 필드 변조를 통과시키지 않는다(R4c).
    #  - 두 필드가 없는 기존 verdict(구 봉인)는 자기 패킷 변경을 허용하지 않는다(라우터 경로만 기존대로).
    if ($selfPacketChanges.Count -gt 0) {
        $vProps = $verdictObj.PSObject.Properties.Name
        $vHeadCommit = ''
        if ($vProps -contains 'headCommit') { $vHeadCommit = [string]$verdictObj.headCommit }
        $vControlHash = ''
        if ($vProps -contains 'packetControlHash') { $vControlHash = [string]$verdictObj.packetControlHash }
        $currentHead = if ($treeState.Head) { [string]$treeState.Head } else { '' }
        if ([string]::IsNullOrWhiteSpace($vHeadCommit)) {
            Write-Log '⚠️ [qa] QA verdict 자동 재봉인 거부 — headCommit이 없는 구 봉인 verdict에 대한 자기 패킷 변경은 허용하지 않습니다(-ResealQaVerdict로 재봉인하세요).' WARN
            return $false
        }
        if ($vHeadCommit -ne $currentHead) {
            Write-Log "⚠️ [qa] QA verdict 자동 재봉인 거부 — HEAD가 봉인 시점($($vHeadCommit.Substring(0, [Math]::Min(12, $vHeadCommit.Length)))…)에서 이동했습니다(현재 $($currentHead.Substring(0, [Math]::Min(12, $currentHead.Length)))…). 자기 패킷 변경을 auto-heal로 은폐하지 않습니다." WARN
            return $false
        }
        if ([string]::IsNullOrWhiteSpace($vControlHash)) {
            Write-Log '⚠️ [qa] QA verdict 자동 재봉인 거부 — packetControlHash가 없는 구 봉인 verdict에 대한 자기 패킷 변경은 허용하지 않습니다(-ResealQaVerdict로 재봉인하세요).' WARN
            return $false
        }
        $currentControl = Get-QaPacketControlFingerprint -TaskId $ExpectedTaskId
        if ([string]::IsNullOrWhiteSpace($currentControl) -or $currentControl -ne $vControlHash) {
            Write-Log '⚠️ [qa] QA verdict 자동 재봉인 거부 — 자기 패킷 제어 지문(Runtime Role Binding·Scope paths·게이트 등급)이 봉인 시점과 다릅니다.' WARN
            return $false
        }
    }

    # (6) treeHash 이외 무결성(schema·taskId·stage·cycle·doneWhen·findings)을 먼저 확인한다 —
    #     깨진 verdict를 자동 치유로 통과시키지 않는다(Invoke-QaVerdictReseal과 동일 전제).
    $validation = Validate-QaVerdict -VerdictObj $verdictObj -ExpectedTaskId $ExpectedTaskId -ExpectedStage 'qa' -ExpectedCycle $ExpectedCycle -SkipWorktreeFingerprint
    if (-not $validation.Valid) { return $false }

    # (7) treeHash·resealCount·lastResealAt 3필드만 RMW로 갱신한다. 판정 내용 필드는 건드리지 않는다.
    $resealAt = [datetime]::UtcNow.ToString('o')
    $script:cfg085AutoHealApplied = $false
    $script:cfg085AutoHealPrevious = $null
    $script:cfg085AutoHealRejected = $null
    Write-AtomicRMW -Path $VerdictPath -Transform {
        param($current)
        if ($null -eq $current) {
            $script:cfg085AutoHealRejected = 'RMW 잠금 안에서 verdict를 다시 읽지 못했습니다.'
            return $null
        }
        if ($current.PSObject.Properties.Name -notcontains 'treeHash' -or [string]::IsNullOrWhiteSpace([string]$current.treeHash)) {
            $script:cfg085AutoHealRejected = 'RMW 잠금 안의 최신 verdict에 기존 treeHash가 없습니다.'
            return $null
        }
        # 초기 검증과 RMW 잠금 획득 사이에 verdict가 바뀔 수 있으므로 최신 객체를 다시 검증한다.
        # 이 검증 없이는 손상된 verdict에 treeHash를 써서 "깨진 verdict는 쓰지 않는다" 계약을 위반한다.
        $lockedValidation = Validate-QaVerdict -VerdictObj $current -ExpectedTaskId $ExpectedTaskId -ExpectedStage 'qa' -ExpectedCycle $ExpectedCycle -SkipWorktreeFingerprint
        if (-not $lockedValidation.Valid) {
            $script:cfg085AutoHealRejected = "RMW 잠금 안의 최신 verdict 무결성 검증 실패: $($lockedValidation.Reasons -join '; ')"
            return $null
        }
        # 병행 경로가 먼저 갱신했으면 중복 계수하지 않는다.
        if ([string]$current.treeHash -eq $newTreeHash) { return $current }
        $script:cfg085AutoHealPrevious = [string]$current.treeHash
        $current | Add-Member -NotePropertyName treeHash -NotePropertyValue $newTreeHash -Force
        $resealCount = 1
        if ($current.PSObject.Properties.Name -contains 'resealCount') {
            $parsedCount = 0
            if ([int]::TryParse([string]$current.resealCount, [ref]$parsedCount) -and $parsedCount -ge 1) { $resealCount = $parsedCount + 1 }
        }
        $current | Add-Member -NotePropertyName resealCount -NotePropertyValue $resealCount -Force
        $current | Add-Member -NotePropertyName lastResealAt -NotePropertyValue $resealAt -Force
        $script:cfg085AutoHealApplied = $true
        return $current
    } -Depth 8
    $applied = [bool]$script:cfg085AutoHealApplied
    $auditPrevious = if ($script:cfg085AutoHealPrevious) { [string]$script:cfg085AutoHealPrevious } else { $previousTreeHash }
    $rejected = [string]$script:cfg085AutoHealRejected
    Remove-Variable -Name cfg085AutoHealApplied -Scope Script -ErrorAction SilentlyContinue
    Remove-Variable -Name cfg085AutoHealPrevious -Scope Script -ErrorAction SilentlyContinue
    Remove-Variable -Name cfg085AutoHealRejected -Scope Script -ErrorAction SilentlyContinue
    if (-not [string]::IsNullOrWhiteSpace($rejected)) {
        Write-Log "⚠️ [qa] QA verdict 자동 재봉인을 거부합니다 — $rejected" WARN
        return $false
    }
    # 병행 경로가 먼저 갱신했으면 감사 로그 없이 성공 처리한다.
    if (-not $applied) { return $true }

    # (8) 실제로 갱신됐으면 append-only 감사 로그를 남긴다 — 수동 재봉인(trigger=manual)과 대조 가능하게.
    $auditRel = ".agents/briefs/logs/$ExpectedTaskId-qa-reseal-audit.log"
    $auditAbs = Resolve-RepoPath $auditRel
    try {
        $auditParent = Split-Path -Parent $auditAbs
        if (-not [string]::IsNullOrWhiteSpace($auditParent) -and -not (Test-Path -LiteralPath $auditParent)) {
            New-Item -ItemType Directory -Path $auditParent -Force | Out-Null
        }
        $auditEntry = [ordered]@{
            at = $resealAt
            taskId = $ExpectedTaskId
            reason = 'auto: scoped bookkeeping-only drift (CFG-BL-059)'
            trigger = 'auto'
            changedPaths = @($changedPaths)
            previousTreeHash = $auditPrevious
            newTreeHash = $newTreeHash
        } | ConvertTo-Json -Compress -Depth 4
        [System.IO.File]::AppendAllText($auditAbs, $auditEntry + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log "⚠️ [qa] 자동 재봉인은 적용됐지만 감사 로그 기록에 실패했습니다($auditRel): $($_.Exception.Message)" WARN
        return $false
    }
    Write-Log "⚠️ [qa] QA verdict treeHash 자동 재봉인(허용목록 범위 확인됨) — $auditPrevious → $newTreeHash" WARN
    return $true
}

# CFG134(R2b/P4c): verdict의 userOverride가 유효한지 판정한다. 통과 조건 —
#  (1) userOverride에 비어 있지 않은 reason, (2) previousVerdict='blocked'(필드가 있을 때),
#  (3) 감사 파일 $LogsDir/$TaskId-qa-override.json이 존재하고 taskId·cycle·reason이 verdict와
#  일치(R2b — 감사 파일 없는/불일치하는 override는 실수나 순진한 우회로 보고 차단한다).
# ExpectedCycle이 -1이면 verdict 자신의 cycle을 쓴다. 감사 파일은 로컬 파일이라 두 파일을 모두
# 위조하는 악의적 에이전트까지는 막지 못한다(R2c — 런북 한계 문구). 반환: @{ Valid; Reason }.
function Test-QaUserOverrideValid {
    param($VerdictObj, [string]$ExpectedTaskId, [int]$ExpectedCycle = -1, [string]$LogsDir)
    if ($null -eq $VerdictObj -or $VerdictObj.PSObject.Properties.Name -notcontains 'userOverride' -or $null -eq $VerdictObj.userOverride) {
        return @{ Valid = $false; Reason = 'userOverride_missing' }
    }
    if ([string]::IsNullOrWhiteSpace($ExpectedTaskId)) { return @{ Valid = $false; Reason = 'taskId_unknown' } }
    if ([string]$VerdictObj.verdict -ne 'blocked') {
        return @{ Valid = $false; Reason = "override_verdict_not_blocked($([string]$VerdictObj.verdict))" }
    }
    if ([bool]$VerdictObj.synthetic -eq $true) {
        return @{ Valid = $false; Reason = 'override_synthetic_verdict_forbidden' }
    }
    $uo = $VerdictObj.userOverride
    $reason = [string]$uo.reason
    if ([string]::IsNullOrWhiteSpace($reason)) { return @{ Valid = $false; Reason = 'override_reason_missing' } }
    if ($uo.PSObject.Properties.Name -contains 'previousVerdict' -and [string]$uo.previousVerdict -ne 'blocked') {
        return @{ Valid = $false; Reason = "override_previousVerdict_invalid($([string]$uo.previousVerdict))" }
    }
    $cycle = -1
    if ($ExpectedCycle -ge 0) { $cycle = $ExpectedCycle }
    elseif ($VerdictObj.PSObject.Properties.Name -contains 'cycle') {
        $parsedCycle = 0
        if (-not [int]::TryParse([string]$VerdictObj.cycle, [ref]$parsedCycle)) {
            return @{ Valid = $false; Reason = 'verdict_cycle_unreadable' }
        }
        $cycle = $parsedCycle
    } else {
        return @{ Valid = $false; Reason = 'verdict_cycle_missing' }
    }
    if ([string]::IsNullOrWhiteSpace($LogsDir)) { return @{ Valid = $false; Reason = 'logs_dir_unknown' } }
    # CFG134: LogsDir는 상대 경로('.agents/briefs/logs')일 수 있다 — Resolve-RepoPath가 있으면
    # 리포 루트 기준으로 고정한다(테스트 등 cwd가 리포 루트가 아닌 환경 대응). 절대 경로면 그대로.
    $logsRoot = [string]$LogsDir
    if (-not [System.IO.Path]::IsPathRooted($logsRoot)) {
        if (Get-Command Resolve-RepoPath -ErrorAction SilentlyContinue) { $logsRoot = Resolve-RepoPath $logsRoot }
    }
    $auditPath = Join-Path $logsRoot "$ExpectedTaskId-qa-override.json"
    if (-not (Test-Path -LiteralPath $auditPath)) { return @{ Valid = $false; Reason = 'override_audit_file_missing' } }
    $audit = $null
    try { $audit = Get-Content -LiteralPath $auditPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {
        return @{ Valid = $false; Reason = 'override_audit_file_unreadable' }
    }
    if ($null -eq $audit) { return @{ Valid = $false; Reason = 'override_audit_file_empty' } }
    if ([string]$audit.taskId -ne $ExpectedTaskId) { return @{ Valid = $false; Reason = 'override_audit_taskId_mismatch' } }
    $auditCycle = -1
    if (-not [int]::TryParse([string]$audit.cycle, [ref]$auditCycle) -or $auditCycle -ne $cycle) {
        return @{ Valid = $false; Reason = "override_audit_cycle_mismatch(audit=$([string]$audit.cycle) verdict=$cycle)" }
    }
    if ([string]$audit.reason -ne $reason) { return @{ Valid = $false; Reason = 'override_audit_reason_mismatch' } }
    return @{ Valid = $true; Reason = $null }
}

# CFG083(CFG-BL-056): ④-1(수동 마이그레이션 원격 적용 등 QA 봉인 이후·⑤ 이전에 사람이 만드는 커밋)
# 이후에도 ⑤ 게이트가 오차단되지 않도록, 사람이 명시적으로 호출하는 treeHash 재봉인 관리자 액션.
# Validate-QaVerdict/Test-QaVerdict의 자동 비교 로직은 한 글자도 바꾸지 않는다 — 여기서는
# verdict의 판정 내용(verdict/doneWhen/findings)에 손대지 않고 treeHash 메타데이터 3필드만 갱신한다.
# 재봉인은 "최초 봉인 우회" 통로가 될 수 없으므로 아래 전제를 전부 만족할 때만 수행한다.

function Invoke-QaVerdictReseal {
    param([string]$Stage, [string]$ReasonText)
    if (-not $Stage -or $Stage -ne 'qa') {
        Write-Log '오류: QA verdict 재봉인은 -Stage qa 와 함께 사용하세요.' ERROR
        return 1
    }
    # 사유 없는 재봉인은 감사 로그의 의미를 없앤다 — -ResetStageLedger의 -ResetReason과 같은 계약.
    if ([string]::IsNullOrWhiteSpace($ReasonText)) {
        Write-Log '오류: -ResealQaVerdict는 -Reason으로 재봉인 사유를 반드시 남기세요 (예: "④-1 마이그레이션 원격 적용 커밋 반영").' ERROR
        return 1
    }
    $verdictRel = $StageConfig['qa'].VerdictFile
    $verdictAbs = Resolve-RepoPath $verdictRel
    if (-not (Test-Path -LiteralPath $verdictAbs)) {
        Write-Log "오류: QA verdict 파일이 없습니다($verdictRel) — 재봉인 대상이 아닙니다." ERROR
        return 1
    }
    $verdictObj = $null
    try {
        $verdictObj = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "오류: QA verdict JSON 파싱 실패($verdictRel) — 재봉인을 거부합니다: $($_.Exception.Message)" ERROR
        return 1
    }
    if ($null -eq $verdictObj) {
        Write-Log "오류: QA verdict가 비어 있습니다($verdictRel) — 재봉인을 거부합니다." ERROR
        return 1
    }
    # 한 번도 정상 봉인된 적 없는 verdict는 재봉인 대상이 아니다. 이 조건이 없으면 재봉인이
    # "최초 봉인 우회" 통로가 되어 QA 시점 트리 정보를 아예 남기지 않고 pass를 밀어 넣을 수 있다.
    if ($verdictObj.PSObject.Properties.Name -notcontains 'treeHash' -or [string]::IsNullOrWhiteSpace([string]$verdictObj.treeHash)) {
        Write-Log '오류: verdict에 기존 treeHash가 없습니다 — 한 번도 봉인된 적 없는 verdict는 재봉인 대상이 아닙니다.' ERROR
        return 1
    }
    # treeHash를 제외한 무결성(schema·taskId·stage·cycle·doneWhen·findings)을 먼저 확인한다.
    # 재봉인으로 "깨진/조작된 verdict"를 세탁할 수 없게 막는 핵심 전제다.
    $selfCycle = 0
    $hasCycle = $verdictObj.PSObject.Properties.Name -contains 'cycle'
    if (-not $hasCycle -or -not [int]::TryParse([string]$verdictObj.cycle, [ref]$selfCycle)) {
        Write-Log '오류: verdict의 cycle을 읽을 수 없습니다 — 무결성 사전검증을 수행할 수 없어 재봉인을 거부합니다.' ERROR
        return 1
    }
    $validation = Validate-QaVerdict -VerdictObj $verdictObj -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $selfCycle -SkipWorktreeFingerprint
    if (-not $validation.Valid) {
        foreach ($r in $validation.Reasons) { Write-Log "⚠️ QA verdict 재봉인 거부 — 무결성 검증 실패: $r" ERROR }
        Write-Log "오류: treeHash 이외 무결성이 깨진 verdict는 재봉인하지 않습니다($($validation.Reasons.Count)건)." ERROR
        return 1
    }
    $treeState = Get-TreeState
    if ($null -eq $treeState -or -not $treeState.FingerprintOk -or [string]::IsNullOrWhiteSpace([string]$treeState.Fingerprint)) {
        Write-Log '오류: 현재 작업 트리 지문을 계산할 수 없습니다(FingerprintOk=false) — 재봉인을 거부합니다.' ERROR
        return 1
    }
    # 살아 있는 실행과 경합하지 않는다 — impl/qa/integration 어느 단계든 진행 중이면 재봉인하지 않는다.
    $live = Test-LiveStageActivity
    if ($live) {
        Write-Log "⛔ [재봉인] 살아 있는 실행이 있어 QA verdict를 재봉인하지 않습니다: $live" ERROR
        return 1
    }
    $previousTreeHash = [string]$verdictObj.treeHash
    $newTreeHash = [string]$treeState.Fingerprint
    # 실질적 변경이 없으면 파일을 쓰지 않는다 — 카운트·감사 로그를 부풀리지 않는다(no-op).
    if ($previousTreeHash -eq $newTreeHash) {
        Write-Log "ℹ️ [qa] QA verdict 재봉인 no-op — 트리 지문이 기존 treeHash와 동일합니다($newTreeHash)." INFO
        return 0
    }
    # 동시 재봉인·다른 하네스 경로의 verdict 보강을 덮어쓰지 않도록 반드시 path 단위 RMW mutex 안에서
    # 수행한다. 갱신 대상은 treeHash·resealCount·lastResealAt 3필드뿐이며 판정 내용은 건드리지 않는다.
    # CFG134(R4a): treeHash와 함께 headCommit·packetControlHash도 현재 상태로 갱신한다 — 재봉인 뒤에도
    # auto-heal의 자기 패킷 조건(R4b/c)이 최신 봉인 기준으로 성립하게 하기 위해서다.
    $resealAt = [datetime]::UtcNow.ToString('o')
    $resealHeadCommit = if ($treeState.Head) { [string]$treeState.Head } else { '' }
    $resealControlHash = Get-QaPacketControlFingerprint -TaskId $TaskId
    $script:cfg083ResealApplied = $false
    $script:cfg083ResealPrevious = $null
    $script:cfg083ResealRejected = $null
    Write-AtomicRMW -Path $verdictAbs -Transform {
        param($current)
        if ($null -eq $current) {
            $script:cfg083ResealRejected = 'QA verdict가 RMW 잠금 획득 전에 사라졌거나 JSON 파싱에 실패했습니다.'
            return $null
        }
        $currentCycle = 0
        if ($current.PSObject.Properties.Name -notcontains 'cycle' -or
            -not [int]::TryParse([string]$current.cycle, [ref]$currentCycle)) {
            $script:cfg083ResealRejected = 'RMW 잠금 안에서 다시 읽은 verdict의 cycle이 유효하지 않습니다.'
            return $null
        }
        $currentValidation = Validate-QaVerdict -VerdictObj $current -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $currentCycle -SkipWorktreeFingerprint
        if (-not $currentValidation.Valid) {
            $script:cfg083ResealRejected = "RMW 잠금 안에서 다시 읽은 verdict 무결성 검증 실패: $($currentValidation.Reasons -join '; ')"
            return $null
        }
        # 다시 읽은 시점에 treeHash가 이미 새 지문이면(동시 재봉인) 중복 계수하지 않는다.
        if ([string]::IsNullOrWhiteSpace([string]$current.treeHash)) {
            $script:cfg083ResealRejected = 'RMW 잠금 안에서 다시 읽은 verdict에 기존 treeHash가 없습니다.'
            return $null
        }
        if ([string]$current.treeHash -eq $newTreeHash) { return $current }
        $script:cfg083ResealPrevious = [string]$current.treeHash
        $current | Add-Member -NotePropertyName treeHash -NotePropertyValue $newTreeHash -Force
        # CFG134(R4a): 재봉인 시점의 HEAD 커밋·제어 지문도 같은 RMW 안에서 갱신한다.
        if (-not [string]::IsNullOrWhiteSpace($resealHeadCommit)) {
            $current | Add-Member -NotePropertyName headCommit -NotePropertyValue $resealHeadCommit -Force
        }
        if (-not [string]::IsNullOrWhiteSpace($resealControlHash)) {
            $current | Add-Member -NotePropertyName packetControlHash -NotePropertyValue $resealControlHash -Force
        }
        $resealCount = 1
        if ($current.PSObject.Properties.Name -contains 'resealCount') {
            $parsedCount = 0
            if ([int]::TryParse([string]$current.resealCount, [ref]$parsedCount) -and $parsedCount -ge 1) { $resealCount = $parsedCount + 1 }
        }
        $current | Add-Member -NotePropertyName resealCount -NotePropertyValue $resealCount -Force
        $current | Add-Member -NotePropertyName lastResealAt -NotePropertyValue $resealAt -Force
        $script:cfg083ResealApplied = $true
        return $current
    } -Depth 8
    $applied = [bool]$script:cfg083ResealApplied
    Remove-Variable -Name cfg083ResealApplied -Scope Script -ErrorAction SilentlyContinue
    $rejected = [string]$script:cfg083ResealRejected
    Remove-Variable -Name cfg083ResealRejected -Scope Script -ErrorAction SilentlyContinue
    if (-not [string]::IsNullOrWhiteSpace($rejected)) {
        Remove-Variable -Name cfg083ResealPrevious -Scope Script -ErrorAction SilentlyContinue
        Write-Log "오류: QA verdict 재봉인을 거부합니다 — $rejected" ERROR
        return 1
    }
    if (-not $applied) {
        Remove-Variable -Name cfg083ResealPrevious -Scope Script -ErrorAction SilentlyContinue
        Write-Log "ℹ️ [qa] QA verdict 재봉인 no-op — 병행 경로가 먼저 갱신했습니다($newTreeHash)." INFO
        return 0
    }
    $auditPrevious = if ($script:cfg083ResealPrevious) { [string]$script:cfg083ResealPrevious } else { $previousTreeHash }
    Remove-Variable -Name cfg083ResealPrevious -Scope Script -ErrorAction SilentlyContinue
    # 실제로 treeHash가 바뀐 경우에만 append-only 감사 로그를 남긴다 — 누가·언제·왜 재봉인했는지.
    $auditRel = "$LogDir/$TaskId-qa-reseal-audit.log"
    $auditAbs = Resolve-RepoPath $auditRel
    try {
        $auditParent = Split-Path -Parent $auditAbs
        if (-not [string]::IsNullOrWhiteSpace($auditParent) -and -not (Test-Path -LiteralPath $auditParent)) {
            New-Item -ItemType Directory -Path $auditParent -Force | Out-Null
        }
        $auditEntry = [ordered]@{
            at = $resealAt
            taskId = $TaskId
            reason = $ReasonText
            trigger = 'manual'
            previousTreeHash = $auditPrevious
            newTreeHash = $newTreeHash
        } | ConvertTo-Json -Compress -Depth 4
        [System.IO.File]::AppendAllText($auditAbs, $auditEntry + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log "오류: QA verdict는 재봉인됐지만 감사 로그 기록에 실패했습니다($auditRel): $($_.Exception.Message)" ERROR
        return 1
    }
    # CFG085(CFG-BL-059) Fix A: 수동 재봉인 성공 시 qa 실패 마커도 함께 해소한다 — 재봉인만으로
    # 이미 성공한 qa 단계가 실패 마커 때문에 체인 재개되지 못하던 2단 원인의 두 번째 고리를 끊는다.
    Clear-FailureMarker -Stage 'qa'
    Write-Log "✅ [qa] QA verdict treeHash 재봉인 — $auditPrevious → $newTreeHash (사유: $ReasonText, 감사: $auditRel)" SUCCESS
    return 0
}

# CFG091(CFG-BL-071 (b)): 마지막 QA 디스패치 "시작" 시각을 확정한다. Invoke-QaVerdictSeal의 (iii)
# 조건(verdict 기록 시각 ≥ 마지막 QA 디스패치 시각)에 쓴다.
#  - stage-state.json이 qa를 가리키면 그 startedAt이 가장 정확한 근거다(CFG057 통합 스키마 — cycle 내
#    보존되므로 실패·완료 후에도 디스패치 시작 시각이 남는다).
#  - 파이프라인이 이미 다음 단계로 넘어가 stage-state가 qa가 아니면 체인 런타임의 qa 기록(recordedAt)을
#    보수적 하한으로 쓴다. 둘 다 없으면 $null을 돌려주고 호출자가 거부한다(오래된 verdict 세탁 차단).
function Get-LastQaDispatchAt {
    $statePath = Resolve-RepoPath "$LogDir/$TaskId-stage-state.json"
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($state -and [string]$state.stage -eq 'qa') {
                foreach ($field in @('startedAt', 'heartbeatAt', 'eventAt')) {
                    $rawValue = [string]$state.$field
                    if ([string]::IsNullOrWhiteSpace($rawValue)) { continue }
                    $parsed = [datetime]::MinValue
                    if ([datetime]::TryParse($rawValue, [ref]$parsed)) { return $parsed.ToUniversalTime() }
                }
            }
        } catch { }
    }
    try {
        $runtime = Read-ChainRuntime
        $qaEntry = $runtime.stages.qa
        if ($qaEntry) {
            $rawValue = [string]$qaEntry.recordedAt
            $parsed = [datetime]::MinValue
            if (-not [string]::IsNullOrWhiteSpace($rawValue) -and [datetime]::TryParse($rawValue, [ref]$parsed)) {
                return $parsed.ToUniversalTime()
            }
        }
    } catch { }
    return $null
}

# CFG091(CFG-BL-071 (b)): QA 실행이 이미 끝난 뒤(하네스가 실패 마커까지 남긴 상태) 최초 봉인(treeHash)이
# 누락된 유효 verdict를 사후 봉인하는 관리자 액션. Invoke-QaVerdictReseal의 반대 케이스다 — 재봉인은
# "이미 treeHash가 있는 verdict"만 대상이지만, 이 액션은 "treeHash가 없어 최초 봉인을 건너뛴 verdict"를
# 대상으로 한다(CFG090의 조건부 자동 봉인이 잡지 못한 잔여 케이스의 복구 경로).
# 오래된 pass 세탁을 막기 위해 (i)~(v) 조건을 모두 만족할 때만 봉인하고, 아니면 사유를 남기고 exit 1.
# 봉인 값은 언제나 하네스가 현재 트리로 계산한다(CFG086 — 에이전트 treeHash 신뢰 경로 금지).
function Invoke-QaVerdictSeal {
    param([string]$Stage, [string]$ReasonText)
    if (-not $Stage -or $Stage -ne 'qa') {
        Write-Log '오류: QA verdict 사후 봉인은 -Stage qa 와 함께 사용하세요.' ERROR
        return 1
    }
    # 사유 없는 봉인은 감사 로그의 의미를 없앤다 — -ResealQaVerdict의 -Reason 계약과 동일.
    if ([string]::IsNullOrWhiteSpace($ReasonText)) {
        Write-Log '오류: -SealQaVerdict는 -Reason으로 사후 봉인 사유를 반드시 남기세요 (예: "비정상 종료 후 유효 verdict 사후 봉인").' ERROR
        return 1
    }
    $verdictRel = $StageConfig['qa'].VerdictFile
    $verdictAbs = Resolve-RepoPath $verdictRel
    if (-not (Test-Path -LiteralPath $verdictAbs)) {
        Write-Log "오류: QA verdict 파일이 없습니다($verdictRel) — 사후 봉인 대상이 아닙니다." ERROR
        return 1
    }
    # (i) verdict JSON 파싱 성공 + treeHash 없음(재봉인과 반대 케이스).
    $verdictObj = $null
    try {
        $verdictObj = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "오류: QA verdict JSON 파싱 실패($verdictRel) — 사후 봉인을 거부합니다: $($_.Exception.Message)" ERROR
        return 1
    }
    if ($null -eq $verdictObj) {
        Write-Log "오류: QA verdict가 비어 있습니다($verdictRel) — 사후 봉인을 거부합니다." ERROR
        return 1
    }
    if ($verdictObj.PSObject.Properties.Name -contains 'treeHash' -and -not [string]::IsNullOrWhiteSpace([string]$verdictObj.treeHash)) {
        Write-Log '오류: verdict에 이미 treeHash가 있습니다 — 이는 재봉인(-ResealQaVerdict)의 영역입니다. 사후 봉인을 거부합니다.' ERROR
        return 1
    }
    # (ii) treeHash를 제외한 무결성(schema·taskId·stage·cycle·doneWhen·findings) 통과.
    $selfCycle = 0
    $hasCycle = $verdictObj.PSObject.Properties.Name -contains 'cycle'
    if (-not $hasCycle -or -not [int]::TryParse([string]$verdictObj.cycle, [ref]$selfCycle)) {
        Write-Log '오류: verdict의 cycle을 읽을 수 없습니다 — 무결성 사전검증을 수행할 수 없어 사후 봉인을 거부합니다.' ERROR
        return 1
    }
    $validation = Validate-QaVerdict -VerdictObj $verdictObj -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $selfCycle -SkipWorktreeFingerprint
    if (-not $validation.Valid) {
        foreach ($r in $validation.Reasons) { Write-Log "⚠️ QA verdict 사후 봉인 거부 — 무결성 검증 실패: $r" ERROR }
        Write-Log "오류: 무결성이 깨진 verdict는 사후 봉인하지 않습니다($($validation.Reasons.Count)건)." ERROR
        return 1
    }
    # (iii) verdict 기록 시각 ≥ 마지막 QA 디스패치 시각 — 최근 QA 결과라는 증거. 확정 불가면 거부.
    $lastQaDispatchAt = Get-LastQaDispatchAt
    if ($null -eq $lastQaDispatchAt) {
        Write-Log '오류: 마지막 QA 디스패치 시각을 확정할 수 없습니다 — 오래된 verdict 세탁을 막기 위해 사후 봉인을 거부합니다.' ERROR
        return 1
    }
    $verdictWrittenUtc = (Get-Item -LiteralPath $verdictAbs).LastWriteTimeUtc
    if ($verdictWrittenUtc -lt $lastQaDispatchAt.ToUniversalTime()) {
        Write-Log "오류: verdict 기록 시각($($verdictWrittenUtc.ToString('o')))이 마지막 QA 디스패치 시각($($lastQaDispatchAt.ToUniversalTime().ToString('o'))) 이전입니다 — 오래된 verdict이므로 사후 봉인을 거부합니다." ERROR
        return 1
    }
    # (iv) verdict보다 늦게 수정된 .agents/briefs/ 밖 추적 파일이 없어야 한다(CFG090 (l)의 수동 하네스화).
    $latePaths = @(Get-ChangedFilesNewerThan -RepoRoot $RepoRoot -ThresholdUtc $verdictWrittenUtc)
    if ($latePaths.Count -gt 0) {
        Write-Log "오류: verdict 이후 .agents/briefs/ 밖 파일이 변경됐습니다 — 사후 봉인을 거부합니다: $($latePaths -join ', ')" ERROR
        return 1
    }
    # (v) 봉인 값은 언제나 하네스가 현재 트리로 계산한다(CFG086).
    $treeState = Get-TreeState
    if ($null -eq $treeState -or -not $treeState.FingerprintOk -or [string]::IsNullOrWhiteSpace([string]$treeState.Fingerprint)) {
        Write-Log '오류: 현재 작업 트리 지문을 계산할 수 없습니다(FingerprintOk=false) — 사후 봉인을 거부합니다.' ERROR
        return 1
    }
    # 살아 있는 실행과 경합하지 않는다.
    $live = Test-LiveStageActivity
    if ($live) {
        Write-Log "⛔ [사후 봉인] 살아 있는 실행이 있어 QA verdict를 사후 봉인하지 않습니다: $live" ERROR
        return 1
    }
    $newTreeHash = [string]$treeState.Fingerprint
    $sealAt = [datetime]::UtcNow.ToString('o')
    # CFG134(R4a): 사후 봉인에도 HEAD 커밋·제어 지문을 함께 기록한다(최초 봉인과 동일 계약).
    $sealHeadCommit = if ($treeState.Head) { [string]$treeState.Head } else { '' }
    $sealControlHash = Get-QaPacketControlFingerprint -TaskId $TaskId
    $script:cfg091SealApplied = $false
    $script:cfg091SealRejected = $null
    Write-AtomicRMW -Path $verdictAbs -Transform {
        param($current)
        if ($null -eq $current) {
            $script:cfg091SealRejected = 'QA verdict가 RMW 잠금 획득 전에 사라졌거나 JSON 파싱에 실패했습니다.'
            return $null
        }
        $currentCycle = 0
        if ($current.PSObject.Properties.Name -notcontains 'cycle' -or
            -not [int]::TryParse([string]$current.cycle, [ref]$currentCycle)) {
            $script:cfg091SealRejected = 'RMW 잠금 안에서 다시 읽은 verdict의 cycle이 유효하지 않습니다.'
            return $null
        }
        # RMW 잠금 안에서 최신 객체를 다시 검증한다 — 초기 검증과 잠금 획득 사이 변경을 반영.
        $currentValidation = Validate-QaVerdict -VerdictObj $current -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $currentCycle -SkipWorktreeFingerprint
        if (-not $currentValidation.Valid) {
            $script:cfg091SealRejected = "RMW 잠금 안에서 다시 읽은 verdict 무결성 검증 실패: $($currentValidation.Reasons -join '; ')"
            return $null
        }
        # 이미 treeHash가 있으면 경합 해소(같은 값) 또는 재봉인 영역(다른 값)이다.
        if ($current.PSObject.Properties.Name -contains 'treeHash' -and -not [string]::IsNullOrWhiteSpace([string]$current.treeHash)) {
            if ([string]$current.treeHash -eq $newTreeHash) { return $current }
            $script:cfg091SealRejected = 'RMW 잠금 안에서 다시 읽은 verdict에 이미 다른 treeHash가 있습니다 — 재봉인(-ResealQaVerdict) 영역입니다.'
            return $null
        }
        $current | Add-Member -NotePropertyName treeHash -NotePropertyValue $newTreeHash -Force
        $current | Add-Member -NotePropertyName sealReason -NotePropertyValue 'sealed-after-the-fact' -Force
        $current | Add-Member -NotePropertyName sealReasonText -NotePropertyValue $ReasonText -Force
        $current | Add-Member -NotePropertyName lastSealAt -NotePropertyValue $sealAt -Force
        if (-not [string]::IsNullOrWhiteSpace($sealHeadCommit)) {
            $current | Add-Member -NotePropertyName headCommit -NotePropertyValue $sealHeadCommit -Force
        }
        if (-not [string]::IsNullOrWhiteSpace($sealControlHash)) {
            $current | Add-Member -NotePropertyName packetControlHash -NotePropertyValue $sealControlHash -Force
        }
        $script:cfg091SealApplied = $true
        return $current
    } -Depth 8
    $applied = [bool]$script:cfg091SealApplied
    $rejected = [string]$script:cfg091SealRejected
    Remove-Variable -Name cfg091SealApplied -Scope Script -ErrorAction SilentlyContinue
    Remove-Variable -Name cfg091SealRejected -Scope Script -ErrorAction SilentlyContinue
    if (-not [string]::IsNullOrWhiteSpace($rejected)) {
        Write-Log "오류: QA verdict 사후 봉인을 거부합니다 — $rejected" ERROR
        return 1
    }
    if (-not $applied) {
        Write-Log "ℹ️ [qa] QA verdict 사후 봉인 no-op — 병행 경로가 먼저 봉인했습니다($newTreeHash)." INFO
        return 0
    }
    # 실제로 봉인했으면 append-only 감사 로그를 남긴다 — 재봉인(trigger=manual)과 대조 가능하게.
    $auditRel = "$LogDir/$TaskId-qa-reseal-audit.log"
    $auditAbs = Resolve-RepoPath $auditRel
    try {
        $auditParent = Split-Path -Parent $auditAbs
        if (-not [string]::IsNullOrWhiteSpace($auditParent) -and -not (Test-Path -LiteralPath $auditParent)) {
            New-Item -ItemType Directory -Path $auditParent -Force | Out-Null
        }
        $auditEntry = [ordered]@{
            at = $sealAt
            taskId = $TaskId
            reason = $ReasonText
            trigger = 'seal-after-the-fact'
            previousTreeHash = $null
            newTreeHash = $newTreeHash
        } | ConvertTo-Json -Compress -Depth 4
        [System.IO.File]::AppendAllText($auditAbs, $auditEntry + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log "오류: QA verdict는 사후 봉인됐지만 감사 로그 기록에 실패했습니다($auditRel): $($_.Exception.Message)" ERROR
        return 1
    }
    Clear-FailureMarker -Stage 'qa'
    Write-Log "✅ [qa] QA verdict 사후 봉인(sealReason=sealed-after-the-fact) — $newTreeHash (사유: $ReasonText, 감사: $auditRel)" SUCCESS
    return 0
}

# CFG134(P4/R2/R3/R6): QA verdict=blocked를 사용자 결정으로 해제하는 사람 전용 관리자 액션.
#  - P4(a)/R6: 대상은 같은 TaskId의 QA verdict 파일이 존재하고 verdict 값이 정확히 'blocked'일 때만.
#    파일 없음·pass·파싱 실패·synthetic·userOverride 중복이면 fail-closed exit 1.
#  - P4(b)/R2b: verdict 값은 바꾸지 않고(userOverride만 RMW로 추가) 감사 파일
#    `$LogDir/$TaskId-qa-override.json`에 {taskId, cycle, treeHash, reason, at, verdictSha256}을 쓴다.
#    Test-QaVerdict는 이 감사 파일과 cycle·reason 일치를 검증한다(R2c — 두 파일 모두 위조하는
#    악의적 에이전트까지는 막지 못한다; 대상은 실수·순진한 우회).
#  - R3: 해제 성공 끝에 Clear-FailureMarker -Stage 'qa' — -Chain 재개가 ④ 재디스패치 없이 ⑤에서 시작.
#  - R6b: treeHash를 건드리지 않는다 — 어긋나면 기존 -ResealQaVerdict/auto-heal이 처리한다.
#  - R6d: 감사 로그는 -ResealQaVerdict와 같은 append-only 방식으로 남긴다(trigger='user-override').
function Invoke-QaVerdictAcceptBlocked {
    param([string]$ReasonText)
    if ([string]::IsNullOrWhiteSpace($ReasonText)) {
        Write-Log '오류: -AcceptBlockedQaVerdict는 -Reason으로 사용자 결정 원문을 반드시 남기세요.' ERROR
        return 1
    }
    $verdictRel = $StageConfig['qa'].VerdictFile
    $verdictAbs = Resolve-RepoPath $verdictRel
    if ([string]::IsNullOrWhiteSpace($verdictAbs) -or -not (Test-Path -LiteralPath $verdictAbs)) {
        Write-Log "오류: QA verdict 파일이 없습니다($verdictRel) — 해제 대상이 아닙니다." ERROR
        return 1
    }
    $verdictObj = $null
    try {
        $verdictObj = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "오류: QA verdict JSON 파싱 실패($verdictRel) — 해제를 거부합니다: $($_.Exception.Message)" ERROR
        return 1
    }
    if ($null -eq $verdictObj) {
        Write-Log "오류: QA verdict가 비어 있습니다($verdictRel) — 해제를 거부합니다." ERROR
        return 1
    }
    $verdictValue = [string]$verdictObj.verdict
    if ($verdictValue -ne 'blocked') {
        Write-Log "오류: QA verdict가 blocked가 아닙니다(verdict=$verdictValue) — pass 등 다른 판정은 해제 대상이 아닙니다." ERROR
        return 1
    }
    if ([bool]$verdictObj.synthetic -eq $true) {
        Write-Log '오류: QA verdict가 합성(synthetic=true)입니다 — 합성 판정은 사용자 해제 대상이 아닙니다.' ERROR
        return 1
    }
    $cycle = 0
    if ($verdictObj.PSObject.Properties.Name -notcontains 'cycle' -or -not [int]::TryParse([string]$verdictObj.cycle, [ref]$cycle)) {
        Write-Log '오류: verdict의 cycle을 읽을 수 없습니다 — 감사 기록을 남길 수 없어 해제를 거부합니다.' ERROR
        return 1
    }
    if ($verdictObj.PSObject.Properties.Name -contains 'userOverride' -and $null -ne $verdictObj.userOverride) {
        Write-Log '오류: verdict에 이미 userOverride가 있습니다 — 중복 해제를 거부합니다.' ERROR
        return 1
    }
    # treeHash 제외 무결성(schema·taskId·stage·cycle·doneWhen·findings)을 먼저 확인한다 —
    # 타 작업 verdict나 깨진 verdict에 userOverride를 찍거나 qa 실패 마커를 지우지 않는다.
    $preValidation = Validate-QaVerdict -VerdictObj $verdictObj -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $cycle -SkipWorktreeFingerprint
    if (-not $preValidation.Valid) {
        foreach ($r in $preValidation.Reasons) { Write-Log "⚠️ QA blocked 사용자 해제 거부 — 무결성 검증 실패: $r" ERROR }
        Write-Log "오류: treeHash 이외 무결성이 깨진 verdict는 사용자 해제하지 않습니다($($preValidation.Reasons.Count)건)." ERROR
        return 1
    }
    # 살아 있는 실행과 경합하지 않는다(R6c) — 재봉인과 동일한 가드.
    $live = Test-LiveStageActivity
    if ($live) {
        Write-Log "⛔ [사용자 해제] 살아 있는 실행이 있어 QA blocked 해제를 진행하지 않습니다: $live" ERROR
        return 1
    }
    $overrideAt = [datetime]::UtcNow.ToString('o')
    # 감사 파일에 기록할 verdict 파일 지문(해제 시점 기준 — 이후 봉인·재봉인으로 바뀔 수 있어 포렌식 근거).
    $verdictSha256 = $null
    try {
        $shaForAudit = [System.Security.Cryptography.SHA256]::Create()
        try {
            $verdictBytes = [System.IO.File]::ReadAllBytes($verdictAbs)
            $verdictSha256 = ([System.BitConverter]::ToString($shaForAudit.ComputeHash($verdictBytes))).Replace('-', '')
        } finally { $shaForAudit.Dispose() }
    } catch { $verdictSha256 = $null }
    $treeHashAtOverride = ''
    if ($verdictObj.PSObject.Properties.Name -contains 'treeHash') { $treeHashAtOverride = [string]$verdictObj.treeHash }

    # 감사 파일을 verdict RMW보다 먼저 쓴다 — RMW 성공 뒤 감사 쓰기가 실패하면 Test-QaVerdict가
    # 감사 파일 부족으로 차단하는 어긋난 상태가 되기 때문이다(R2b의 검증 순서와 정합).
    # RMW가 잠금 안에서 거부되면 새로 쓴 감사 파일을 정리해 고아 감사 파일이 남지 않게 한다.
    $auditRel = "$LogDir/$TaskId-qa-override.json"
    $auditAbs = Resolve-RepoPath $auditRel
    $auditExistedBefore = Test-Path -LiteralPath $auditAbs
    $auditValue = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        cycle = $cycle
        treeHash = $treeHashAtOverride
        reason = $ReasonText
        at = $overrideAt
        verdictSha256 = $verdictSha256
    }
    try {
        Write-AtomicJson -Path $auditAbs -Value $auditValue -Depth 6
    } catch {
        Write-Log "오류: 사용자 해제 감사 파일 기록에 실패했습니다($auditRel) — 해제를 거부합니다: $($_.Exception.Message)" ERROR
        return 1
    }

    $script:cfg134OverrideApplied = $false
    $script:cfg134OverrideRejected = $null
    try {
        Write-AtomicRMW -Path $verdictAbs -Transform {
            param($current)
            if ($null -eq $current) {
                $script:cfg134OverrideRejected = 'QA verdict가 RMW 잠금 획득 전에 사라졌거나 JSON 파싱에 실패했습니다.'
                return $null
            }
            # 잠금 안에서 최신 객체를 다시 검증한다 — 초기 검증과 잠금 획득 사이에 바뀌었을 수 있다.
            $currentValue = [string]$current.verdict
            if ($currentValue -ne 'blocked') {
                $script:cfg134OverrideRejected = "RMW 잠금 안에서 다시 읽은 verdict가 blocked가 아닙니다(verdict=$currentValue)."
                return $null
            }
            if ([bool]$current.synthetic -eq $true) {
                $script:cfg134OverrideRejected = 'RMW 잠금 안에서 다시 읽은 verdict가 합성(synthetic=true)입니다.'
                return $null
            }
            $lockedCycle = 0
            if ($current.PSObject.Properties.Name -notcontains 'cycle' -or -not [int]::TryParse([string]$current.cycle, [ref]$lockedCycle) -or $lockedCycle -ne $cycle) {
                $script:cfg134OverrideRejected = "RMW 잠금 안에서 다시 읽은 verdict의 cycle이 감사 기록($cycle)과 다릅니다."
                return $null
            }
            if ($current.PSObject.Properties.Name -contains 'userOverride' -and $null -ne $current.userOverride) {
                $script:cfg134OverrideRejected = 'RMW 잠금 안에서 다시 읽은 verdict에 이미 userOverride가 있습니다.'
                return $null
            }
            $lockedValidation = Validate-QaVerdict -VerdictObj $current -ExpectedTaskId $TaskId -ExpectedStage 'qa' -ExpectedCycle $lockedCycle -SkipWorktreeFingerprint
            if (-not $lockedValidation.Valid) {
                $script:cfg134OverrideRejected = "RMW 잠금 안에서 다시 읽은 verdict 무결성 검증 실패: $($lockedValidation.Reasons -join '; ')"
                return $null
            }
            $current | Add-Member -NotePropertyName userOverride -NotePropertyValue ([pscustomobject][ordered]@{
                reason = $ReasonText
                at = $overrideAt
                previousVerdict = 'blocked'
            }) -Force
            $script:cfg134OverrideApplied = $true
            return $current
        } -Depth 8
    } catch {
        if (-not $auditExistedBefore -and (Test-Path -LiteralPath $auditAbs)) { Remove-Item -LiteralPath $auditAbs -Force -ErrorAction SilentlyContinue }
        Remove-Variable -Name cfg134OverrideApplied -Scope Script -ErrorAction SilentlyContinue
        Remove-Variable -Name cfg134OverrideRejected -Scope Script -ErrorAction SilentlyContinue
        Write-Log "오류: QA blocked 사용자 해제 RMW 실패: $($_.Exception.Message)" ERROR
        return 1
    }
    $applied = [bool]$script:cfg134OverrideApplied
    $rejected = [string]$script:cfg134OverrideRejected
    Remove-Variable -Name cfg134OverrideApplied -Scope Script -ErrorAction SilentlyContinue
    Remove-Variable -Name cfg134OverrideRejected -Scope Script -ErrorAction SilentlyContinue
    if (-not [string]::IsNullOrWhiteSpace($rejected)) {
        if (-not $auditExistedBefore -and (Test-Path -LiteralPath $auditAbs)) { Remove-Item -LiteralPath $auditAbs -Force -ErrorAction SilentlyContinue }
        Write-Log "오류: QA blocked 사용자 해제를 거부합니다 — $rejected" ERROR
        return 1
    }
    if (-not $applied) { return 0 }
    # CFG134(R3): 해제 성공 시 qa 실패 마커를 해소한다 — -Chain 재개가 ④ 재디스패치 없이 ⑤에서 시작한다.
    Clear-FailureMarker -Stage 'qa'
    # CFG134(R6d): 재봉인과 같은 append-only 감사 로그에도 남긴다(trigger 구분).
    try {
        $resealAuditRel = "$LogDir/$TaskId-qa-reseal-audit.log"
        $resealAuditAbs = Resolve-RepoPath $resealAuditRel
        $resealAuditParent = Split-Path -Parent $resealAuditAbs
        if (-not [string]::IsNullOrWhiteSpace($resealAuditParent) -and -not (Test-Path -LiteralPath $resealAuditParent)) {
            New-Item -ItemType Directory -Path $resealAuditParent -Force | Out-Null
        }
        $auditEntry = [ordered]@{
            at = $overrideAt
            taskId = $TaskId
            reason = $ReasonText
            trigger = 'user-override'
            previousTreeHash = $treeHashAtOverride
            newTreeHash = $treeHashAtOverride
        } | ConvertTo-Json -Compress -Depth 4
        [System.IO.File]::AppendAllText($resealAuditAbs, $auditEntry + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log "⚠️ [qa] 사용자 해제는 적용됐지만 감사 로그 기록에 실패했습니다: $($_.Exception.Message)" WARN
    }
    Write-Log "✅ [qa] QA blocked 사용자 해제 — verdict 값 보존, userOverride 기록, qa 실패 마커 해소 (사유: $ReasonText, 감사: $auditRel)" SUCCESS
    return 0
}

# ── CFG043: 수동 완료·안전 재개 ─────────────────────────────────────────────
# 실행 중('running'/'starting') lease가 아직 만료되지 않았거나 살아 있는 락이 있는지 판정한다.
# 자동 재개(-Chain)가 이들을 "건드리지 않고" 멈추기 위한 가드다. stale(만료) lease나 종결
# lease는 재개를 막지 않는다 — 그게 재개가 진행해야 할 대상이기 때문이다.
# CFG071: -StagesToCheck 매개변수로 검사할 스테이지 집합을 좁힐 수 있다(기본값: 전체 3종).

