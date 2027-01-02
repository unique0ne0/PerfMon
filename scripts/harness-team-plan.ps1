# Harness team plan module — CFG139: quota exhaustion team reassignment.
# Resolve-QuotaTeamPlan is a pure function: no file, network, clock or process access.
# Get-QuotaTeamStates collects cached telemetry/health into per-team states (P2).

function Get-TeamPlanRawState {
    param([hashtable]$TeamStates, [string]$Team)
    if ($null -eq $TeamStates) { return 'unknown' }
    $key = $Team
    if ($Team -eq 'opencode') {
        if ($TeamStates.ContainsKey('opencode-go')) { $key = 'opencode-go' }
    }
    $raw = $null
    if ($TeamStates.ContainsKey($key)) { $raw = $TeamStates[$key] }
    if ($null -eq $raw) { return 'unknown' }
    $text = ([string]$raw).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($text)) { return 'unknown' }
    if ($text -notin @('ok', 'low', 'out', 'unknown')) { return 'unknown' }
    return $text
}

function Test-TeamPlanUnavailable {
    param([hashtable]$TeamStates, [string]$Team, [bool]$TreatLowAsExhausted)
    $state = Get-TeamPlanRawState -TeamStates $TeamStates -Team $Team
    if ($state -eq 'out') { return $true }
    if ($TreatLowAsExhausted -and $state -eq 'low') { return $true }
    return $false
}

function Get-TeamPlanCompletedTeams {
    param([hashtable]$CompletedStages, [string]$Stage)
    if ($null -eq $CompletedStages) { return @() }
    if (-not $CompletedStages.ContainsKey($Stage)) { return @() }
    $value = $CompletedStages[$Stage]
    if ($null -eq $value) { return @() }
    $teams = @()
    foreach ($item in @($value)) {
        $text = ([string]$item).Trim()
        if (-not [string]::IsNullOrWhiteSpace($text)) { $teams += $text }
    }
    return $teams
}

function Get-TeamPlanFixedTeams {
    param([hashtable]$FixedAssignees, [string]$Stage)
    if ($null -eq $FixedAssignees) { return @() }
    if (-not $FixedAssignees.ContainsKey($Stage)) { return @() }
    $value = $FixedAssignees[$Stage]
    if ($null -eq $value) { return @() }
    $teams = @()
    foreach ($item in @($value)) {
        $text = ([string]$item).Trim()
        if (-not [string]::IsNullOrWhiteSpace($text)) { $teams += $text }
    }
    return $teams
}

function Get-TeamPlanProfileTeam {
    param([string]$ProfileName)
    if ($ProfileName -match '^(claude|codex|gemini|opencode)-') { return $Matches[1].ToLowerInvariant() }
    return $null
}

function Get-TeamPlanExplicitProfile {
    # 패킷 Runtime Role Binding 또는 설정(roles.*)에 직접 적은 QA·최종 프로필. 기획 어댑터에서 유도된 값은 제외한다.
    param([string]$Role, [object]$RuntimeRoleBinding, [object]$Config)
    $field = "${Role}Profile"
    if ($null -ne $RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties[$field] -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeRoleBinding.$field)) {
        return [string]$RuntimeRoleBinding.$field
    }
    if ($null -ne $Config -and $null -ne $Config.roles -and $Config.roles.PSObject.Properties[$Role]) { return [string]$Config.roles.$Role }
    return ''
}

function Test-TeamPlanPreferredEligible {
    param([hashtable]$Avail, [object[]]$ImplTeams, [string]$Team)
    if ([string]::IsNullOrWhiteSpace($Team) -or -not $Avail.ContainsKey($Team) -or -not $Avail[$Team]) { return $false }
    if ($ImplTeams -contains $Team) { return $false }
    if ($Team -eq 'opencode' -and $ImplTeams -contains 'opencode-free') { return $false }
    return $true
}

