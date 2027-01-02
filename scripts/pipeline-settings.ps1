# /0 첫 줄: 파이프라인 팀 구성 한 줄 + Claude 주간 사용량/해당 요일 상한. 디스패처와 같은 판정 함수를 쓴다(읽기 전용).
param(
    [string]$ProjectRoot = (Get-Location).Path,
    [string]$ClaudeQuotaPath,
    [string]$AgyQuotaPath,
    [string]$CodexSessionsRoot,
    [string]$ProviderHealthPath,
    [switch]$NoProbe
)
$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false); [Console]::OutputEncoding = $utf8NoBom; $OutputEncoding = $utf8NoBom
. (Join-Path $PSScriptRoot 'model-profile.ps1')
$contractsModule = Join-Path $PSScriptRoot 'harness-contracts.ps1'
if (Test-Path -LiteralPath $contractsModule) { . $contractsModule }
$healthModule = Join-Path $PSScriptRoot 'harness-model-chain.ps1'
if (Test-Path -LiteralPath $healthModule) { . $healthModule }
$teamPlanModule = Join-Path $PSScriptRoot 'harness-team-plan.ps1'
if (-not (Test-Path -LiteralPath $teamPlanModule)) { $teamPlanModule = Join-Path $ProjectRoot 'global\harness\harness-team-plan.ps1' }
if (Test-Path -LiteralPath $teamPlanModule) { . $teamPlanModule }

if ([string]::IsNullOrWhiteSpace($ClaudeQuotaPath)) { $ClaudeQuotaPath = Get-QuotaTelemetryPath }
if ([string]::IsNullOrWhiteSpace($AgyQuotaPath)) { $AgyQuotaPath = Get-AgyQuotaTelemetryPath }
if ([string]::IsNullOrWhiteSpace($CodexSessionsRoot)) { $CodexSessionsRoot = Get-CodexQuotaSessionsRoot }
if ([string]::IsNullOrWhiteSpace($ProviderHealthPath)) {
    $stateRoot = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.agents\harness-state' } else { Join-Path ([IO.Path]::GetTempPath()) 'agents-harness-state' }
    $ProviderHealthPath = Join-Path $stateRoot 'provider-health.json'
}

$central = Join-Path $ProjectRoot 'scripts/model-profiles.json'
if (-not (Test-Path -LiteralPath $central)) { $central = Join-Path $PSScriptRoot 'model-profiles.json' }
# CFG139 P8: 로컬 설정은 디스패처와 같은 저장소 루트 파일을 읽는다(scripts/ 아래가 아니다).
$local = Join-Path $ProjectRoot 'model-profiles.local.json'
$overrides = @()
try {
    $config = Read-ModelProfileConfig -CentralPath $central -LocalPath $local -LocalOverrides ([ref]$overrides) 3>$null
    $now = Get-Date
    # CFG125 R1(a): 판정 전에 주간 쿼터 스냅샷을 갱신한다. probeEnabled일 때만 호출하며
    # 10분 캐시가 살아 있으면 네트워크를 타지 않는다(실패는 $false로 무시 — 기존 fallback 경로).
    $probePolicy = $config.planningQuotaPolicy
    if (-not $NoProbe -and $null -ne $probePolicy -and $probePolicy.enabled -eq $true -and $probePolicy.probeEnabled -eq $true) {
        $null = Update-ClaudeQuotaTelemetry -Path $ClaudeQuotaPath -Policy $probePolicy -Now $now
    }
    $plan = Resolve-RoleProfile -Role planning -Config $config -LocalOverrides $overrides -QuotaTelemetryPath $ClaudeQuotaPath -Now $now
    $r = Resolve-PipelineRouting -Config $config -PlanningProfile $plan.Name -PlanningAdapter $plan.Adapter -AllowReassignment 3>$null
} catch {
    Write-Output "파이프라인 세팅 판정 실패 — $($_.Exception.Message)"
    exit 0
}

