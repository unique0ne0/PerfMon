# /0 첫 줄: 파이프라인 팀 구성 한 줄 + Claude 주간 사용량/해당 요일 상한. 디스패처와 같은 판정 함수를 쓴다(읽기 전용).
param(
    [string]$ProjectRoot = (Get-Location).Path,
    [string]$ClaudeQuotaPath,
    [string]$AgyQuotaPath,
    [string]$CodexSessionsRoot,
    [switch]$NoProbe
)
$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false); [Console]::OutputEncoding = $utf8NoBom; $OutputEncoding = $utf8NoBom
. (Join-Path $PSScriptRoot 'model-profile.ps1')

if ([string]::IsNullOrWhiteSpace($ClaudeQuotaPath)) { $ClaudeQuotaPath = Get-QuotaTelemetryPath }
if ([string]::IsNullOrWhiteSpace($AgyQuotaPath)) { $AgyQuotaPath = Get-AgyQuotaTelemetryPath }
if ([string]::IsNullOrWhiteSpace($CodexSessionsRoot)) { $CodexSessionsRoot = Get-CodexQuotaSessionsRoot }

$central = Join-Path $ProjectRoot 'scripts/model-profiles.json'
if (-not (Test-Path -LiteralPath $central)) { $central = Join-Path $PSScriptRoot 'model-profiles.json' }
$local = Join-Path $ProjectRoot 'scripts/model-profiles.local.json'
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
    $r = Resolve-PipelineRouting -Config $config -PlanningProfile $plan.Name -PlanningAdapter $plan.Adapter 3>$null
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

# 기획 챌린지 리뷰는 하네스 디스패치가 아니라 기획 세션의 agy 직접 호출이다(런북 CFG041 절).
$reviewModel = [string]$config.profiles.'gemini-planning'.model
$planDisplay = Get-QuotaAwareStageDisplay -StartProfile $plan.Name -FallbackAdapter $plan.Adapter -FallbackModel $plan.Model
$reviewDisplay = Get-QuotaAwareStageDisplay -StartProfile 'gemini-planning' -FallbackAdapter 'agy' -FallbackModel $reviewModel -KeepAdapter
$qaDisplay = Get-QuotaAwareStageDisplay -StartProfile $r.QaProfile.Name -FallbackAdapter $r.QaProfile.Adapter -FallbackModel $r.QaProfile.Model
$integrationDisplay = Get-QuotaAwareStageDisplay -StartProfile $r.IntegrationProfile.Name -FallbackAdapter $r.IntegrationProfile.Adapter -FallbackModel $r.IntegrationProfile.Model
$impl = [string](@($r.ImplementationModels)[0])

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

Write-Output ("기획($($planDisplay.Adapter)/$($planDisplay.Model))-기획리뷰($($reviewDisplay.Adapter)/$($reviewDisplay.Model))-구현/자체리뷰($impl)-QA($($qaDisplay.Adapter)/$($qaDisplay.Model))-최종($($integrationDisplay.Adapter)/$($integrationDisplay.Model)) | Claude 주간 $usage / $capText$suffix")