function New-TeamPlanStage {
    param([object]$Team, [string]$Action, [string]$Reason, [object[]]$Teams = $null)
    $teamText = $null
    if ($null -ne $Team) {
        $candidateText = ([string]$Team).Trim()
        if (-not [string]::IsNullOrWhiteSpace($candidateText)) { $teamText = $candidateText }
    }
    $teamList = @()
    if ($null -ne $Teams) { $teamList = @($Teams | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
    if ($teamList.Count -eq 0 -and $null -ne $teamText) { $teamList = @($teamText) }
    return [pscustomobject]@{
        Team = $teamText
        Teams = $teamList
        Action = $Action
        Reason = $Reason
    }
}

function Get-TeamPlanFinalCandidate {
    param(
        [hashtable]$Avail,
        [object[]]$ImplTeams,
        [hashtable]$FixedAssignees,
        [string]$PreferredTeam
    )
    $fixedFinal = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'integration')
    if ($fixedFinal.Count -gt 0) {
        $ft = $fixedFinal[0]
        if ($Avail.ContainsKey($ft) -and $Avail[$ft] -and $ImplTeams -notcontains $ft) { return $ft }
        return $null
    }
    if (Test-TeamPlanPreferredEligible -Avail $Avail -ImplTeams $ImplTeams -Team $PreferredTeam) { return $PreferredTeam }
    $candidate = $null
    if ($Avail['claude']) { $candidate = 'claude' }
    elseif ($Avail['codex']) { $candidate = 'codex' }
    if ($null -eq $candidate) { return $null }
    if ($ImplTeams -contains $candidate) { return $null }
    return $candidate
}

function Get-TeamPlanQaCandidate {
    param(
        [hashtable]$Avail,
        [object[]]$ImplTeams,
        [object]$FinalTeam,
        [hashtable]$FixedAssignees,
        [string]$PreferredTeam
    )
    $fixedQa = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'qa')
    if ($fixedQa.Count -gt 0) {
        $fq = $fixedQa[0]
        if ($Avail.ContainsKey($fq) -and $Avail[$fq] -and $ImplTeams -notcontains $fq -and $fq -ne $FinalTeam) { return $fq }
        return $null
    }
    if ($PreferredTeam -ne $FinalTeam -and (Test-TeamPlanPreferredEligible -Avail $Avail -ImplTeams $ImplTeams -Team $PreferredTeam)) { return $PreferredTeam }
    foreach ($candidate in @('codex', 'gemini')) {
        if ($Avail[$candidate] -and $ImplTeams -notcontains $candidate -and $candidate -ne $FinalTeam) { return $candidate }
    }
    return $null
}