# CFG135(P4/R8): 캐시 기반 사전 전환 표시. 이 스크립트는 agy를 실행하지 않는다(캐시 읽기만).
$providerPolicy = $config.providerQuotaPolicy
$providerTelemetry = @{
    claude = Read-QuotaTelemetry -Path $ClaudeQuotaPath
    codex  = Read-CodexQuotaTelemetry -SessionsRoot $CodexSessionsRoot
    gemini = Read-AgyQuotaTelemetry -Path $AgyQuotaPath
}
$preemptEnabled = ($null -ne $providerPolicy -and $providerPolicy.enabled -eq $true)

function Get-QuotaAwareStageDisplay {
    param([string]$StartProfile, [string]$FallbackAdapter, [string]$FallbackModel, [switch]$KeepAdapter)
    $adapter = $FallbackAdapter
    $model = $FallbackModel
    $startProfileObj = $null
    if ($config.profiles -and $StartProfile) { $startProfileObj = $config.profiles.$StartProfile }
    if ($startProfileObj) {
        if (-not $adapter) { $adapter = [string]$startProfileObj.adapter }
        if (-not $model) { $model = [string]$startProfileObj.model }
    }
    if ($preemptEnabled -and $startProfileObj) {
        try {
            $chainNames = Resolve-ProfileChain -ProfileName $StartProfile -Config $config
            $selection = Resolve-QuotaPreemptedChain -ProfileNames $chainNames -Config $config -Policy $providerPolicy -Telemetry $providerTelemetry -PlanningPolicy $config.planningQuotaPolicy -Now $now
            if ($null -ne $selection.Preempted -and $selection.Slots.Count -gt 0) {
                if (-not $KeepAdapter) { $adapter = [string]$selection.Slots[0].Adapter }
                $model = "$([string]$selection.Slots[0].Model) (쿼터 전환)"
            }
        } catch { }
    }
    return @{ Adapter = $adapter; Model = $model }
}

function Get-TeamPlanStageDisplay {
    param([string]$Team, [string]$Role, [object]$StagePlan = $null)
    if ($null -ne $StagePlan -and $StagePlan.PSObject.Properties['Reason'] -and [string]$StagePlan.Reason -eq 'go-review-substitute') {
        if ($StagePlan.PSObject.Properties['ReviewModel'] -and -not [string]::IsNullOrWhiteSpace([string]$StagePlan.ReviewModel)) {
            return [string]$StagePlan.ReviewModel
        }
    }
    if ([string]::IsNullOrWhiteSpace($Team)) { return $null }
    if ($Role -eq 'impl') {
        $routeName = Resolve-TeamPlanImplementationRoute -Team $Team -Config $config
        if ($Team -eq 'opencode' -and $config.roles -and $config.roles.PSObject.Properties['impl']) {
            $configuredRoute = [string]$config.roles.impl
            if ($configuredRoute -in @('independent-planned', 'claude-planned')) { $routeName = $configuredRoute }
        }
        $models = @()
        if ($null -ne $config.routes.$routeName) { $models = @($config.routes.$routeName) }
        if ($teamPlan -and $teamPlan.ClaudeProxied) {
            $filtered = @()
            foreach ($m in $models) {
                $fam = ''
                if ($config.modelCatalog -and $config.modelCatalog.$m) { $fam = [string]$config.modelCatalog.$m.family }
                if ($fam -eq 'glm') { continue }
                $filtered += $m
            }
            if ($filtered.Count -gt 0) { $models = @($filtered) }
        }
        if ($models.Count -gt 0) { return [string]$models[0] }
        return $Team
    }
    $profileRole = if ($Role -eq 'qa') { 'qa' } elseif ($Role -eq 'integration') { 'integration' } else { 'planning' }
    $profileName = Resolve-TeamPlanProfileName -Team $Team -Role $profileRole
    $preferredProfile = if ($Role -eq 'planning') { [string]$plan.Name } elseif ($Role -in @('qa', 'integration')) { Get-TeamPlanExplicitProfile -Role $Role -Config $config } else { '' }
    if ((Get-TeamPlanProfileTeam $preferredProfile) -eq $Team) { $profileName = $preferredProfile }
    if ([string]::IsNullOrWhiteSpace($profileName) -or -not $config.profiles.$profileName) { return $Team }
    $disp = Get-QuotaAwareStageDisplay -StartProfile $profileName -FallbackAdapter ([string]$config.profiles.$profileName.adapter) -FallbackModel ([string]$config.profiles.$profileName.model)
    $displayAdapter = [string]$disp.Adapter
    if ($Role -eq 'planning_review' -and $displayAdapter -eq 'antigravity') { $displayAdapter = 'agy' }
    return "$displayAdapter/$($disp.Model)"
}

# 주간 사용량·해당 요일 상한
$policy = $config.planningQuotaPolicy
$telemetry = Read-QuotaTelemetry -Path $ClaudeQuotaPath
$usage = if ($telemetry -and $null -ne $telemetry.SevenDayPercent) { "$($telemetry.SevenDayPercent)%" } else { '미수집' }
$capText = '정책 꺼짐'
if ($policy -and $policy.enabled -eq $true) {
    $d = Get-QuotaPlanningDecision -Policy $policy -SevenDayPercent 0 -ObservedAt $now -Now $now
    $dayKo = @{ Monday='월'; Tuesday='화'; Wednesday='수'; Thursday='목'; Friday='금'; Saturday='토'; Sunday='일' }[[string]$d.WindowDay]
    $capText = "$dayKo $($d.Cap)%"
}
$suffix = if ($overrides.Count) { " (로컬 오버레이: $($overrides -join ', '))" } else { '' }

$teamPlan = $null
if (Get-Command Resolve-QuotaTeamPlan -ErrorAction SilentlyContinue) {
    try {
        $teamDetails = Get-TeamQuotaStateDetails -Config $config -ClaudeQuotaPath $ClaudeQuotaPath -CodexSessionsRoot $CodexSessionsRoot -AgyQuotaPath $AgyQuotaPath -ProviderHealthPath $ProviderHealthPath -Now $now
        $teamStates = @{}
        foreach ($tk in @('claude', 'codex', 'gemini', 'opencode-go', 'opencode-free')) {
            if ($teamDetails.ContainsKey($tk)) { $teamStates[$tk] = [string]$teamDetails[$tk].State }
        }
        $defaultImplTeam = Get-DefaultImplTeamFromRoute -Config $config
        $preferredTeams = @{ planning = (Get-TeamPlanProfileTeam ([string]$plan.Name)) }
        foreach ($role in @('qa', 'integration')) { $preferredTeams[$role] = Get-TeamPlanProfileTeam (Get-TeamPlanExplicitProfile -Role $role -Config $config) }
        # CFG142 P5: /0은 캐시만 읽는다(네트워크 호출 없음). 캐시가 없거나 만료면 지금처럼 생략.
        $goReviewForDisplay = $null
        try {
            if ($config.PSObject.Properties['goReviewPolicy'] -and $null -ne $config.goReviewPolicy) {
                $routeNameForDisplay = 'independent-planned'
                if ($config.roles -and $config.roles.PSObject.Properties['impl'] -and -not [string]::IsNullOrWhiteSpace([string]$config.roles.impl)) { $routeNameForDisplay = [string]$config.roles.impl }
                $routeModelsForDisplay = @()
                if ($config.routes -and $config.routes.PSObject.Properties[$routeNameForDisplay]) { $routeModelsForDisplay = @($config.routes.$routeNameForDisplay) }
                $claudeStateForDisplay = if ($teamStates.ContainsKey('claude')) { [string]$teamStates['claude'] } else { 'unknown' }
                $claudeProxiedForDisplay = ($claudeStateForDisplay -eq 'low' -or $claudeStateForDisplay -eq 'out')
                $goReviewForDisplay = Get-GoReviewDecision -Policy $config.goReviewPolicy -ProfileConfig $config -TeamStates $teamStates -RouteModels $routeModelsForDisplay -ClaudeProxied:$claudeProxiedForDisplay -CachePath (Get-GoQuotaCachePath) -Now $now -UseFirstImplForQa
            }
        } catch { $goReviewForDisplay = $null }
        $teamPlan = Resolve-QuotaTeamPlan -TeamStates $teamStates -DefaultImplTeam $defaultImplTeam -PreferredTeams $preferredTeams -GoReview $goReviewForDisplay
    } catch { $teamPlan = $null }
}