function Invoke-TeamPlanCompute {
    param(
        [hashtable]$TeamStates,
        [string]$DefaultImplTeam,
        [hashtable]$CompletedStages,
        [hashtable]$FixedAssignees,
        [bool]$TreatLowAsExhausted,
        [bool]$ClaudeProxied,
        [object[]]$ImplContributingTeams = @(),
        [hashtable]$PreferredTeams = @{}
    )
    $priorImpl = @()
    foreach ($pt in @($ImplContributingTeams)) {
        $ptText = ([string]$pt).Trim()
        if (-not [string]::IsNullOrWhiteSpace($ptText) -and $priorImpl -notcontains $ptText) { $priorImpl += $ptText }
    }
    $avail = @{}
    foreach ($t in @('codex', 'gemini', 'opencode', 'opencode-free')) {
        $avail[$t] = -not (Test-TeamPlanUnavailable -TeamStates $TeamStates -Team $t -TreatLowAsExhausted $TreatLowAsExhausted)
    }
    $claudeDirect = -not (Test-TeamPlanUnavailable -TeamStates $TeamStates -Team 'claude' -TreatLowAsExhausted $TreatLowAsExhausted)
    $claudeProxy = $avail['opencode']
    $avail['claude'] = ($claudeDirect -or $claudeProxy)

    $stages = [ordered]@{}

    # ── planning ──────────────────────────────────────────────────────────
    $completedPlanning = @(Get-TeamPlanCompletedTeams -CompletedStages $CompletedStages -Stage 'planning')
    if ($completedPlanning.Count -gt 0) {
        $stages.planning = New-TeamPlanStage -Team $completedPlanning[0] -Action 'skip' -Reason 'completed'
    } else {
        $fixedPlanning = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'planning')
        if ($fixedPlanning.Count -gt 0) {
            $missing = $false
            foreach ($ft in $fixedPlanning) { if (-not $avail.ContainsKey($ft) -or -not $avail[$ft]) { $missing = $true } }
            if ($missing) {
                $stages.planning = New-TeamPlanStage -Team $fixedPlanning[0] -Action 'stop' -Reason 'fixed-assignee-exhausted'
            } else {
                $stages.planning = New-TeamPlanStage -Team $fixedPlanning[0] -Action 'run' -Reason 'fixed'
            }
        } else {
            $planningTeam = $null
            foreach ($candidate in @(@($PreferredTeams['planning'], 'claude', 'codex', 'gemini', 'opencode') | Where-Object { $_ })) {
                if ($avail[$candidate]) { $planningTeam = $candidate; break }
            }
            if ($null -eq $planningTeam) {
                $stages.planning = New-TeamPlanStage -Team $null -Action 'stop' -Reason 'all-teams-exhausted'
            } else {
                $stages.planning = New-TeamPlanStage -Team $planningTeam -Action 'run' -Reason 'selected'
            }
        }
    }
    $planningTeam = $stages.planning.Team

    # ── impl ──────────────────────────────────────────────────────────────
    $completedImpl = @(Get-TeamPlanCompletedTeams -CompletedStages $CompletedStages -Stage 'impl')
    $implTeams = @()
    if ($completedImpl.Count -gt 0) {
        $implTeams = @($completedImpl)
        foreach ($pt in $priorImpl) { if ($implTeams -notcontains $pt) { $implTeams += $pt } }
        $stages.impl = New-TeamPlanStage -Team $implTeams[0] -Action 'skip' -Reason 'completed' -Teams $implTeams
    } else {
        $fixedImpl = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'impl')
        if ($fixedImpl.Count -gt 0) {
            $missing = $false
            foreach ($ft in $fixedImpl) { if (-not $avail.ContainsKey($ft) -or -not $avail[$ft]) { $missing = $true } }
            if ($missing) {
                $stages.impl = New-TeamPlanStage -Team $fixedImpl[0] -Action 'stop' -Reason 'fixed-assignee-exhausted' -Teams $fixedImpl
            } else {
                $implTeams = @($fixedImpl)
                foreach ($pt in $priorImpl) { if ($implTeams -notcontains $pt) { $implTeams += $pt } }
                $stages.impl = New-TeamPlanStage -Team $implTeams[0] -Action 'run' -Reason 'fixed' -Teams $implTeams
            }
        } else {
            $order = @($DefaultImplTeam)
            foreach ($d in @('opencode', 'gemini')) {
                if ($order -notcontains $d) { $order += $d }
            }
            if ($order -notcontains 'codex') { $order += 'codex' }
            if ($order -notcontains 'opencode-free') { $order += 'opencode-free' }
            $chosen = $null
            $firstAvailable = $null
            foreach ($candidate in $order) {
                if (-not $avail[$candidate]) { continue }
                if ($null -eq $firstAvailable) { $firstAvailable = $candidate }
                if ($candidate -in @('opencode', 'gemini') -or $candidate -eq $DefaultImplTeam) {
                    $candImplTeams = @($candidate)
                    foreach ($pt in $priorImpl) { if ($candImplTeams -notcontains $pt) { $candImplTeams += $pt } }
                    $finCand = Get-TeamPlanFinalCandidate -Avail $avail -ImplTeams $candImplTeams -FixedAssignees $FixedAssignees -PreferredTeam $PreferredTeams['integration']
                    $qaCand = Get-TeamPlanQaCandidate -Avail $avail -ImplTeams $candImplTeams -FinalTeam $finCand -FixedAssignees $FixedAssignees -PreferredTeam $PreferredTeams['qa']
                    if ($null -ne $qaCand) { $chosen = $candidate; break }
                }
            }
            if ($null -eq $chosen) { $chosen = $firstAvailable }
            if ($null -eq $chosen) {
                $stages.impl = New-TeamPlanStage -Team $null -Action 'stop' -Reason 'all-teams-exhausted'
            } else {
                $implTeams = @($chosen)
                foreach ($pt in $priorImpl) { if ($implTeams -notcontains $pt) { $implTeams += $pt } }
                $stages.impl = New-TeamPlanStage -Team $chosen -Action 'run' -Reason 'selected' -Teams $implTeams
            }
        }
    }
    if ($implTeams.Count -eq 0 -and $null -ne $stages.impl.Team) { $implTeams = @([string]$stages.impl.Team) }

    # ── integration (final) ───────────────────────────────────────────────
    $completedFinal = @(Get-TeamPlanCompletedTeams -CompletedStages $CompletedStages -Stage 'integration')
    if ($completedFinal.Count -gt 0) {
        $stages.integration = New-TeamPlanStage -Team $completedFinal[0] -Action 'skip' -Reason 'completed'
    } else {
        $fixedFinal = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'integration')
        if ($fixedFinal.Count -gt 0) {
            $missing = $false
            foreach ($ft in $fixedFinal) { if (-not $avail.ContainsKey($ft) -or -not $avail[$ft]) { $missing = $true } }
            if ($missing) {
                $stages.integration = New-TeamPlanStage -Team $fixedFinal[0] -Action 'stop' -Reason 'fixed-assignee-exhausted'
            } elseif ($implTeams -contains $fixedFinal[0]) {
                $stages.integration = New-TeamPlanStage -Team $fixedFinal[0] -Action 'stop' -Reason 'role-contention'
            } else {
                $stages.integration = New-TeamPlanStage -Team $fixedFinal[0] -Action 'run' -Reason 'fixed'
            }
        } else {
            $finalTeam = Get-TeamPlanFinalCandidate -Avail $avail -ImplTeams $implTeams -FixedAssignees @{} -PreferredTeam $PreferredTeams['integration']
            if ($null -eq $finalTeam) {
                $stages.integration = New-TeamPlanStage -Team $null -Action 'wait' -Reason 'final-pending'
            } else {
                $stages.integration = New-TeamPlanStage -Team $finalTeam -Action 'run' -Reason 'selected'
            }
        }
    }
    $finalTeam = $stages.integration.Team

    # ── planning_review ───────────────────────────────────────────────────
    $completedReview = @(Get-TeamPlanCompletedTeams -CompletedStages $CompletedStages -Stage 'planning_review')
    if ($completedReview.Count -gt 0) {
        $stages.planning_review = New-TeamPlanStage -Team $completedReview[0] -Action 'skip' -Reason 'completed'
    } else {
        $fixedReview = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'planning_review')
        if ($fixedReview.Count -gt 0) {
            $missing = $false
            foreach ($ft in $fixedReview) { if (-not $avail.ContainsKey($ft) -or -not $avail[$ft]) { $missing = $true } }
            if ($missing) {
                $stages.planning_review = New-TeamPlanStage -Team $fixedReview[0] -Action 'stop' -Reason 'fixed-assignee-exhausted'
            } elseif ($fixedReview[0] -eq $planningTeam -or $implTeams -contains $fixedReview[0]) {
                $stages.planning_review = New-TeamPlanStage -Team $fixedReview[0] -Action 'stop' -Reason 'role-contention'
            } else {
                $stages.planning_review = New-TeamPlanStage -Team $fixedReview[0] -Action 'run' -Reason 'fixed'
            }
        } else {
            $reviewTeam = $null
            foreach ($candidate in @('gemini', 'codex')) {
                if ($avail[$candidate] -and $candidate -ne $planningTeam -and $implTeams -notcontains $candidate) { $reviewTeam = $candidate; break }
            }
            if ($null -eq $reviewTeam) {
                $stages.planning_review = New-TeamPlanStage -Team $null -Action 'skip' -Reason 'no-eligible-team'
            } else {
                $stages.planning_review = New-TeamPlanStage -Team $reviewTeam -Action 'run' -Reason 'selected'
            }
        }
    }

    # ── qa ────────────────────────────────────────────────────────────────
    $completedQa = @(Get-TeamPlanCompletedTeams -CompletedStages $CompletedStages -Stage 'qa')
    if ($completedQa.Count -gt 0) {
        $stages.qa = New-TeamPlanStage -Team $completedQa[0] -Action 'skip' -Reason 'completed'
    } else {
        $fixedQa = @(Get-TeamPlanFixedTeams -FixedAssignees $FixedAssignees -Stage 'qa')
        if ($fixedQa.Count -gt 0) {
            $missing = $false
            foreach ($ft in $fixedQa) { if (-not $avail.ContainsKey($ft) -or -not $avail[$ft]) { $missing = $true } }
            if ($missing) {
                $stages.qa = New-TeamPlanStage -Team $fixedQa[0] -Action 'stop' -Reason 'fixed-assignee-exhausted'
            } elseif ($implTeams -contains $fixedQa[0] -or $fixedQa[0] -eq $finalTeam) {
                $stages.qa = New-TeamPlanStage -Team $fixedQa[0] -Action 'stop' -Reason 'role-contention'
            } else {
                $stages.qa = New-TeamPlanStage -Team $fixedQa[0] -Action 'run' -Reason 'fixed'
            }
        } else {
            $qaTeam = Get-TeamPlanQaCandidate -Avail $avail -ImplTeams $implTeams -FinalTeam $finalTeam -FixedAssignees @{} -PreferredTeam $PreferredTeams['qa']
            if ($null -eq $qaTeam) {
                $stages.qa = New-TeamPlanStage -Team $null -Action 'skip' -Reason 'no-eligible-team'
            } else {
                $stages.qa = New-TeamPlanStage -Team $qaTeam -Action 'run' -Reason 'selected'
            }
        }
    }

    return [pscustomobject]@{
        ClaudeProxied = [bool]$ClaudeProxied
        Stages = [pscustomobject]$stages
    }
}