if ($null -ne $teamPlan) {
    $planEntry = $teamPlan.Stages.planning
    $reviewEntry = $teamPlan.Stages.planning_review
    $implEntry = $teamPlan.Stages.impl
    $qaEntry = $teamPlan.Stages.qa
    $finalEntry = $teamPlan.Stages.integration
    $planValue = if ($planEntry.Action -eq 'run') { Get-TeamPlanStageDisplay -Team $planEntry.Team -Role 'planning' } elseif ($planEntry.Action -eq 'stop') { '중단' } else { '생략' }
    $reviewValue = if ($reviewEntry.Action -eq 'run') { Get-TeamPlanStageDisplay -Team $reviewEntry.Team -Role 'planning_review' -StagePlan $reviewEntry } elseif ($reviewEntry.Action -eq 'stop') { '중단' } else { '생략' }
    $implValue = if ($implEntry.Action -eq 'run') { Get-TeamPlanStageDisplay -Team $implEntry.Team -Role 'impl' } elseif ($implEntry.Action -eq 'stop') { '중단' } else { '생략' }
    $qaValue = if ($qaEntry.Action -eq 'run') { Get-TeamPlanStageDisplay -Team $qaEntry.Team -Role 'qa' -StagePlan $qaEntry } elseif ($qaEntry.Action -eq 'stop') { '중단' } else { '생략' }
    $finalValue = if ($finalEntry.Action -eq 'run') { Get-TeamPlanStageDisplay -Team $finalEntry.Team -Role 'integration' } elseif ($finalEntry.Action -eq 'wait') { '대기' } elseif ($finalEntry.Action -eq 'stop') { '중단' } else { '생략' }
    $planDisplayText = $planValue
    $reviewDisplayText = $reviewValue
    $urlImplText = $implValue
    $qaDisplayText = $qaValue
    $integrationDisplayText = $finalValue
} else {
    $reviewModel = [string]$config.profiles.'gemini-planning'.model
    $planDisp = Get-QuotaAwareStageDisplay -StartProfile $plan.Name -FallbackAdapter $plan.Adapter -FallbackModel $plan.Model
    $reviewDisp = Get-QuotaAwareStageDisplay -StartProfile 'gemini-planning' -FallbackAdapter 'agy' -FallbackModel $reviewModel -KeepAdapter
    $qaDisp = Get-QuotaAwareStageDisplay -StartProfile $r.QaProfile.Name -FallbackAdapter $r.QaProfile.Adapter -FallbackModel $r.QaProfile.Model
    $intDisp = Get-QuotaAwareStageDisplay -StartProfile $r.IntegrationProfile.Name -FallbackAdapter $r.IntegrationProfile.Adapter -FallbackModel $r.IntegrationProfile.Model
    $implFirst = [string](@($r.ImplementationModels)[0])
    $planDisplayText = "$($planDisp.Adapter)/$($planDisp.Model)"
    $reviewDisplayText = "$($reviewDisp.Adapter)/$($reviewDisp.Model)"
    $urlImplText = $implFirst
    $qaDisplayText = "$($qaDisp.Adapter)/$($qaDisp.Model)"
    $integrationDisplayText = "$($intDisp.Adapter)/$($intDisp.Model)"
}

Write-Output ("기획($planDisplayText)-기획리뷰($reviewDisplayText)-구현/자체리뷰($urlImplText)-QA($qaDisplayText)-최종($integrationDisplayText) | Claude 주간 $usage / $capText$suffix")