function Resolve-QuotaTeamPlan {
    # Pure function: maps team states + completed/fixed assignees to per-stage team plans.
    # CFG142: optional -GoReview ({Eligible; PlanningReviewModel; QaModel; QaModels}) fills
    # skip/no-eligible-team review slots with an opencode Go model when quota allows.
    param(
        [hashtable]$TeamStates = @{},
        [string]$DefaultImplTeam = 'opencode',
        [hashtable]$CompletedStages = @{},
        [hashtable]$FixedAssignees = @{},
        [object[]]$ImplContributingTeams = @(),
        # 직접 지정된 기본 담당(planning·qa·integration) — 가용하면 표의 기본 순서보다 먼저 쓴다.
        [hashtable]$PreferredTeams = @{},
        [object]$GoReview = $null
    )
    if ($null -eq $TeamStates) { $TeamStates = @{} }
    if ($null -eq $CompletedStages) { $CompletedStages = @{} }
    if ($null -eq $FixedAssignees) { $FixedAssignees = @{} }
    if ($null -eq $PreferredTeams) { $PreferredTeams = @{} }
    $validTeams = @('claude', 'codex', 'gemini', 'opencode', 'opencode-free')
    foreach ($fixedStage in $FixedAssignees.Keys) {
        if ($fixedStage -notin @('planning', 'planning_review', 'impl', 'qa', 'integration')) {
            throw "Unknown fixed role: $fixedStage"
        }
        foreach ($ft in @($FixedAssignees[$fixedStage])) {
            if (-not [string]::IsNullOrWhiteSpace([string]$ft) -and ([string]$ft) -notin $validTeams) {
                throw "Unknown fixed assignee team: $ft"
            }
        }
    }
    if ($DefaultImplTeam -notin @('opencode', 'gemini', 'codex')) {
        throw "Unknown default implementation team: $DefaultImplTeam"
    }
    $claudeRaw = Get-TeamPlanRawState -TeamStates $TeamStates -Team 'claude'
    $claudeProxied = ($claudeRaw -eq 'low' -or $claudeRaw -eq 'out')
    $first = Invoke-TeamPlanCompute -TeamStates $TeamStates -DefaultImplTeam $DefaultImplTeam -CompletedStages $CompletedStages -FixedAssignees $FixedAssignees -TreatLowAsExhausted $true -ClaudeProxied $claudeProxied -ImplContributingTeams $ImplContributingTeams -PreferredTeams $PreferredTeams
    $finalPlan = $first
    if ($first.Stages.qa.Action -eq 'skip' -or $first.Stages.integration.Action -eq 'wait') {
        $finalPlan = Invoke-TeamPlanCompute -TeamStates $TeamStates -DefaultImplTeam $DefaultImplTeam -CompletedStages $CompletedStages -FixedAssignees $FixedAssignees -TreatLowAsExhausted $false -ClaudeProxied $claudeProxied -ImplContributingTeams $ImplContributingTeams -PreferredTeams $PreferredTeams
    }
    # CFG142 P1: Go 대체는 기존 1차·2차 계산이 끝난 최종 결과의 생략 자리(skip/no-eligible-team)만 채운다.
    # completed·fixed-*·role-contention·최종 wait는 건드리지 않는다. -GoReview 없으면 완전히 동일하다.
    if ($null -ne $GoReview -and $GoReview.PSObject.Properties['Eligible'] -and $GoReview.Eligible -eq $true) {
        $reviewStage = $finalPlan.Stages.planning_review
        if ($null -ne $reviewStage -and $reviewStage.Action -eq 'skip' -and $reviewStage.Reason -eq 'no-eligible-team') {
            $reviewModel = $null
            if ($GoReview.PSObject.Properties['PlanningReviewModel'] -and -not [string]::IsNullOrWhiteSpace([string]$GoReview.PlanningReviewModel)) {
                $reviewModel = [string]$GoReview.PlanningReviewModel
            }
            if ($reviewModel) {
                $reviewStage.Team = 'opencode'
                $reviewStage.Teams = @('opencode')
                $reviewStage.Action = 'run'
                $reviewStage.Reason = 'go-review-substitute'
                $reviewStage | Add-Member -NotePropertyName ReviewModel -NotePropertyValue $reviewModel -Force
                $reviewStage | Add-Member -NotePropertyName ReviewModels -NotePropertyValue @($reviewModel) -Force
            }
        }
        # 최종이 wait이면 QA도 채우지 않는다(지금의 최종 대기 흐름 유지).
        if ($finalPlan.Stages.integration.Action -ne 'wait') {
            $qaStage = $finalPlan.Stages.qa
            if ($null -ne $qaStage -and $qaStage.Action -eq 'skip' -and $qaStage.Reason -eq 'no-eligible-team') {
                $qaModel = $null
                if ($GoReview.PSObject.Properties['QaModel'] -and -not [string]::IsNullOrWhiteSpace([string]$GoReview.QaModel)) {
                    $qaModel = [string]$GoReview.QaModel
                }
                if ($qaModel) {
                    $qaModels = @($qaModel)
                    if ($GoReview.PSObject.Properties['QaModels'] -and $null -ne $GoReview.QaModels -and @($GoReview.QaModels).Count -gt 0) {
                        $qaModels = @($GoReview.QaModels | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                    }
                    if ($qaModels.Count -eq 0) { $qaModels = @($qaModel) }
                    $qaStage.Team = 'opencode'
                    $qaStage.Teams = @('opencode')
                    $qaStage.Action = 'run'
                    $qaStage.Reason = 'go-review-substitute'
                    $qaStage | Add-Member -NotePropertyName ReviewModel -NotePropertyValue $qaModel -Force
                    $qaStage | Add-Member -NotePropertyName ReviewModels -NotePropertyValue @($qaModels) -Force
                }
            }
        }
    }
    return $finalPlan
}

function ConvertTo-TeamQuotaStateFromProviderState {
    param([object]$State)
    if ($null -eq $State) { return 'unknown' }
    $value = [string]$State.State
    $reason = ([string]$State.Reason).Trim()
    if ($value -eq 'ok') { return 'ok' }
    if ($value -eq 'low') {
        $minRemaining = $null
        $values = @($State.WeeklyRemaining, $State.FiveHourRemaining)
        foreach ($v in $values) {
            if ($null -eq $v) { continue }
            $parsed = Get-QuotaNumberOrNull -Value $v
            if ($null -eq $parsed) { continue }
            if ($null -eq $minRemaining -or $parsed -lt $minRemaining) { $minRemaining = $parsed }
        }
        if ($null -ne $minRemaining -and $minRemaining -le 1.0) { return 'out' }
        if ($reason -in @('over-cap', 'hard-cap')) { return 'low' }
        return 'low'
    }
    if ($value -eq 'out') { return 'out' }
    return 'unknown'
}

function Get-TeamQuotaStateDetails {
    param(
        [object]$Config,
        [string]$ClaudeQuotaPath,
        [string]$CodexSessionsRoot,
        [string]$AgyQuotaPath,
        [string]$ProviderHealthPath,
        [DateTime]$Now = (Get-Date)
    )
    $providerPolicy = $null
    $planningPolicy = $null
    if ($null -ne $Config) {
        if ($Config.PSObject.Properties['providerQuotaPolicy']) { $providerPolicy = $Config.providerQuotaPolicy }
        if ($Config.PSObject.Properties['planningQuotaPolicy']) { $planningPolicy = $Config.planningQuotaPolicy }
    }
    $details = @{}
    foreach ($t in @('claude', 'codex', 'gemini', 'opencode-go', 'opencode-free')) {
        $details[$t] = [pscustomobject]@{ State = 'unknown'; Reason = 'unknown' }
    }
    try {
        if ($providerPolicy -and $providerPolicy.enabled -eq $true) {
            $claudeTelemetry = Read-QuotaTelemetry -Path $ClaudeQuotaPath
            $claudeState = Get-ProviderQuotaState -Principal 'claude' -Policy $providerPolicy -Telemetry $claudeTelemetry -Now $Now -PlanningPolicy $planningPolicy
            $st = ConvertTo-TeamQuotaStateFromProviderState -State $claudeState
            $r = if ($claudeState) { [string]$claudeState.Reason } else { 'unknown' }
            if ($st -eq 'out' -and $r -like 'low-*') { $r = 'out-' + $r.Substring(4) }
            $details.claude = [pscustomobject]@{ State = $st; Reason = $r }
        }
    } catch { }
    try {
        if ($providerPolicy -and $providerPolicy.enabled -eq $true) {
            $codexTelemetry = Read-CodexQuotaTelemetry -SessionsRoot $CodexSessionsRoot
            $codexState = Get-ProviderQuotaState -Principal 'codex' -Policy $providerPolicy -Telemetry $codexTelemetry -Now $Now
            $st = ConvertTo-TeamQuotaStateFromProviderState -State $codexState
            $r = if ($codexState) { [string]$codexState.Reason } else { 'unknown' }
            if ($st -eq 'out' -and $r -like 'low-*') { $r = 'out-' + $r.Substring(4) }
            $details.codex = [pscustomobject]@{ State = $st; Reason = $r }
        }
    } catch { }
    try {
        if ($providerPolicy -and $providerPolicy.enabled -eq $true) {
            $geminiTelemetry = Read-AgyQuotaTelemetry -Path $AgyQuotaPath
            $geminiState = Get-ProviderQuotaState -Principal 'gemini' -Policy $providerPolicy -Telemetry $geminiTelemetry -Now $Now
            $st = ConvertTo-TeamQuotaStateFromProviderState -State $geminiState
            $r = if ($geminiState) { [string]$geminiState.Reason } else { 'unknown' }
            if ($st -eq 'out' -and $r -like 'low-*') { $r = 'out-' + $r.Substring(4) }
            $details.gemini = [pscustomobject]@{ State = $st; Reason = $r }
        }
    } catch { }
    try {
        $state = Get-OpenCodeTeamQuotaState -ProviderHealthPath $ProviderHealthPath -Principal 'opencode-go'
        $reason = if ($state -eq 'out') { 'quota-cooldown' } else { 'ok' }
        $details['opencode-go'] = [pscustomobject]@{ State = $state; Reason = $reason }
    } catch { }
    try {
        $state = Get-OpenCodeTeamQuotaState -ProviderHealthPath $ProviderHealthPath -Principal 'opencode-free'
        $reason = if ($state -eq 'out') { 'quota-cooldown' } else { 'ok' }
        $details['opencode-free'] = [pscustomobject]@{ State = $state; Reason = $reason }
    } catch { }
    return $details
}

function Get-OpenCodeTeamQuotaState {
    param([string]$ProviderHealthPath, [string]$Principal)
    if ([string]::IsNullOrWhiteSpace($ProviderHealthPath) -or -not (Test-Path -LiteralPath $ProviderHealthPath)) { return 'ok' }
    $health = $null
    try { $health = Read-ProviderHealth -Path $ProviderHealthPath } catch { return 'unknown' }
    if ($null -eq $health -or $null -eq $health.providers) { return 'ok' }
    $entry = $health.providers."principal:$Principal"
    if ($null -eq $entry -or -not $entry.nextProbeAt) { return 'ok' }
    $probeLocal = $null
    try { $probeLocal = ConvertTo-QuotaLocalTime -Value $entry.nextProbeAt } catch { $probeLocal = $null }
    if ($null -eq $probeLocal -or $probeLocal -le (Get-Date)) { return 'ok' }
    $reason = ([string]$entry.reason).Trim().ToLowerInvariant()
    $source = ([string]$entry.source).Trim().ToLowerInvariant()
    if ($source -eq 'operator') { return 'out' }
    if ($reason -in @('quota', 'billing')) { return 'out' }
    return 'ok'
}

function Get-QuotaTeamStates {
    # P2 state collection from cached telemetry/provider health. No external process/network call.
    param(
        [object]$Config,
        [string]$ClaudeQuotaPath,
        [string]$CodexSessionsRoot,
        [string]$AgyQuotaPath,
        [string]$ProviderHealthPath,
        [DateTime]$Now = (Get-Date),
        [hashtable]$OverrideStates = $null
    )
    $providerPolicy = $null
    $planningPolicy = $null
    if ($null -ne $Config) {
        if ($Config.PSObject.Properties['providerQuotaPolicy']) { $providerPolicy = $Config.providerQuotaPolicy }
        if ($Config.PSObject.Properties['planningQuotaPolicy']) { $planningPolicy = $Config.planningQuotaPolicy }
    }
    $states = @{
        claude = 'unknown'
        codex = 'unknown'
        gemini = 'unknown'
        'opencode-go' = 'unknown'
        'opencode-free' = 'unknown'
    }
    try {
        $claudeTelemetry = $null
        if ($providerPolicy -and $providerPolicy.enabled -eq $true) {
            $claudeTelemetry = Read-QuotaTelemetry -Path $ClaudeQuotaPath
            $claudeState = Get-ProviderQuotaState -Principal 'claude' -Policy $providerPolicy -Telemetry $claudeTelemetry -Now $Now -PlanningPolicy $planningPolicy
            $states.claude = ConvertTo-TeamQuotaStateFromProviderState -State $claudeState
        }
    } catch { $states.claude = 'unknown' }
    try {
        if ($providerPolicy -and $providerPolicy.enabled -eq $true) {
            $codexTelemetry = Read-CodexQuotaTelemetry -SessionsRoot $CodexSessionsRoot
            $codexState = Get-ProviderQuotaState -Principal 'codex' -Policy $providerPolicy -Telemetry $codexTelemetry -Now $Now
            $states.codex = ConvertTo-TeamQuotaStateFromProviderState -State $codexState
        }
    } catch { $states.codex = 'unknown' }
    try {
        if ($providerPolicy -and $providerPolicy.enabled -eq $true) {
            $geminiTelemetry = Read-AgyQuotaTelemetry -Path $AgyQuotaPath
            $geminiState = Get-ProviderQuotaState -Principal 'gemini' -Policy $providerPolicy -Telemetry $geminiTelemetry -Now $Now
            $states.gemini = ConvertTo-TeamQuotaStateFromProviderState -State $geminiState
        }
    } catch { $states.gemini = 'unknown' }
    try { $states['opencode-go'] = Get-OpenCodeTeamQuotaState -ProviderHealthPath $ProviderHealthPath -Principal 'opencode-go' } catch { $states['opencode-go'] = 'unknown' }
    try { $states['opencode-free'] = Get-OpenCodeTeamQuotaState -ProviderHealthPath $ProviderHealthPath -Principal 'opencode-free' } catch { $states['opencode-free'] = 'unknown' }
    if ($null -ne $OverrideStates) {
        foreach ($key in $OverrideStates.Keys) {
            $states[$key] = [string]$OverrideStates[$key]
        }
    }
    return $states
}

function Get-DefaultImplTeamFromRoute {
    param([object]$Config)
    if ($null -eq $Config) { return 'opencode' }
    $routeName = $null
    if ($Config.PSObject.Properties['roles'] -and $null -ne $Config.roles -and $Config.roles.PSObject.Properties['impl']) {
        $routeName = [string]$Config.roles.impl
    }
    if ([string]::IsNullOrWhiteSpace($routeName)) { return 'opencode' }
    if ($routeName -eq 'gemini-implementation') { return 'gemini' }
    if ($routeName -eq 'codex-implementation') { return 'codex' }
    return 'opencode'
}

function Resolve-TeamPlanProfileName {
    param([string]$Team, [string]$Role)
    if ([string]::IsNullOrWhiteSpace($Team)) { return $null }
    switch ($Role) {
        'planning' {
            switch ($Team) {
                'claude' { return 'claude-planning' }
                'codex' { return 'codex-planning' }
                'gemini' { return 'gemini-planning' }
                'opencode' { return 'opencode-planning' }
            }
        }
        'planning_review' {
            switch ($Team) {
                'claude' { return 'claude-planning' }
                'codex' { return 'codex-planning' }
                'gemini' { return 'gemini-planning' }
                'opencode' { return 'opencode-planning' }
            }
        }
        'qa' {
            switch ($Team) {
                'claude' { return 'claude-qa' }
                'codex' { return 'codex-qa' }
                'gemini' { return 'gemini-qa' }
                'opencode' { return 'opencode-qa' }
            }
        }
        'integration' {
            switch ($Team) {
                'claude' { return 'claude-integration-opus' }
                'codex' { return 'codex-integration' }
                'gemini' { return 'gemini-integration' }
                'opencode' { return 'opencode-integration' }
            }
        }
    }
    return $null
}

function Resolve-TeamPlanImplementationRoute {
    param([string]$Team, [object]$Config)
    if ([string]::IsNullOrWhiteSpace($Team)) { return 'independent-planned' }
    if ($Team -eq 'gemini') { return 'gemini-implementation' }
    if ($Team -eq 'codex') { return 'codex-implementation' }
    if ($Team -eq 'opencode-free') { return 'free-implementation' }
    return 'independent-planned'
}
