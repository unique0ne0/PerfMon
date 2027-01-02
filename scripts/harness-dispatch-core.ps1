# Harness dispatch core module — main dispatch orchestration, chain control, verify gate, and pipeline management.
# Depends on: harness-io.ps1, harness-lock.ps1, harness-ledger.ps1, harness-verdict.ps1, harness-contracts.ps1
# Depends on: harness-stage-engine.ps1, harness-model-chain.ps1, harness-session-continuation.ps1, model-profile.ps1
# Caller must provide: $RepoRoot, $LogDir, $TaskId, $TaskLogPrefix, $StageConfig, $ProfileConfig, $PipelineRouting
# Caller must provide: $ProviderHealthPath, $RuntimeRoleBinding, $HardTimeoutMinutes, $HangWaitSeconds
# Also depends on main dispatcher functions: Resolve-RepoPath, Write-Log, Get-TreeState, Write-StageState
# Also depends on: Validate-TaskId, Assert-ModelIdentifier, Build-ToolCommand, Resolve-BashExe, Measure-ContextBytes
# Also depends on: Get-SessionHealthRole, Invoke-SessionHealthCheck, Find-PacketByTaskId, New-DispatchCycle

function Test-StageDispatchAllowed {
    param([string]$Stage)
    # CFG141(R2/R7): 한도 판정은 공용 순수 함수(큐 사전 검사와 동일)로 읽고, 마커 본문에는
    # 초기화 명령을 넣지 않는다. 초기화 명령은 반환 사유에만 붙인다.
    $logDirAbs = Resolve-RepoPath $LogDir
    $status = Get-StageLedgerLimitStatus -LogDirPath $logDirAbs -TaskId $TaskId -Stage $Stage
    if ($status.Blocked) {
        if ($status.Kind -eq 'ledger-limit') {
            Write-BlockedMarker -Stage $Stage -Reason $status.MarkerReason -OwnerTaskId $TaskId -OwnerProcessId $PID
        }
        $resetHint = Get-StageLedgerResetCommand -TaskId $TaskId -Stage $Stage
        return @{ Allowed = $false; Reason = "$($status.Reason). 초기화: $resetHint" }
    }
    return @{ Allowed = $true }
}

function Get-PacketFileSnapshot {
    $packetDir = Resolve-RepoPath '.agents/briefs/packets'
    if (-not (Test-Path -LiteralPath $packetDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $packetDir -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
}

function Get-RouterTableSnapshot {
    $routerPath = Resolve-RepoPath '.agents/briefs/handoff-log.md'
    if (-not (Test-Path -LiteralPath $routerPath)) { return @{} }
    $rows = @{}
    $lines = Get-Content -LiteralPath $routerPath -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($line in $lines) {
        if ($line -match '^\s*\|\s*([^|]+)\s*\|') {
            $tId = $Matches[1].Trim()
            if ($tId -and $tId -notmatch '^-+$' -and $tId -ne '작업 ID' -and $tId -ne 'Task ID') {
                $rows[$tId] = $line.Trim()
            }
        }
    }
    return $rows
}

function Get-ProtocolPollutionAllowlist {
    # CFG084: impl 단계 실행 창 동안의 동시 작업(후속 패킷 준비, 타 작업 라우터 행 갱신)을
    # 구현자의 권한 초과로 오귀속하지 않도록, 사전에 명시 등록된 만료 시간부 예외만 반환한다.
    # 파일 부재·파싱 실패는 fail-safe("예외 없음")로 처리한다 — 읽지 못한 화이트리스트가
    # 전부 면제로 새면 안 되므로, 못 읽으면 기존과 동일하게 전부 오염 탐지 대상이 된다.
    $path = Resolve-RepoPath '.agents/briefs/logs/.protocol-pollution-allowlist.json'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
        $parsed = $raw | ConvertFrom-Json
    } catch {
        return @()
    }
    $now = [datetime]::UtcNow
    $active = @()
    foreach ($entry in @($parsed.entries)) {
        if ($null -eq $entry) { continue }
        $expires = [datetime]::MinValue
        if (-not [datetime]::TryParse([string]$entry.expiresAt, [ref]$expires)) { continue }
        # 'o' 포맷의 Z 접미사를 TryParse 하면 Kind=Local 로 변환돼 Ticks 가 로컬 벽시계가 된다.
        # UtcNow 와 Ticks 를 직접 비교하면 오프셋만큼 어긋나므로 UTC 로 정규화해 비교한다.
        if ($expires.ToUniversalTime() -gt $now) { $active += $entry }
    }
    return $active
}

function Register-ProtocolPollutionException {
    # CFG084: 화이트리스트 항목 등록. -Reason 필수(무기한·무사유 예외 금지), 만료 시간 필수.
    # 등록과 동시에 같은 트랜잭션 안에서 이미 만료된 기존 항목을 prune 한다.
    param(
        [Parameter(Mandatory = $true)][ValidateSet('packet', 'router')][string]$Kind,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Reason,
        [int]$TtlMinutes = 240
    )
    if ([string]::IsNullOrWhiteSpace($Reason)) {
        Write-Log "프로토콜 오염 예외 등록 거부: -Reason 이 비어 있습니다" ERROR
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($Key)) {
        Write-Log "프로토콜 오염 예외 등록 거부: -Key 가 비어 있습니다" ERROR
        return $null
    }
    $path = Resolve-RepoPath '.agents/briefs/logs/.protocol-pollution-allowlist.json'
    $registeredAt = [datetime]::UtcNow
    $capturedRecord = [ordered]@{
        kind = $Kind
        key = $Key.Trim()
        reason = $Reason.Trim()
        registeredAt = $registeredAt.ToString('o')
        expiresAt = $registeredAt.AddMinutes($TtlMinutes).ToString('o')
    }
    Write-AtomicRMW -Path $path -Transform {
        param($previous)
        $now = [datetime]::UtcNow
        $kept = @()
        foreach ($entry in @($previous.entries)) {
            if ($null -eq $entry) { continue }
            $expires = [datetime]::MinValue
            if ([datetime]::TryParse([string]$entry.expiresAt, [ref]$expires) -and $expires.ToUniversalTime() -gt $now) { $kept += $entry }
        }
        $kept += $capturedRecord
        return [ordered]@{ schemaVersion = 1; entries = $kept }
    } -Depth 6
    return $capturedRecord
}

function Test-ProtocolPollution {
    param(
        [string]$Stage,
        [string[]]$PacketsBefore,
        [hashtable]$RouterBefore
    )
    if ($Stage -ne 'impl') { return @{ Polluted = $false } }
    # CFG084: 사전 등록된 만료 시간부 예외만 오염 후보에서 제외한다. 등록되지 않은 변경은
    # 기존과 완전히 동일하게 오염으로 판정한다(기본 탐지 강도 무변경).
    $allowlist = @(Get-ProtocolPollutionAllowlist)
    $packetsAfter = Get-PacketFileSnapshot
    $newPackets = @($packetsAfter | Where-Object { $_ -notin $PacketsBefore })
    $newPackets = @($newPackets | Where-Object {
        $candidate = $_
        -not (@($allowlist | Where-Object { $_.kind -eq 'packet' -and $_.key -eq $candidate }).Count -gt 0)
    })
    if ($newPackets.Count -gt 0) {
        $msg = "신규 패킷 파일 생성 감지 ($($newPackets -join ', ')) — 구현 단계 권한 초과"
        Write-Log "❌ [$Stage] $msg" ERROR
        return @{ Polluted = $true; Reason = $msg }
    }
    $routerAfter = Get-RouterTableSnapshot
    foreach ($k in $RouterBefore.Keys) {
        if ($k -eq $TaskId -or $k -eq (Get-NormalizedTaskId $TaskId)) { continue }
        if ($routerAfter.ContainsKey($k) -and $routerAfter[$k] -ne $RouterBefore[$k]) {
            if (@($allowlist | Where-Object { $_.kind -eq 'router' -and $_.key -eq $k }).Count -gt 0) { continue }
            $msg = "타 작업($k) 라우터 행 임의 변경 감지 — 구현 단계 권한 초과"
            Write-Log "❌ [$Stage] $msg" ERROR
            return @{ Polluted = $true; Reason = $msg }
        }
    }
    return @{ Polluted = $false }
}

# ── CFG097: impl 단계 전후 인코딩 오염 스냅샷·결정론적 복원 ─────────────────────
# 사용자 지시(2026-10-05): 오염이 재발해도(특히 Gemini/agy 구현) 회피하지 않고 하네스가
# 복원·재시도한다. CFG095 사건에서 구현 에이전트가 라우터·패킷·소스를 mojibake로 파괴하고
# BOM을 붙였으나, 기존 Test-ProtocolPollution은 "실패 처리"만 하고 복원하지 않았다.
# 여기서는 impl 단계 전 바이트를 리포 밖($env:TEMP\<TaskId>-prestage\<cycle>\)에 보존하고,
# 단계 직후 outcome(ok·타임아웃·크래시)과 무관하게 바이트 기준(U+FFFD·BOM 증감·한글 급감)
# 오염을 판정해 오염본을 quarantine으로 옮긴 뒤 복원한다. 삭제 명령은 쓰지 않는다.

function Get-ImplPrestageRoot {
    param([string]$TaskId)
    return (Join-Path ([System.IO.Path]::GetTempPath()) "$TaskId-prestage")
}

function Get-ImplQuarantineRoot {
    param([string]$TaskId)
    return (Join-Path ([System.IO.Path]::GetTempPath()) "$TaskId-quarantine")
}

function Remove-ImplPrestage {
    # 체인 정상 종료 시 정리한다. 실패·중단 시에는 진단을 위해 남긴다(quarantine은 항상 보존).
    param([string]$TaskId)
    $root = Get-ImplPrestageRoot -TaskId $TaskId
    if (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-ImplLogRel {
    # 테스트 AST 픽스처는 $LogDir 없이 함수를 로드한다 — 그 때의 안전한 기본값.
    if ([string]::IsNullOrEmpty($LogDir)) { return '.agents/briefs/logs' }
    return ([string]$LogDir).TrimEnd('/')
}

function Get-DirtyRepoFiles {
    # impl 단계 시작 시점의 더티 파일(미추적 포함) 상대 경로. 로그·휘발성 산출물은
    # Get-TreeState와 동일하게 제외해 디스패치 자체가 만든 파일이 판정을 오염시키지 않게 한다.
    # CFG117(BL-112): 경로 파싱 git 호출은 Invoke-GitPathList로 통일한다(quotepath=false + UTF-8
    # 콘솔 디코드). status --porcelain에는 -z를 쓰지 않는다 — rename이 2토큰이라 텍스트 파싱을 유지한다.
    $repo = Resolve-RepoPath '.'
    $logPrefix = (Get-ImplLogRel) + '/'
    # --untracked-files=all: 기본 모드는 미추적 디렉터리를 '?? src/'처럼 접어서 보고해
    # 디렉터리 안 파일이 스냅샷·오염 판정에서 누락된다.
    $lines = @(Invoke-GitPathList -RepoRoot $repo -GitArgs @('status', '--porcelain', '--untracked-files=all'))
    $out = @()
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line) -or $line.Length -le 3) { continue }
        $path = $line.Substring(3).Trim()
        if ($path -match ' -> ') { $path = @($path -split ' -> ')[-1].Trim() }
        $path = $path.Trim('"').Replace('\', '/')
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        if ($path.EndsWith('/')) { continue }
        if ($path.StartsWith($logPrefix)) { continue }
        if ($path.StartsWith('.codebase-memory/')) { continue }
        $out += $path
    }
    return @($out | Sort-Object -Unique)
}

function Get-ByteFacts {
    # CFG117: 바이트에서 BOM·SHA256·본문을 한 번에 계산한다(작업트리 파일·HEAD blob 공용).
    # ReadAllText/Get-Content는 BOM을 제거하므로 BOM 증감을 볼 수 없다 — 첫 3바이트를 직접 본다.
    # CFG134(P1): HasNul — 앞 8000바이트(git과 같은 휴리스틱)에 NUL(0x00)이 있는지. 바이너리 판정 근거.
    param([byte[]]$Bytes)
    if ($null -eq $Bytes) {
        return @{ Exists = $false; HasBom = $false; HasNul = $false; Sha256 = $null; Text = ''; Length = 0 }
    }
    $hasBom = ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = ([System.BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '')
    } finally { $sha.Dispose() }
    $hasNul = $false
    $nulLimit = [Math]::Min($Bytes.Length, 8000)
    for ($nulIdx = 0; $nulIdx -lt $nulLimit; $nulIdx++) {
        if ($Bytes[$nulIdx] -eq 0) { $hasNul = $true; break }
    }
    $text = ''
    if ($Bytes.Length -gt 3) {
        $offset = if ($hasBom) { 3 } else { 0 }
        $text = [System.Text.Encoding]::UTF8.GetString($Bytes, $offset, $Bytes.Length - $offset)
    } elseif (-not $hasBom -and $Bytes.Length -gt 0) {
        $text = [System.Text.Encoding]::UTF8.GetString($Bytes, 0, $Bytes.Length)
    }
    return @{ Exists = $true; HasBom = $hasBom; HasNul = $hasNul; Sha256 = $hash; Text = $text; Length = $Bytes.Length }
}

function Get-ByteFactFlag {
    # CFG134(P1): facts 객체에서 bool 플래그(HasNul·IsBinary 등)를 읽는다. 실제 Get-ByteFacts 값은
    # hashtable이고 회귀 테스트 목 객체는 hashtable·pscustomobject 둘 다 가능하므로 둘 다 지원한다.
    # 필드가 없으면 $null을 돌려주고 호출부가 "모름"으로 처리한다(R1 — 목 객체 호환).
    param($Facts, [string]$Name)
    if ($null -eq $Facts) { return $null }
    if ($Facts -is [System.Collections.IDictionary]) {
        if ($Facts.Contains($Name)) { return $Facts[$Name] }
        return $null
    }
    $prop = $Facts.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Get-ByteFactBool {
    # CFG134(P1): Get-ByteFactFlag의 bool 정규화. 필드가 없으면 $null, 문자열이면 'true' 비교.
    param($Facts, [string]$Name)
    $raw = Get-ByteFactFlag -Facts $Facts -Name $Name
    if ($null -eq $raw) { return $null }
    if ($raw -is [bool]) { return $raw }
    return ((([string]$raw).Trim()).ToLowerInvariant() -eq 'true')
}

function Get-FileByteFacts {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @{ Exists = $false; HasBom = $false; HasNul = $false; Sha256 = $null; Text = ''; Length = 0 }
    }
    return Get-ByteFacts -Bytes ([System.IO.File]::ReadAllBytes($Path))
}

function Get-HeadBlobBytes {
    # CFG117(BL-113): HEAD:<rel> blob의 원시 바이트를 반환한다(HEAD에 없으면 $null).
    # PS 5.1에서 `git show` 파이프 출력은 문자열로 변환되어(콘솔 인코딩·개행) 바이트가 변형되므로,
    # System.Diagnostics.Process로 stdout의 BaseStream을 직접 읽어 바이트를 그대로 보존한다.
    # 비ASCII 경로는 double-quote로 감싸 argv로 전달한다. 빈 blob은 byte[0]으로 반환해
    # "HEAD에 없음($null)"과 구분한다(단항 콤마로 파이프라인 열거를 막는다).
    param([string]$RelPath)
    if ([string]::IsNullOrWhiteSpace($RelPath)) { return $null }
    $repo = Resolve-RepoPath '.'
    $gitRel = $RelPath -replace '\\', '/'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $psi.Arguments = '-C "{0}" show "HEAD:{1}"' -f $repo, $gitRel
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $process = $null
    $stream = $null
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
        $stream = New-Object System.IO.MemoryStream
        $process.StandardOutput.BaseStream.CopyTo($stream)
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { return $null }
        return , $stream.ToArray()
    } catch {
        return $null
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $process) { $process.Dispose() }
    }
}

function Get-HeadFileByteFacts {
    # CFG117(BL-113): HEAD에 추적된 파일이면 HEAD 바이트 기준 facts를, 아니면 Exists=$false facts를
    # 돌려준다. prestage baseline이 없는 추적 파일(시작 시 깨끗했던 파일)의 대체 baseline이다.
    param([string]$RelPath)
    return Get-ByteFacts -Bytes (Get-HeadBlobBytes -RelPath $RelPath)
}

# CFG134(P1): 인코딩 오염 판정에서 제외할 알려진 바이너리 확장자. NUL 헤더가 없는 바이너리에 대한
# 보강이며, .ps1/.md/.json·라우터·패킷 경로(보호 대상)에는 적용하지 않는다(R1). 함수로 제공한다 —
# 회귀 테스트가 AST로 이 함수만 임포트해도 목록이 따라와야 하기 때문이다(스크립트 스코프 변수 불가).
function Get-KnownBinaryPollutionExtensions {
    return @(
        '.png', '.jpg', '.jpeg', '.gif', '.webp', '.ico', '.bmp', '.pdf', '.zip', '.gz',
        '.7z', '.woff', '.woff2', '.ttf', '.otf', '.mp3', '.mp4', '.wav', '.webm', '.exe', '.dll'
    )
}

function Test-FileEncodingPollution {
    # 확장자별 BOM 규칙(.ps1 BOM 필수, .md/.json No-BOM)과 U+FFFD·한글 급감 AND '?' 연속 증가를
    # 본다. 한글 급감 단독은 오염이 아니다(정상적인 영문화 편집 오탐 방지).
    # CFG134(P1/R1): 바이너리 파일(webp·png 등)은 인코딩 오염이 아니다 — 판정은 앞 8000바이트의
    # NUL 또는 알려진 바이너리 확장자로 하고, 바이너리면 Polluted=$false를 즉시 돌려준다(BH-BL-127:
    # 바이너리를 U+FFFD 카운트로 오염 오판해 신규 미추적 파일이 quarantine 이동·삭제되는 피해 차단).
    # 단 .ps1/.md/.json과 라우터·패킷 경로는 보호 대상이라 바이너리 제외를 적용하지 않고, 이
    # 확장자에서 baseline에 없던 NUL이 새로 생기면 오염 사유('NUL 바이트(UTF-16 의심)')를 추가한다.
    # U+FFFD·한글 급감·BOM 규칙은 그대로다. HasNul을 모르는 구형 목 객체는 기존 규칙만 적용한다.
    param([string]$RelPath, $Current, $Baseline)
    $reasons = New-Object System.Collections.Generic.List[string]
    if (-not $Current -or -not $Current.Exists) {
        return @{ Polluted = $false; Reasons = @() }
    }
    $ext = [System.IO.Path]::GetExtension($RelPath).ToLowerInvariant()
    $normalizedRel = ([string]$RelPath -replace '\\', '/')
    $normalizedRelLower = $normalizedRel.ToLowerInvariant()
    $protectedPath = ($ext -in @('.ps1', '.md', '.json')) -or
        $normalizedRelLower.StartsWith('.agents/briefs/handoff-log.md') -or
        $normalizedRelLower.StartsWith('.agents/briefs/packets/')
    $curHasNul = Get-ByteFactBool -Facts $Current -Name 'HasNul'
    if (-not $protectedPath) {
        $isBinary = Get-ByteFactBool -Facts $Current -Name 'IsBinary'
        if ($null -eq $isBinary) {
            if ($curHasNul -eq $true) { $isBinary = $true }
            elseif ((Get-KnownBinaryPollutionExtensions) -contains $ext) { $isBinary = $true }
            else { $isBinary = $false }
        }
        if ($isBinary) {
            # CFG134(P1): 바이너리는 UTF-8 디코드 시 U+FFFD가 생기는 게 정상이므로 오염 아님.
            return @{ Polluted = $false; Reasons = @() }
        }
    }
    $baseHasNul = Get-ByteFactBool -Facts $Baseline -Name 'HasNul'
    if ($curHasNul -eq $true -and -not ($baseHasNul -eq $true)) {
        # R1: 보호 확장자에서 새로 생긴 NUL은 UTF-16 오염 의심 사유다(보호 밖 확장자는 위에서
        # 바이너리로 분기되므로 사실상 보호 경로만 여기에 온다).
        $reasons.Add('NUL 바이트(UTF-16 의심)')
    }
    if ($ext -eq '.ps1') {
        # CFG-BL-095: baseline에도 BOM이 없던 파일의 BOM 부재는 오염 사유에서 제외한다(정상 편집 오탐 방지).
        # baseline 없음·0바이트는 신규 파일로 보아 BOM 필수 불변식을 유지한다.
        $baselineHasContent = $Baseline -and $Baseline.Exists -and ($null -eq $Baseline.Length -or $Baseline.Length -gt 0)
        $baselineNoBom = $baselineHasContent -and (-not $Baseline.HasBom)
        if (-not $Current.HasBom -and -not $baselineNoBom) { $reasons.Add('BOM 결손(.ps1 BOM 필수)') }
    } elseif ($ext -eq '.md' -or $ext -eq '.json') {
        if ($Current.HasBom) { $reasons.Add('BOM 추가(.md/.json No-BOM 위반)') }
    } elseif ($Baseline -and $Baseline.Exists) {
        if ($Current.HasBom -and -not $Baseline.HasBom) { $reasons.Add('BOM 추가') }
        elseif (-not $Current.HasBom -and $Baseline.HasBom) { $reasons.Add('BOM 결손') }
    }
    $curUffd = ([regex]::Matches([string]$Current.Text, '\uFFFD')).Count
    $baseUffd = if ($Baseline -and $Baseline.Exists) { ([regex]::Matches([string]$Baseline.Text, '\uFFFD')).Count } else { 0 }
    $uffdFlag = ($curUffd -gt 0 -and $curUffd -gt $baseUffd)
    if ($uffdFlag) { $reasons.Add("U+FFFD 대체 문자 검출 (${curUffd}개)") }
    if (-not $uffdFlag -and $Baseline -and $Baseline.Exists) {
        $curHangul = ([regex]::Matches([string]$Current.Text, '[\uAC00-\uD7A3]')).Count
        $baseHangul = ([regex]::Matches([string]$Baseline.Text, '[\uAC00-\uD7A3]')).Count
        $curQ = ([regex]::Matches([string]$Current.Text, '\?{3,}')).Count
        $baseQ = ([regex]::Matches([string]$Baseline.Text, '\?{3,}')).Count
        if ($baseHangul -gt 0 -and $curHangul -lt ($baseHangul * 0.5) -and $curQ -gt $baseQ) {
            $reasons.Add("한글 급감(${baseHangul} -> ${curHangul}) 및 '?' 연속 증가(${baseQ} -> ${curQ})")
        }
    }
    return @{ Polluted = ($reasons.Count -gt 0); Reasons = @($reasons) }
}

function Test-BomOnlyEncodingPollution {
    # CFG121(A-0): "BOM 추가" 사유 하나뿐인 정규화 대상 판정 헬퍼 — 라우터·자기 패킷·기존 .md/.json
    # 소스 3곳에서 공통 사용한다. U+FFFD·한글 급감(모지바케) 사유가 섞이면 대상이 아니며, .ps1은
    # BOM 필수 규칙이 달라 이 분기에서 제외한다(Scope 불변식 vi). BOM 결손(제거)은 대상이 아니다.
    param([string]$RelPath, $Pollution)
    if (-not $Pollution -or -not $Pollution.Polluted) { return $false }
    if ([System.IO.Path]::GetExtension([string]$RelPath).ToLowerInvariant() -eq '.ps1') { return $false }
    $reasons = @($Pollution.Reasons | Where-Object { $_ })
    if ($reasons.Count -ne 1) { return $false }
    return ([string]$reasons[0] -like 'BOM 추가*')
}

function Remove-FileUtf8Bom {
    # CFG121(A-1): 파일 앞 3바이트의 UTF-8 BOM만 제거한다. 나머지 바이트(CRLF/LF 포함)는
    # 1바이트도 건드리지 않는다. 파일 잠금 등으로 실패하면 예외를 삼키지 않고 $false를 돌려주고,
    # 호출부가 fail-closed(차단성 복원)로 처리한다.
    param([string]$Path)
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) { return $false }
        $newLen = $bytes.Length - 3
        $out = New-Object byte[] $newLen
        if ($newLen -gt 0) { [System.Array]::Copy($bytes, 3, $out, 0, $newLen) }
        [System.IO.File]::WriteAllBytes($Path, $out)
        return $true
    } catch {
        return $false
    }
}

function Copy-ImplFileToQuarantine {
    param([string]$SourceAbs, [string]$RelPath, [string]$TaskId, [int]$Cycle)
    if (-not (Test-Path -LiteralPath $SourceAbs -PathType Leaf)) { return $null }
    $dest = Join-Path (Join-Path (Get-ImplQuarantineRoot -TaskId $TaskId) ([string]$Cycle)) ($RelPath -replace '/', '\')
    $destDir = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
    if (Test-Path -LiteralPath $dest) { $dest = $dest + '.dup-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
    Copy-Item -LiteralPath $SourceAbs -Destination $dest -Force
    return $dest
}

function Move-ImplFileToQuarantine {
    param([string]$SourceAbs, [string]$RelPath, [string]$TaskId, [int]$Cycle)
    if (-not (Test-Path -LiteralPath $SourceAbs -PathType Leaf)) { return $null }
    $dest = Join-Path (Join-Path (Get-ImplQuarantineRoot -TaskId $TaskId) ([string]$Cycle)) ($RelPath -replace '/', '\')
    $destDir = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
    if (Test-Path -LiteralPath $dest) { $dest = $dest + '.dup-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
    Move-Item -LiteralPath $SourceAbs -Destination $dest -Force
    return $dest
}

function Restore-ImplFileFromPrestage {
    # prestage에 있던 파일이면 오염본을 quarantine에 복사 보관한 뒤 원본 바이트로 되돌린다.
    # CFG117(BL-113): prestage에 없지만 HEAD에 추적된 파일(시작 시 깨끗했던 추적 파일)이면 오염본을
    # quarantine에 복사 보관한 뒤 HEAD 바이트로 덮어쓴다 — 파일을 트리에서 치우지 않는다. prestage에도
    # HEAD에도 없는 신규 파일만 quarantine으로 이동한다(삭제 금지 — 권한 분류기가 삭제를 거부한 이력).
    param([string]$RelPath, [hashtable]$Prestage, [string]$TaskId, [int]$Cycle)
    $repo = Resolve-RepoPath '.'
    $abs = Join-Path $repo ($RelPath -replace '/', '\')
    $baseAbs = Join-Path $Prestage.Root ($RelPath -replace '/', '\')
    $restoreBytes = $null
    $hasRestoreBytes = $false
    if (Test-Path -LiteralPath $baseAbs -PathType Leaf) {
        $restoreBytes = [System.IO.File]::ReadAllBytes($baseAbs)
        $hasRestoreBytes = $true
    } else {
        $headBytes = Get-HeadBlobBytes -RelPath $RelPath
        if ($null -ne $headBytes) { $restoreBytes = $headBytes; $hasRestoreBytes = $true }
    }
    if (-not $hasRestoreBytes) {
        $null = Move-ImplFileToQuarantine -SourceAbs $abs -RelPath $RelPath -TaskId $TaskId -Cycle $Cycle
        return
    }
    if (Test-Path -LiteralPath $abs -PathType Leaf) {
        $null = Copy-ImplFileToQuarantine -SourceAbs $abs -RelPath $RelPath -TaskId $TaskId -Cycle $Cycle
    }
    $destDir = Split-Path -Parent $abs
    if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
    [System.IO.File]::WriteAllBytes($abs, $restoreBytes)
}

function New-ImplPrestageSnapshot {
    # 라우터·packets/* 와 시작 시점의 더티 파일 전부(prestage 기준)를 리포 밖에 바이트로 보존한다.
    # 리포 안에 두면 Get-TreeState가 dirty로 오인하므로 $env:TEMP 하위에 리포 상대 경로를 보존한다.
    param([string]$TaskId, [int]$Cycle)
    $repo = Resolve-RepoPath '.'
    $cycleDir = Join-Path (Get-ImplPrestageRoot -TaskId $TaskId) ([string]$Cycle)
    if (Test-Path -LiteralPath $cycleDir) { Remove-Item -LiteralPath $cycleDir -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $cycleDir -Force | Out-Null

    $candidate = @{}
    foreach ($rel in (Get-DirtyRepoFiles)) { $candidate[$rel] = $true }
    $candidate['.agents/briefs/handoff-log.md'] = $true
    $packetDirAbs = Join-Path $repo '.agents\briefs\packets'
    if (Test-Path -LiteralPath $packetDirAbs) {
        foreach ($f in @(Get-ChildItem -LiteralPath $packetDirAbs -File -ErrorAction SilentlyContinue)) {
            $candidate['.agents/briefs/packets/' + $f.Name] = $true
        }
    }
    $manifest = @{}
    foreach ($rel in $candidate.Keys) {
        $abs = Join-Path $repo ($rel -replace '/', '\')
        if (Test-Path -LiteralPath $abs -PathType Leaf) {
            $dest = Join-Path $cycleDir ($rel -replace '/', '\')
            $destDir = Split-Path -Parent $dest
            if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
            Copy-Item -LiteralPath $abs -Destination $dest -Force
            $manifest[$rel] = $true
        } else {
            $manifest[$rel] = $false
        }
    }
    return @{ Root = $cycleDir; TaskRoot = (Get-ImplPrestageRoot -TaskId $TaskId); Files = $manifest }
}

# ── CFG119(BL-114): ② 착수 시점 커밋 기준선(선행 더티 vs 파이프라인 이탈 구분) ──────────────
# ⑤ Integration이 "시작 전부터 더티였던 무관 파일"과 "②~④ 중 파이프라인이 바꾼 Scope 밖 파일"을
# 구분하려면 ② 최초 착수 시점의 더티 집합과 내용 해시가 필요하다. 기준선은 리포 밖($env:TEMP)에
# 두어 git이 추적·표시하지 않게 하고, 커밋 허용 산출물 목록에 등록하지 않는다. 한 번 쓰면
# 덮어쓰지 않는다 — 재시도·QA 반려 후 ② 재진입에도 최초 시작 시점을 가리켜야 한다(idempotent).
function Get-ImplCommitBaselinePath {
    param([string]$TaskId)
    return (Join-Path ([System.IO.Path]::GetTempPath()) "$TaskId-commit-baseline\baseline.json")
}

function New-ImplCommitBaseline {
    param([string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($TaskId)) { return $null }
    $path = Get-ImplCommitBaselinePath -TaskId $TaskId
    if (Test-Path -LiteralPath $path) { return $path }
    $repo = Resolve-RepoPath '.'
    $files = [ordered]@{}
    foreach ($rel in @(Get-DirtyRepoFiles)) {
        $abs = Join-Path $repo ($rel -replace '/', '\')
        $facts = Get-FileByteFacts -Path $abs
        $files[$rel] = if ($facts.Exists) { $facts.Sha256 } else { $null }
    }
    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        createdAt = [datetime]::UtcNow.ToString('o')
        files = $files
    }
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
    $json = $value | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Read-ImplCommitBaseline {
    # 기준선 파일이 없거나 읽지 못하면 $null을 돌려준다 — 호출부(⑤)가 fail-safe 문구로 처리한다.
    # 빈 해시 테이블(기준선은 있으나 ② 시작 시 더티 파일이 없음)과 $null(기준선 없음)은 다르다.
    param([string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($TaskId)) { return $null }
    $path = Get-ImplCommitBaselinePath -TaskId $TaskId
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        $parsed = $raw | ConvertFrom-Json
    } catch {
        return $null
    }
    $files = @{}
    if ($null -ne $parsed.files) {
        foreach ($prop in @($parsed.files.psobject.Properties)) { $files[$prop.Name] = $prop.Value }
    }
    return $files
}

function Get-DirtyCurrentHashes {
    # 현재 더티 파일의 내용 SHA256 맵(경로→해시, 없으면 $null). 기준선과 대조해 겹침(c)을 판정한다.
    $repo = Resolve-RepoPath '.'
    $map = @{}
    foreach ($rel in @(Get-DirtyRepoFiles)) {
        $abs = Join-Path $repo ($rel -replace '/', '\')
        $facts = Get-FileByteFacts -Path $abs
        $map[$rel] = if ($facts.Exists) { $facts.Sha256 } else { $null }
    }
    return $map
}

function Get-RouterStatusColumnIndex {
    # CFG126: 라우터 작업 표 헤더에서 '상태'/'Status' 열 인덱스를 찾는다. 열 순서가 다른
    # 저장소(blogger: `| TaskId | 상태 | ... |`)에서 3번째 칸 고정은 엉뚱한 칸을 읽는다.
    # 작업 표 헤더를 못 찾으면 기존 값 2로 폴백하고 1회 경고한다.
    [CmdletBinding()]
    param([string[]]$Lines)
    $columns = Get-RouterTableColumns -Lines $Lines
    if ($columns -and $columns.ContainsKey('Status')) { return [int]$columns['Status'] }
    Write-Warning "라우터 작업 표 헤더를 찾지 못해 상태 열을 3번째 칸(인덱스 2)으로 가정합니다."
    return 2
}

function Get-RouterRowInfo {
    # 라우터 표에서 "작업 행"만 반환한다. 첫 칸을 정규화(영숫자만·대문자)한 뒤 `^[A-Z]+\d+$`에
    # 맞아야 한다 — 팀표 헤더('기본 팀')·구분행(':---')·빈 칸·기타 표는 $null. 정규화가 하이픈
    # 표기(CS-030 → CS030)를 흡수하므로 과거 작업 ID도 작업 행으로 인식된다(CFG-BL-097).
    # CFG126: 상태 열 인덱스는 호출자가 헤더에서 해석해 넘긴다. 미지정 시 기존 동작(3번째 칸).
    param([string]$Line, [int]$StatusIndex = 2)
    if ([string]::IsNullOrWhiteSpace($Line) -or $Line -notmatch '^\s*\|') { return $null }
    $cells = @($Line.Trim().Trim('|').Split('|') | ForEach-Object { $_.Trim() })
    if ($cells.Count -lt 3) { return $null }
    $tId = $cells[0]
    if ((Get-NormalizedTaskId -TaskId $tId) -notmatch '^[A-Z]+\d+$') { return $null }
    $status = ''
    if ($StatusIndex -ge 0 -and $StatusIndex -lt $cells.Count) { $status = $cells[$StatusIndex] }
    return @{ TaskId = $tId; Status = $status; Cells = $cells }
}

function Restore-RouterOutOfScopeRows {
    # 자기 TaskId 행 외 줄(타 작업·미등록 신규 행)을 baseline으로 선별 복원한다. 자기 행과
    # 면제된 기획팀 신규 행은 보존한다 — 사람·기획팀의 병행 편집을 유실하지 않기 위함이다.
    param(
        [string]$CurrentPath,
        [string]$BaselinePath,
        [string]$TaskId,
        [string[]]$ExemptTaskIds = @()
    )
    if (-not (Test-Path -LiteralPath $CurrentPath) -or -not (Test-Path -LiteralPath $BaselinePath)) {
        return @{ Changed = $false; Tasks = @(); OutputLines = @(); ExemptedTasks = @(); Warnings = @() }
    }
    $normSelf = Get-NormalizedTaskId -TaskId $TaskId
    $baselineLines = @(Get-Content -LiteralPath $BaselinePath -Encoding UTF8)
    $currentLines = @(Get-Content -LiteralPath $CurrentPath -Encoding UTF8)
    $baselineRows = @{}
    $baselineNonTask = @{}
    foreach ($line in $baselineLines) {
        $info = Get-RouterRowInfo -Line $line
        if ($info) { $baselineRows[(Get-NormalizedTaskId -TaskId $info.TaskId)] = $line }
        else { $baselineNonTask[$line] = $true }
    }
    $exemptNorm = @($ExemptTaskIds | ForEach-Object { Get-NormalizedTaskId -TaskId $_ })
    $out = New-Object System.Collections.Generic.List[string]
    $offending = New-Object System.Collections.Generic.List[string]
    $exempted = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $currentNonTask = @{}
    foreach ($line in $currentLines) {
        $info = Get-RouterRowInfo -Line $line
        if (-not $info) {
            # 비작업 행(팀표·구분행 등)은 복원하지 않고 현재 값을 보존한다. baseline과 달라졌으면
            # 경고만 남긴다 — 오탐 복원으로 라우터 헤더를 손상시키지 않기 위함이다(CFG-BL-097).
            $currentNonTask[$line] = $true
            if (-not $baselineNonTask.ContainsKey($line)) {
                $warnings.Add("라우터 비작업 행 변경 감지(복원하지 않고 보존): $($line.Trim())")
            }
            $out.Add($line); continue
        }
        $norm = Get-NormalizedTaskId -TaskId $info.TaskId
        if ($norm -eq $normSelf) { $out.Add($line); continue }
        if ($exemptNorm -contains $norm) { $out.Add($line); $exempted.Add($info.TaskId); continue }
        if ($baselineRows.ContainsKey($norm)) {
            if ($baselineRows[$norm] -ne $line) { $offending.Add($info.TaskId) }
            $out.Add($baselineRows[$norm])
        } else {
            $offending.Add($info.TaskId)
        }
    }
    $original = $currentLines -join "`n"
    $rebuilt = ($out -join "`n")
    foreach ($bl in $baselineNonTask.Keys) {
        if (-not $currentNonTask.ContainsKey($bl)) {
            $warnings.Add("라우터 비작업 행 삭제 감지(복원하지 않음): $($bl.Trim())")
        }
    }
    return @{ Changed = ($original -ne $rebuilt); Tasks = @($offending); OutputLines = @($out); ExemptedTasks = @($exempted); Warnings = @($warnings) }
}

function Get-ImplPollutionRetryNotice {
    # CFG136(R2): 재시도 프롬프트 문구를 실제 차단 사유(인코딩 오염 / 범위 밖 변경)별로 만든다.
    # 신규 필드가 없는 레거시 결과 객체는 Kind로 폴백한다(source→인코딩, packet/router→범위 밖).
    param($PollutionResult)
    $encodingNotice = '직전 시도가 인코딩 오염으로 복원됐다 — 기존 파일 BOM 유무 보존(.ps1만 BOM, .md/.json은 No-BOM), 파일 전체 재작성 금지, 편집은 부분 치환만 해라.'
    $scopeNotice = '직전 시도에서 이 작업 범위 밖의 신규 패킷/라우터 행 변경이 격리됐다 — 다른 패킷·라우터 타 행을 만들거나 고치지 마라.'

    $hasEncodingField = $false
    $hasScopeField = $false
    $hasEncoding = $false
    $hasScope = $false
    $kind = 'none'
    $reasons = @()
    $retryFiles = @()
    if ($null -ne $PollutionResult) {
        if ($PollutionResult -is [System.Collections.IDictionary]) {
            $hasEncodingField = $PollutionResult.Contains('HasEncodingPollution')
            $hasScopeField = $PollutionResult.Contains('HasScopePollution')
            if ($hasEncodingField) { $hasEncoding = [bool]$PollutionResult['HasEncodingPollution'] }
            if ($hasScopeField) { $hasScope = [bool]$PollutionResult['HasScopePollution'] }
            if ($PollutionResult.Contains('BlockingReasons')) { $reasons = @($PollutionResult['BlockingReasons']) }
            if ($PollutionResult.Contains('RetryFiles')) { $retryFiles = @($PollutionResult['RetryFiles']) }
            if ($PollutionResult.Contains('Kind')) { $kind = [string]$PollutionResult['Kind'] }
        } else {
            $names = @($PollutionResult.PSObject.Properties.Name)
            $hasEncodingField = ($names -contains 'HasEncodingPollution')
            $hasScopeField = ($names -contains 'HasScopePollution')
            if ($hasEncodingField) { $hasEncoding = [bool]$PollutionResult.HasEncodingPollution }
            if ($hasScopeField) { $hasScope = [bool]$PollutionResult.HasScopePollution }
            if ($names -contains 'BlockingReasons') { $reasons = @($PollutionResult.BlockingReasons) }
            if ($names -contains 'RetryFiles') { $retryFiles = @($PollutionResult.RetryFiles) }
            if ($names -contains 'Kind') { $kind = [string]$PollutionResult.Kind }
        }
    }
    if (-not $hasEncodingField -and -not $hasScopeField) {
        if ($kind -eq 'source') { $hasEncoding = $true }
        elseif ($kind -in @('packet', 'router')) { $hasScope = $true }
    }
    if (-not $hasEncoding -and -not $hasScope) {
        if ($PollutionResult -and [bool]$PollutionResult.Polluted) { $hasEncoding = $true }
    }

    $parts = @()
    if ($hasEncoding) { $parts += $encodingNotice }
    if ($hasScope) { $parts += $scopeNotice }
    $notice = @($parts) -join ' '
    $retryList = @($retryFiles | Where-Object { $_ })
    if ($retryList.Count -gt 0) {
        $label = if ($reasons -match '^삭제 파일 복원:') { '다음 파일을 복원했다' } else { '다음 파일만 인코딩 오염으로 되돌렸다' }
        $notice = "$notice ${label}: $($retryList -join ', ') — 이 파일만 부분 치환으로 다시 고쳐라."
    } elseif ($hasScope -and -not $hasEncoding) {
        # 범위 밖 차단만 있는 경우에는 인코딩 문구가 나가지 않아야 한다(T3).
        $notice = $notice.Trim()
    }
    $reasonList = @($reasons | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($reasonList.Count -gt 0) {
        $notice = "$notice 사유: $(@($reasonList) -join '; ')"
    }
    return $notice
}

function Test-PlanningCreatedPacketRow {
    # CFG084/CFG136: 라우터에 해당 행이 있고 대응 패킷이 기획팀이 만든 것이면 구현 실행 창 중
    # 기획팀이 준비한 후속 패킷으로 본다(오탐 방지). 정본은 CFG084 허용 목록이다.
    # CFG136(R1): 복원 전 스냅샷(-RouterLines·-BaselineTaskIds)을 주면 prestage 기준선에 없던
    # 신규 행 + 상태 WAITING|ACTIVE + `From: 기획팀...`(뒤에 /모델명·(모델) 허용)을 면제한다.
    # 기준선을 넘기지 않으면 기존 계약(WAITING만 인정)을 유지한다(CFG126 테스트 호환).
    param(
        [string]$TaskId,
        [string[]]$RouterLines,
        [string[]]$BaselineTaskIds,
        [string]$BaselinePacketDir,
        [string]$PacketName,
        [int]$StatusIndex = -1
    )
    if ([string]::IsNullOrWhiteSpace($TaskId)) { return $false }
    $norm = Get-NormalizedTaskId -TaskId $TaskId
    $hasRouterLines = $PSBoundParameters.ContainsKey('RouterLines')
    $hasBaseline = $PSBoundParameters.ContainsKey('BaselineTaskIds')
    $lines = @()
    if ($hasRouterLines) {
        $lines = @($RouterLines)
    } else {
        $routerPath = Resolve-RepoPath '.agents/briefs/handoff-log.md'
        if (-not (Test-Path -LiteralPath $routerPath)) { return $false }
        $lines = @(Get-Content -LiteralPath $routerPath -Encoding UTF8)
    }
    if ($lines.Count -eq 0) { return $false }
    if ($StatusIndex -lt 0) { $StatusIndex = Get-RouterStatusColumnIndex -Lines $lines }
    if ($hasBaseline) {
        $baselineNorm = @($BaselineTaskIds | Where-Object { $_ } | ForEach-Object { Get-NormalizedTaskId -TaskId $_ })
        if ($baselineNorm -contains $norm) { return $false }
    }
    $status = $null
    foreach ($line in $lines) {
        $info = Get-RouterRowInfo -Line $line -StatusIndex $StatusIndex
        if ($info -and (Get-NormalizedTaskId -TaskId $info.TaskId) -eq $norm) { $status = ([string]$info.Status).Trim(); break }
    }
    if ($null -eq $status) { return $false }
    $statusNorm = $status.ToUpperInvariant()
    if ($hasBaseline) {
        if ($statusNorm -notin @('WAITING', 'ACTIVE')) { return $false }
    } else {
        if ($statusNorm -ne 'WAITING') { return $false }
    }
    $packetDir = Resolve-RepoPath '.agents/briefs/packets'
    if (-not (Test-Path -LiteralPath $packetDir)) { return $false }
    foreach ($f in @(Get-ChildItem -LiteralPath $packetDir -File -Filter '*.md' -ErrorAction SilentlyContinue)) {
        if ($PacketName -and $f.Name -ne $PacketName) { continue }
        if ($BaselinePacketDir -and (Test-Path -LiteralPath (Join-Path $BaselinePacketDir $f.Name))) { continue }
        $prefix = ($f.BaseName -split '-')[0]
        if ((Get-NormalizedTaskId -TaskId $prefix) -ne $norm) { continue }
        $text = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
        if ($text -match '(?m)^-\s*From:\s*기획팀(?:\s|/|\(|$)') { return $true }
    }
    return $false
}

function Invoke-ImplPollutionRestore {
    # impl 단계 직후 1회 호출. prestage 스냅샷과 현재 바이트를 대조해 오염을 판정하고 정규화·복원한다.
    # 반환: Polluted / Reason / Kind / Restored / Quarantined / Exempted / EvidencePath / Normalized / RetryFiles.
    # CFG121(A): "복원 후 재디스패치"를 "현장 정규화·계속"으로 전환한다.
    #  - A-1 BOM 전용 오염(라우터·자기 패킷·신규가 아닌 .md/.json): BOM 3바이트만 제거하고
    #    Polluted=$false로 둔다(재디스패치 없음 — 구현자의 Pipeline Status 체크가 사라지지 않는다).
    #  - A-2 라우터 타 작업 행 변경: 선별 복원 후 자기 행·자기 패킷이 온전하면 Polluted=$false.
    #  - A-3 소스 인코딩 오염(U+FFFD 등): 오염 파일만 복원(깨끗한 변경은 유지, 삭제된 파일은 복원 대상) + Polluted=$true 재디스패치.
    #  - A-4 타 패킷 변조·신규 패킷 quarantine·패킷 삭제 복원은 현행 그대로(차단성).
    # 차단성 사유는 $blockingReasons에만 모아 Polluted를 판정하고, 정규화·행 복원 내역은 fileDetails에만
    # 남긴다(챌린지 f3). RetryFiles는 재시도 프롬프트에 실을 차단성 복원 파일 — 라우터 행 복원·BOM 제거
    # 파일은 제외한다(소스 분기 복원분만 포함).
    param(
        [string]$TaskId,
        [int]$Cycle,
        [int]$Attempt = 0,
        [hashtable]$Prestage,
        [string]$Adapter,
        [string]$Model
    )
    $result = [ordered]@{
        Polluted = $false; Reason = $null; Kind = 'none'
        HasEncodingPollution = $false; HasScopePollution = $false; BlockingReasons = @()
        Restored = @(); Quarantined = @(); Exempted = @(); EvidencePath = $null
        Normalized = @(); RetryFiles = @()
    }
    if ($null -eq $Prestage -or -not $Prestage.Root) { return [pscustomobject]$result }

    $repo = Resolve-RepoPath '.'
    $routerRel = '.agents/briefs/handoff-log.md'
    $packetPrefix = '.agents/briefs/packets/'
    $normSelf = Get-NormalizedTaskId -TaskId $TaskId
    $allowlist = @(Get-ProtocolPollutionAllowlist)
    $blockingReasons = New-Object System.Collections.Generic.List[string]
    $kinds = New-Object System.Collections.Generic.List[string]
    $restored = New-Object System.Collections.Generic.List[string]
    $quarantined = New-Object System.Collections.Generic.List[string]
    $exempted = New-Object System.Collections.Generic.List[string]
    $normalized = New-Object System.Collections.Generic.List[string]
    $sourceRetry = New-Object System.Collections.Generic.List[string]
    $fileDetails = New-Object System.Collections.Generic.List[object]
    $routerRowTasks = $null
    $selfPacketIntact = $true
    $hasEncodingPollution = $false
    $hasScopePollution = $false

    # ── CFG136(R1): 라우터 복원/BOM 정규화 전 스냅샷을 메모리에 캡처한다. 라우터 분기와 패킷
    #    분기 모두 이 복원 전 행 목록·prestage 기준선 행 ID로 면제를 판정해야 신규 기획 행이
    #    먼저 복원돼 사라지는 오판(f4)을 막을 수 있다. ──
    $routerAbs = Join-Path $repo ($routerRel -replace '/', '\')
    $routerBaseAbs = Join-Path $Prestage.Root ($routerRel -replace '/', '\')
    $basePacketDir = Join-Path $Prestage.Root $packetPrefix
    $routerSnapshotLines = @()
    $routerSnapshotStatusIndex = 2
    $baselineRowIds = @()
    if (Test-Path -LiteralPath $routerAbs) {
        $routerSnapshotLines = @(Get-Content -LiteralPath $routerAbs -Encoding UTF8)
        $routerSnapshotStatusIndex = Get-RouterStatusColumnIndex -Lines $routerSnapshotLines
    }
    if (Test-Path -LiteralPath $routerBaseAbs) {
        $baseRouterLines = @(Get-Content -LiteralPath $routerBaseAbs -Encoding UTF8)
        $baseStatusIndex = Get-RouterStatusColumnIndex -Lines $baseRouterLines
        foreach ($bl in $baseRouterLines) {
            $bi = Get-RouterRowInfo -Line $bl -StatusIndex $baseStatusIndex
            if ($bi) { $baselineRowIds += (Get-NormalizedTaskId -TaskId $bi.TaskId) }
        }
    }

    # ── 라우터: 바이트 무변경이면 검사 생략, BOM 전용은 현장 정규화, 그 외 인코딩 오염은 전체 복원,
    #    내용 차이는 행 선별 복원(타 작업 행만) ──
    $curRouter = Get-FileByteFacts -Path $routerAbs
    $baseRouter = Get-FileByteFacts -Path $routerBaseAbs
    $routerBlocking = $false
    if ($curRouter.Exists -and $baseRouter.Exists -and $curRouter.Sha256 -ne $baseRouter.Sha256) {
        $routerEnc = Test-FileEncodingPollution -RelPath $routerRel -Current $curRouter -Baseline $baseRouter
        if ($routerEnc.Polluted) {
            if ((Test-BomOnlyEncodingPollution -RelPath $routerRel -Pollution $routerEnc) -and -not $baseRouter.HasBom) {
                if (Remove-FileUtf8Bom -Path $routerAbs) {
                    $normalized.Add($routerRel)
                    $fileDetails.Add([ordered]@{ path = $routerRel; kind = 'router'; change = 'bom-stripped' })
                    Write-Log "⚠️ 라우터 BOM 전용 오염 — 현장 정규화(BOM 제거, 재디스패치 없음): $routerRel" WARN
                } else {
                    Restore-ImplFileFromPrestage -RelPath $routerRel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
                    $restored.Add($routerRel); $quarantined.Add($routerRel); $kinds.Add('router')
                    $blockingReasons.Add("라우터 인코딩 오염 — BOM 제거 실패(파일 잠김): $routerRel")
                    $hasEncodingPollution = $true
                    $fileDetails.Add([ordered]@{ path = $routerRel; kind = 'router'; change = 'encoding'; reasons = @($routerEnc.Reasons) })
                    $routerBlocking = $true
                }
            } else {
                Restore-ImplFileFromPrestage -RelPath $routerRel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
                $restored.Add($routerRel); $quarantined.Add($routerRel); $kinds.Add('router')
                $blockingReasons.Add("라우터 인코딩 오염: $($routerEnc.Reasons -join ', ')")
                $hasEncodingPollution = $true
                $fileDetails.Add([ordered]@{ path = $routerRel; kind = 'router'; change = 'encoding'; reasons = @($routerEnc.Reasons) })
                $routerBlocking = $true
            }
        }
        if (-not $routerBlocking) {
            $exemptTasks = New-Object System.Collections.Generic.List[string]
            foreach ($cl in $routerSnapshotLines) {
                $ci = Get-RouterRowInfo -Line $cl -StatusIndex $routerSnapshotStatusIndex
                if (-not $ci) { continue }
                $cNorm = Get-NormalizedTaskId -TaskId $ci.TaskId
                if ($baselineRowIds -contains $cNorm) { continue }
                $allow = @($allowlist | Where-Object { $_.kind -eq 'router' -and (Get-NormalizedTaskId -TaskId $_.key) -eq $cNorm }).Count -gt 0
                if ($allow -or (Test-PlanningCreatedPacketRow -TaskId $ci.TaskId -BaselinePacketDir $basePacketDir -RouterLines $routerSnapshotLines -BaselineTaskIds $baselineRowIds -StatusIndex $routerSnapshotStatusIndex)) {
                    $exemptTasks.Add($ci.TaskId); $exempted.Add($ci.TaskId)
                }
            }
            $sel = Restore-RouterOutOfScopeRows -CurrentPath $routerAbs -BaselinePath $routerBaseAbs -TaskId $TaskId -ExemptTaskIds @($exemptTasks)
            foreach ($et in $sel.ExemptedTasks) { if ($exempted -notcontains $et) { $exempted.Add($et) } }
            foreach ($w in @($sel.Warnings)) {
                if ($w -and (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)) { Write-Log $w WARN }
            }
            if ($sel.Changed) {
                $null = Copy-ImplFileToQuarantine -SourceAbs $routerAbs -RelPath $routerRel -TaskId $TaskId -Cycle $Cycle
                [System.IO.File]::WriteAllLines($routerAbs, $sel.OutputLines, (New-Object System.Text.UTF8Encoding($false)))
                $restored.Add($routerRel); $quarantined.Add($routerRel)
                $routerRowTasks = @($sel.Tasks)
                $fileDetails.Add([ordered]@{ path = $routerRel; kind = 'router'; change = 'out-of-scope-row'; tasks = @($sel.Tasks) })
            }
        }
    }

    # ── 패킷: 신규는 면제(기획팀) 아니면 quarantine, 기존은 변조 시 복원(자기 패킷은 BOM 전용 정규화) ──
    $packetDirAbs = Join-Path $repo ($packetPrefix.TrimEnd('/') -replace '/', '\')

    if (Test-Path -LiteralPath $packetDirAbs) {
        foreach ($f in @(Get-ChildItem -LiteralPath $packetDirAbs -File -ErrorAction SilentlyContinue)) {
            $rel = $packetPrefix + $f.Name
            $baseAbs = Join-Path $basePacketDir $f.Name
            $isSelf = ((Get-NormalizedTaskId -TaskId (($f.BaseName -split '-')[0])) -eq $normSelf)
            if (-not (Test-Path -LiteralPath $baseAbs -PathType Leaf)) {
                $allow = @($allowlist | Where-Object { $_.kind -eq 'packet' -and $_.key -eq $f.Name }).Count -gt 0
                if ($allow -or (Test-PlanningCreatedPacketRow -TaskId (($f.BaseName -split '-')[0]) -PacketName $f.Name -RouterLines $routerSnapshotLines -BaselineTaskIds $baselineRowIds -StatusIndex $routerSnapshotStatusIndex)) {
                    $exempted.Add($rel)
                    $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'new'; exempted = $true })
                    continue
                }
                $null = Move-ImplFileToQuarantine -SourceAbs $f.FullName -RelPath $rel -TaskId $TaskId -Cycle $Cycle
                $quarantined.Add($rel); $kinds.Add('packet')
                $blockingReasons.Add("신규 패킷 생성 ($($f.Name))")
                $hasScopePollution = $true
                $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'new'; exempted = $false })
                continue
            }
            $cur = Get-FileByteFacts -Path $f.FullName
            $base = Get-FileByteFacts -Path $baseAbs
            if ($cur.Sha256 -eq $base.Sha256) { continue }
            $enc = Test-FileEncodingPollution -RelPath $rel -Current $cur -Baseline $base
            if ($isSelf) {
                # 자기 패킷의 내용 변경(체크박스 ②③ 등)은 정상 수백 — 인코딩 오염이 있을 때만 개입한다(불변식 i).
                if ($enc.Polluted) {
                    if ((Test-BomOnlyEncodingPollution -RelPath $rel -Pollution $enc) -and -not $base.HasBom) {
                        if (Remove-FileUtf8Bom -Path $f.FullName) {
                            $normalized.Add($rel)
                            $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'bom-stripped' })
                            Write-Log "⚠️ 자기 패킷 BOM 전용 오염 — 현장 정규화(BOM 제거, 재디스패치 없음): $rel" WARN
                        } else {
                            Restore-ImplFileFromPrestage -RelPath $rel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
                            $restored.Add($rel); $quarantined.Add($rel); $kinds.Add('packet')
                            $blockingReasons.Add("자기 패킷 인코딩 오염 — BOM 제거 실패(파일 잠김) ($($f.Name))")
                            $hasEncodingPollution = $true
                            $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'encoding'; reasons = @($enc.Reasons) })
                            $selfPacketIntact = $false
                        }
                    } else {
                        Restore-ImplFileFromPrestage -RelPath $rel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
                        $restored.Add($rel); $quarantined.Add($rel); $kinds.Add('packet')
                        $blockingReasons.Add("자기 패킷 인코딩 오염 ($($f.Name)): $($enc.Reasons -join ', ')")
                        $hasEncodingPollution = $true
                        $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'encoding'; reasons = @($enc.Reasons) })
                        $selfPacketIntact = $false
                    }
                }
            } else {
                Restore-ImplFileFromPrestage -RelPath $rel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
                $restored.Add($rel); $quarantined.Add($rel); $kinds.Add('packet')
                $blockingReasons.Add("타 패킷 변조 ($($f.Name))")
                $hasScopePollution = $true
                $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'modified' })
            }
        }
    }
    if (Test-Path -LiteralPath $basePacketDir) {
        foreach ($bf in @(Get-ChildItem -LiteralPath $basePacketDir -File -ErrorAction SilentlyContinue)) {
            $nowAbs = Join-Path $packetDirAbs $bf.Name
            if (Test-Path -LiteralPath $nowAbs) { continue }
            $rel = $packetPrefix + $bf.Name
            $dest = Join-Path $repo ($rel -replace '/', '\')
            Copy-Item -LiteralPath $bf.FullName -Destination $dest -Force
            $restored.Add($rel); $kinds.Add('packet')
            $blockingReasons.Add("패킷 삭제 복원 ($($bf.Name))")
            $hasScopePollution = $true
            $fileDetails.Add([ordered]@{ path = $rel; kind = 'packet'; change = 'deleted-restored' })
            if ((Get-NormalizedTaskId -TaskId (($bf.BaseName -split '-')[0])) -eq $normSelf) { $selfPacketIntact = $false }
        }
    }

    # ── 소스(작업 트리): 차단성 인코딩 오염 파일만 복원(정규화·계속) — 깨끗한 변경은 유지한다 ──
    $dirtyNow = @(Get-DirtyRepoFiles)
    $candidates = @($Prestage.Files.Keys + $dirtyNow | Sort-Object -Unique)
    $changed = New-Object System.Collections.Generic.List[string]
    $pollutedSources = New-Object System.Collections.Generic.List[string]
    $deletedSources = New-Object System.Collections.Generic.List[string]
    $sourceDetails = @{}
    $existedBefore = @{}
    foreach ($rel in $candidates) {
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }
        if ($rel -eq $routerRel -or $rel.StartsWith($packetPrefix)) { continue }
        $abs = Join-Path $repo ($rel -replace '/', '\')
        $baseAbs = Join-Path $Prestage.Root ($rel -replace '/', '\')
        $cur = Get-FileByteFacts -Path $abs
        $base = Get-FileByteFacts -Path $baseAbs
        if (-not $base.Exists) {
            # CFG117(BL-113): prestage는 시작 시 더티였던 파일만 담는다. 시작 시 깨끗했던 추적 파일은
            # prestage baseline이 없으므로 HEAD 바이트를 baseline으로 삼는다 — 그래야 HEAD에 원래
            # 있던 U+FFFD를 신규 오염으로 오판하지 않고, 시작 시 깨끗했던 추적 파일을 삭제한 경우도
            # differs=true가 되어 복원 시 HEAD 바이트로 되살아난다. $differs 판정 이전에 대체한다.
            $headFacts = Get-HeadFileByteFacts -RelPath $rel
            if ($headFacts.Exists) { $base = $headFacts }
        }
        if ($base.Exists) { $existedBefore[$rel] = $true }
        $differs = $false
        if ($cur.Exists -ne $base.Exists) { $differs = $true }
        elseif ($cur.Exists -and $base.Exists -and $cur.Sha256 -ne $base.Sha256) { $differs = $true }
        if (-not $differs) { continue }
        $changed.Add($rel)
        if ($cur.Exists) {
            $enc = Test-FileEncodingPollution -RelPath $rel -Current $cur -Baseline $base
            if ($enc.Polluted) {
                if ((Test-BomOnlyEncodingPollution -RelPath $rel -Pollution $enc) -and $base.Exists -and -not $base.HasBom -and ([IO.Path]::GetExtension($rel).ToLowerInvariant() -in @('.md', '.json'))) {
                    # A-1: 기존 파일의 BOM 전용 오염 — 현장 정규화. 신규 파일은 대상이 아니다(면제 없이 복원).
                    if (Remove-FileUtf8Bom -Path $abs) {
                        $normalized.Add($rel)
                        $fileDetails.Add([ordered]@{ path = $rel; kind = 'source'; change = 'bom-stripped' })
                        Write-Log "⚠️ 소스 BOM 전용 오염 — 현장 정규화(BOM 제거, 재디스패치 없음): $rel" WARN
                    } else {
                        $pollutedSources.Add($rel)
                        $sourceDetails[$rel] = @{ Reasons = @(@($enc.Reasons) + 'BOM 제거 실패(파일 잠김 — 복원으로 처리)') }
                    }
                } else {
                    $pollutedSources.Add($rel); $sourceDetails[$rel] = $enc
                }
            }
        } else {
            # 시도 중 삭제된 파일: 차단성 복원이 발생하는 경우에 한해 되살린다(CFG117 (f) 계약 유지).
            $deletedSources.Add($rel)
        }
    }
    if ($pollutedSources.Count -gt 0) {
        $sourceRestoredAll = New-Object System.Collections.Generic.List[string]
        foreach ($rel in $pollutedSources) {
            Restore-ImplFileFromPrestage -RelPath $rel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
            $restored.Add($rel); $quarantined.Add($rel); $sourceRetry.Add($rel); $sourceRestoredAll.Add($rel)
        }
        foreach ($rel in $deletedSources) {
            Restore-ImplFileFromPrestage -RelPath $rel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
            $restored.Add($rel); $sourceRetry.Add($rel); $sourceRestoredAll.Add($rel)
        }
        # CFG117 설계3(복원 후 트리 불변식): 복원 대상이었던 파일이 복원 후 트리에서 사라지면 안 된다.
        # 결손이 있으면 HEAD 바이트로 재복원하고 WARN을 남긴다.
        $missingAfterRestore = @($sourceRestoredAll | Where-Object {
                $existedBefore[$_] -and -not (Test-Path -LiteralPath (Join-Path $repo ($_ -replace '/', '\')) -PathType Leaf)
            })
        if ($missingAfterRestore.Count -gt 0) {
            Write-Log "⚠️ 복원 후 소스 파일 결손 감지 — HEAD 바이트로 재복원: $($missingAfterRestore -join ', ')" WARN
            foreach ($rel in $missingAfterRestore) {
                Restore-ImplFileFromPrestage -RelPath $rel -Prestage $Prestage -TaskId $TaskId -Cycle $Cycle
            }
        }
        $kinds.Add('source')
        $blockingReasons.Add("소스 인코딩 오염 — 오염 파일만 복원(깨끗한 변경 유지): $($pollutedSources -join ', ')")
        $hasEncodingPollution = $true
        if ($deletedSources.Count -gt 0) {
            $blockingReasons.Add("삭제 파일 복원: $($deletedSources -join ', ')")
        }
        foreach ($rel in $pollutedSources) {
            $fileDetails.Add([ordered]@{ path = $rel; kind = 'source'; change = 'encoding'; reasons = @($sourceDetails[$rel].Reasons) })
        }
        foreach ($rel in $deletedSources) {
            $fileDetails.Add([ordered]@{ path = $rel; kind = 'source'; change = 'deleted-restored' })
        }
    }

    # ── 라우터 행 복원의 차단성 판정은 자기 패킷 검사 뒤에 확정한다(챌린지 f3 — 판정 순서 역전 방지) ──
    if ($null -ne $routerRowTasks) {
        $selfRowIntact = $false
        foreach ($rl in @(Get-Content -LiteralPath $routerAbs -Encoding UTF8)) {
            $ri = Get-RouterRowInfo -Line $rl -StatusIndex $routerSnapshotStatusIndex
            if ($ri -and (Get-NormalizedTaskId -TaskId $ri.TaskId) -eq $normSelf) { $selfRowIntact = $true; break }
        }
        if (-not ($selfRowIntact -and $selfPacketIntact)) {
            $blockingReasons.Add("라우터 타 작업 행 변경(자기 행/자기 패킷 손상 동반): $($routerRowTasks -join ', ')")
            $kinds.Add('router')
            $hasScopePollution = $true
        }
    }

    $result.Polluted = ($blockingReasons.Count -gt 0)
    $result.Kind = if ($kinds.Count -gt 0) { [string]$kinds[0] } else { 'none' }
    $result.HasEncodingPollution = [bool]$hasEncodingPollution
    $result.HasScopePollution = [bool]$hasScopePollution
    $result.BlockingReasons = @($blockingReasons)
    $result.Restored = @($restored | Sort-Object -Unique)
    $result.Quarantined = @($quarantined | Sort-Object -Unique)
    $result.Exempted = @($exempted | Sort-Object -Unique)
    $result.Normalized = @($normalized | Sort-Object -Unique)
    $result.RetryFiles = @($sourceRetry | Sort-Object -Unique)
    $result.Reason = if ($result.Polluted) { ($blockingReasons -join '; ') } else { $null }
    if ($result.Polluted -or $exempted.Count -gt 0 -or $fileDetails.Count -gt 0) {
        $evidence = [ordered]@{
            schemaVersion = 1
            timestamp = [datetime]::UtcNow.ToString('o')
            taskId = $TaskId
            cycle = $Cycle
            attempt = $Attempt
            adapter = $Adapter
            model = $Model
            polluted = $result.Polluted
            reason = $result.Reason
            restored = @($result.Restored)
            quarantined = @($result.Quarantined)
            exemptedPlanning = @($result.Exempted)
            normalized = @($result.Normalized)
            files = [object[]]$fileDetails
        }
        $evidenceAbs = Resolve-RepoPath ("$(Get-ImplLogRel)/$TaskId-pollution.json")
        Write-AtomicJson -Path $evidenceAbs -Value $evidence -Depth 8
        $result.EvidencePath = $evidenceAbs
    }
    return [pscustomobject]$result
}

# CFG087: verify 캡처 파일은 verify의 손자 프로세스(Gradle --no-daemon JVM 등)가 아직 stdout
# 핸들을 쥐고 있으면 잠겨 있을 수 있다. FileShare.ReadWrite|Delete로 열고, 실패하면 최대
# 5회 × 1초 백오프로 재시도한다. 끝내 실패하면 예외가 아니라 Success=$false를 돌려준다 —
# 호출부(Invoke-VerifyGateCore)가 그 결과를 실패로 반환해 CFG074 재검증 경로를 타게 하며,
# 캡처 읽기 실패를 성공으로 승격하지 않는다.
function Read-CaptureFileText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [System.Text.Encoding]$Encoding,
        [int]$MaxAttempts = 5,
        [int]$RetryDelayMs = 1000
    )
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $share = ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
            $stream = New-Object System.IO.FileStream -ArgumentList @($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            try {
                $reader = New-Object System.IO.StreamReader -ArgumentList @($stream, $Encoding)
                try {
                    return [pscustomobject]@{ Success = $true; Text = $reader.ReadToEnd() }
                } finally { $reader.Dispose() }
            } finally { $stream.Dispose() }
        } catch {
            $readException = $_.Exception
            while ($readException.InnerException) { $readException = $readException.InnerException }
            if (-not ($readException -is [System.IO.IOException])) { throw }
            if ($attempt -ge $MaxAttempts) {
                return [pscustomobject]@{ Success = $false; Text = $null }
            }
            Start-Sleep -Milliseconds $RetryDelayMs
        }
    }
    return [pscustomobject]@{ Success = $false; Text = $null }
}

function Invoke-VerifyGateCore {
    param([string]$Stage, [string]$AttemptLabel)

    Write-Log "검증 게이트(scripts/verify.ps1) 실행${AttemptLabel}..." INFO
    # CFG074: 재시도 시도는 별도 파일에 남긴다 — 같은 경로에 덮어쓰면 최초(스퓨리어스일 수 있는)
    # 실패의 verify.ps1 출력이 재검증 통과와 동시에 사라져, 나중에 CFG-BL-047 근본 원인을
    # 진단할 유일한 증거가 소실된다.
    $verifyLogSuffix = if ($AttemptLabel) { '-retry' } else { '' }
    $verifyLogRel = "$LogDir/$TaskId-verify-$Stage$verifyLogSuffix.log"
    $verifyLogAbs = Resolve-RepoPath $verifyLogRel
    # PS 5.1: 이 파일은 전역이 $ErrorActionPreference='Stop'인데, native 명령의 stderr를 2>&1로
    # 성공 스트림에 합치면 stderr 한 줄마다 NativeCommandError가 terminating error로 승격된다.
    # verify가 exit 0으로 끝나도 하위 프로세스(테스트 러너 등)가 stderr를 한 줄만 쓰면 디스패치
    # 스크립트 전체가 그 자리에서 죽어 — 폴백도 실패 마커도 남지 않는다. 이 호출 구간만 Continue로 낮춘다.
    $verifyOut = Join-Path ([System.IO.Path]::GetTempPath()) ("verify-$TaskId-$Stage-$([guid]::NewGuid().ToString('N')).out")
    $verifyErr = Join-Path ([System.IO.Path]::GetTempPath()) ("verify-$TaskId-$Stage-$([guid]::NewGuid().ToString('N')).err")
    $verifyMinutes = [Math]::Max(5, $HardTimeoutMinutes)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # See Invoke-StageProcess: keep the verify PowerShell invisible without mixing the
        # incompatible -WindowStyle Hidden and -NoNewWindow parameters on PS 5.1.
        $verifyArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $RepoRoot 'scripts\verify.ps1'))
        if ($Stage -eq 'integration') { $verifyArgs += '-NoSkip' }
        $verify = Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList $verifyArgs -PassThru -RedirectStandardOutput $verifyOut -RedirectStandardError $verifyErr
        $null = $verify.Handle
        if (-not $verify.WaitForExit($verifyMinutes * 60 * 1000)) {
            Stop-ProcessTree $verify.Id
            Write-Log "❌ [$Stage] verify 게이트가 ${verifyMinutes}분 안에 끝나지 않아 종료했습니다" ERROR
            return @{ Success = $false; FailureReason = 'verify 게이트 시간 초과'; Output = @() }
        }
        $verifyExit = $verify.ExitCode
        $verifyEncoding = [Console]::OutputEncoding
        $verifyOutput = @()
        # CFG087: 캡처 읽기는 Read-CaptureFileText가 FileShare.ReadWrite|Delete + 5×1초 재시도로
        # 처리한다. 끝내 실패해도 예외를 던지지 않고 실패 결과를 반환해 Invoke-VerifyGate의
        # CFG074 자동 재검증 경로를 타게 한다.
        $captureReadFailed = $false
        foreach ($capture in @($verifyOut, $verifyErr)) {
            if (-not (Test-Path $capture)) { continue }
            $captureResult = Read-CaptureFileText -Path $capture -Encoding $verifyEncoding
            if (-not $captureResult.Success) { $captureReadFailed = $true; break }
            $captureText = $captureResult.Text
            if ($captureText.Length -gt 0) { $verifyOutput += ($captureText.TrimEnd("`r", "`n") -split "`r?`n") }
        }
        if ($captureReadFailed) {
            Write-Log "❌ [$Stage] verify 캡처 파일 읽기 실패(잠금) — verify 종료 코드: $verifyExit" ERROR
            return @{ Success = $false; FailureReason = 'verify 캡처 파일 읽기 실패(잠금)'; Output = @() }
        }
    } finally {
        $ErrorActionPreference = $prevEap
        # CFG087: 잠금 때문에 정리가 실패해도 조용히 삼키지 않는다 — 잔존 경로를 WARN으로 남긴다.
        foreach ($capturePath in @($verifyOut, $verifyErr)) {
            try {
                Remove-Item -LiteralPath $capturePath -Force -ErrorAction Stop
            } catch {
                if (Test-Path -LiteralPath $capturePath) {
                    Write-Log "⚠️ [$Stage] verify 캡처 임시 파일 정리 실패 — 잔존: $capturePath ($($_.Exception.Message))" WARN
                }
            }
        }
    }
    $verifyOutput | Out-File $verifyLogAbs -Encoding UTF8
    if ($verifyExit -ne 0) {
        Write-Log "❌ [$Stage] 검증 게이트 실패 — verify 로그: $verifyLogRel" ERROR
        Write-Log "마지막 30줄:" WARN
        $verifyOutput | Select-Object -Last 30 | ForEach-Object { Write-Host "    $_" }
        return @{ Success = $false; FailureReason = "verify 게이트 실패 ($verifyLogRel)"; Output = $verifyOutput }
    }

    return @{ Success = $true; FailureReason = $null; Output = $verifyOutput }
}

function Invoke-VerifyGate {
    param([string]$Stage)

    $firstResult = Invoke-VerifyGateCore -Stage $Stage -AttemptLabel ''
    if ($firstResult.Success) {
        return @{ Success = $true; FailureReason = $null; Retried = $false; RetryRecovered = $false }
    }

    Write-Log "⚠️ [$Stage] 검증 게이트 최초 실패 — 자동 단독 재검증 시작 (상한 1회, CFG074)" WARN
    $retryResult = Invoke-VerifyGateCore -Stage $Stage -AttemptLabel ' (자동 재검증)'

    if ($retryResult.Success) {
        Write-Log "✅ [$Stage] 검증 게이트 자동 재검증 통과 — 최초 실패는 스퓨리어스로 판단, 정상 진행 (CFG074)" SUCCESS
        return @{ Success = $true; FailureReason = $null; Retried = $true; RetryRecovered = $true }
    }

    Write-Log "❌ [$Stage] 검증 게이트 자동 재검증도 실패 — 진짜 실패로 확정 (CFG074)" ERROR
    return @{ Success = $false; FailureReason = $retryResult.FailureReason; Retried = $true; RetryRecovered = $false }
}

function Get-PacketGateTier {
    param([string]$PacketPath)
    if (-not $PacketPath -or -not (Test-Path -LiteralPath $PacketPath)) { return 'full' }
    $text = Get-Content -LiteralPath $PacketPath -Raw -Encoding UTF8
    if ($text -match '(?im)^-\s*게이트\s*등급\s*[:：]\s*경량\b') { return 'light' }
    return 'full'
}

function Assert-PlanningChallengeReviewReady {
    param([string]$PacketPath)
    $status = Get-PlanningChallengeReviewStatus -PacketPath $PacketPath
    if (-not $status.Ready) {
        throw "Planning Challenge Review blocks implementation: $($status.Reason) (Decision=$($status.Decision))"
    }
    return $status
}

function Set-PacketCheckboxes {
    param([string]$PacketPath, [int[]]$Indexes, [string]$Annotation)
    if (-not $PacketPath -or -not (Test-Path -LiteralPath $PacketPath)) { return $false }
    $lines = @(Get-Content -LiteralPath $PacketPath -Encoding UTF8)
    $inSection = $false
    $changed = $false
    $circles = '①②③④⑤'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^##\s+Pipeline Status\s*$') { $inSection = $true; continue }
        if ($inSection -and $line -match '^##\s+') { break }
        if (-not $inSection -or $line -notmatch '^\s*-\s*\[([ xX])\]') { continue }
        if ($line -match '^\s*-\s*\[[xX]\]') { continue }
        $stageMatch = [regex]::Match($line, '[①②③④⑤]')
        if (-not $stageMatch.Success) { continue }
        $idx = $circles.IndexOf($stageMatch.Value) + 1
        if ($Indexes -notcontains $idx) { continue }
        $newLine = $line -replace '^(\s*-\s*)\[ \]', '$1[x]'
        if ($Annotation) { $newLine = "$newLine $Annotation" }
        $lines[$i] = $newLine
        $changed = $true
    }
    if ($changed) {
        [System.IO.File]::WriteAllLines($PacketPath, $lines, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

function Get-StagePipelineIndexes {
    param([string]$Stage)
    switch ($Stage) {
        'impl' { return @(2, 3) }
        'qa' { return @(4) }
        'integration' { return @(5) }
    }
}

function Get-EffectivePipelineStage {
    param([object]$PipelineStatus)
    if ($null -eq $PipelineStatus -or -not $PipelineStatus.HasPipelineStatus -or $null -eq $PipelineStatus.FirstUnchecked) { return $null }
    switch ([int]$PipelineStatus.FirstUnchecked.Index) {
        { $_ -in @(2, 3) } { return 'impl' }
        4 { return 'qa' }
        5 { return 'integration' }
        default { return $null }
    }
}

function Get-TeamIdFromProfileName {
    param([string]$ProfileName)
    if ([string]::IsNullOrWhiteSpace($ProfileName)) { return $null }
    $n = $ProfileName.Trim()
    if ($n -like 'claude-*') { return 'claude' }
    if ($n -like 'codex-*') { return 'codex' }
    if ($n -like 'gemini-*') { return 'gemini' }
    if ($n -like 'opencode-*') { return 'opencode' }
    return $null
}

function Get-TeamIdFromRouteName {
    param([string]$RouteName)
    if ([string]::IsNullOrWhiteSpace($RouteName)) { return $null }
    switch ($RouteName) {
        'gemini-implementation' { return 'gemini' }
        'codex-implementation' { return 'codex' }
        'free-implementation' { return 'opencode-free' }
        default { return 'opencode' }
    }
}

function Get-TeamPlanFixedAssignees {
    param(
        [object]$RuntimeRoleBinding,
        [string]$PlanningProfileName,
        [string]$QaProfileName,
        [string]$IntegrationProfileName,
        [string]$ImplTeam
    )
    $fixed = @{}
    if ($null -eq $RuntimeRoleBinding) { return $fixed }
    $roles = @()
    if ($RuntimeRoleBinding.PSObject.Properties['fixedRoles'] -and $null -ne $RuntimeRoleBinding.fixedRoles) { $roles = @($RuntimeRoleBinding.fixedRoles) }
    foreach ($role in $roles) {
        $r = ([string]$role).Trim().ToLowerInvariant()
        if ($r -eq 'planning') {
            $t = Get-TeamIdFromProfileName $PlanningProfileName
            if ($t) { $fixed.planning = $t }
        } elseif ($r -eq 'planning_review') {
            $fixed.planning_review = 'gemini'
        } elseif ($r -eq 'impl') {
            if (-not [string]::IsNullOrWhiteSpace($ImplTeam)) { $fixed.impl = $ImplTeam }
        } elseif ($r -eq 'qa') {
            $t = Get-TeamIdFromProfileName $QaProfileName
            if ($t) { $fixed.qa = $t }
        } elseif ($r -eq 'integration') {
            $t = Get-TeamIdFromProfileName $IntegrationProfileName
            if ($t) { $fixed.integration = $t }
        }
    }
    return $fixed
}

function Get-ChainRuntimeImplTeams {
    $teams = @()
    if (-not (Get-Command Read-ChainRuntime -ErrorAction SilentlyContinue)) { return $teams }
    $runtime = $null
    try { $runtime = Read-ChainRuntime } catch { $runtime = $null }
    if ($null -eq $runtime -or $null -eq $runtime.stages -or $null -eq $runtime.stages.impl) { return $teams }
    return @(Get-RecordedImplTeams -Entry $runtime.stages.impl)
}

function Get-CompletedStageAssignmentsForTeamPlan {
    param([string]$PacketPath, [string]$PlanningProfileName = $null)
    $completed = @{}
    if ([string]::IsNullOrWhiteSpace($PacketPath) -or -not (Test-Path -LiteralPath $PacketPath)) { return $completed }
    if (-not (Get-Command Get-PacketPipelineStatus -ErrorAction SilentlyContinue)) { return $completed }
    $status = $null
    try { $status = Get-PacketPipelineStatus -PacketPath $PacketPath } catch { $status = $null }
    if ($null -eq $status -or -not $status.HasPipelineStatus) { return $completed }
    $checked = @{}
    foreach ($item in @($status.Items)) { $checked[[int]$item.Index] = [bool]$item.Checked }
    if ($checked.ContainsKey(1) -and $checked[1]) {
        # CFG139 P1: 끝난 기획 단계의 실제 담당은 고정한다(팀을 알 수 없으면 'completed' 표식만 둔다).
        $planningTeam = $null
        if (-not [string]::IsNullOrWhiteSpace($PlanningProfileName)) { $planningTeam = Get-TeamIdFromProfileName $PlanningProfileName }
        if (-not $planningTeam -and (Get-Command Get-RuntimeRoleBinding -ErrorAction SilentlyContinue)) {
            try {
                $binding = Get-RuntimeRoleBinding -PacketPath $PacketPath
                if ($null -ne $binding -and -not [string]::IsNullOrWhiteSpace([string]$binding.PlanningProfile)) {
                    $planningTeam = Get-TeamIdFromProfileName ([string]$binding.PlanningProfile)
                }
            } catch { $planningTeam = $null }
        }
        if ($planningTeam) { $completed.planning = @($planningTeam) } else { $completed.planning = @('completed') }
    }
    if (($checked.ContainsKey(2) -and $checked[2]) -or ($checked.ContainsKey(3) -and $checked[3])) {
        $teams = @(Get-ChainRuntimeImplTeams)
        if ($teams.Count -gt 0) { $completed.impl = @($teams) } else { $completed.impl = @('completed') }
    }
    # 구현을 다시 하는 중이면(②·③ 미체크) 이전 ④ 완료는 새 구현의 QA가 아니다.
    $implDone = (-not $checked.ContainsKey(2) -or $checked[2]) -and (-not $checked.ContainsKey(3) -or $checked[3])
    if ($implDone -and $checked.ContainsKey(4) -and $checked[4]) { $completed.qa = @('completed') }
    if ($checked.ContainsKey(5) -and $checked[5]) { $completed.integration = @('completed') }
    return $completed
}

function Update-TeamQuotaTelemetryForDispatch {
    param([object]$ProfileConfig)
    if ($null -eq $ProfileConfig) { return }
    try {
        $planningPolicy = $ProfileConfig.planningQuotaPolicy
        if ($null -ne $planningPolicy -and $planningPolicy.enabled -eq $true -and $planningPolicy.probeEnabled -eq $true) {
            $null = Update-ClaudeQuotaTelemetry -Path (Get-QuotaTelemetryPath) -Policy $planningPolicy
        }
        $providerPolicy = $ProfileConfig.providerQuotaPolicy
        if ($null -ne $providerPolicy -and $providerPolicy.enabled -eq $true) {
            $agyMaxAge = 30
            if ($null -ne $providerPolicy.telemetryMaxAgeMinutes) {
                $parsedAgyMaxAge = ConvertTo-QuotaPercent -Value $providerPolicy.telemetryMaxAgeMinutes.gemini
                if ($null -ne $parsedAgyMaxAge) { $agyMaxAge = $parsedAgyMaxAge }
            }
            $agyTimeout = 60
            $parsedAgyTimeout = ConvertTo-QuotaPercent -Value $providerPolicy.agyUsageTimeoutSeconds
            if ($null -ne $parsedAgyTimeout -and $parsedAgyTimeout -gt 0) { $agyTimeout = $parsedAgyTimeout }
            $null = Update-AgyQuotaTelemetry -Path (Get-AgyQuotaTelemetryPath) -MaxAgeMinutes $agyMaxAge -TimeoutSeconds $agyTimeout
        }
    } catch {
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "쿼터 텔레메트리 갱신 실패(무시): $($_.Exception.Message)" WARN }
    }
}

function Get-TeamQuotaPlanContext {
    param(
        [string]$PacketPath,
        [object]$ProfileConfig,
        [object]$StageConfig,
        [string]$ProviderHealthPath,
        [object]$RuntimeRoleBinding,
        [string]$PlanningProfileName,
        [string]$QaProfileName,
        [string]$IntegrationProfileName,
        [string]$DefaultImplTeam,
        [switch]$RefreshTelemetry,
        [hashtable]$OverrideStates = $null,
        [datetime]$Now = (Get-Date),
        [switch]$AllowGoReviewQuery,
        [scriptblock]$GoQuotaInvoker = $null,
        [string]$GoQuotaAuthPath = $null,
        [string]$GoQuotaCachePath = $null
    )
    if ([string]::IsNullOrWhiteSpace($ProviderHealthPath)) {
        $stateRoot = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.agents\harness-state' } else { Join-Path ([IO.Path]::GetTempPath()) 'agents-harness-state' }
        $ProviderHealthPath = Join-Path $stateRoot 'provider-health.json'
    }
    if ($RefreshTelemetry) { Update-TeamQuotaTelemetryForDispatch -ProfileConfig $ProfileConfig }
    if ([string]::IsNullOrWhiteSpace($DefaultImplTeam)) { $DefaultImplTeam = Get-DefaultImplTeamFromRoute -Config $ProfileConfig }
    if ($RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties['implementationRoute'] -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeRoleBinding.implementationRoute)) {
        $routeDefaultTeam = Get-TeamIdFromRouteName ([string]$RuntimeRoleBinding.implementationRoute)
        if ($routeDefaultTeam) {
            if ($routeDefaultTeam -eq 'opencode-free') { $routeDefaultTeam = 'opencode' }
            $DefaultImplTeam = $routeDefaultTeam
        }
    }
    if ([string]::IsNullOrWhiteSpace($PlanningProfileName) -and $RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties['planningProfile']) {
        $PlanningProfileName = [string]$RuntimeRoleBinding.planningProfile
    }
    $explicitQaProfile = Get-TeamPlanExplicitProfile -Role qa -RuntimeRoleBinding $RuntimeRoleBinding -Config $ProfileConfig
    $explicitIntegrationProfile = Get-TeamPlanExplicitProfile -Role integration -RuntimeRoleBinding $RuntimeRoleBinding -Config $ProfileConfig
    if (-not [string]::IsNullOrWhiteSpace($explicitQaProfile)) { $QaProfileName = $explicitQaProfile }
    if (-not [string]::IsNullOrWhiteSpace($explicitIntegrationProfile)) { $IntegrationProfileName = $explicitIntegrationProfile }
    if ([string]::IsNullOrWhiteSpace($QaProfileName)) {
        if ($RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties['qaProfile'] -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeRoleBinding.qaProfile)) {
            $QaProfileName = [string]$RuntimeRoleBinding.qaProfile
        } elseif ($StageConfig -and $StageConfig.ContainsKey('qa') -and $StageConfig['qa'].ProfileChain -and @($StageConfig['qa'].ProfileChain).Count -gt 0) {
            $QaProfileName = [string]@($StageConfig['qa'].ProfileChain)[0]
        } elseif ($ProfileConfig -and $ProfileConfig.roles -and $ProfileConfig.roles.PSObject.Properties['qa']) {
            $QaProfileName = [string]$ProfileConfig.roles.qa
        }
    }
    if ([string]::IsNullOrWhiteSpace($IntegrationProfileName)) {
        if ($RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties['integrationProfile'] -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeRoleBinding.integrationProfile)) {
            $IntegrationProfileName = [string]$RuntimeRoleBinding.integrationProfile
        } elseif ($StageConfig -and $StageConfig.ContainsKey('integration') -and $StageConfig['integration'].ProfileChain -and @($StageConfig['integration'].ProfileChain).Count -gt 0) {
            $IntegrationProfileName = [string]@($StageConfig['integration'].ProfileChain)[0]
        } elseif ($ProfileConfig -and $ProfileConfig.roles -and $ProfileConfig.roles.PSObject.Properties['integration']) {
            $IntegrationProfileName = [string]$ProfileConfig.roles.integration
        }
    }
    $details = Get-TeamQuotaStateDetails -Config $ProfileConfig -ClaudeQuotaPath (Get-QuotaTelemetryPath) -CodexSessionsRoot (Get-CodexQuotaSessionsRoot) -AgyQuotaPath (Get-AgyQuotaTelemetryPath) -ProviderHealthPath $ProviderHealthPath -Now $Now
    $states = @{}
    foreach ($t in @('claude', 'codex', 'gemini', 'opencode-go', 'opencode-free')) {
        if ($details.ContainsKey($t)) { $states[$t] = [string]$details[$t].State }
    }
    if ($null -ne $OverrideStates) {
        foreach ($k in $OverrideStates.Keys) { $states[$k] = [string]$OverrideStates[$k] }
    }
    $completed = Get-CompletedStageAssignmentsForTeamPlan -PacketPath $PacketPath -PlanningProfileName $PlanningProfileName
    $implContributingTeams = @(Get-ChainRuntimeImplTeams)
    $implTeam = $DefaultImplTeam
    if ($RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties['implementationRoute'] -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeRoleBinding.implementationRoute)) {
        $mapped = Get-TeamIdFromRouteName ([string]$RuntimeRoleBinding.implementationRoute)
        if ($mapped) { $implTeam = $mapped }
    }
    if ($completed.ContainsKey('impl') -and @($completed.impl)[0] -eq 'completed') {
        # 구현 기록 자체가 없으면(다른 PC·로그 정리) 배정된 라우트의 팀을 구현 팀으로 본다 — 자기 작업 QA 방지.
        $implRuntime = $null
        try { $implRuntime = Read-ChainRuntime } catch { $implRuntime = $null }
        if ($null -eq $implRuntime -or $null -eq $implRuntime.stages -or $null -eq $implRuntime.stages.impl) { $completed.impl = @($implTeam) }
    }
    $fixed = Get-TeamPlanFixedAssignees -RuntimeRoleBinding $RuntimeRoleBinding -PlanningProfileName $PlanningProfileName -QaProfileName $QaProfileName -IntegrationProfileName $IntegrationProfileName -ImplTeam $implTeam
    $preferredTeams = @{ qa = (Get-TeamPlanProfileTeam $explicitQaProfile); integration = (Get-TeamPlanProfileTeam $explicitIntegrationProfile) }
    $plan = Resolve-QuotaTeamPlan -TeamStates $states -DefaultImplTeam $DefaultImplTeam -CompletedStages $completed -FixedAssignees $fixed -ImplContributingTeams $implContributingTeams -PreferredTeams $preferredTeams
    # CFG142 P1/R3: Go 대체는 기존 계산이 생략(no-eligible-team)을 확정한 뒤에만 판정한다.
    # AllowGoReviewQuery가 꺼진 경로(Resolve-DispatchPlan·DryRun·/0·verify)는 캐시만 읽는다.
    $goReview = $null
    try {
        $needsGoReview = $false
        $prStage = $plan.Stages.planning_review
        if (-not $AllowGoReviewQuery -and $null -ne $prStage -and $prStage.Action -eq 'skip' -and $prStage.Reason -eq 'no-eligible-team') { $needsGoReview = $true }
        $qaStageCheck = $plan.Stages.qa
        if ($null -ne $qaStageCheck -and $qaStageCheck.Action -eq 'skip' -and $qaStageCheck.Reason -eq 'no-eligible-team' -and $plan.Stages.integration.Action -ne 'wait') { $needsGoReview = $true }
        if ($needsGoReview) {
            $routeNameForGo = 'independent-planned'
            if ($RuntimeRoleBinding -and $RuntimeRoleBinding.PSObject.Properties['implementationRoute'] -and -not [string]::IsNullOrWhiteSpace([string]$RuntimeRoleBinding.implementationRoute)) {
                $routeNameForGo = [string]$RuntimeRoleBinding.implementationRoute
            } elseif ($ProfileConfig -and $ProfileConfig.PSObject.Properties['roles'] -and $ProfileConfig.roles.PSObject.Properties['impl'] -and -not [string]::IsNullOrWhiteSpace([string]$ProfileConfig.roles.impl)) {
                $routeNameForGo = [string]$ProfileConfig.roles.impl
            }
            $routeModelsForGo = @()
            if ($ProfileConfig -and $ProfileConfig.PSObject.Properties['routes'] -and $ProfileConfig.routes.PSObject.Properties[$routeNameForGo]) {
                $routeModelsForGo = @($ProfileConfig.routes.$routeNameForGo)
            }
            $goPolicy = $null
            if ($ProfileConfig -and $ProfileConfig.PSObject.Properties['goReviewPolicy']) { $goPolicy = $ProfileConfig.goReviewPolicy }
            $goReview = Get-GoReviewDecision -Policy $goPolicy -ProfileConfig $ProfileConfig -TeamStates $states -RuntimeImplEntry (Get-ChainRuntimeImplEntry) -RouteModels $routeModelsForGo -ClaudeProxied:([bool]$plan.ClaudeProxied) -CachePath $GoQuotaCachePath -Now $Now -AllowQuery:$AllowGoReviewQuery -Invoker $GoQuotaInvoker -AuthPath $GoQuotaAuthPath
            if ($null -ne $goReview -and $goReview.Eligible -eq $true) {
                $plan = Resolve-QuotaTeamPlan -TeamStates $states -DefaultImplTeam $DefaultImplTeam -CompletedStages $completed -FixedAssignees $fixed -ImplContributingTeams $implContributingTeams -PreferredTeams $preferredTeams -GoReview $goReview
            }
        }
    } catch {
        if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "Go 리뷰 대체 판정 실패(생략 유지): $($_.Exception.Message)" WARN }
        $goReview = $null
    }
    # 같은 팀이 맡으면 팀 기본 프로필 대신 원래 지정·유도된 프로필을 그대로 쓴다.
    $plan | Add-Member -NotePropertyName PreferredProfiles -NotePropertyValue @{ qa = $QaProfileName; integration = $IntegrationProfileName } -Force
    return [pscustomobject]@{
        Plan = $plan
        States = $states
        Details = $details
        Completed = $completed
        Fixed = $fixed
        DefaultImplTeam = $DefaultImplTeam
        ImplTeam = $implTeam
        ProviderHealthPath = $ProviderHealthPath
        GoReview = $goReview
    }
}

function Get-TeamSwitchReasonText {
    param([object]$Details, [string]$Team)
    if ($null -ne $Details -and $Details.ContainsKey($Team)) {
        $r = ([string]$Details[$Team].Reason).ToLowerInvariant()
        if ($r -like '*five-hour*' -or $r -like '*fivehour*') { return "five-hour: $r" }
        if ($r -like '*weekly*') { return "weekly: $r" }
        if ($r -eq 'over-cap' -or $r -eq 'hard-cap') { return "weekly: $r" }
        if (-not [string]::IsNullOrWhiteSpace($r)) { return "quota: $r" }
    }
    return 'quota-exhausted'
}

function Set-StageTeamPlanConfig {
    param(
        [string]$Stage,
        [object]$TeamPlan,
        [hashtable]$StageConfig,
        [object]$ProfileConfig,
        [object]$PipelineRouting,
        [string]$RepoRoot,
        [object]$StateDetails = $null,
        [switch]$ForceFreeModel
    )
    $result = [ordered]@{ Applied = $false; Reassignment = $null; Blocked = $false; Reason = $null }
    if ($Stage -notin @('impl', 'qa', 'integration')) { return [pscustomobject]$result }
    if ($null -eq $TeamPlan -or $null -eq $TeamPlan.Stages) { return [pscustomobject]$result }
    $stagePlan = $TeamPlan.Stages.$Stage
    if ($null -eq $stagePlan) { return [pscustomobject]$result }
    if ($stagePlan.Action -in @('stop', 'wait')) {
        $result.Blocked = $true
        $result.Reason = "$($Stage) team plan action=$($stagePlan.Action) reason=$($stagePlan.Reason)"
        return [pscustomobject]$result
    }
    if ([string]::IsNullOrWhiteSpace([string]$stagePlan.Team)) { return [pscustomobject]$result }
    $team = [string]$stagePlan.Team
    $currentConfig = $StageConfig[$Stage]
    $previousTeam = $null
    if ($currentConfig.ContainsKey('Team') -and -not [string]::IsNullOrWhiteSpace([string]$currentConfig.Team)) { $previousTeam = [string]$currentConfig.Team }

    if ($Stage -eq 'impl') {
        # 사람이 완료한 구현처럼 팀을 알 수 없으면 현재 라우트를 유지한다.
        if ($team -notin @('opencode', 'opencode-free', 'gemini', 'codex')) { return [pscustomobject]$result }
        $routeName = Resolve-TeamPlanImplementationRoute -Team $team -Config $ProfileConfig
        if ($team -eq 'opencode' -and $ProfileConfig.roles -and $ProfileConfig.roles.PSObject.Properties['impl']) {
            $configuredRoute = [string]$ProfileConfig.roles.impl
            if ($configuredRoute -in @('independent-planned', 'claude-planned')) { $routeName = $configuredRoute }
        }
        if ($team -eq 'opencode' -and $null -ne $PipelineRouting -and $PipelineRouting.PSObject.Properties['ImplementationRoute'] -and (Get-TeamIdFromRouteName ([string]$PipelineRouting.ImplementationRoute)) -eq 'opencode') {
            $routeName = [string]$PipelineRouting.ImplementationRoute
        }
        if (($ForceFreeModel -or ($ProfileConfig.PSObject.Properties['preferCost'] -and [string]$ProfileConfig.preferCost -eq 'free')) -and $ProfileConfig.routes -and $ProfileConfig.routes.PSObject.Properties['free-implementation']) {
            $routeName = 'free-implementation'
            $team = 'opencode-free'
        }
        if ($null -eq $ProfileConfig.routes -or $null -eq $ProfileConfig.routes.$routeName) {
            $result.Blocked = $true
            $result.Reason = "Unknown implementation route for team ${team}: $routeName"
            return [pscustomobject]$result
        }
        $routeModels = @($ProfileConfig.routes.$routeName)
        if ($TeamPlan.ClaudeProxied) {
            $filtered = @()
            foreach ($m in $routeModels) {
                $fam = ''
                if ($ProfileConfig.modelCatalog -and $ProfileConfig.modelCatalog.$m) { $fam = [string]$ProfileConfig.modelCatalog.$m.family }
                if ($fam -eq 'glm') { continue }
                $filtered += $m
            }
            if ($filtered.Count -gt 0) { $routeModels = @($filtered) }
        }
        if ($routeModels.Count -eq 0) {
            $result.Blocked = $true
            $result.Reason = "Empty implementation route for team ${team}: $routeName"
            return [pscustomobject]$result
        }
        $adapterMap = @{}
        $modelMap = @{}
        foreach ($slot in $routeModels) {
            $meta = $null
            if ($ProfileConfig.modelCatalog) { $meta = $ProfileConfig.modelCatalog.$slot }
            $slotAdapter = 'opencode'
            if ($meta -and $meta.PSObject.Properties['adapter'] -and $meta.adapter) { $slotAdapter = [string]$meta.adapter }
            $adapterMap[$slot] = $slotAdapter
            if ($meta -and $meta.PSObject.Properties['invokeModel'] -and $meta.invokeModel) { $modelMap[$slot] = [string]$meta.invokeModel }
        }
        $firstSlot = [string]$routeModels[0]
        if ($currentConfig.ContainsKey('ModelChain')) { $currentConfig.Remove('ModelChain') }
        if ($currentConfig.ContainsKey('ProfileChain')) { $currentConfig.Remove('ProfileChain') }
        if ($currentConfig.ContainsKey('AdapterChain')) { $currentConfig.Remove('AdapterChain') }
        $currentConfig.ModelFallback = @($routeModels)
        $currentConfig.AdapterMap = $adapterMap
        $currentConfig.ModelMap = $modelMap
        $currentConfig.Adapter = if ($adapterMap.ContainsKey($firstSlot)) { [string]$adapterMap[$firstSlot] } else { 'opencode' }
        $currentConfig.Model = $firstSlot
        $currentConfig.Team = $team
        if ($currentConfig.Adapter -eq 'antigravity' -and -not $currentConfig.ContainsKey('ProjectId')) {
            $currentConfig.ProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepoRoot
        }
        if ($null -ne $PipelineRouting -and $PipelineRouting.PSObject.Properties['ImplementationRoute']) {
            $PipelineRouting.ImplementationRoute = $routeName
            $PipelineRouting.ImplementationAdapter = [string]$currentConfig.Adapter
            $PipelineRouting.ImplementationModels = @($routeModels)
        }
    } else {
        $role = if ($Stage -eq 'qa') { 'qa' } else { 'integration' }
        $isGoReview = ($Stage -eq 'qa' -and $stagePlan.Reason -eq 'go-review-substitute')
        $goReviewProfileName = $null
        $goReviewModel = $null
        if ($isGoReview) {
            # CFG142 P2/P4/R2: Go 대체 QA는 review 표시 모델의 전용 프로필을 쓰고, 제외 계열은
            # 라우트 전체가 아니라 실제 기여 계열(R1)에서 계산한다.
            $reviewModels = @()
            if ($stagePlan.PSObject.Properties['ReviewModels'] -and $null -ne $stagePlan.ReviewModels -and @($stagePlan.ReviewModels).Count -gt 0) {
                $reviewModels = @($stagePlan.ReviewModels | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            } elseif ($stagePlan.PSObject.Properties['ReviewModel'] -and -not [string]::IsNullOrWhiteSpace([string]$stagePlan.ReviewModel)) {
                $reviewModels = @([string]$stagePlan.ReviewModel)
            }
            $reviewProfiles = @(Get-GoReviewReviewProfileNames -ProfileConfig $ProfileConfig -ReviewModels $reviewModels)
            if ($reviewProfiles.Count -eq 0) {
                $result.Blocked = $true
                $result.Reason = "No Go review profile for models: $($reviewModels -join ', ')"
                return [pscustomobject]$result
            }
            $goReviewProfileName = [string]$reviewProfiles[0]
            $goReviewModel = [string]$reviewModels[0]
            $implFamilies = @()
            $famInfoForGo = Get-GoReviewContributingFamilies -ProfileConfig $ProfileConfig -RuntimeImplEntry (Get-ChainRuntimeImplEntry)
            if ($famInfoForGo.Known -eq $true) { $implFamilies = @($famInfoForGo.Families) }
            $chainNames = @()
            foreach ($rp in $reviewProfiles) {
                foreach ($cn in @(Resolve-ProfileChain -ProfileName $rp -Config $ProfileConfig)) {
                    if ($chainNames -notcontains $cn) { $chainNames += $cn }
                }
            }
            $profileName = $goReviewProfileName
        } else {
            $profileName = Resolve-TeamPlanProfileName -Team $team -Role $role
            if ($TeamPlan.PSObject.Properties['PreferredProfiles'] -and (Get-TeamPlanProfileTeam ([string]$TeamPlan.PreferredProfiles[$role])) -eq $team) {
                $profileName = [string]$TeamPlan.PreferredProfiles[$role]
            }
            if ([string]::IsNullOrWhiteSpace($profileName) -or $null -eq $ProfileConfig.profiles.$profileName) {
                $result.Blocked = $true
                $result.Reason = "No profile for team ${team} role ${role}"
                return [pscustomobject]$result
            }
            $implFamilies = @()
            if ($StageConfig.ContainsKey('impl')) {
                foreach ($slot in @($StageConfig['impl'].ModelFallback)) {
                    if ($ProfileConfig.modelCatalog -and $ProfileConfig.modelCatalog.$slot) {
                        $fam = [string]$ProfileConfig.modelCatalog.$slot.family
                        if (-not [string]::IsNullOrWhiteSpace($fam) -and $fam -ne 'unknown' -and $implFamilies -notcontains $fam) { $implFamilies += $fam }
                    }
                }
            }
            $chainNames = Resolve-ProfileChain -ProfileName $profileName -Config $ProfileConfig
        }
        $slots = Resolve-StageProfileSlots -ProfileNames $chainNames -Config $ProfileConfig -ImplementerFamilies $implFamilies -Stage $Stage
        if ($slots.Count -eq 0) {
            $result.Blocked = $true
            $result.Reason = "No eligible $Stage slots for team $team (profile $profileName)"
            return [pscustomobject]$result
        }
        $currentConfig.ModelChain = @($slots | ForEach-Object { $_.Model })
        $currentConfig.AdapterChain = @($slots | ForEach-Object { $_.Adapter })
        $currentConfig.ProfileChain = @($slots | ForEach-Object { $_.Name })
        $currentConfig.Adapter = [string]$slots[0].Adapter
        $currentConfig.Model = [string]$slots[0].Model
        $currentConfig.Team = $team
        if ($isGoReview -and $goReviewModel) { $currentConfig.GoReviewModel = $goReviewModel }
        if ($currentConfig.Adapter -eq 'antigravity' -and -not $currentConfig.ContainsKey('ProjectId')) {
            $currentConfig.ProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepoRoot
        }
        if ($Stage -eq 'qa' -and $null -ne $PipelineRouting -and $PipelineRouting.PSObject.Properties['QaProfile']) {
            $resolvedProfile = Resolve-RoleProfile -Role qa -Config $ProfileConfig -ExplicitProfile $profileName
            $PipelineRouting.QaProfile = $resolvedProfile
        }
        if ($Stage -eq 'integration' -and $null -ne $PipelineRouting -and $PipelineRouting.PSObject.Properties['IntegrationProfile']) {
            $resolvedProfile = Resolve-RoleProfile -Role integration -Config $ProfileConfig -ExplicitProfile $profileName
            $PipelineRouting.IntegrationProfile = $resolvedProfile
        }
        if ($isGoReview) {
            $result.Applied = $true
            $result | Add-Member -NotePropertyName GoReviewModel -NotePropertyValue $goReviewModel -Force
            if ($previousTeam -ne 'opencode') {
                $result.Reassignment = [ordered]@{ stage = 'qa'; from = $previousTeam; to = 'opencode'; reason = 'go-review-substitute'; reviewModel = $goReviewModel }
            }
            return [pscustomobject]$result
        }
    }
    $result.Applied = $true
    if (-not [string]::IsNullOrWhiteSpace($previousTeam) -and $previousTeam -ne $team) {
        $reasonText = Get-TeamSwitchReasonText -Details $StateDetails -Team $previousTeam
        $result.Reassignment = [ordered]@{ stage = $Stage; from = $previousTeam; to = $team; reason = $reasonText }
    }
    return [pscustomobject]$result
}

function Write-FinalPendingArtifact {
    param([string]$TaskId, [string]$LogDir, [object]$Extra = $null)
    $path = "$LogDir/$TaskId-final-pending.json"
    $abs = Resolve-RepoPath $path
    $parent = Split-Path -Parent $abs
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        stage = 'integration'
        state = 'final_pending'
        recordedAt = [datetime]::UtcNow.ToString('o')
    }
    if ($null -ne $Extra) {
        foreach ($p in @($Extra.PSObject.Properties)) { $value[$p.Name] = $p.Value }
    }
    Write-AtomicJson -Path $abs -Value $value -Depth 6
    return $abs
}

function Get-FinalPendingEntries {
    param([string]$LogDir)
    $entries = @()
    $abs = Resolve-RepoPath $LogDir
    if (-not (Test-Path -LiteralPath $abs)) { return $entries }
    foreach ($file in @(Get-ChildItem -LiteralPath $abs -Filter '*-final-pending.json' -File -ErrorAction SilentlyContinue)) {
        $name = $file.Name
        $idx = $name.LastIndexOf('-final-pending.json')
        if ($idx -le 0) { continue }
        $taskId = $name.Substring(0, $idx)
        $entries += [pscustomobject]@{ TaskId = $taskId; Path = $file.FullName }
    }
    return $entries
}

function Test-TaskPacketArchived {
    param([string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($TaskId)) { return $false }
    $packetsDir = Resolve-RepoPath '.agents/briefs/packets'
    $active = @()
    if (Test-Path -LiteralPath $packetsDir) {
        $active = @(Get-ChildItem -LiteralPath $packetsDir -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue)
    }
    if ($active.Count -gt 0) { return $false }
    $archiveDir = Resolve-RepoPath '.agents/briefs/archive'
    if (Test-Path -LiteralPath $archiveDir) {
        $archived = @(Get-ChildItem -LiteralPath $archiveDir -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue)
        if ($archived.Count -gt 0) { return $true }
    }
    return $false
}

function Clear-FinalPendingMarkersForResolvedPackets {
    param([string]$LogDir)
    $cleared = @()
    foreach ($entry in @(Get-FinalPendingEntries -LogDir $LogDir)) {
        if (Test-TaskPacketArchived -TaskId $entry.TaskId) {
            try {
                Remove-Item -LiteralPath $entry.Path -Force -ErrorAction Stop
                $cleared += $entry.TaskId
            } catch { }
        }
    }
    return $cleared
}

function Assert-FinalPendingDoesNotBlockTask {
    param([string]$TaskId, [string]$LogDir, [string]$CurrentStage = $null)
    # Returns blocking entry or $null. Same task is never blocked (resume allowed).
    $normCurrent = if (Get-Command Get-NormalizedTaskId -ErrorAction SilentlyContinue) { Get-NormalizedTaskId -TaskId $TaskId } else { ($TaskId -replace '[-_\s]', '').ToUpperInvariant() }
    foreach ($entry in @(Get-FinalPendingEntries -LogDir $LogDir)) {
        $entryTask = if (Get-Command Get-NormalizedTaskId -ErrorAction SilentlyContinue) { Get-NormalizedTaskId -TaskId $entry.TaskId } else { ($entry.TaskId -replace '[-_\s]', '').ToUpperInvariant() }
        if ($entryTask -eq $normCurrent) { continue }
        return $entry
    }
    return $null
}

function Set-PacketQaQuotaSkipEvidence {
    param([string]$PacketPath, [string]$TaskId, [string]$LogDir, [object]$TeamStates, [object[]]$ImplTeams = @())
    if (-not [string]::IsNullOrWhiteSpace($PacketPath) -and (Test-Path -LiteralPath $PacketPath)) {
        $null = Set-PacketCheckboxes -PacketPath $PacketPath -Indexes @(4) -Annotation 'QA 생략 — 쿼터 소진'
    }
    $skipPath = "$LogDir/$TaskId-qa-skip.json"
    $abs = Resolve-RepoPath $skipPath
    $parent = Split-Path -Parent $abs
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $stateOut = [ordered]@{}
    if ($null -ne $TeamStates) {
        if ($TeamStates -is [System.Collections.IDictionary]) {
            foreach ($k in $TeamStates.Keys) { $stateOut[[string]$k] = [string]$TeamStates[$k] }
        }
    }
    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        stage = 'qa'
        verdict = 'skipped_quota'
        reason = 'QA 생략 — 쿼터 소진'
        recordedAt = [datetime]::UtcNow.ToString('o')
        teamStates = $stateOut
        implTeams = @($ImplTeams)
    }
    Write-AtomicJson -Path $abs -Value $value -Depth 6
    # QA 생략이 확정되면 이전 Go 같은 팀 QA 근거는 무효다.
    $staleSameTeam = Resolve-RepoPath "$LogDir/$TaskId-qa-same-team.json"
    if (Test-Path -LiteralPath $staleSameTeam) { Remove-Item -LiteralPath $staleSameTeam -Force -ErrorAction SilentlyContinue }
    Clear-QaQuotaSkipFailureMarker -TaskId $TaskId -LogDir $LogDir
    return $abs
}

# 구현이나 QA를 실제로 실행하면 이전 생략 근거(파일·패킷 표식)는 무효다. 남겨 두면 ⑤가 새 QA verdict를 무시하거나 막힌다.
# 구현을 다시 하면 ④ 체크도 푼다(경량 게이트 패킷의 선언된 생략은 유지).
function Clear-StaleQaQuotaSkipEvidence {
    param([string]$PacketPath, [string]$TaskId, [string]$LogDir, [switch]$ResetQaCheck)
    $skipAbs = Resolve-RepoPath "$LogDir/$TaskId-qa-skip.json"
    if (Test-Path -LiteralPath $skipAbs) {
        Remove-Item -LiteralPath $skipAbs -Force
        Write-Log "이전 QA 생략 근거 삭제: $TaskId-qa-skip.json" INFO
    }
    $sameTeamAbs = Resolve-RepoPath "$LogDir/$TaskId-qa-same-team.json"
    if (Test-Path -LiteralPath $sameTeamAbs) {
        Remove-Item -LiteralPath $sameTeamAbs -Force
        Write-Log "이전 같은 팀 QA 근거 삭제: $TaskId-qa-same-team.json" INFO
    }
    if ([string]::IsNullOrWhiteSpace($PacketPath) -or -not (Test-Path -LiteralPath $PacketPath)) { return }
    $text = [System.IO.File]::ReadAllText($PacketPath, [System.Text.Encoding]::UTF8)
    $clean = [regex]::Replace($text, '(?m)^(\s*-\s*\[[ xX]\][^\r\n]*④[^\r\n]*?)[ \t]*QA\s*생략\s*—\s*쿼터\s*소진', '$1')
    if ($ResetQaCheck -and (Get-PacketGateTier -PacketPath $PacketPath) -ne 'light') {
        $section = [regex]::Match($clean, '(?ms)^##\s+Pipeline Status\s*$.*?(?=^##\s|\z)')
        if ($section.Success) {
            $reset = [regex]::Replace($section.Value, '(?m)^(\s*-\s*)\[[xX]\](?=\s*④)', '$1[ ]')
            $clean = $clean.Substring(0, $section.Index) + $reset + $clean.Substring($section.Index + $section.Length)
        }
    }
    if ($clean -ne $text) { [System.IO.File]::WriteAllText($PacketPath, $clean, (New-Object System.Text.UTF8Encoding($false))) }
}

function Test-PipelineRoleContention {
    param(
        [string]$ImplPrincipal,
        [string]$QaPrincipal,
        [string]$IntegrationPrincipal,
        # CFG142 P4: Go 대체 QA이고 구현·QA 모델 계열이 다를 때만 같은 principal을 허용한다.
        [switch]$GoReviewSubstitute,
        [string[]]$ImplModelFamilies = @(),
        [string[]]$QaModelFamilies = @()
    )
    $stages = [ordered]@{
        impl = $ImplPrincipal
        qa = $QaPrincipal
        integration = $IntegrationPrincipal
    }
    $seen = @{}
    $contentions = @()
    foreach ($stageName in $stages.Keys) {
        $p = $stages[$stageName]
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if ($seen.ContainsKey($p)) {
            $otherStage = $seen[$p]
            $allowImplQa = $false
            if ($GoReviewSubstitute -and $otherStage -eq 'impl' -and $stageName -eq 'qa') {
                $implFams = @($ImplModelFamilies | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_ -and $_ -ne 'unknown' } | Select-Object -Unique)
                $qaFams = @($QaModelFamilies | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_ -and $_ -ne 'unknown' } | Select-Object -Unique)
                if ($implFams.Count -gt 0 -and $qaFams.Count -gt 0) {
                    $overlap = @($implFams | Where-Object { $qaFams -contains $_ })
                    if ($overlap.Count -eq 0) { $allowImplQa = $true }
                }
            }
            if ($allowImplQa) { continue }
            $contentions += "$otherStage & $stageName share principal '$p'"
        } else {
            $seen[$p] = $stageName
        }
    }
    if ($contentions.Count -gt 0) {
        return [pscustomobject]@{ Contention = $true; Details = ($contentions -join '; ') }
    }
    return [pscustomobject]@{ Contention = $false; Details = $null }
}

function Show-StageDryRun {
    param([string]$Stage, [hashtable]$Config, [string]$LogRel, [string]$PromptOverride, [string]$Model, [bool]$BypassToolPermissions)

    $toolCmd = Build-ToolCommand -Config $Config -Stage $Stage -PromptOverride $PromptOverride -Model $Model -BypassToolPermissions:$BypassToolPermissions
    Write-Log "작업 $TaskId [$Stage] 디스패치" INFO
    Write-Log "명령: $toolCmd" INFO
    Write-Log "로그: $LogRel" INFO
    $shPath = New-DispatchScript -ToolCmd $toolCmd -LogFile $LogRel -Suffix "dryrun-$TaskId-$Stage"
    try {
        Write-Log "[DryRun] 실행 생략 — 생성될 bash 스크립트:" WARN
        Write-Host ([System.IO.File]::ReadAllText($shPath, [System.Text.UTF8Encoding]::new($false)))
    } finally {
        Remove-Item $shPath -ErrorAction SilentlyContinue
    }
    return @{ Success = $true; FailureReason = $null; QaDispatchedAt = $null }
}

# CFG-BL-116: 디스패처 프로세스 트리가 통째로 강제 종료되면 종료 상태를 쓸 주체가 없어 stage-state가
# 'running'/'starting'에 방치된다. 다음 디스패치가 시작될 때 이전 상태의 소유 PID가 죽어 있으면
# 'failed(unexpected-exit)'로 확정 기록해 감사 흔적을 남긴다(PID 재사용은 드물어 감수).
function Resolve-OrphanedStageState {
    $statePath = Resolve-RepoPath "$LogDir/$TaskId-stage-state.json"
    if (-not (Test-Path -LiteralPath $statePath)) { return }
    try {
        $prev = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$prev.state -notmatch '^(starting|running)$') { return }
        $ownerPid = 0
        if (-not [int]::TryParse([string]$prev.pid, [ref]$ownerPid) -or $ownerPid -eq $PID) { return }
        if (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue) { return }
        $cycleId = 0
        [void][int]::TryParse([string]$prev.cycle, [ref]$cycleId)
        $note = if ([string]$prev.stage -eq 'integration') { ' — integration이면 검증·아카이브는 끝나고 커밋/push만 미완일 수 있으니 git status 확인' } else { '' }
        $reason = "unexpected-exit: 소유 PID $ownerPid 소멸, 마지막 heartbeat $($prev.heartbeatAt)$note"
        Write-StageState -Stage ([string]$prev.stage) -Cycle $cycleId -State 'failed' -ProcessId $PID -EvidencePaths @($prev.evidencePaths) -Reason $reason -Model ([string]$prev.model)
        Write-Log "⚠️ 이전 [$($prev.stage)] 단계가 $($prev.state)에서 방치됨 — $reason" WARN
    } catch {
        Write-Log "⚠️ 방치된 stage-state 확인 실패(무시): $($_.Exception.Message)" WARN
    }
}

function Initialize-StageDispatch {
    param([string]$Stage, [hashtable]$Config, [string]$LogRel)

    $logDirAbs = Resolve-RepoPath $LogDir
    if (-not (Test-Path $logDirAbs)) { New-Item -ItemType Directory -Path $logDirAbs -Force | Out-Null }
    Resolve-OrphanedStageState
    Initialize-WatcherLog -Stage $Stage
    $cycle = New-DispatchCycle -Stage $Stage
    Write-StageState -Stage $Stage -Cycle $cycle.Id -State 'starting' -ProcessId $PID -EvidencePaths @($LogRel) -Reason 'dispatcher accepted stage' -Model $null
    Write-Log "디스패치 사이클: $($cycle.Token) (id $($cycle.Id))" INFO
    return $cycle
}

function Clear-QaArtifacts {
    param([string]$Stage, [hashtable]$Config)

    if ($Stage -ne 'qa') { return $null }
    foreach ($rel in @($Config.VerdictFile, $Config.ReportFile)) {
        $abs = Resolve-RepoPath $rel
        if (Test-Path $abs) {
            Remove-Item $abs -Force
            Write-Log "이전 실행 산출물 삭제: $rel" INFO
        }
    }
    return (Get-Date)
}

# CFG131(R7): Integration 착수 전 이전 verdict를 지운다 — 옛 pass가 이번 attempt의 성공 근거로
# 재사용되거나, hang 폴백 보고서(New-StageReportFallback)가 시작 이전 verdict를 읽지 않도록 한다.
# 판정 함수의 stale 검사는 단위 테스트로 유지한다.
function Clear-IntegrationVerdict {
    param([hashtable]$Config)
    if ($null -eq $Config -or -not $Config.ContainsKey('VerdictFile')) { return }
    $rel = [string]$Config.VerdictFile
    if ([string]::IsNullOrWhiteSpace($rel)) { return }
    $abs = Resolve-RepoPath $rel
    if (Test-Path -LiteralPath $abs) {
        Remove-Item -LiteralPath $abs -Force
        Write-Log "이전 실행 산출물 삭제: $rel" INFO
    }
}

# CFG138(R4): ⑤ Integration 커밋 범위 목록 파일의 경로 — $LogDir 기준이고 .gitignore 대상이다.
function Get-IntegrationCommitScopeListPath {
    param([string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($TaskId)) { return $null }
    return "$LogDir/$TaskId-integration-commit-scope.md"
}

# CFG138(R4): ⑤ 착수 때 같은 작업의 이전 목록 파일을 지운다. 삭제 실패는 단계를 막지 않는다.
function Clear-IntegrationCommitScopeList {
    param([string]$TaskId)
    $rel = Get-IntegrationCommitScopeListPath -TaskId $TaskId
    if ([string]::IsNullOrWhiteSpace($rel)) { return $null }
    $abs = Resolve-RepoPath $rel
    if (Test-Path -LiteralPath $abs -PathType Leaf) {
        try {
            Remove-Item -LiteralPath $abs -Force -ErrorAction Stop
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "이전 Integration 커밋 범위 목록 삭제: $rel" INFO }
        } catch {
            if (Get-Command Write-Log -ErrorAction SilentlyContinue) { Write-Log "⚠️ 이전 Integration 커밋 범위 목록 삭제 실패(무시하고 진행): $rel — $($_.Exception.Message)" WARN }
        }
    }
    return $rel
}

# CFG138(P3/R5): 레거시 폴백(이전 계약 모듈)에서도 목록 상한을 적용한다 — 목록 파일은 쓰지 않고
# 앞 10건(1,024바이트 경로 단위) 축약과 기록 실패 확인 문구만 붙인다.
function Format-LegacyIntegrationCommitExclusionList {
    param([string[]]$Exclusions, [int]$MaxItems = 10, [int]$MaxBytes = 1024)
    $items = @($Exclusions | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($items.Count -eq 0) { return '없음' }
    $joined = $items -join ', '
    $byteLen = if (Get-Command Get-Utf8ByteLength -ErrorAction SilentlyContinue) { Get-Utf8ByteLength -Text $joined } else { [System.Text.Encoding]::UTF8.GetByteCount($joined) }
    if ($byteLen -le 4096) { return $joined }
    $preview = New-Object System.Collections.Generic.List[string]
    $used = 0
    foreach ($p in $items) {
        if ($preview.Count -ge $MaxItems) { break }
        $sep = if ($preview.Count -gt 0) { ', ' } else { '' }
        $add = [System.Text.Encoding]::UTF8.GetByteCount($sep + $p)
        if ($used + $add -gt $MaxBytes) { break }
        $preview.Add($p)
        $used += $add
    }
    return "$($items.Count)건 — 앞 ${MaxItems}건: $($preview -join ', '). 전체 목록 기록 실패 — 목록에 없는 Scope 밖 변경은 커밋하지 말고 ``git status --porcelain --untracked-files=all``로 확인해 보고"
}

function Invoke-StagePreflightGate {
    param([string]$Stage, [hashtable]$config, $Cycle, [string]$LogRel, $qaDispatchedAt)

    $preflight = Test-AntigravityPreflight -Stage $Stage
    if (-not $preflight.Ready) {
        $reason = "Antigravity preflight 실패: $($preflight.Warnings -join '; ')"
        if (($config.AdapterChain -and $config.AdapterChain.Count -gt 0) -or ($config.AdapterMap -and $config.AdapterMap.Count -gt 1)) {
            Write-Log "⚠️ [$Stage] $reason (AdapterChain 설정됨 — 슬롯별 폴백을 위해 모델 루프 계속 진행)" WARN
        } else {
            Write-Log "❌ [$Stage] $reason" ERROR
            Write-StageState -Stage $Stage -Cycle $Cycle.Id -State 'failed' -ProcessId $PID -EvidencePaths @($LogRel) -Reason $reason -Model $null
            return @{ Abort = $true; Reason = $reason }
        }
    }
    if ($config.Adapter -eq 'antigravity' -and $preflight.Executable) { $config.Executable = $preflight.Executable }
    if ($preflight.Diagnostics.Count -gt 0) { Write-Log "[$Stage] preflight: $($preflight.Diagnostics -join ' | ')" INFO }
    return @{ Abort = $false }
}

function Resolve-SlotAdapter {
    param([hashtable]$config, [string]$Stage, [int]$ModelIndex, [string]$Model, [string]$RepoRoot)

    # impl 체인은 preflight cooldown 필터로 슬롯이 걸러지므로 인덱스 기반 AdapterChain은 필터 후
    # 어긋난다. AdapterMap(모델 식별자 → 어댑터)이 있으면 그쪽을 우선한다.
    if ($config.AdapterMap -and $Model -and $config.AdapterMap.ContainsKey($Model)) {
        $config.Adapter = [string]$config.AdapterMap[$Model]
    } elseif ($config.AdapterChain -and $ModelIndex -lt $config.AdapterChain.Count) {
        $config.Adapter = $config.AdapterChain[$ModelIndex]
    } else {
        return @{ Next = $false; Failure = $null }
    }
    if ($config.Adapter -ne 'antigravity') { return @{ Next = $false; Failure = $null } }
    try {
        $config.ProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepoRoot
        $slotPreflight = Test-AntigravityPreflight -Stage $Stage
        if ($slotPreflight.Executable) { $config.Executable = $slotPreflight.Executable }
        return @{ Next = $false; Failure = $null }
    } catch {
        $slotReason = "슬롯 $($ModelIndex + 1) antigravity 매핑/preflight 실패: $($_.Exception.Message)"
        Write-Log "⚠️ [$Stage] $slotReason — 다음 슬롯 모델로 전환합니다" WARN
        return @{ Next = $true; Failure = "model $($ModelIndex + 1) ($Model): $slotReason" }
    }
}

function Complete-StageApprovalRequired {
    param([string]$Stage, [hashtable]$config, $Cycle, [int]$AttemptNumber, [string]$Model, [string]$AttemptLog, [string]$LogRel, $qaDispatchedAt, $Evidence)

    $target = if ($Evidence) { $Evidence.Target } else { $null }
    $targetLabel = if ($target) { $target } elseif ($Evidence) { "null ($($Evidence.TargetExtractionReason))" } else { 'null (structured terminal evidence missing)' }
    $approvalPath = Write-ApprovalRecord -Stage $Stage -CycleNumber $Cycle.Id -AttemptNumber $AttemptNumber -Model $Model -AttemptLog $AttemptLog -Evidence $Evidence
    Write-Log "❌ [$Stage] Antigravity headless 권한 요청 → 승인 대기 (approval_required)" ERROR
    Write-Log "대상 명령: $targetLabel" WARN
    Write-Log "승인 기록: $approvalPath" INFO
    Write-Log "동작: 대상 확인 후 headless 프로세스 밖에서 승인을 마치고, 명시적으로 새 사이클의 fresh 디스패치를 시작하세요." WARN
    Write-StageState -Stage $Stage -Cycle $Cycle.Id -State 'approval_required' -ProcessId $PID -EvidencePaths @($LogRel) -Reason $targetLabel -Model $Model
    $null = Record-StageAttempt -Stage $Stage -Signature "deterministic:$($config.Adapter):approval_required" -FailureClass 'deterministic'
    return @{ Success = $false; Outcome = 'approval_required'; ApprovalPath = $approvalPath; QaDispatchedAt = $qaDispatchedAt; CycleId = $Cycle.Id }
}

function Resolve-OutcomeReason {
    param([string]$Outcome)

    if ($Outcome -eq 'hang') { return 'hang' }
    elseif ($Outcome -eq 'timeout') { return '하드 상한 초과' }
    elseif ($Outcome -eq 'provider_timeout') { return 'provider print timeout (자동 재개 한도 또는 건강도 미충족)' }
    elseif ($Outcome -eq 'quota') { return '잔액·쿼터 부족' }
    elseif ($Outcome -eq 'billing') { return '잔액·쿼터 부족' }
    elseif ($Outcome -eq 'rate_limited') { return '사전 시간당 호출 상한 도달' }
    elseif ($Outcome -eq 'authentication') { return '로그인 만료 — 다시 로그인 필요' } # CFG141(P5): 인증 실패 사유를 구체화
    elseif ($Outcome -eq 'unavailable') { return '모델·프로바이더 사용 불가' }
    elseif ($Outcome -eq 'noop') { return '무산출 조기 실패' }
    elseif ($Outcome -eq 'argument_too_long') { return '명령 인자 길이 초과' }
    elseif ($Outcome -eq 'pollution') { return '프로토콜 오염 감지' }
    elseif ($Outcome -eq 'pollution_restored') { return '프로토콜 오염 복원 후 재시도' }
    return '알 수 없는 실행 실패'
}

function Ensure-PreviousSlotCleared {
    param([string]$Stage)

    if (-not $script:ActiveChildProcessId) { return $true }
    try {
        $orphanProc = Get-Process -Id $script:ActiveChildProcessId -ErrorAction SilentlyContinue
        if ($orphanProc -and -not $orphanProc.HasExited) {
            Write-Log "⚠️ [$Stage] 이전 슬롯 프로세스(PID $($script:ActiveChildProcessId)) 정리 및 종료 확인" INFO
            Stop-ProcessTree -ProcessId $script:ActiveChildProcessId
            Start-Sleep -Milliseconds 500
            $checkProc = Get-Process -Id $script:ActiveChildProcessId -ErrorAction SilentlyContinue
            if ($checkProc -and -not $checkProc.HasExited) {
                Write-Log "❌ [$Stage] 프로세스 트리(PID $($script:ActiveChildProcessId)) 종료 확인 실패 — 좀비 방지를 위해 전진하지 않고 중단" ERROR
                return $false
            }
        }
    } catch { }
    $script:ActiveChildProcessId = $null
    return $true
}

function Complete-StageFailure {
    param([string]$Stage, $Cycle, [string]$Outcome, $AttemptFailures, $Before, [string]$Model, [string]$LogRel, $qaDispatchedAt, [object]$ImplModelFallback = $null)

    $attemptSummary = if ($AttemptFailures.Count -gt 0) { " (시도별 사유: $($AttemptFailures -join '; '))" } else { '' }
    $failureOutcomes = @{
        hang = @{ Reason = 'hang'; KilledContext = '강제 종료'; ShowLogTail = $false }
        timeout = @{ Reason = '하드 상한 초과'; KilledContext = '하드 상한 초과로 강제 종료'; ShowLogTail = $false }
        provider_timeout = @{ Reason = 'provider print timeout'; KilledContext = $null; ShowLogTail = $true }
        quota = @{ Reason = '잔액·쿼터 부족'; KilledContext = $null; ShowLogTail = $true }
        billing = @{ Reason = '잔액·쿼터 부족'; KilledContext = $null; ShowLogTail = $true }
        # CFG141(P3/P5): 로그인 만료는 같은 계정의 다른 모델·다른 팀으로 넘기지 않고 즉시 중단한다.
        authentication = @{ Reason = '로그인 만료 — 다시 로그인 필요'; KilledContext = $null; ShowLogTail = $true; NoFallback = $true; Guidance = '`codex login`으로 다시 로그인한 뒤 같은 명령으로 재디스패치하세요. `codex login status`는 폐기된 토큰도 정상으로 표시하므로 확인 근거가 되지 않습니다.' }
        unavailable = @{ Reason = '모델·프로바이더 사용 불가'; KilledContext = $null; ShowLogTail = $false }
        noop = @{ Reason = '무산출 조기 실패'; KilledContext = $null; ShowLogTail = $false }
        # CFG138(R1): 인자 길이 초과는 프롬프트가 원인이라 모델 폴백 없이 즉시 중단한다.
        argument_too_long = @{ Reason = '명령 인자 길이 초과'; KilledContext = $null; ShowLogTail = $true; NoFallback = $true }
        pollution = @{ Reason = 'impl 폴루션 감지'; KilledContext = $null; ShowLogTail = $true }
    }
    if (-not $failureOutcomes.ContainsKey($Outcome)) { return $null }
    $failure = $failureOutcomes[$Outcome]
    $chainSuffix = if ($failure.ContainsKey('NoFallback') -and $failure.NoFallback) { '폴백 없이 중단' } else { '모델 체인 전부 소진, 중단' }
    $failureMessage = "$($failure.Reason) — $chainSuffix"
    if ($Outcome -in @('quota', 'billing')) { $failureMessage += '. 프로바이더 결제 상태를 확인하세요.' }
    if ($failure.ContainsKey('Guidance')) { $failureMessage += ". $($failure.Guidance)" }
    Write-Log "❌ [$Stage] $failureMessage$attemptSummary" ERROR
    $failureSuffix = if ($failure.ContainsKey('NoFallback') -and $failure.NoFallback) { '폴백 없이 중단' } else { '모델 체인 전부 소진' }
    $failureReason = "$($failure.Reason) — $failureSuffix$attemptSummary"
    if ($failure.ContainsKey('Guidance')) { $failureReason += " $($failure.Guidance)" }
    if ($failure.KilledContext) {
        Write-KilledLeftover -Before $Before -Stage $Stage -Context $failure.KilledContext
    }
    if ($failure.ShowLogTail) {
        $logAbs = Resolve-RepoPath $LogRel
        if (Test-Path $logAbs) { Get-Content $logAbs -Tail 15 -Encoding UTF8 | ForEach-Object { Write-Host "    $_" } }
    }
    Write-StageState -Stage $Stage -Cycle $Cycle.Id -State 'failed' -ProcessId $PID -EvidencePaths @($LogRel) -Reason $failureReason -Model $Model
    Record-ChainRuntime -Stage $Stage -Model $Model -Status 'failed' -Reason $failureReason -Adapter $config.Adapter -Team ([string]$config.Team) -ImplModelFallback $ImplModelFallback
    # CFG141(R1): 호출부(Invoke-StageWithLock)가 원래 outcome을 보고 후처리를 건너뛸 수 있게 담는다.
    return @{ Success = $false; FailureReason = $failureReason; QaDispatchedAt = $qaDispatchedAt; Outcome = $Outcome }
}

function Complete-StageExitFailure {
    param([string]$Stage, $Cycle, $Exit, [string]$LogRel, [string]$Model, $qaDispatchedAt, [object]$ImplModelFallback = $null)

    $exitLabel = if ($null -eq $Exit) { '<unknown>' } else { $Exit }
    Write-Log "프로세스 종료 (Exit Code: $exitLabel)" INFO
    if ($null -eq $Exit) {
        Write-Log "⚠️ [$Stage] 종료 코드를 읽지 못함 — 검증 게이트 결과로 판정" WARN
        return $null
    }
    if ($Exit -eq 0) { return $null }
    Write-Log "⚠️ [$Stage] 실패 (Exit $Exit) — 로그 끝부분:" WARN
    $failureReason = "종료 코드 $Exit"
    $logAbs = Resolve-RepoPath $LogRel
    if (Test-Path $logAbs) { Get-Content $logAbs -Tail 15 | ForEach-Object { Write-Host "    $_" } }
    Write-StageState -Stage $Stage -Cycle $Cycle.Id -State 'failed' -ProcessId $PID -EvidencePaths @($LogRel) -Reason $failureReason -Model $Model
    Record-ChainRuntime -Stage $Stage -Model $Model -Status 'failed' -Reason $failureReason -Adapter $config.Adapter -Team ([string]$config.Team) -ImplModelFallback $ImplModelFallback
    return @{ Success = $false; FailureReason = $failureReason; QaDispatchedAt = $qaDispatchedAt }
}

function Warn-UnchangedTree {
    param([string]$Stage, $Before)

    $after = Get-TreeState
    if ($null -eq $Before -or $null -eq $after) { return }
    if (-not $Before.FingerprintOk -or -not $after.FingerprintOk) {
        Write-Log "[$Stage] 작업트리 변경 여부 판정 불가 (지문 계산 실패) — 무변경 경고를 생략합니다" WARN
    } elseif ($Before.Head -eq $after.Head -and $Before.Dirty -eq $after.Dirty -and
              $Before.Fingerprint -eq $after.Fingerprint) {
        Write-Log "⚠️ [$Stage] 작업트리 변경 없음 (HEAD·미커밋 파일 모두 동일) — 이 단계가 실제로 무엇을 했는지 다음 리뷰 단계에서 확인할 것" WARN
    }
}

function Resolve-QaAttemptCompletion {
    # CFG090: 모델 폴백·hang 재시도에 앞서 "이미 완결된 QA attempt"인지 판정한다. Done When 2
    # (hang 오탐)와 Done When 3 (비정상 종료 후 유효 verdict)이 이 지점을 공유한다. 판정만 하며
    # 파일을 쓰거나 봉인하지 않는다.
    param([string]$Stage, [string]$Outcome, [hashtable]$Attempt, [string]$AttemptLog)
    if ($Stage -ne 'qa') { return @{ Accept = $false; Reason = 'not the qa stage' } }

    # Done When 2: watcher가 이미 완결을 확인하고 프로세스 트리를 정리한 경우(hang 오탐).
    # 이 경로는 verdict 값이 pass가 아니어도(blocked 등) 완결로 넘겨 기존 verdict 게이트가 판정하게 한다.
    if ($Attempt.ContainsKey('CompletedAfterArtifacts') -and $Attempt.CompletedAfterArtifacts) {
        return @{ Accept = $true; SealReason = $null; AbnormalExitCode = $null; OriginalOutcome = 'hang' }
    }

    # Done When 3: 비정상 종료(exit≠0 또는 quota/billing 등 실패 분류). approval_required·
    # pollution·provider_timeout은 같은 세션 자동 재개·사람 확인 경로가 따로 있어 제외한다.
    if ($Outcome -in @('ok', 'approval_required', 'pollution', 'provider_timeout', 'argument_too_long')) {
        return @{ Accept = $false; Reason = "outcome '$Outcome' is not eligible for completion acknowledgment" }
    }
    if (-not $Attempt.ContainsKey('AttemptStartedAt') -or $null -eq $Attempt.AttemptStartedAt) {
        return @{ Accept = $false; Reason = 'attempt start time is unavailable' }
    }
    $artifacts = Test-QaTerminalArtifactsComplete -Since ([datetime]$Attempt.AttemptStartedAt)
    if (-not $artifacts.Complete) {
        return @{ Accept = $false; Reason = "terminal artifacts incomplete: $($artifacts.Reasons -join '; ')" }
    }
    $verdictObj = $null
    try {
        $verdictAbs = Resolve-RepoPath ([string]$StageConfig['qa'].VerdictFile)
        $verdictObj = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return @{ Accept = $false; Reason = "verdict unreadable: $($_.Exception.Message)" }
    }
    if ([string]$verdictObj.verdict -ne 'pass') {
        return @{ Accept = $false; Reason = "verdict is not pass: $($verdictObj.verdict)" }
    }
    return @{ Accept = $true; SealReason = 'abnormal-exit-after-verdict'; AbnormalExitCode = $Attempt.ExitCode; OriginalOutcome = $Outcome }
}

function Dispatch-Stage {
    param([string]$Stage, [string]$PromptOverride)
    # CFG140(P2/P3): 슬롯 과금 메타·쿨다운 사유 판정. AST 단위 테스트가 최소 mock으로 Dispatch-Stage만
    # 불러오는 경우에도 동작하도록 지역 스크립트블록으로 둔다.
    $getSlotMeta = {
        param([string]$SlotModel)
        if ([string]::IsNullOrWhiteSpace($SlotModel) -or $null -eq $script:ProfileConfig) { return $null }
        if (-not $script:ProfileConfig.PSObject.Properties['modelCatalog'] -or $null -eq $script:ProfileConfig.modelCatalog) { return $null }
        return $script:ProfileConfig.modelCatalog.$SlotModel
    }
    $isOpencodePaidSlot = {
        param([string]$SlotModel)
        $slotMetaValue = & $getSlotMeta $SlotModel
        if ($null -eq $slotMetaValue) { return $false }
        return ([string]$slotMetaValue.cost -eq 'paid' -and [string]$slotMetaValue.principal -eq 'opencode-go')
    }
    $isOpencodeFreeSlot = {
        param([string]$SlotModel)
        $slotMetaValue = & $getSlotMeta $SlotModel
        if ($null -eq $slotMetaValue) { return $false }
        return ([string]$slotMetaValue.cost -eq 'free')
    }
    $isPaidQuotaLikeCooldown = {
        param($SkipInfo)
        if ($null -eq $SkipInfo) { return $false }
        if (-not (& $isOpencodePaidSlot ([string]$SkipInfo.Model))) { return $false }
        if ([string]$SkipInfo.Kind -notin @('model-cooldown', 'principal-cooldown')) { return $false }
        $skipReasonText = ([string]$SkipInfo.Reason).Trim().ToLowerInvariant()
        if ($skipReasonText -in @('quota', 'billing')) { return $true }
        if (([string]$SkipInfo.Source).Trim().ToLowerInvariant() -eq 'operator') { return $true }
        return (-not [string]::IsNullOrWhiteSpace([string]$SkipInfo.Operator))
    }
    $isImplFreeBlockedForPaidQuota = {
        param([string]$CheckStage, [string]$TeamId, [string]$SlotModel, [bool]$PaidQuota, [bool]$ForceFree)
        if ($CheckStage -ne 'impl' -or -not $PaidQuota -or $ForceFree) { return $false }
        if ($TeamId -ne 'opencode') { return $false }
        return (& $isOpencodeFreeSlot $SlotModel)
    }
    $config = $StageConfig[$Stage]
    $logRel = $config.LogFile
    $quotaPreempted = $null
    $script:StageTeamReassignments = @()
    $stagePacketPath = $null
    $stageTeamPlanContext = $null
    $goReviewQaActive = $false
    $goReviewQaModel = $null
    # CFG140(P2/R6): -ForceFreeModel·preferCost:free 실행은 무료 슬롯만 쓰는 정책이지 팀 안 폴백이 아니다.
    $implForceFreeActive = [bool]$script:ForceFreeModel
    if (-not $implForceFreeActive -and $script:ProfileConfig -and $script:ProfileConfig.PSObject.Properties['preferCost'] -and [string]$script:ProfileConfig.preferCost -eq 'free') { $implForceFreeActive = $true }

    # CFG139 P3: 단계 시작 직전 P1으로 팀 배정을 확정한다. 외부 텔레메트리 갱신은 실제 실행 때만.
    try {
        if (Get-Command Find-PacketByTaskId -ErrorAction SilentlyContinue) {
            try { $stagePacketPath = Find-PacketByTaskId -SearchTaskId $TaskId -ProjectPath $RepoRoot } catch { $stagePacketPath = $null }
        }
        $stageDefaultImpl = Get-DefaultImplTeamFromRoute -Config $script:ProfileConfig
        $stageTeamPlanContext = Get-TeamQuotaPlanContext -PacketPath $stagePacketPath -ProfileConfig $script:ProfileConfig -StageConfig $StageConfig -ProviderHealthPath $script:ProviderHealthPath -RuntimeRoleBinding $script:RuntimeRoleBinding -DefaultImplTeam $stageDefaultImpl -RefreshTelemetry:(-not $DryRun) -Now (Get-Date) -AllowGoReviewQuery:($Stage -eq 'qa' -and -not $DryRun)
        $stagePlanEntry = $stageTeamPlanContext.Plan.Stages.$Stage
        if ($null -ne $stagePlanEntry) {
            if ($Stage -eq 'qa' -and $stageTeamPlanContext.Plan.Stages.integration.Action -eq 'wait') {
                return @{ Success = $false; FinalPending = $true; FailureReason = '최종 대기' }
            }
            if ($stagePlanEntry.Action -eq 'skip' -and $Stage -eq 'qa') {
                if ($DryRun -or $stagePlanEntry.Reason -eq 'completed') {
                    Write-Log "[$Stage] 이미 완료된 단계 — 팀 계획 skip(completed)" INFO
                    return @{ Success = $true; FailureReason = $null; QaDispatchedAt = $null; CycleId = 0; QaSkipped = $true; VerifyPassed = $true; Warnings = @() }
                }
                $null = Set-PacketQaQuotaSkipEvidence -PacketPath $stagePacketPath -TaskId $TaskId -LogDir $LogDir -TeamStates $stageTeamPlanContext.States -ImplTeams @($stageTeamPlanContext.Plan.Stages.impl.Teams)
                Write-Log '⚠️ [qa] QA 생략 — 쿼터 소진 (QA를 맡을 다른 팀 없음)' WARN
                return @{ Success = $true; FailureReason = $null; QaDispatchedAt = $null; CycleId = 0; QaSkipped = $true; VerifyPassed = $true; Warnings = @() }
            }
            if ($stagePlanEntry.Action -eq 'wait' -and $Stage -eq 'integration') {
                Write-Log '⚠️ [integration] 최종 대기 — Integration 담당 팀 없음 (final_pending)' WARN
                return @{ Success = $false; FailureReason = '최종 대기 — 최종 담당 팀 없음'; QaDispatchedAt = $null; CycleId = 0; FinalPending = $true; QuotaPreempted = $quotaPreempted }
            }
            if ($stagePlanEntry.Action -eq 'stop') {
                $stageStopReason = "팀 배정 중단 — $($stagePlanEntry.Reason)"
                Write-Log "⛔ [$Stage] $stageStopReason" ERROR
                return @{ Success = $false; FailureReason = $stageStopReason; QaDispatchedAt = $null; QuotaTeamBlocked = $true; QuotaPreempted = $quotaPreempted }
            }
            $stageApplyResult = Set-StageTeamPlanConfig -Stage $Stage -TeamPlan $stageTeamPlanContext.Plan -StageConfig $StageConfig -ProfileConfig $script:ProfileConfig -PipelineRouting $script:PipelineRouting -RepoRoot $RepoRoot -StateDetails $stageTeamPlanContext.Details -ForceFreeModel:([bool]$script:ForceFreeModel)
            if ($stageApplyResult.Blocked) {
                Write-Log "⚠️ [$Stage] 팀 배정 적용 불가(원래 배정으로 진행): $($stageApplyResult.Reason)" WARN
            }
            if ($stageApplyResult.Reassignment) {
                $script:StageTeamReassignments = @($stageApplyResult.Reassignment)
                Write-Log ("쿼터 팀 전환: {0} {1} → {2} ({3})" -f $Stage, $stageApplyResult.Reassignment.from, $stageApplyResult.Reassignment.to, $stageApplyResult.Reassignment.reason) INFO
            }
            if ($Stage -eq 'qa' -and $stagePlanEntry.Reason -eq 'go-review-substitute' -and -not $stageApplyResult.Blocked) {
                $goReviewQaActive = $true
                if ($stageApplyResult.PSObject.Properties['GoReviewModel'] -and $stageApplyResult.GoReviewModel) { $goReviewQaModel = [string]$stageApplyResult.GoReviewModel }
                elseif ($stagePlanEntry.PSObject.Properties['ReviewModel']) { $goReviewQaModel = [string]$stagePlanEntry.ReviewModel }
                Write-Log "⚠️ [qa] Go 리뷰 대체 — 구현에 쓰지 않은 Go 모델($goReviewQaModel)로 QA를 수행합니다" WARN
            }
        }
    } catch {
        if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "쿼터 팀 배정 계산 실패(원래 배정으로 진행): $($_.Exception.Message)" WARN }
    }

    # 컨텍스트 측정은 순수 관측이다 — 여기서 난 예외로 파이프라인이 멈춰서는 안 된다.
    try { Measure-ContextBytes -Stage $Stage } catch { Write-Log "[context-size] 측정 실패(무시하고 진행): $($_.Exception.Message)" WARN }

    # CFG025: 헤드리스 antigravity는 모든 run_command를 승인 대기로 거부한다. QA는 이미 직접 수정
    # 권한을 가진 신뢰 단계이므로 사용자 승인(2026-08-19)에 따라 항상 --dangerously-skip-permissions를 부여한다.
    if ($Stage -eq 'qa') { $BypassToolPermissions = $true }
    # CFG024: 디스패치 전 원장/차단 마커 검사 — 상한 도달 시 모델을 띄우기 전에 즉시 거부한다.
    $allowed = Test-StageDispatchAllowed -Stage $Stage
    if (-not $allowed.Allowed) {
        $failureReason = "디스패치 거부: $($allowed.Reason)"
        Write-Log "❌ [$Stage] $failureReason" ERROR
        return @{ Success = $false; FailureReason = $failureReason; QaDispatchedAt = $null; QuotaPreempted = $quotaPreempted }
    }

    $models = Resolve-ModelChain -Config $config -Stage $Stage
    if ($models.Count -eq 0) {
        # CFG140(P2/R2): 유료 쿨다운(quota·billing·operator)으로 남은 후보가 무료뿐이거나 0개이면
        # 빈 체인 종료보다 팀 교체 판정을 먼저 한다(본 루프에서 처리).
        $prePaidQuotaCooldown = $false
        if ($Stage -eq 'impl' -and -not $implForceFreeActive) {
            $preTeam = ''
            if ($config.ContainsKey('Team')) { $preTeam = ([string]$config.Team).Trim().ToLowerInvariant() }
            if ($preTeam -eq 'opencode') {
                $preSkippedSlots = @()
                $preSkippedProp = $models.PSObject.Properties['SkippedSlots']
                if ($null -ne $preSkippedProp -and $null -ne $preSkippedProp.Value) { $preSkippedSlots = @($preSkippedProp.Value) }
                foreach ($preSkip in $preSkippedSlots) {
                    if (& $isPaidQuotaLikeCooldown $preSkip) { $prePaidQuotaCooldown = $true; break }
                }
            }
        }
        if ($prePaidQuotaCooldown -and -not $DryRun) {
            Write-Log '[impl] 유료 모델 쿨다운(쿼터·과금) — 빈 체인 종료 대신 팀 전환을 먼저 계산합니다' WARN
        } else {
        $quotaExhausted = $false
        $blockedPrincipalsList = @()
        # qa/integration의 ModelChain은 Resolve-ProfileChain/Resolve-StageProfileSlots가 정적으로
        # 미리 계산해 채워 넣으며(3370행 부근), 그 계산에는 provider-health.json 쿨다운이 관여하지
        # 않는다 — family 충돌·알 수 없는 프로필로만 비워진다. impl만 Resolve-ModelChain 내부에서
        # 쿨다운으로 필터링되어 0개가 될 수 있으므로(1167행), 쿼터 소진 판정도 impl로 한정한다.
        # 그렇지 않으면 qa/integration의 family 충돌(모델 체인 비어있음)이 무관한 principal의
        # 쿨다운과 우연히 겹칠 때 "쿼터 소진"으로 오분류되어 잘못된 재개 절차를 안내하게 된다.
        if ($Stage -eq 'impl' -and $script:ProviderHealthPath -and (Test-Path -LiteralPath $script:ProviderHealthPath)) {
            try {
                $health = Read-ProviderHealth -Path $script:ProviderHealthPath
                foreach ($prop in @($health.providers.psobject.Properties)) {
                    if ($prop.Name -like 'principal:*') {
                        $pEntry = $prop.Value
                        if ($pEntry.nextProbeAt) {
                            [datetime]$pProbe = [datetime]::MinValue
                            if ([datetime]::TryParse([string]$pEntry.nextProbeAt, [ref]$pProbe) -and $pProbe.ToUniversalTime() -gt [datetime]::UtcNow) {
                                $quotaExhausted = $true
                                $blockedPrincipalsList += "$($prop.Name -replace 'principal:','') (until $($pProbe.ToUniversalTime().ToString('o')))"
                            }
                        }
                    }
                }
            } catch { }
        }
        if ($quotaExhausted) {
            $failureReason = "쿼터 소진 — 역할 재배정 필요 (차단된 principal: $($blockedPrincipalsList -join ', '))"
            Write-Log "❌ [$Stage] $failureReason" ERROR
            Write-Log "재개 절차: 패킷의 Runtime Role Binding 5필드 또는 model-profiles.local.json을 편집해 쿼터가 남은 팀으로 재배정하세요." ERROR
            Write-BlockedMarker -Stage $Stage -Reason $failureReason -OwnerTaskId $TaskId -OwnerProcessId $PID
            $firstModel = ''
            if ($config.ModelFallback) { $firstModel = @($config.ModelFallback)[0] }
            elseif ($config.ModelChain) { $firstModel = @($config.ModelChain)[0] }
            Record-ChainRuntime -Stage $Stage -Model $firstModel -Status 'quota_exhausted' -Reason $failureReason -Adapter $config.Adapter
            $blockedPath = Resolve-RepoPath "$LogDir/$TaskId-blocked.json"
            $blockedValue = [ordered]@{
                schemaVersion = 1
                taskId = $TaskId
                timestamp = [datetime]::UtcNow.ToString('o')
                reason = $failureReason
                stages = [ordered]@{ current = [ordered]@{ stage = $Stage; model = $firstModel } }
                recoverySteps = @(
                    '패킷의 Runtime Role Binding 5필드(Planning Profile/Adapter, QA Profile/Adapter, Integration Profile/Adapter)를 쿼터가 남은 팀으로 변경'
                    '또는 model-profiles.local.json의 roles 항목을 편집해 쿼터가 남은 프로필로 재배정'
                    'provider-health.json의 nextProbeAt 만료 후 재시도 가능'
                )
            }
            Write-AtomicJson -Path $blockedPath -Value $blockedValue -Depth 6
            try { [System.Console]::Beep() } catch { }
            return @{ Success = $false; FailureReason = $failureReason; QaDispatchedAt = $null; QuotaPreempted = $quotaPreempted }
        }
        $failureReason = '모델 체인이 비어 있음 — 단계 구성 오류'
        Write-Log "❌ [$Stage] $failureReason" ERROR
        return @{ Success = $false; FailureReason = $failureReason; QaDispatchedAt = $null; QuotaPreempted = $quotaPreempted }
        }
    }

    if ($DryRun) {
        return (Show-StageDryRun -Stage $Stage -Config $config -LogRel $logRel -PromptOverride $PromptOverride -Model $models[0] -BypassToolPermissions $BypassToolPermissions)
    }
    # CFG135(R1/P3/R2): 실제 qa·integration 실행 직전에만 Claude 프로브와 agy 텔레메트리 갱신을
    # 수행하고, 남은 쿼터가 낮으면 같은 체인의 다음 프로필부터 시작한다. Resolve-DispatchPlan(순수
    # 계획)·-DryRun·impl 경로에서는 외부 호출·캐시 덮어쓰기를 하지 않는다.
    if ($Stage -in @('qa', 'integration')) {
        try {
            $quotaProfileConfig = $script:ProfileConfig
            if ($null -ne $quotaProfileConfig) {
                $planningPolicy = $quotaProfileConfig.planningQuotaPolicy
                $providerPolicy = $quotaProfileConfig.providerQuotaPolicy
                if ($null -ne $planningPolicy -and $planningPolicy.enabled -eq $true -and $planningPolicy.probeEnabled -eq $true) {
                    $null = Update-ClaudeQuotaTelemetry -Path (Get-QuotaTelemetryPath) -Policy $planningPolicy
                }
                if ($null -ne $providerPolicy -and $providerPolicy.enabled -eq $true) {
                    $agyMaxAge = 30
                    $parsedAgyMaxAge = ConvertTo-QuotaPercent -Value $providerPolicy.telemetryMaxAgeMinutes.gemini
                    if ($null -ne $parsedAgyMaxAge) { $agyMaxAge = $parsedAgyMaxAge }
                    $agyTimeout = 60
                    $parsedAgyTimeout = ConvertTo-QuotaPercent -Value $providerPolicy.agyUsageTimeoutSeconds
                    if ($null -ne $parsedAgyTimeout -and $parsedAgyTimeout -gt 0) { $agyTimeout = $parsedAgyTimeout }
                    $null = Update-AgyQuotaTelemetry -Path (Get-AgyQuotaTelemetryPath) -MaxAgeMinutes $agyMaxAge -TimeoutSeconds $agyTimeout
                    $profileNames = @()
                    if ($config.ContainsKey('ProfileChain')) { $profileNames = @($config.ProfileChain) }
                    if ($profileNames.Count -gt 0) {
                        $quotaTelemetry = @{
                            claude = Read-QuotaTelemetry -Path (Get-QuotaTelemetryPath)
                            codex = Read-CodexQuotaTelemetry
                            gemini = Read-AgyQuotaTelemetry -Path (Get-AgyQuotaTelemetryPath)
                        }
                        $preempt = Resolve-QuotaPreemptedChain -ProfileNames $profileNames -Config $quotaProfileConfig -Policy $providerPolicy -Telemetry $quotaTelemetry -PlanningPolicy $planningPolicy -Now (Get-Date)
                        if ($null -ne $preempt.Preempted) {
                            $quotaPreempted = $preempt.Preempted
                            $config.ModelChain = @($preempt.Slots | ForEach-Object { $_.Model })
                            $config.AdapterChain = @($preempt.Slots | ForEach-Object { $_.Adapter })
                            $config.ProfileChain = @($preempt.ProfileNames)
                            $config.Adapter = $config.AdapterChain[0]
                            $config.Model = $config.ModelChain[0]
                            if ($config.Adapter -eq 'antigravity' -and -not $config.ProjectId) { $config.ProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepoRoot }
                            $models = Resolve-ModelChain -Config $config -Stage $Stage
                            $quotaCulture = [Globalization.CultureInfo]::InvariantCulture
                            $weeklyText = if ($null -ne $preempt.WeeklyRemaining) { ([double]$preempt.WeeklyRemaining).ToString('0.####', $quotaCulture) } else { 'unknown' }
                            $fiveHourText = if ($null -ne $preempt.FiveHourRemaining) { ([double]$preempt.FiveHourRemaining).ToString('0.####', $quotaCulture) } else { 'unknown' }
                            Write-Log ("쿼터 사전 전환: {0}({1}) → {2}({3}) — {4} 주간 남은 {5}% / 5시간 남은 {6}%" -f $preempt.Preempted.from, $preempt.FromModel, $preempt.Preempted.to, $preempt.ToModel, $preempt.Principal, $weeklyText, $fiveHourText) INFO
                        } elseif ($preempt.Unknown) {
                            $unknownReason = if ($preempt.State) { [string]$preempt.State.Reason } else { 'unknown' }
                            Write-Log ("쿼터 사전 전환 판정 불가: {0} ({1}) — 현행 체인 유지" -f $Stage, $unknownReason) INFO
                        }
                    }
                }
            }
        } catch {
            Write-Log "쿼터 사전 전환 판정 실패(무시하고 현행 체인으로 진행): $($_.Exception.Message)" WARN
        }
    }
    $cycle = Initialize-StageDispatch -Stage $Stage -Config $config -LogRel $logRel
    # CFG073: QA agent가 추측하지 않도록, cycle을 할당한 뒤 실제 값을 기본 프롬프트에 넣는다.
    # PromptOverride는 호출자의 명시적 지시이므로 덮어쓰지 않는다.
    if ($Stage -eq 'qa' -and [string]::IsNullOrWhiteSpace($PromptOverride)) {
        $PromptOverride = "$($config.DefaultPrompt) 이번 QA verdict JSON의 cycle은 $($cycle.Id)로 기록해."
    }
    # CFG107/CFG119/CFG138: ⑤ Integration이 커밋 범위를 패킷 Scope paths + 하네스 정상 산출물로
    # 한정하도록, 착수 시점의 작업 트리 변경을 (a) 제외 / (b) Scope 이탈 / (c) 겹침으로 분류해
    # 프롬프트에 주입한다. git 호출은 호출자가 하고 순수 함수(contracts)에는 목록만 넘긴다.
    # CFG138(R4): ⑤ 착수 때 같은 작업의 이전 목록 파일을 지운다. 계산 실패는 단계를 막지 않는다.
    $integrationScopeListRel = $null
    if ($Stage -eq 'integration') {
        if (Get-Command Clear-IntegrationCommitScopeList -ErrorAction SilentlyContinue) {
            $integrationScopeListRel = Clear-IntegrationCommitScopeList -TaskId $TaskId
        } else {
            $integrationScopeListRel = "$LogDir/$TaskId-integration-commit-scope.md"
        }
    }
    if ($Stage -eq 'integration' -and [string]::IsNullOrWhiteSpace($PromptOverride)) {
        $commitScopeNotice = $null
        try {
            $commitPacket = $null
            if (Get-Command Find-PacketByTaskId -ErrorAction SilentlyContinue) {
                $commitPacket = Find-PacketByTaskId -SearchTaskId $TaskId -ProjectPath $RepoRoot
            }
            if (Get-Command Get-IntegrationCommitScopeNotice -ErrorAction SilentlyContinue) {
                $statusLines = @()
                if (Get-Command Invoke-GitPathList -ErrorAction SilentlyContinue) {
                    $statusLines = @(Invoke-GitPathList -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain', '--untracked-files=all'))
                }
                $baseline = $null
                if (Get-Command Read-ImplCommitBaseline -ErrorAction SilentlyContinue) {
                    $baseline = Read-ImplCommitBaseline -TaskId $TaskId
                }
                $currentHashes = @{}
                if (Get-Command Get-DirtyCurrentHashes -ErrorAction SilentlyContinue) {
                    $currentHashes = Get-DirtyCurrentHashes
                }
                $scopeListRel = if ($integrationScopeListRel) { $integrationScopeListRel } else { "$LogDir/$TaskId-integration-commit-scope.md" }
                $scopeListWriteFailed = $false
                $canDelegate = (Get-Command Measure-IntegrationCommitScopeListBytes -ErrorAction SilentlyContinue) -and
                    (Get-Command Format-IntegrationCommitScopeListFile -ErrorAction SilentlyContinue) -and
                    (Get-Command Get-IntegrationCommitScopeClassification -ErrorAction SilentlyContinue)
                if ($canDelegate) {
                    $scopeCls = Get-IntegrationCommitScopeClassification -PacketPath $commitPacket -TaskId $TaskId -StatusLines $statusLines -Baseline $baseline -CurrentHashes $currentHashes -ScopeListFilePath $scopeListRel
                    $scopeListBytes = Measure-IntegrationCommitScopeListBytes -Exclusions $scopeCls.Exclusions -Drift $scopeCls.Drift -Overlaps $scopeCls.Overlaps
                    if ($scopeListBytes -gt 4096) {
                        try {
                            $scopeListAbs = Resolve-RepoPath $scopeListRel
                            $scopeListParent = Split-Path -Parent $scopeListAbs
                            if ($scopeListParent -and -not (Test-Path -LiteralPath $scopeListParent)) { $null = New-Item -ItemType Directory -Path $scopeListParent -Force }
                            $scopeListContent = Format-IntegrationCommitScopeListFile -TaskId $TaskId -Exclusions $scopeCls.Exclusions -Drift $scopeCls.Drift -Overlaps $scopeCls.Overlaps
                            [System.IO.File]::WriteAllText($scopeListAbs, $scopeListContent, (New-Object System.Text.UTF8Encoding($false)))
                            Write-Log "[$Stage] Integration 커밋 범위 목록 위임 — 합산 ${scopeListBytes}바이트 > 4,096바이트, 전체 목록: $scopeListRel" INFO
                        } catch {
                            $scopeListWriteFailed = $true
                            Write-Log "⚠️ [$Stage] Integration 커밋 범위 목록 파일 기록 실패 — 프롬프트에 확인 안내를 붙입니다: $($_.Exception.Message)" WARN
                        }
                    }
                    $commitScopeNotice = Get-IntegrationCommitScopeNotice -PacketPath $commitPacket -TaskId $TaskId -StatusLines $statusLines -Baseline $baseline -CurrentHashes $currentHashes -ScopeListFilePath $scopeListRel -ScopeListWriteFailed:$scopeListWriteFailed
                } else {
                    $commitScopeNotice = Get-IntegrationCommitScopeNotice -PacketPath $commitPacket -TaskId $TaskId -StatusLines $statusLines -Baseline $baseline -CurrentHashes $currentHashes
                }
            } else {
                # 레거시 폴백(이전 계약 모듈): 제외 목록만 주입하고 목록 상한을 같은 기준으로 적용한다.
                $commitScopeNotice = ' [커밋 범위] 패킷 Scope paths와 아래 정상 산출물만 커밋해.'
                if (Get-Command Get-HarnessCommitAllowedArtifacts -ErrorAction SilentlyContinue) {
                    $allowedArtifacts = @(Get-HarnessCommitAllowedArtifacts -TaskId $TaskId)
                    $commitScopeNotice += " 정상 산출물 허용 목록: $($allowedArtifacts -join ', ')."
                }
                if (Get-Command Get-IntegrationCommitExclusions -ErrorAction SilentlyContinue) {
                    $exclCommand = Get-Command Get-IntegrationCommitExclusions -ErrorAction SilentlyContinue
                    $legacyExclusions = @()
                    if ($exclCommand -and $exclCommand.Parameters.ContainsKey('ScopeListFilePath')) {
                        $legacyExclusions = @(Get-IntegrationCommitExclusions -PacketPath $commitPacket -RepoRoot $RepoRoot -TaskId $TaskId -ScopeListFilePath $integrationScopeListRel)
                    } else {
                        $legacyExclusions = @(Get-IntegrationCommitExclusions -PacketPath $commitPacket -RepoRoot $RepoRoot -TaskId $TaskId)
                    }
                    $legacyText = if (Get-Command Format-LegacyIntegrationCommitExclusionList -ErrorAction SilentlyContinue) {
                        Format-LegacyIntegrationCommitExclusionList -Exclusions $legacyExclusions
                    } elseif (Get-Command Format-IntegrationCommitExclusionList -ErrorAction SilentlyContinue) {
                        Format-IntegrationCommitExclusionList -Exclusions $legacyExclusions
                    } elseif ($legacyExclusions.Count -gt 0) { $legacyExclusions -join ', ' } else { '없음' }
                    $commitScopeNotice += " 이번 커밋에서 제외할 파일: $legacyText."
                }
            }
        } catch {
            $commitScopeNotice = ' [커밋 범위] 패킷 Scope paths와 아래 정상 산출물만 커밋해. (제외·이탈 목록 계산 실패 — Scope paths와 정상 산출물만 커밋하고, Scope 밖 변경은 커밋 전 반드시 보고해.)'
        }
        $PromptOverride = "$($config.DefaultPrompt)$commitScopeNotice"
    }
    # CFG087(060c): 재시도 attempt에 맥락 안내를 덧붙일 때 기준이 되는 원본 프롬프트.
    $basePrompt = if ([string]::IsNullOrWhiteSpace($PromptOverride)) { $config.DefaultPrompt } else { $PromptOverride }
    # CFG108: opencode impl 어댑터가 파일 쓰기마다 BOM을 덧붙이는 오염이 재발한다(CFG104·105·107).
    # 오염 감지 후 복원·재시도(Invoke-ImplPollutionRestore)와 별개로, 첫 시도부터 기계적 BOM 금지
    # 지침을 프롬프트에 상시 포함해 재발 자체를 줄인다. 지침 문구는 opencode 조건부에만 넣는다.
    $bomWriteInstruction = '파일을 쓸 때 BOM 없는 UTF-8로 저장해. .ps1은 BOM이 이미 있으니 그대로 유지하고, 기존 파일은 BOM 유무를 보존.'
    if ($Stage -eq 'impl' -and $config.Adapter -eq 'opencode') {
        $basePrompt = "$basePrompt $bomWriteInstruction"
    }
    # CFG136(R4): Auto Push: false(또는 Access Readiness push 승인 지시) 패킷이면 명시 -Prompt와
    # DefaultPrompt 양쪽 모두 최종 basePrompt 뒤에 push 금지 지시를 멱등하게 주입한다.
    $integrationPushRestricted = $false
    if ($Stage -eq 'integration') {
        $pushPolicyPacket = $null
        if (Get-Command Find-PacketByTaskId -ErrorAction SilentlyContinue) {
            try { $pushPolicyPacket = Find-PacketByTaskId -SearchTaskId $TaskId -ProjectPath $RepoRoot } catch { $pushPolicyPacket = $null }
        }
        if ($pushPolicyPacket -and (Test-Path -LiteralPath $pushPolicyPacket)) {
            if (Get-Command Get-PacketAutoPushPolicy -ErrorAction SilentlyContinue) {
                $pushPolicy = Get-PacketAutoPushPolicy -PacketPath $pushPolicyPacket
                $integrationPushRestricted = ($pushPolicy.AutoPush -eq $false)
            }
            if (Get-Command Add-PushProhibitionNotice -ErrorAction SilentlyContinue) {
                $basePrompt = Add-PushProhibitionNotice -Prompt $basePrompt -PacketPath $pushPolicyPacket
            }
            if (Get-Command Test-QaQuotaSkipEvidence -ErrorAction SilentlyContinue) {
                $integrationQaSkip = Test-QaQuotaSkipEvidence -TaskId $TaskId -LogDir $LogDir -PacketPath $pushPolicyPacket
                if ($integrationQaSkip.Valid) {
                    $qaSkipPromptLine = 'QA가 생략됐으니 전체 변경분을 처음부터 검토하고, 완료 보고에 `QA 생략 — 쿼터 소진`을 따로 적는다.'
                    if ($basePrompt.IndexOf($qaSkipPromptLine, [System.StringComparison]::Ordinal) -lt 0) { $basePrompt = "$basePrompt $qaSkipPromptLine" }
                    if (Get-Command Test-QuotaSkipSensitivePushRestriction -ErrorAction SilentlyContinue) {
                        if (Test-QuotaSkipSensitivePushRestriction -PacketPath $pushPolicyPacket -QaSkipped $true) {
                            $integrationPushRestricted = $true
                            $sensitiveInstruction = Get-SensitiveChangePushProhibitionInstruction
                            if ($basePrompt.IndexOf($sensitiveInstruction, [System.StringComparison]::Ordinal) -lt 0) { $basePrompt = "$basePrompt [push 금지] $sensitiveInstruction" }
                        }
                    }
                }
            }
            # CFG142 R5: 같은 팀 모델이 QA한 근거 파일. 체인·단독 ⑤·재개 모두 이 파일로 판정한다.
            if (Get-Command Test-SameTeamQaEvidence -ErrorAction SilentlyContinue) {
                $sameTeamEvidence = Test-SameTeamQaEvidence -TaskId $TaskId -LogDir $LogDir
                $missingProof = $false
                if (-not $sameTeamEvidence.Valid) {
                    $missingProof = $sameTeamEvidence.Present
                    if (-not $missingProof -and (Get-Command Read-ChainRuntime -ErrorAction SilentlyContinue)) {
                        $qaRuntime = (Read-ChainRuntime).stages.qa
                        $missingProof = ($qaRuntime.status -eq 'success' -and $qaRuntime.model -like 'opencode-go/*' -and -not $integrationQaSkip.Valid)
                    }
                }
                if ($missingProof -or $sameTeamEvidence.SameTeamQa -or $sameTeamEvidence.CycleMismatch) {
                    $sameTeamPromptLine = '같은 팀 모델이 QA를 수행했으니 해당 범위를 다시 확인하고, 완료 보고에 같은 팀 모델이 QA였음을 따로 적는다.'
                    if ($basePrompt.IndexOf($sameTeamPromptLine, [System.StringComparison]::Ordinal) -lt 0) { $basePrompt = "$basePrompt $sameTeamPromptLine" }
                    $applySameTeamPush = $false
                    if ($missingProof -or $sameTeamEvidence.ForcePushRestriction) {
                        $applySameTeamPush = $true
                    } elseif (Get-Command Test-SameTeamQaSensitivePushRestriction -ErrorAction SilentlyContinue) {
                        $applySameTeamPush = [bool](Test-SameTeamQaSensitivePushRestriction -PacketPath $pushPolicyPacket -SameTeamQa $true)
                    }
                    if ($applySameTeamPush) {
                        $integrationPushRestricted = $true
                        $sameTeamInstruction = Get-SameTeamQaPushProhibitionInstruction
                        if ($basePrompt.IndexOf($sameTeamInstruction, [System.StringComparison]::Ordinal) -lt 0) { $basePrompt = "$basePrompt [push 금지] $sameTeamInstruction" }
                    }
                }
            }
        }
    }
    $qaDispatchedAt = Clear-QaArtifacts -Stage $Stage -Config $config
    if ($Stage -in @('impl', 'qa') -and (Get-Command Clear-StaleQaQuotaSkipEvidence -ErrorAction SilentlyContinue)) {
        Clear-StaleQaQuotaSkipEvidence -PacketPath $stagePacketPath -TaskId $TaskId -LogDir $LogDir -ResetQaCheck:($Stage -eq 'impl')
    }
    if ($Stage -eq 'integration') { Clear-IntegrationVerdict -Config $config }
    Invoke-SessionHealthCheck -Stage $Stage
    $preflight = Invoke-StagePreflightGate -Stage $Stage -config $config -Cycle $cycle -LogRel $logRel -qaDispatchedAt $qaDispatchedAt
    if ($preflight.Abort) {
        return @{ Success = $false; FailureReason = $preflight.Reason; QaDispatchedAt = $qaDispatchedAt; CycleId = $cycle.Id; QuotaPreempted = $quotaPreempted }
    }

    # CFG097: impl 단계 전 바이트 스냅샷 — 라우터·packets/*와 시작 시점 더티 파일을 리포 밖에 보존한다.
    # AST 픽스처처럼 헬퍼가 로드되지 않은 실행에서는 건너뛴다(기존 단계 동작 보존).
    $implPrestage = $null
    if ($Stage -eq 'impl' -and (Get-Command New-ImplPrestageSnapshot -ErrorAction SilentlyContinue)) {
        $implPrestage = New-ImplPrestageSnapshot -TaskId $TaskId -Cycle $cycle.Id
    }
    # CFG119: ② 최초 착수 시점의 더티 파일 기준선(경로+내용 해시)을 리포 밖에 남긴다. 이미 있으면
    # 덮어쓰지 않는다 — 재시도·QA 반려 후 재진입에도 최초 시작 시점을 가리켜야 한다.
    if ($Stage -eq 'impl' -and (Get-Command New-ImplCommitBaseline -ErrorAction SilentlyContinue)) {
        $null = New-ImplCommitBaseline -TaskId $TaskId
    }
    $before = Get-TreeState
    # CFG136(R5): Auto Push: false 패킷의 Integration 전 push 기준점(현재 HEAD·@{u}). 업스트림이
    # 없어도 오류 없이 $null로 잡힌다.
    $integrationPushBefore = $null
    if ($Stage -eq 'integration' -and $integrationPushRestricted -and (Get-Command Get-GitPushWatchState -ErrorAction SilentlyContinue)) {
        try { $integrationPushBefore = Get-GitPushWatchState -RepoRoot $RepoRoot } catch { $integrationPushBefore = $null }
    }
    $logicalStartedAt = Get-Date
    $logicalHardLimit = if ($config.HardTimeoutMinutes) { $config.HardTimeoutMinutes } else { $HardTimeoutMinutes }
    $logicalAbsoluteDeadline = $logicalStartedAt.AddMinutes($logicalHardLimit * 3)
    $continuationCount = 0
    $exit = $null; $outcome = $null; $attemptFailures = @()
    # CFG131(R1): 성공으로 끝난 마지막 attempt의 시작 시각 — integration verdict 신선도 기준.
    $lastAttemptStartedAt = $null
    # CFG131(INT-001): 게이트에 닿기 전 실패한 경우에도 체인 요약 폴백이 verdict 신선도를 판정할 수 있게 노출한다.
    $script:LastStageAttemptStartedAt = $null
    $modelIndex = 0; $attemptNumber = 0; $previousAttemptModel = $null; $lastDeterministicSig = $null; $consecutiveDeterministicCount = 0
    # CFG097: 오염 복원 재시도 정책 — 같은 모델 최대 2회, 총 3회 도달 시 사람 개입 마커.
    $pollutionTotal = 0
    $pollutionSameModel = 0
    $pollutionRetryNotice = $null
    $suppressLeftoverNotice = $false
    # CFG090: 완결 인정 attempt의 원래 실패 서명·종료 코드를 보존해 봉인·감사에 남긴다.
    $completionAcknowledged = $false
    $sealReason = $null
    $abnormalExitCode = $null
    $originalFailureOutcome = $null

    $teamSwitchCount = 0
    $stageQuotaOutcomeSeen = $false
    $stageNonQuotaFailureSeen = $false
    $stageTeamOutOverrides = @{}
    $implModelFallback = $null
    $stageSwitchLoop = $true
    while ($stageSwitchLoop) {
    $models = Resolve-ModelChain -Config $config -Stage $Stage
    $modelIndex = 0
    $paidQuotaSeen = $false
    $paidUnavailableSeen = $false
    $paidCooldownSeen = $false
    $paidApiKeyExpiredSeen = $false
    $implFailedModelList = @()
    $pendingImplLedgerRecord = $null
    $currentTeamId = ''
    if ($config.ContainsKey('Team')) { $currentTeamId = ([string]$config.Team).Trim().ToLowerInvariant() }
    $iterationSkippedSlots = @()
    $skippedProp = $models.PSObject.Properties['SkippedSlots']
    if ($null -ne $skippedProp -and $null -ne $skippedProp.Value) { $iterationSkippedSlots = @($skippedProp.Value) }
    if ($Stage -eq 'impl') {
        foreach ($skipInfo in $iterationSkippedSlots) {
            $skipModel = [string]$skipInfo.Model
            if (& $isOpencodePaidSlot $skipModel) {
                if ($implFailedModelList -notcontains $skipModel) { $implFailedModelList += $skipModel }
                if ([string]$skipInfo.Kind -in @('model-cooldown', 'principal-cooldown')) { $paidCooldownSeen = $true }
                if (& $isPaidQuotaLikeCooldown $skipInfo) { $paidQuotaSeen = $true }
            }
        }
    }
    $skipAllModelsForImplTeamSwitch = $false
    if ($Stage -eq 'impl' -and -not $implForceFreeActive -and $currentTeamId -eq 'opencode' -and $paidQuotaSeen) {
        $stageQuotaOutcomeSeen = $true
        $remainingExecutablePaid = $false
        foreach ($candidateModel in @($models)) {
            if (& $isOpencodePaidSlot ([string]$candidateModel)) { $remainingExecutablePaid = $true; break }
        }
        if (-not $remainingExecutablePaid) { $skipAllModelsForImplTeamSwitch = $true }
    }
    if ($models.Count -eq 0) {
        $outcome = 'quota'
        $stageQuotaOutcomeSeen = $true
    } elseif ($skipAllModelsForImplTeamSwitch) {
        $outcome = 'quota'
        $stageQuotaOutcomeSeen = $true
        $modelIndex = $models.Count
        Write-Log '[impl] 유료 모델 쿨다운(쿼터·과금) — 실행 후보가 무료뿐이므로 무료 실행 없이 팀 전환을 계산합니다' WARN
    }
    while ($modelIndex -lt $models.Count) {
        $candidate = $models[$modelIndex]
        # CFG140(P2): 유료 슬롯이 쿼터·과금으로 실패했으면 같은 라우트의 무료 슬롯으로 내려가지 않는다.
        if (& $isImplFreeBlockedForPaidQuota $Stage $currentTeamId ([string]$candidate) $paidQuotaSeen $implForceFreeActive) {
            Write-Log "[impl] 유료 쿼터·과금 실패 — 같은 팀 무료 슬롯($candidate)은 실행하지 않고 팀 전환 계산으로 넘깁니다" WARN
            if ($null -eq $outcome) { $outcome = 'quota'; $stageQuotaOutcomeSeen = $true }
            $modelIndex++
            continue
        }
        $model = $candidate
        $isOpencodeFreeModel = ($Stage -eq 'impl' -and (& $isOpencodeFreeSlot ([string]$model)))
        if ($isOpencodeFreeModel -and -not $implForceFreeActive -and $currentTeamId -eq 'opencode' -and $null -eq $implModelFallback -and @($implFailedModelList).Count -gt 0) {
            $fallbackReason = 'other'
            if ($paidApiKeyExpiredSeen) { $fallbackReason = 'api_key_expired' }
            elseif ($paidUnavailableSeen) { $fallbackReason = 'unavailable' }
            elseif ($paidCooldownSeen) { $fallbackReason = 'cooldown' }
            $implModelFallback = [ordered]@{
                reason = $fallbackReason
                failedModels = @($implFailedModelList | ForEach-Object { [string]$_ })
                usedModel = $null
            }
            Write-Log ("⚠️ [impl] 유료 모델 사용 불가({0}) — 같은 팀 무료 모델로 계속: {1} (실패·제외 모델: {2})" -f $fallbackReason, $model, (@($implFailedModelList) -join ', ')) WARN
        }
        $pollutionSameModel = 0
        $slot = Resolve-SlotAdapter -config $config -Stage $Stage -ModelIndex $modelIndex -Model $model -RepoRoot $RepoRoot
        if ($slot.Next) {
            $attemptFailures += $slot.Failure
            $modelIndex++
            continue
        }
        # CFG097: 직전 시도가 오염 복원으로 폐기됐으면 같은 모델 재시도 프롬프트에 복원 안내를 덧붙인다.
        # CFG108: 첫 시도부터 $basePrompt를 쓰도록 해 opencode impl BOM 금지 지침을 상시 포함한다
        # (PromptOverride가 비면 기존 Build-ToolCommand 폴백과 동일하게 $config.DefaultPrompt를 쓴다).
        $attemptPrompt = $basePrompt
        if ($pollutionRetryNotice) {
            $attemptPrompt = "$basePrompt`n`n$pollutionRetryNotice"
            $pollutionRetryNotice = $null
        }
        $toolCmd = Build-ToolCommand -Config $config -Stage $Stage -PromptOverride $attemptPrompt -Model $model -BypassToolPermissions:$BypassToolPermissions
        # CFG087: 세션 resume/continuation 명령으로 이어가는 attempt는 새 명령으로 덮어쓰지
        # 않도록 표시한다(아래 재시도 맥락 재조립에서 제외).
        $attemptCmdIsContinuation = $false
        $modelTag = if ($model) { " (모델 $($modelIndex + 1)/$($models.Count): $model)" } else { "" }
        Write-Log "작업 $TaskId [$Stage] 디스패치$modelTag" INFO
        Write-Log "명령: $toolCmd" INFO
        Write-Log "로그: $logRel" INFO
        $attempt = 1
        while ($true) {
            $attemptNumber++
            # CFG087(060c): 모델 폴백 등으로 두 번째 이후 attempt를 새로 시작할 때, 첫 attempt
            # 시작 전보다 작업 트리에 새 미커밋 변경이 있으면 그것이 직전 attempt의 잔여물임을
            # 프롬프트 끝에 알린다(060(c) — 이미 있던 구현으로 오인해 사실과 다른 인계를 막는다).
            # 세션 resume/continuation 명령은 대상에서 제외한다($attemptCmdIsContinuation).
            if ($attemptNumber -gt 1 -and $attempt -eq 1 -and -not $attemptCmdIsContinuation -and -not $suppressLeftoverNotice -and $null -ne $before) {
                $retryTree = Get-TreeState
                # Only uncommitted content belongs to this warning. A changed HEAD alone means
                # the prior attempt committed work; it must not be described as uncommitted residue.
                $treeChangedSinceFirst = $null -ne $retryTree -and (
                    $before.Dirty -ne $retryTree.Dirty -or
                    ($before.FingerprintOk -and $retryTree.FingerprintOk -and $before.Fingerprint -ne $retryTree.Fingerprint))
                if ($treeChangedSinceFirst) {
                    $contextPrompt = "$basePrompt`n`n직전 attempt($previousAttemptModel)가 중단되며 남긴 미커밋 변경이 작업 트리에 있다. 이를 이미 있던 구현으로 간주하지 말고, 검토 후 이어서 완성하거나 바로잡아라."
                    $toolCmd = Build-ToolCommand -Config $config -Stage $Stage -PromptOverride $contextPrompt -Model $model -BypassToolPermissions:$BypassToolPermissions
                    Write-Log "⚠️ [$Stage] 재시도 맥락 안내 추가 — 첫 attempt 이후 미커밋 변경 감지, 프롬프트에 직전 잔여물 주의를 덧붙였습니다" WARN
                }
            }
            $suppressLeftoverNotice = $false
            $attemptLog = Get-AttemptLogPath -LogFile $logRel -CycleNumber $cycle.Id -AttemptNumber $attemptNumber
            Write-Log "시도 로그: $attemptLog (latest: $logRel)" INFO
            if ($Stage -eq 'impl') { $attemptTree = Get-TreeState }
            $attemptResult = Invoke-ModelAttempt -Stage $Stage -Config $config -ToolCmd $toolCmd -AttemptLog $attemptLog -LatestLog $logRel -Cycle $cycle.Id -Model $model
            if ($null -ne $attemptResult.AttemptStartedAt) { $lastAttemptStartedAt = $attemptResult.AttemptStartedAt; $script:LastStageAttemptStartedAt = $attemptResult.AttemptStartedAt }
            $exit = $attemptResult.ExitCode
            $outcome = Classify-AttemptFailure -Attempt $attemptResult -Before $before -AttemptLog $attemptLog
            # Same-team retries can switch models without ever switching teams. 'ok' attempts count too:
            # 오염 복원은 오염 파일만 되돌리므로 정상 종료한 모델의 나머지 변경이 남은 채 다음 모델로 넘어간다.
            if ($Stage -eq 'impl') {
                $afterAttempt = Get-TreeState
                if (-not $attemptTree.FingerprintOk -or -not $afterAttempt.FingerprintOk -or
                    $attemptTree.Head -ne $afterAttempt.Head -or $attemptTree.Dirty -ne $afterAttempt.Dirty -or
                    $attemptTree.Fingerprint -ne $afterAttempt.Fingerprint) {
                    Record-ChainRuntime -Stage impl -Model $model -Status 'partial' -Reason 'attempt changed tree' -Adapter $config.Adapter -Team $config.Team
                }
            }
            # CFG138(R1): 인자 길이 초과는 공급자 건강도·콜레이트를 갱신하지 않는다(프롬프트 원인).
            if ($Stage -eq 'impl' -and $outcome -ne 'argument_too_long' -and (Get-Command Update-ProviderHealth -ErrorAction SilentlyContinue)) { Update-ProviderHealth -Model $model -Outcome $outcome -AttemptLog $attemptLog }

            # CFG097: outcome(ok·타임아웃·크래시)과 무관하게 impl 단계 전후 인코딩 오염을 검사·복원한다.
            # CFG024의 기존 Test-ProtocolPollution은 신규 패킷·타 작업 라우터 행만 실패 처리했고
            # ok일 때만 돌았다 — 여기서는 복원까지 하고 재시도한다.
            if ($Stage -eq 'impl' -and $outcome -ne 'approval_required' -and $null -ne $implPrestage) {
                $pollutionResult = Invoke-ImplPollutionRestore -TaskId $TaskId -Cycle $cycle.Id -Attempt $attemptNumber -Prestage $implPrestage -Adapter $config.Adapter -Model $model
                if ($pollutionResult.Polluted -and $outcome -notin @('argument_too_long', 'authentication')) {
                    $outcome = 'pollution_restored'
                    $pollutionTotal++
                    $pollutionSameModel++
                    Write-Log "⚠️ [$Stage] 프로토콜 오염 감지·복원: $($pollutionResult.Reason)" WARN
                    if ($pollutionTotal -ge 3) {
                        Write-Log "❌ [$Stage] 오염 복원 3회 도달 — 사람 개입 필요 (adapter=$($config.Adapter), model=$model)" ERROR
                        Write-BlockedMarker -Stage $Stage -Reason "오염 복원 3회 도달 — 사람 개입 필요" -OwnerTaskId $TaskId -OwnerProcessId $PID
                        $modelIndex = $models.Count
                        break
                    }
                    # CFG136(R2): 재시도 안내 문구는 실제 차단 사유(인코딩/범위 밖)별로 분기하고
                    # 사유 원문(BlockingReasons)을 함께 싣는다. 복원 파일 목록은 차단성 복원(소스 분기)만.
                    $pollutionRetryNotice = Get-ImplPollutionRetryNotice -PollutionResult $pollutionResult
                    if ($pollutionSameModel -lt 2) {
                        # 같은 모델 최대 2회 시도 후 다음 모델로 1회 폴백(총 3회 상한은 위 pollutionTotal 검사).
                        # inner loop의 continue는 outer loop의 toolCmd 재조립을 거치지 않으므로 여기서 직접 다시 만든다.
                        $toolCmd = Build-ToolCommand -Config $config -Stage $Stage -PromptOverride "$basePrompt`n`n$pollutionRetryNotice" -Model $model -BypassToolPermissions:$BypassToolPermissions
                        $suppressLeftoverNotice = $true
                        $attemptFailures += "$model`: 프로토콜 오염 복원 후 재시도"
                        continue
                    }
                    $pollutionSameModel = 0
                    $suppressLeftoverNotice = $true
                    break
                }
            }
            # CFG090 Done When 2·3: attempt 종결 인정 — hang 재시도·모델 폴백보다 먼저 판정한다.
            # 완결된 QA를 다른 모델로 다시 돌리지 않는다. 인정되면 outcome을 ok로 승격하고
            # 원래 실패 서명·종료 코드를 보존한 채 attempt 루프를 빠져나간다.
            if ($Stage -eq 'qa' -and ($attemptResult.CompletedAfterArtifacts -or $outcome -notin @('ok', 'approval_required', 'pollution', 'provider_timeout', 'argument_too_long'))) {
                $completion = Resolve-QaAttemptCompletion -Stage $Stage -Outcome $outcome -Attempt $attemptResult -AttemptLog $attemptLog
                if ($completion.Accept) {
                    $originalFailureOutcome = $completion.OriginalOutcome
                    $completionAcknowledged = $true
                    $sealReason = $completion.SealReason
                    $abnormalExitCode = $completion.AbnormalExitCode
                    # 쿼터 소진 사실을 숨기지 않는다 — 원래 실패 outcome을 provider health에 남긴다
                    # (Update-ProviderHealth는 모델 식별자가 catalog에 없으면 no-op이다).
                    if ((Get-Command Update-ProviderHealth -ErrorAction SilentlyContinue) -and $abnormalExitCode -ne $null) {
                        Update-ProviderHealth -Model $model -Outcome $originalFailureOutcome -AttemptLog $attemptLog
                    }
                    if ($abnormalExitCode -ne $null) {
                        Write-Log "⚠️ [qa] 비정상 종료(exit=$abnormalExitCode, 원래 outcome=$originalFailureOutcome)지만 종결 verdict가 신선·pass — 정상 완료로 인정하고 진행 (sealReason=$sealReason)" WARN
                    }
                    $outcome = 'ok'; $exit = 0
                    break
                }
            }
            if ($outcome -eq 'approval_required') {
                $approvalResult = Complete-StageApprovalRequired -Stage $Stage -config $config -Cycle $cycle -AttemptNumber $attemptNumber -Model $model -AttemptLog $attemptLog -LogRel $logRel -qaDispatchedAt $qaDispatchedAt -Evidence $attemptResult.ApprovalEvidence
                if ($approvalResult -is [System.Collections.IDictionary] -and $null -ne $quotaPreempted) { $approvalResult['QuotaPreempted'] = $quotaPreempted }
                if ($null -ne $integrationPushBefore) {
                    $approvalResult['Warnings'] = @(Invoke-IntegrationPushWatch -Before $integrationPushBefore -RepoRoot $RepoRoot)
                }
                return $approvalResult
            }
            if ($outcome -eq 'provider_timeout') {
                $resume = Resume-ProviderTimeout -Stage $Stage -config $config -Cycle $cycle -Attempt $attemptResult -AttemptNumber $attemptNumber -Model $model -AttemptLog $attemptLog -ContinuationCount $continuationCount -LogicalHardLimit $logicalHardLimit -LogicalAbsoluteDeadline $logicalAbsoluteDeadline
                if ($resume.Continue) { $continuationCount = $resume.ContinuationCount; $toolCmd = $resume.ToolCmd; $attemptCmdIsContinuation = $true; continue }
            }
            $fClass = Get-FailureClass -Outcome $outcome
            if ($outcome -eq 'hang' -and $config.Retry -and $attempt -eq 1 -and $fClass -ne 'deterministic') {
                $retry = Prepare-HangRetry -Stage $Stage -config $config -Cycle $cycle -Attempt $attemptResult -AttemptNumber $attemptNumber -Model $model -AttemptLog $attemptLog -LogicalHardLimit $logicalHardLimit -Before $before
                if ($retry.ShouldRetry) {
                    $attempt = 2
                    if ($retry.ToolCmd) { $toolCmd = $retry.ToolCmd }
                    $attemptCmdIsContinuation = $true
                    Write-Log "⚠️ 재시도는 위 상태를 정리하지 않고 그대로 이어서 실행합니다." WARN
                    continue
                }
            }
            break
        }
        if ($outcome -eq 'ok') {
            if ($Stage -eq 'impl' -and $null -ne $implModelFallback -and $null -eq $implModelFallback['usedModel']) {
                if (& $isOpencodeFreeSlot ([string]$model)) { $implModelFallback['usedModel'] = [string]$model }
            }
            break
        }
        $isImplPaidSlot = ($Stage -eq 'impl' -and (& $isOpencodePaidSlot ([string]$model)))
        $isImplFreeSlot = ($Stage -eq 'impl' -and (& $isOpencodeFreeSlot ([string]$model)))
        if ($Stage -eq 'impl' -and $implFailedModelList -notcontains [string]$model) { $implFailedModelList += [string]$model }
        if ($isImplPaidSlot -and $outcome -in @('quota', 'billing')) { $paidQuotaSeen = $true }
        if ($isImplPaidSlot -and $outcome -eq 'unavailable') {
            $paidUnavailableSeen = $true
            if (-not $paidApiKeyExpiredSeen -and $attemptLog) {
                try {
                    $attemptLogAbs = Resolve-RepoPath $attemptLog
                    if (Test-Path -LiteralPath $attemptLogAbs) {
                        $attemptLogText = Get-Content -LiteralPath $attemptLogAbs -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                        if ($attemptLogText -match 'API key has expired') { $paidApiKeyExpiredSeen = $true }
                    }
                } catch { }
            }
        }
        if ($outcome -in @('quota', 'billing')) {
            # CFG140(P2): 무료 슬롯의 쿼터·과금 실패만으로 팀 교체(agy 등)를 시도하지 않는다.
            if (-not $isImplFreeSlot) { $stageQuotaOutcomeSeen = $true }
        } elseif ($Stage -ne 'impl' -or $currentTeamId -ne 'opencode' -or $outcome -ne 'unavailable') {
            # CFG140(R8): 쿼터·과금·unavailable 조합만 팀 교체를 허용한다(noop·hang 등이 섞이면 중단).
            $stageNonQuotaFailureSeen = $true
        }
        if ($outcome -eq 'pollution_restored') {
            # CFG097: 같은 모델 재시도(2회)를 소진했거나 사람 개입 상한(3회)에 도달했다.
            # pollution_restored는 결정론적 실패가 아니므로 원장 1회 상한으로 영구 블록되지 않는다.
            $pollutionReason = Resolve-OutcomeReason -Outcome $outcome
            $attemptFailures += "${model}: $pollutionReason"
            $previousAttemptModel = $model
            $pClass = Get-FailureClass -Outcome $outcome
            $pSig = Get-FailureSignature -FailureClass $pClass -Adapter $config.Adapter -Reason $pollutionReason
            $null = Record-StageAttempt -Stage $Stage -Signature $pSig -FailureClass $pClass
            if ($modelIndex -ge $models.Count) { continue }
            $modelIndex++
            if ($modelIndex -lt $models.Count) {
                if (-not (Ensure-PreviousSlotCleared -Stage $Stage)) { $modelIndex = $models.Count; continue }
                Write-Log "⚠️ [$Stage] $model 에서 $pollutionReason — 다음 모델로 전환: $($models[$modelIndex])" WARN
                Write-KilledLeftover -Before $before -Stage $Stage -Context "$pollutionReason — 모델 전환"
            }
            continue
        }
        $reason = Resolve-OutcomeReason -Outcome $outcome
        $attemptFailures += "${model}: $reason"
        $previousAttemptModel = $model
        if ($outcome -eq 'authentication') {
            # CFG141(P4/R4): 로그인 만료는 같은 계정의 자격증명 문제라 원장·차단 마커를 만들지 않고
            # 팀 전환·모델 폴백 없이 단계를 즉시 끝낸다. 앞 슬롯이 남긴 보류 원장도 기록하지 않는다.
            $stageNonQuotaFailureSeen = $true
            $modelIndex = $models.Count
            continue
        }
        $fClass = Get-FailureClass -Outcome $outcome
        $quotaSwitchable = ($outcome -in @('quota', 'billing') -and $teamSwitchCount -lt 3)
        $sigForRecord = Get-FailureSignature -FailureClass $fClass -Adapter $config.Adapter -Reason $reason
        # CFG139 R1 + CFG140 R1: impl의 unavailable·quota·billing 실패는 이번 호출에서 이어 갈 슬롯이나
        # 팀이 남아 있으면 원장에 적재하지 않고 연속 서명 횟수도 올리지 않는다. 마지막 실패만 적재한다.
        $skipLedgerForImplDestination = $false
        $nextExecutableModelExists = $false
        if ($Stage -eq 'impl' -and $outcome -in @('unavailable', 'quota', 'billing')) {
            for ($lookAhead = $modelIndex + 1; $lookAhead -lt $models.Count; $lookAhead++) {
                $nextCandidate = [string]$models[$lookAhead]
                if (& $isImplFreeBlockedForPaidQuota $Stage $currentTeamId $nextCandidate $paidQuotaSeen $implForceFreeActive) { continue }
                $nextExecutableModelExists = $true
                break
            }
            $teamSwitchPossibleNow = ($stageQuotaOutcomeSeen -and -not $stageNonQuotaFailureSeen -and $teamSwitchCount -lt 3)
            if ($nextExecutableModelExists -or $teamSwitchPossibleNow) { $skipLedgerForImplDestination = $true }
            if ($skipLedgerForImplDestination -and -not $nextExecutableModelExists) {
                $pendingImplLedgerRecord = @{ Signature = $sigForRecord; FailureClass = $fClass }
            }
        }
        if ($skipLedgerForImplDestination -or ($Stage -ne 'impl' -and $quotaSwitchable)) {
            # CFG139 R1: 팀 전환이 가능한 쿼터·과금 실패는 원장 시도 상한에 적재하지 않는다.
            # (같은 팀의 모든 슬롯을 시도하고 팀 전환으로 이어 간다.)
            $lastDeterministicSig = $null
            $consecutiveDeterministicCount = 0
        } else {
            $ledgerClass = $fClass
            $sig = $sigForRecord
            $rec = Record-StageAttempt -Stage $Stage -Signature $sig -FailureClass $ledgerClass

            # CFG024 §6-4: 동일 결정적 실패 서명 2회 연속 시 전역 실패 판정(체인 중단). 로컬 상태 3개를
            # 함께 돌려줘야 해서 인라인 유지(CFG040 결정) — 루프 제어를 도우미로 옮기면 분산 위험이 크다.
            if ($ledgerClass -eq 'deterministic' -and $sig -eq $lastDeterministicSig) {
                $consecutiveDeterministicCount++
                if ($consecutiveDeterministicCount -ge 2) {
                    Write-Log "⚠️ [$Stage] 동일 결정적 실패 서명($sig) 연속 2회 발생 — 전역 실패로 판정하고 체인 즉시 중단" WARN
                    $modelIndex = $models.Count
                    continue
                }
            } elseif ($fClass -eq 'deterministic') {
                $lastDeterministicSig = $sig
                $consecutiveDeterministicCount = 1
            }
        }

        # CFG138(R1): argument_too_long은 프롬프트가 원인이므로 폴백 없이 즉시 중단한다.
        # provider timeout / pollution / unknown / argument_too_long 은 모델 폴백 없이 현재 cycle 종료
        if ($outcome -in @('provider_timeout', 'unknown', 'pollution', 'argument_too_long')) { $modelIndex = $models.Count; continue }
        $modelIndex++
        if ($modelIndex -lt $models.Count) {
            if (-not (Ensure-PreviousSlotCleared -Stage $Stage)) { $modelIndex = $models.Count; continue }
            Write-Log "⚠️ [$Stage] $model 에서 $reason — 다음 모델로 전환: $($models[$modelIndex])" WARN
            Write-KilledLeftover -Before $before -Stage $Stage -Context "$reason — 모델 전환"
        }
    }

    # CFG142: Go 대체 리뷰가 pass가 아닌 verdict(반려·손상)를 남겼으면 아래 두 생략 경로 모두 그 결과를 덮지 않는다.
    $goReviewLeftVerdict = $false
    if ($goReviewQaActive -and $config.VerdictFile) {
        $goVerdictAbs = Resolve-RepoPath ([string]$config.VerdictFile)
        if (Test-Path -LiteralPath $goVerdictAbs) {
            $goVerdictValue = $null
            try { $goVerdictValue = [string](Get-Content -LiteralPath $goVerdictAbs -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop).verdict } catch { }
            $goReviewLeftVerdict = ($goVerdictValue -ne 'pass')
        }
    }

    # CFG139 P3: 단계 안에서 쿼터 사유로 모든 슬롯이 실패하면 그 팀을 out으로 두고 다시 계산한다(최대 3회).
    $canTrySwitch = ($outcome -notin @('ok', 'authentication') -and $stageQuotaOutcomeSeen -and -not $stageNonQuotaFailureSeen -and $teamSwitchCount -lt 3 -and -not $goReviewLeftVerdict)
    if ($canTrySwitch) {
        $currentTeam = if ($config.ContainsKey('Team')) { [string]$config.Team } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($currentTeam)) {
            $outTeamKey = if ($currentTeam -eq 'opencode') { 'opencode-go' } else { $currentTeam }
            $overrideStates = @{}
            foreach ($prevOutKey in $stageTeamOutOverrides.Keys) { $overrideStates[$prevOutKey] = $stageTeamOutOverrides[$prevOutKey] }
            $overrideStates[$outTeamKey] = 'out'
            $switchApplied = $false
            try {
                $switchDefaultImpl = Get-DefaultImplTeamFromRoute -Config $script:ProfileConfig
                $switchCtx = Get-TeamQuotaPlanContext -PacketPath $stagePacketPath -ProfileConfig $script:ProfileConfig -StageConfig $StageConfig -ProviderHealthPath $script:ProviderHealthPath -RuntimeRoleBinding $script:RuntimeRoleBinding -DefaultImplTeam $switchDefaultImpl -OverrideStates $overrideStates -Now (Get-Date) -AllowGoReviewQuery:($Stage -eq 'qa' -and -not $DryRun)
                $switchStagePlan = $switchCtx.Plan.Stages.$Stage
                if ($Stage -in @('qa','integration') -and $switchCtx.Plan.Stages.integration.Action -eq 'wait') {
                    return @{ Success = $false; FinalPending = $true; FailureReason = '최종 대기' }
                }
                if ($null -ne $switchStagePlan -and $switchStagePlan.Action -eq 'run') {
                    $beforeSwitchAdapter = [string]$config.Adapter
                    $switchApply = Set-StageTeamPlanConfig -Stage $Stage -TeamPlan $switchCtx.Plan -StageConfig $StageConfig -ProfileConfig $script:ProfileConfig -PipelineRouting $script:PipelineRouting -RepoRoot $RepoRoot -StateDetails $switchCtx.Details -ForceFreeModel:([bool]$script:ForceFreeModel)
                    $switchGoReview = ($Stage -eq 'qa' -and $switchStagePlan.Reason -eq 'go-review-substitute' -and -not $switchApply.Blocked)
                    if ($switchApply.Applied -and ($switchApply.Reassignment -or $switchGoReview)) {
                        $stageTeamOutOverrides = $overrideStates
                        $teamSwitchCount++
                        if ($switchApply.Reassignment) { $script:StageTeamReassignments += @($switchApply.Reassignment) }
                        $switchTo = if ($switchApply.Reassignment) { [string]$switchApply.Reassignment.to } else { [string]$config.Team }
                        try { Record-ChainRuntime -Stage $Stage -Model $model -Status 'quota_exhausted' -Reason ("quota team switch {0} -> {1}" -f $currentTeam, $switchTo) -Adapter $beforeSwitchAdapter -Team $currentTeam } catch { }
                        if ($switchApply.Reassignment) {
                            Write-Log ("쿼터 팀 전환({0}/3): {1} {2} → {3} ({4})" -f $teamSwitchCount, $Stage, $switchApply.Reassignment.from, $switchApply.Reassignment.to, $switchApply.Reassignment.reason) INFO
                        } else {
                            Write-Log ("쿼터 팀 전환({0}/3): {1} {2} → {3}" -f $teamSwitchCount, $Stage, $currentTeam, $switchTo) INFO
                        }
                        if ($switchGoReview) {
                            $goReviewQaActive = $true
                            if ($switchApply.PSObject.Properties['GoReviewModel'] -and $switchApply.GoReviewModel) { $goReviewQaModel = [string]$switchApply.GoReviewModel }
                            elseif ($switchStagePlan.PSObject.Properties['ReviewModel']) { $goReviewQaModel = [string]$switchStagePlan.ReviewModel }
                            Write-Log "⚠️ [qa] Go 리뷰 대체 — 구현에 쓰지 않은 Go 모델($goReviewQaModel)로 QA를 수행합니다" WARN
                        } else {
                            $goReviewQaActive = $false
                            $goReviewQaModel = $null
                        }
                        $lastDeterministicSig = $null
                        $consecutiveDeterministicCount = 0
                        $attemptFailures = @()
                        $outcome = $null
                        $exit = $null
                        $stageQuotaOutcomeSeen = $false
                        $stageNonQuotaFailureSeen = $false
                        $previousAttemptModel = $null
                        $implModelFallback = $null
                        $pendingImplLedgerRecord = $null
                        $switchApplied = $true
                    }
                } elseif ($null -ne $switchStagePlan -and $switchStagePlan.Action -eq 'skip' -and $Stage -eq 'qa') {
                    # R3: 생략 근거 기록 전 Go 대체 판정 함수는 위 Get-TeamQuotaPlanContext 안에서 이미 호출됐다.
                    $null = Set-PacketQaQuotaSkipEvidence -PacketPath $stagePacketPath -TaskId $TaskId -LogDir $LogDir -TeamStates $switchCtx.States -ImplTeams @($switchCtx.Plan.Stages.impl.Teams)
                    Write-Log '⚠️ [qa] QA 생략 — 쿼터 소진 (모든 QA 팀 소진)' WARN
                    return @{ Success = $true; FailureReason = $null; QaDispatchedAt = $qaDispatchedAt; CycleId = $cycle.Id; QaSkipped = $true; VerifyPassed = $true; QuotaPreempted = $quotaPreempted; Warnings = @() }
                } else {
                    if ($null -ne $switchStagePlan) {
                        Write-Log ("⚠️ [{0}] 팀 전환 후보 없음(action={1}, reason={2}) — 더 이상 전환하지 않음" -f $Stage, $switchStagePlan.Action, $switchStagePlan.Reason) WARN
                    }
                }
            } catch {
                if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "팀 전환 재계산 실패: $($_.Exception.Message)" WARN }
            }
            if ($switchApplied) { continue }
        }
    }
    # A substitute review that could not finish (outage, hang, timeout, crash) must not block the original
    # quota-skip path.
    if ($goReviewQaActive -and -not $goReviewLeftVerdict -and $outcome -notin @('ok','pollution') -and -not $DryRun -and (Ensure-PreviousSlotCleared -Stage $Stage)) {
        Write-Log "⚠️ [qa] Go 대체 리뷰를 마치지 못해($outcome) 기존 동작대로 QA를 생략합니다 (시도별 사유: $($attemptFailures -join '; '))" WARN
        if ($outcome -in @('hang','timeout')) { Write-KilledLeftover -Before $before -Stage $Stage -Context 'Go 대체 리뷰 강제 종료' }
        $skipStates = $stageTeamPlanContext.States.Clone()
        foreach ($key in $stageTeamOutOverrides.Keys) { $skipStates[$key] = $stageTeamOutOverrides[$key] }
        if ($stageQuotaOutcomeSeen) { $skipStates['opencode-go'] = 'out' }
        $null = Set-PacketQaQuotaSkipEvidence -PacketPath $stagePacketPath -TaskId $TaskId -LogDir $LogDir -TeamStates $skipStates -ImplTeams @($stageTeamPlanContext.Plan.Stages.impl.Teams)
        return @{ Success = $true; QaDispatchedAt = $qaDispatchedAt; CycleId = $cycle.Id; QaSkipped = $true; VerifyPassed = $true; Warnings = @() }
    }
    if ($outcome -notin @('ok', 'authentication') -and $null -ne $pendingImplLedgerRecord) {
        $null = Record-StageAttempt -Stage $Stage -Signature $pendingImplLedgerRecord.Signature -FailureClass $pendingImplLedgerRecord.FailureClass
    }
    break
    }

    # CFG136(R5): Auto Push: false 패킷이면 Integration 전후 @{u}를 비교해 push 발생을 WARN·요약 경고로 남긴다.
    $stageWarnings = @()
    if ($Stage -eq 'integration' -and $integrationPushRestricted -and $null -ne $integrationPushBefore) {
        if (Get-Command Invoke-IntegrationPushWatch -ErrorAction SilentlyContinue) {
            $stageWarnings = @(Invoke-IntegrationPushWatch -Before $integrationPushBefore -RepoRoot $RepoRoot)
        }
    }

    $failure = Complete-StageFailure -Stage $Stage -Cycle $cycle -Outcome $outcome -AttemptFailures $attemptFailures -Before $before -Model $model -LogRel $logRel -qaDispatchedAt $qaDispatchedAt -ImplModelFallback $implModelFallback
    if ($null -ne $failure) {
        if ($failure -is [System.Collections.IDictionary]) {
            if ($null -ne $quotaPreempted) { $failure['QuotaPreempted'] = $quotaPreempted }
            $failure['Warnings'] = @($stageWarnings)
        } else {
            $failure | Add-Member -NotePropertyName 'Warnings' -NotePropertyValue @($stageWarnings) -Force
        }
        return $failure
    }
    $exitFailure = Complete-StageExitFailure -Stage $Stage -Cycle $cycle -Exit $exit -LogRel $logRel -Model $model -qaDispatchedAt $qaDispatchedAt -ImplModelFallback $implModelFallback
    if ($null -ne $exitFailure) {
        if ($exitFailure -is [System.Collections.IDictionary]) {
            if ($null -ne $quotaPreempted) { $exitFailure['QuotaPreempted'] = $quotaPreempted }
            $exitFailure['Warnings'] = @($stageWarnings)
        } else {
            $exitFailure | Add-Member -NotePropertyName 'Warnings' -NotePropertyValue @($stageWarnings) -Force
        }
        return $exitFailure
    }

    $verifyResult = Invoke-VerifyGate -Stage $Stage
    if (-not $verifyResult.Success) {
        # CFG042 완료 정리 경계 ①: Integration이 검증 게이트를 통과하지 못하면 파이프라인 완료 정리
        # (⑤ 체크·router DONE·아카이브 이동·완료 커밋 메시지)를 금지한다. 패킷은 미완료 상태로 남아
        # 오케스트레이터가 실패를 전제로 재진행해야 한다 — 이 경계 이전에 완료를 주장하는 정리는 없어야 한다.
        if ($Stage -eq 'integration') {
            Write-Log '⛔ [integration] 검증 실패 — 완료 정리 금지 (⑤ 체크·router DONE·아카이브·완료 커밋 불가, 패킷 미완료 유지)' ERROR
        }
        $failReason = $verifyResult.FailureReason
        if ($verifyResult.Retried) { $failReason = "$failReason (auto-retry also failed)" }
        Write-StageState -Stage $Stage -Cycle $cycle.Id -State 'failed' -ProcessId $PID -EvidencePaths @($logRel) -Reason $failReason -Model $model
        Record-ChainRuntime -Stage $Stage -Model $model -Status 'failed' -Reason $failReason -Adapter $config.Adapter -Team ([string]$config.Team) -ImplModelFallback $implModelFallback
        return @{ Success = $false; FailureReason = $failReason; QaDispatchedAt = $qaDispatchedAt; CycleId = $cycle.Id; VerifyPassed = $false; IntegrationVerdict = $null; QuotaPreempted = $quotaPreempted; Warnings = @($stageWarnings) }
    }

    # CFG131(P2): verify를 통과했어도 Integration은 이번 attempt에서 새로 쓴 verdict='pass'가 있어야
    # 성공이다. 차단되면 Success=$false를 반환해 호출부가 ⑤ 자동 체크·라우터 갱신(완료 정리)을 하지 않는다.
    $integrationVerdict = $null
    if ($Stage -eq 'integration') {
        $gateStartedAt = $logicalStartedAt
        if ($null -ne $lastAttemptStartedAt) {
            $gateStartedAt = $lastAttemptStartedAt
        } else {
            Write-Log '⚠️ [integration] attempt 시작 시각을 확보하지 못해 논리 시작 시각으로 verdict 신선도를 판정합니다' WARN
        }
        $verdictRel = if ($config.ContainsKey('VerdictFile')) { [string]$config.VerdictFile } else { '' }
        $findingsRel = if ($config.ContainsKey('FindingsFile')) { [string]$config.FindingsFile } else { '' }
        $verdictAbs = if ([string]::IsNullOrWhiteSpace($verdictRel)) { '' } else { Resolve-RepoPath $verdictRel }
        $findingsAbs = if ([string]::IsNullOrWhiteSpace($findingsRel)) { '' } else { Resolve-RepoPath $findingsRel }
        $gate = Test-IntegrationVerdictGate -VerdictPath $verdictAbs -FindingsPath $findingsAbs -StartedAt $gateStartedAt
        foreach ($gateWarning in @($gate.Warnings)) { if ($gateWarning) { Write-Log $gateWarning WARN } }
        $integrationVerdict = @{ verdict = $null; reason = [string]$gate.Reason; fresh = $false }
        if (-not [string]::IsNullOrWhiteSpace($verdictAbs) -and (Test-Path -LiteralPath $verdictAbs)) {
            $isVerdictFresh = $false
            try {
                $verdictItem = Get-Item -LiteralPath $verdictAbs -ErrorAction Stop
                $isVerdictFresh = ($gateStartedAt -eq [datetime]::MinValue) -or ($verdictItem.LastWriteTimeUtc -ge $gateStartedAt.ToUniversalTime())
                $verdictObj = Get-Content -LiteralPath $verdictAbs -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                if ($null -ne $verdictObj -and $verdictObj -is [pscustomobject]) {
                    $verdictReason = if (-not $isVerdictFresh) { [string]$gate.Reason } elseif (-not [string]::IsNullOrWhiteSpace([string]$verdictObj.reason)) { [string]$verdictObj.reason } else { [string]$gate.Reason }
                    $integrationVerdict = @{ verdict = [string]$verdictObj.verdict; reason = $verdictReason; fresh = $isVerdictFresh }
                } else {
                    $integrationVerdict = @{ verdict = $null; reason = [string]$gate.Reason; fresh = $isVerdictFresh }
                }
            } catch {
                $integrationVerdict = @{ verdict = $null; reason = [string]$gate.Reason; fresh = $isVerdictFresh }
            }
        }
        if (-not $gate.Pass) {
            $failReason = "integration verdict blocked: $($gate.Reason)"
            Write-Log "⛔ [integration] Integration verdict 미통과 — 완료 정리 금지 ($($gate.Reason))" ERROR
            Write-StageState -Stage $Stage -Cycle $cycle.Id -State 'failed' -ProcessId $PID -EvidencePaths @($logRel) -Reason $failReason -Model $model
            Record-ChainRuntime -Stage $Stage -Model $model -Status 'failed' -Reason $failReason -Adapter $config.Adapter -Team ([string]$config.Team)
            return @{ Success = $false; FailureReason = $failReason; QaDispatchedAt = $qaDispatchedAt; CycleId = $cycle.Id; VerifyPassed = $true; IntegrationVerdict = $integrationVerdict; IntegrationVerdictBlocked = $true; QuotaPreempted = $quotaPreempted; Warnings = @($stageWarnings) }
        }
    }

    # CFG017: 이전 승인 대기 상태가 fresh cycle 성공 시 resolved로 해소된다 (qa는 verdict 통과 후 별도 해소).
    if ($Stage -ne 'qa') { Resolve-ApprovalRecords -Stage $Stage -ResolvingCycle $cycle.Id }
    Warn-UnchangedTree -Stage $Stage -Before $before

    $successReason = 'stage succeeded and verify passed'
    if ($verifyResult.Retried -and $verifyResult.RetryRecovered) {
        $successReason = 'stage succeeded and verify passed (auto-retry after spurious failure)'
    }
    if ($completionAcknowledged) {
        # CFG090: 원래 실패 outcome을 기록에 남겨 쿼터 소진 사실을 숨기지 않는다.
        $successReason += " [CFG090 accepted after abnormal termination: original outcome=$originalFailureOutcome exit=$abnormalExitCode]"
    }
    Write-Log "✅ [$Stage] 성공 + 검증 통과" SUCCESS
    # CFG042 완료 정리 경계 ②: Integration이 검증 게이트를 통과한 이 지점에 이르러서야 완료 정리
    # (⑤ 체크·router DONE·아카이브 이동·완료 커밋·push)가 허용된다. 이 경계 앞에서는 할 수 없다.
    if ($Stage -eq 'integration') {
        Write-Log '✅ [integration] 검증 성공 — 완료 정리 허용 (⑤ 체크·router DONE·아카이브·완료 커밋 가능)' INFO
    }
    Write-StageState -Stage $Stage -Cycle $cycle.Id -State 'completed' -ProcessId $PID -EvidencePaths @($logRel) -Reason $successReason -Model $model
    Record-ChainRuntime -Stage $Stage -Model $model -Status 'success' -Reason $successReason -Adapter $config.Adapter -Team ([string]$config.Team) -ImplModelFallback $implModelFallback
    # CFG142 R5: Go 대체 QA가 정상 종료하면 같은 팀 모델 QA 근거 파일을 남긴다(⑤ 프롬프트·push 감시 공용).
    if ($Stage -eq 'qa' -and $goReviewQaActive -and -not $DryRun -and (Get-Command Set-SameTeamQaEvidence -ErrorAction SilentlyContinue)) {
        try {
            $sameTeamImplTeams = @()
            $sameTeamImplModels = @()
            $implEntryForEvidence = $null
            if (Get-Command Get-ChainRuntimeImplEntry -ErrorAction SilentlyContinue) { $implEntryForEvidence = Get-ChainRuntimeImplEntry }
            if ($null -ne $implEntryForEvidence) {
                if ($implEntryForEvidence.PSObject.Properties['contributingTeams'] -and $null -ne $implEntryForEvidence.contributingTeams) {
                    $sameTeamImplTeams = @($implEntryForEvidence.contributingTeams | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                }
                if ($implEntryForEvidence.PSObject.Properties['contributingModels'] -and $null -ne $implEntryForEvidence.contributingModels) {
                    $sameTeamImplModels = @($implEntryForEvidence.contributingModels)
                }
            }
            if ($sameTeamImplTeams.Count -eq 0 -and $null -ne $stageTeamPlanContext -and $null -ne $stageTeamPlanContext.Plan) {
                $planImplTeams = @($stageTeamPlanContext.Plan.Stages.impl.Teams | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                if ($planImplTeams.Count -gt 0) { $sameTeamImplTeams = @($planImplTeams) }
            }
            $evidenceModel = $model
            if ([string]::IsNullOrWhiteSpace([string]$evidenceModel)) { $evidenceModel = $goReviewQaModel }
            $null = Set-SameTeamQaEvidence -TaskId $TaskId -LogDir $LogDir -QaCycle $cycle.Id -ReviewModel ([string]$evidenceModel) -ImplTeams $sameTeamImplTeams -ImplModels $sameTeamImplModels
        } catch {
            Write-Log "⚠️ [qa] 같은 팀 QA 근거 파일 기록 실패(무시): $($_.Exception.Message)" WARN
        }
    }
    if ($Stage -eq 'integration') {
        try {
            $finalPendingPath = Resolve-RepoPath "$LogDir/$TaskId-final-pending.json"
            if (Test-Path -LiteralPath $finalPendingPath) { Remove-Item -LiteralPath $finalPendingPath -Force -ErrorAction SilentlyContinue }
        } catch { }
    }
    return @{ Success = $true; FailureReason = $null; QaDispatchedAt = $qaDispatchedAt; CycleId = $cycle.Id; SealReason = $sealReason; AbnormalExitCode = $abnormalExitCode; VerifyPassed = $true; IntegrationVerdict = $integrationVerdict; QuotaPreempted = $quotaPreempted; Warnings = @($stageWarnings) }
}

function Test-LiveStageActivity {
    param([string]$TargetTaskId = $TaskId, [string[]]$StagesToCheck = @('impl','qa','integration'))
    $target = if ([string]::IsNullOrWhiteSpace($TargetTaskId)) { $TaskId } else { $TargetTaskId }
    $live = @()
    foreach ($s in $StagesToCheck) {
        $lock = Read-DispatchLock $s
        if ($lock -and $lock.Alive) { $live += "[$s] 살아있는 락 PID $($lock.ProcId)" }
        $leasePath = Resolve-RepoPath "$LogDir/$target-stage-state.json"
        if (Test-Path -LiteralPath $leasePath) {
            try {
                $lease = Get-Content -LiteralPath $leasePath -Raw -Encoding UTF8 | ConvertFrom-Json
            } catch { $lease = $null }
            if ($lease -and [string]$lease.stage -eq $s -and [string]$lease.state -match '^(starting|running)$') {
                try {
                    $heartbeat = ([datetime]$lease.heartbeatAt).ToUniversalTime()
                    $fresh = (([datetime]::UtcNow) - $heartbeat).TotalSeconds -lt 600
                } catch { $fresh = $false }
                if ($fresh) {
                    # CFG087: heartbeat가 신선해도 lease PID가 죽어 있으면 살아 있다고 보지 않는다.
                    # PID가 0이거나 없으면(구 스키마·수동 기록) 기존 heartbeat 판정을 그대로 쓴다.
                    # PID 재사용으로 다른 프로세스가 같은 PID를 받은 경우는 heartbeat 판정과 동등하다.
                    $leasePid = 0
                    $leasePidKnown = [int]::TryParse([string]$lease.pid, [ref]$leasePid) -and $leasePid -gt 0
                    $leasePidAlive = (-not $leasePidKnown) -or ($null -ne (Get-Process -Id $leasePid -ErrorAction SilentlyContinue))
                    if ($leasePidAlive) { $live += "[$s] 살아있는 running lease cycle $($lease.cycle) PID $($lease.pid)" }
                }
            }
        }
    }
    if ($live.Count -eq 0) { return $null }
    return ($live -join ', ')
}

function Invoke-ManualStageTermination {
    param([string]$Stage, [switch]$Complete, [string]$ReasonText)
    if (-not $Stage -or @('impl','qa','integration') -notcontains $Stage) {
        Write-Log '오류: 수동 완료/중단은 -Stage impl|qa|integration 과 함께 사용하세요.' ERROR
        return 1
    }
    # 살아 있는 실행이 있으면 종결하지 않는다 — 사용자 개입이라도 실제 진행 중 lease를 덮어쓰지 않는다.
    $live = Test-LiveStageActivity
    if ($live) {
        Write-Log "⛔ [수동종결] 살아 있는 실행이 있어 lease를 종결하지 않습니다: $live" ERROR
        Write-Log '수동 완료/중단은 실행이 종료된 뒤(또는 만료된 lease)에만 사용 가능합니다. 실행이 끝나기를 기다리거나 해당 세션을 정리하세요.' ERROR
        return 1
    }
    $statePath = Resolve-RepoPath "$LogDir/$TaskId-stage-state.json"
    $cycle = 1
    $evidence = @()
    try {
        if (Test-Path -LiteralPath $statePath) {
            $prev = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([string]$prev.stage -eq $Stage) {
                $c = 0
                if ([int]::TryParse([string]$prev.cycle, [ref]$c)) { $cycle = $c }
                foreach ($e in @($prev.evidencePaths)) { if (-not [string]::IsNullOrWhiteSpace([string]$e)) { $evidence += [string]$e } }
            }
        }
    } catch { }
    $target = if ($Complete) { 'completed' } else { 'failed' }
    $detail = if ([string]::IsNullOrWhiteSpace($ReasonText)) { '' } else { " — $ReasonText" }
    $reason = if ($Complete) { "수동 완료 — 사용자 권한으로 단계 실행 종결$detail" } else { "수동 중단 — 사용자 권한으로 실행 중단$detail" }
    Write-StageState -Stage $Stage -Cycle $cycle -State $target -ProcessId $PID -EvidencePaths $evidence -Reason $reason -Model $null -ManualIntervention
    # BH-BL-138: 수동 완료한 단계의 실패 마커가 남으면 Resolve-PipelineStartStage가 그 단계로 되감아
    # -Chain이 끝난 단계를 다시 실행한다. lease 기록 뒤에 해소하고, 수동 중단은 실패 증거이므로 남긴다.
    if ($Complete) { Clear-FailureMarker -Stage $Stage }
    $mark = if ($Complete) { '✅' } else { '❌' }
    Write-Log "$mark [$Stage] 수동 $(if ($Complete) { '완료' } else { '중단' }) — terminal lease '$target' 기록 (cycle $cycle, reason: $reason)" SUCCESS
    return 0
}

function Invoke-DispatcherCleanup {
    if ($script:CleanupStarted) { return }
    $script:CleanupStarted = $true
    try {
        if ($script:ActiveChildProcessId) {
            if ($script:ActiveChildStage -eq 'integration') {
                Write-Log "⚠️ dispatcher interruption left integration PID $script:ActiveChildProcessId running; do not kill a commit/push stage automatically." WARN
            } else {
                Stop-ProcessTree $script:ActiveChildProcessId
                Write-Log "dispatcher interruption stopped child process tree PID $script:ActiveChildProcessId" WARN
            }
        }
    } finally {
        if ($script:ActiveLockStage) { Exit-DispatchLock -Stage $script:ActiveLockStage }
    }
}

# CFG105 Done When 2: 체인이 integration 성공으로 끝난 뒤에도 DONE 패킷이 packets/에 남아 있으면
# 관찰 경고를 남긴다. 판정·경고 로직은 기존 check-packet-archive.ps1을 재사용하며(게이트를 막지
# 않도록 관찰 모드로만 실행), 이 경고는 종료 코드에 영향을 주지 않는다(경고 1건).
function Write-PostChainArchiveWarning {
    param([string]$RepoRoot, [string]$CheckerPath)
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return }
    if ([string]::IsNullOrWhiteSpace($CheckerPath)) {
        foreach ($candidate in @((Join-Path $RepoRoot 'scripts\check-packet-archive.ps1'), (Join-Path $RepoRoot 'global\harness\check-packet-archive.ps1'))) {
            if (Test-Path -LiteralPath $candidate) { $CheckerPath = $candidate; break }
        }
    }
    if (-not $CheckerPath -or -not (Test-Path -LiteralPath $CheckerPath)) { return }
    try {
        $output = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $CheckerPath -RepoRoot $RepoRoot 2>&1)
    } catch {
        Write-Log "DONE 패킷 잔존 검사 실행 실패(무시): $($_.Exception.Message)" WARN
        return
    }
    $lines = @($output | ForEach-Object { $_.ToString() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -gt 0) {
        Write-Log ("⚠️ [integration] 완료 정리 경고 — DONE 패킷이 packets/에 남아 있습니다(archive/로 이동 권장, 관찰 전용; 게이트 비차단): " + ($lines -join ' | ')) WARN
    }
}

function Invoke-StageWithLock {
    param([string]$Stage, [string]$PromptOverride, [bool]$CheckPipelineBefore, [string]$CheckPipelinePacket)
    if ($DryRun) { return (Dispatch-Stage -Stage $Stage -PromptOverride $PromptOverride) }
    # 락 획득 실패는 이 작업의 실패가 아니라 "지금은 때가 아님"이므로 마커를 남기지 않는다.
    if (-not (Enter-DispatchLock -Stage $Stage -PacketPath $CheckPipelinePacket)) { return $false }
    try {
        $scopeSnapshot = Get-ChangedFileSnapshot
        if ($CheckPipelineBefore) { Test-RequestedPipelineStage -Stage $Stage -PacketPath $CheckPipelinePacket }
        # 성공/실패 어느 쪽이든 마커 상태를 확정한다 — 실패는 다음 실행까지 눈에 남고, 성공은 즉시 지운다.
        $result = Dispatch-Stage -Stage $Stage -PromptOverride $PromptOverride
        $cycleId = if ($result.CycleId) { [int]$result.CycleId } else { 0 }
        # CFG141(R1): 로그인 만료는 원장·합성 verdict를 만들지 않는다.
        if (-not $result.QaSkipped -and -not $result.FinalPending -and $result.Outcome -ne 'authentication') {
            Write-SyntheticQaVerdict -Stage $Stage -Result $result -CycleNumber $cycleId
            Ensure-QaLedger -Stage $Stage -Result $result
        }
        if ($result.Success) {
            # CFG105: ⑤ Integration이 완료 정리로 패킷을 packets/에서 archive/로 옮겼을 수 있다.
            # 고정 경로를 재해석해 후처리(⑤ 자동 체크·라우터 행 갱신·Scope 이탈 판정)가 이동 후에도
            # 같은 패킷을 찾도록 한다.
            $CheckPipelinePacket = Resolve-PacketPathForPostProcessing -PacketPath $CheckPipelinePacket
            Test-PipelineStageUpdated -Stage $Stage -PacketPath $CheckPipelinePacket
            # CFG079: 단계 성공 시 라우터 행의 "다음 단계"·갱신일을 하네스가 직접 갱신 — 에이전트 기탁 누락 방지.
            # CFG096: 라벨의 담당팀은 해석된 어댑터(런타임 > 정적 라우팅)에서 유도한다.
            Update-RouterRowAfterStage -Stage $Stage -PacketPath $CheckPipelinePacket -Adapter (Resolve-RouterLabelAdapter -Stage $Stage)
            if ($Stage -ne 'integration') {
                Clear-FailureMarker -Stage $Stage
            }
            $drift = Get-ScopeDriftWarnings -PacketPath $CheckPipelinePacket -BeforeSnapshot $scopeSnapshot
            if ($drift.Count -gt 0) {
                Write-Log "⚠️ [$Stage] Scope 범위 이탈 감지 — 선언된 Scope paths 밖 파일 변경: $($drift -join ', ')" WARN
            }
            # CFG088: ⑤의 모든 성공 후처리까지 끝난 뒤에만 같은 TaskId의 실패 마커를 정리한다.
            # 이보다 앞에서 지우면 scope drift 확인 등이 예외로 끝나 최종 실패가 된 경우에도
            # impl/qa 증거가 이미 사라져 "⑤ 실패 시 미정리" 계약을 깨뜨린다.
            if ($Stage -eq 'integration') {
                $clearedMarkers = @(Clear-TaskFailureMarkers -Stages @('impl', 'qa', 'integration'))
                if ($clearedMarkers.Count -gt 0) {
                    Write-Log "🧹 [integration] 성공 — 이전 단계 실패 마커 정리: $($clearedMarkers -join ', ')" INFO
                }
            }
        }
        elseif ($result.Outcome -eq 'approval_required') {
            # CFG017: 승인 대기는 failure 마커를 남기지 않는다 — 승인 기록 파일 자체가 상태·감사 증거다.
            # 자동 재시도 계기가 될 만한 "실패" 흔적을 남기지 않기 위함이다.
            Write-Log "[$Stage] 승인 대기 — failure 마커 대신 승인 기록이 상태를 나타냅니다 ($($result.ApprovalPath))" INFO
        }
        elseif ($result.FinalPending) {
            # CFG139 P6: 최종 대기는 실패가 아니다 — 실패·차단 마커를 만들지 않고 시도 횟수도 소비하지 않는다.
            Write-Log "[$Stage] 최종 대기(final_pending) — failure 마커 없이 종료합니다" INFO
        }
        else {
            # CFG131(P4): verdict가 blocked/missing/stale이어도 에이전트가 이미 ⑤를 체크했거나 패킷을
            # archive/로 옮겼을 수 있다. 하네스는 그 산출물을 되돌리지 않는다 — 대신 수동 확인을 남긴다.
            if ($Stage -eq 'integration') {
                try {
                    $postPacket = Resolve-PacketPathForPostProcessing -PacketPath $CheckPipelinePacket
                    $manualCheck = $false
                    if ($postPacket -and ($postPacket -ne $CheckPipelinePacket -or $postPacket -match '[/\\]archive[/\\]')) { $manualCheck = $true }
                    if ($postPacket) {
                        $CheckPipelinePacket = $postPacket
                        $postStatus = Get-PacketPipelineStatus -PacketPath $postPacket
                        $stage5 = @($postStatus.Items | Where-Object { [int]$_.Index -eq 5 -and $_.Checked })
                        if ($stage5.Count -gt 0) { $manualCheck = $true }
                    }
                    if ($manualCheck) {
                        Write-Log "⚠️ [integration] verdict 미통과인데 ⑤ 체크/아카이브 이동이 이미 됨 — 수동 확인 필요: $postPacket" WARN
                    }
                } catch { }
            }
            Write-FailureMarker -Stage $Stage -Reason $result.FailureReason
        }
        return $result
    } catch {
        Write-FailureMarker -Stage $Stage -Reason "예외: $($_.Exception.Message)"
        throw
    } finally {
        # CFG092(CFG-BL-076 (a)): 성공 후처리나 예외가 패킷 손상 때문에 실패해도 반드시 검사한다.
        # 반환 객체가 호출자의 stage result에 섞이지 않도록 출력도 명시적으로 버린다.
        if (Get-Command Test-PacketCorruption -ErrorAction SilentlyContinue) {
            $null = Test-PacketCorruption -PacketPath $CheckPipelinePacket -Stage $Stage -TaskId $TaskId
        }
        Exit-DispatchLock -Stage $Stage
    }
}

function Resolve-DispatchPlan {
    param(
        [Parameter(Mandatory=$false)][string]$TaskId,
        [Parameter(Mandatory=$false)][string]$Stage,
        [Parameter(Mandatory=$false)][string]$Prompt,
        [Parameter(Mandatory=$false)][string]$Model,
        [Parameter(Mandatory=$false)][switch]$Chain,
        [Parameter(Mandatory=$false)][switch]$DryRun,
        [Parameter(Mandatory=$false)][switch]$SkipVerdictGate,
        # CFG121(B-3): 체인 프리플라이트 verify 생략 — 환경성 verify 실패를 이미 해소·재검증한 뒤
        # 이번 실행만 건너뛸 때 사용한다(기본 off). standalone 단일 Stage 디스패치는 영향이 없다.
        [Parameter(Mandatory=$false)][switch]$SkipPreflightVerify,
        [Parameter(Mandatory=$false)][switch]$ForceFreeModel,
        [Parameter(Mandatory=$false)][switch]$ResetStageLedger,
        [Parameter(Mandatory=$false)][string]$ResetReason,
        [Parameter(Mandatory=$false)][switch]$ManualComplete,
        [Parameter(Mandatory=$false)][switch]$ManualAbort,
        [Parameter(Mandatory=$false)][switch]$ChallengeReview,
        [Parameter(Mandatory=$false)][switch]$ResealQaVerdict,
        [Parameter(Mandatory=$false)][switch]$ClearFinalPending,
        # CFG091(CFG-BL-071 (b)): 최초 봉인이 누락된 유효 QA verdict를 사후 봉인하는 관리자 액션.
        [Parameter(Mandatory=$false)][switch]$SealQaVerdict,
        # CFG134(P4/R6): QA verdict=blocked를 사용자 결정으로 해제하는 사람 전용 관리자 액션.
        # -Reason 필수. 구현·QA 에이전트 프롬프트에 안내하지 않는다.
        [Parameter(Mandatory=$false)][switch]$AcceptBlockedQaVerdict,
        # CFG093(CFG-BL-074): 사람이 설정하는 공급자 쿨다운 관리자 액션.
        [Parameter(Mandatory=$false)][switch]$MarkProviderCooldown,
        [Parameter(Mandatory=$false)][switch]$ClearProviderCooldown,
        [Parameter(Mandatory=$false)][string]$Principal,
        [Parameter(Mandatory=$false)][string]$Until,
        [Parameter(Mandatory=$false)][string]$Reason,
        [Parameter(Mandatory=$false)][hashtable]$StageConfig,
        [Parameter(Mandatory=$false)][string]$RepoRoot,
        [Parameter(Mandatory=$false)][string]$ProfileModule,
        [Parameter(Mandatory=$false)][string]$ProfileConfigPath
    )

    # ── CFG139: 최종 대기 표시 해제 스위치 ───────────────────────────────────
    if ($ClearFinalPending) {
        if ($Chain -or $Stage) {
            Write-Log '오류: -ClearFinalPending은 -Chain/-Stage와 함께 사용할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ClearFinalPending cannot be combined with Chain or Stage' }
        }
        if ($ResetStageLedger -or $ManualComplete -or $ManualAbort -or $ResealQaVerdict -or $SealQaVerdict -or $AcceptBlockedQaVerdict -or $MarkProviderCooldown -or $ClearProviderCooldown -or $ChallengeReview) {
            Write-Log '오류: -ClearFinalPending은 다른 관리자 액션 스위치와 조합할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ClearFinalPending cannot be combined with admin-action switches' }
        }
        Validate-TaskId -Id $TaskId
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'ClearFinalPending requested'; Action = 'clearFinalPending'; ActionTaskId = $TaskId }
    }

    # ── CFG134(P4/R6): QA blocked verdict 사용자 해제 (실행 대신 관리자 액션) ──
    # 다른 관리자 스위치 분기보다 먼저 평가해야 -ResealQaVerdict 등과의 조합이 조용히 타 스위치를
    # 실행(exit 0)하지 않고 fail-closed(exit 1)로 차단된다.
    if ($AcceptBlockedQaVerdict) {
        if ($Chain) {
            Write-Log '오류: -AcceptBlockedQaVerdict는 -Chain과 함께 사용할 수 없습니다 — 해제 후 -Chain 재개는 별도 호출로 합니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'AcceptBlockedQaVerdict cannot be combined with Chain' }
        }
        if ($ChallengeReview) {
            Write-Log '오류: -AcceptBlockedQaVerdict는 -ChallengeReview와 함께 사용할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'AcceptBlockedQaVerdict cannot be combined with ChallengeReview' }
        }
        if ($ResealQaVerdict -or $SealQaVerdict -or $ManualComplete -or $ManualAbort -or $MarkProviderCooldown -or $ClearProviderCooldown -or $ResetStageLedger) {
            Write-Log '오류: -AcceptBlockedQaVerdict는 다른 관리자 액션 스위치와 조합할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'AcceptBlockedQaVerdict cannot be combined with admin-action switches' }
        }
        if ($Stage) {
            # EarlyExit이면 지정한 -Stage 실행이 건너뛰어지므로 조용히 먹히지 않게 fail-closed로 막는다.
            Write-Log '오류: -AcceptBlockedQaVerdict는 단독으로 사용하세요 (-Stage와 함께 쓰면 실행이 건너뛰어집니다).' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'AcceptBlockedQaVerdict must be used alone (no Stage)' }
        }
        if ([string]::IsNullOrWhiteSpace($Reason)) {
            Write-Log '오류: -AcceptBlockedQaVerdict는 -Reason으로 사용자 결정 원문을 반드시 남기세요 (예: "사용자가 AM4 결정으로 해제 승인").' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'AcceptBlockedQaVerdict requires Reason' }
        }
        Validate-TaskId -Id $TaskId
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'AcceptBlockedQaVerdict requested'; Action = 'acceptBlockedQaVerdict'; ActionReason = $Reason }
    }

    # ── CFG093: 사람이 설정하는 공급자 쿨다운 관리자 액션 (-MarkProviderCooldown / -ClearProviderCooldown) ──
    if ($MarkProviderCooldown -and $ClearProviderCooldown) {
        Write-Log '-MarkProviderCooldown and -ClearProviderCooldown are mutually exclusive.' ERROR
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'MarkProviderCooldown and ClearProviderCooldown mutually exclusive' }
    }
    if ($MarkProviderCooldown) {
        if ($Chain) {
            Write-Log '오류: -MarkProviderCooldown은 -Chain과 함께 사용할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'MarkProviderCooldown cannot be combined with Chain' }
        }
        if ([string]::IsNullOrWhiteSpace($Principal)) {
            Write-Log '오류: -MarkProviderCooldown은 -Principal <name> 지정이 필수입니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'MarkProviderCooldown requires Principal' }
        }
        if ([string]::IsNullOrWhiteSpace($Until)) {
            Write-Log '오류: -MarkProviderCooldown은 -Until <ISO8601|상대시간> 지정이 필수입니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'MarkProviderCooldown requires Until' }
        }
        if ([string]::IsNullOrWhiteSpace($Reason)) {
            Write-Log '오류: -MarkProviderCooldown은 -Reason 지정이 필수입니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'MarkProviderCooldown requires Reason' }
        }
        $untilUtc = $null
        try {
            $untilUtc = ConvertTo-CooldownUtcDateTime -Until $Until
        } catch {
            Write-Log "오류: -MarkProviderCooldown -Until 거부 ($($_.Exception.Message))" ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = "Invalid Until: $($_.Exception.Message)" }
        }
        return [pscustomobject]@{
            EarlyExit = $true
            ExitCode = 0
            Reason = 'MarkProviderCooldown requested'
            Action = 'markProviderCooldown'
            ActionPrincipal = $Principal
            ActionUntil = $untilUtc.ToString('o')
            ActionReason = $Reason
        }
    }
    if ($ClearProviderCooldown) {
        if ($Chain) {
            Write-Log '오류: -ClearProviderCooldown은 -Chain과 함께 사용할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ClearProviderCooldown cannot be combined with Chain' }
        }
        if ([string]::IsNullOrWhiteSpace($Principal)) {
            Write-Log '오류: -ClearProviderCooldown은 -Principal <name> 지정이 필수입니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ClearProviderCooldown requires Principal' }
        }
        return [pscustomobject]@{
            EarlyExit = $true
            ExitCode = 0
            Reason = 'ClearProviderCooldown requested'
            Action = 'clearProviderCooldown'
            ActionPrincipal = $Principal
        }
    }

    Validate-TaskId -Id $TaskId

    if (-not $ResetStageLedger -and -not $ManualComplete -and -not $ManualAbort -and -not $ResealQaVerdict -and -not $SealQaVerdict -and -not $ChallengeReview) {
        $finalLogDir = if ([string]::IsNullOrWhiteSpace($LogDir)) { '.agents/briefs/logs' } else { $LogDir }
        if (Get-Command Clear-FinalPendingMarkersForResolvedPackets -ErrorAction SilentlyContinue) {
            $clearedFinal = @(Clear-FinalPendingMarkersForResolvedPackets -LogDir $finalLogDir)
            if ($clearedFinal.Count -gt 0) {
                Write-Log ("✅ 최종 대기 표시 정리(패킷 아카이브 확인): {0}" -f ($clearedFinal -join ', ')) INFO
            }
        }
        if (Get-Command Assert-FinalPendingDoesNotBlockTask -ErrorAction SilentlyContinue) {
            $blockFinal = Assert-FinalPendingDoesNotBlockTask -TaskId $TaskId -LogDir $finalLogDir -CurrentStage $Stage
            if ($null -ne $blockFinal) {
                $blockFinalMsg = "다른 작업 $($blockFinal.TaskId)이 최종 대기(final_pending) 상태입니다 — 같은 저장소에서 다른 작업을 디스패치할 수 없습니다. 표시 파일: $($blockFinal.Path)"
                Write-Log "⛔ $blockFinalMsg" ERROR
                return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = $blockFinalMsg }
            }
        }
    }

    if ($ResetStageLedger) {
        if (-not $Stage) {
            Write-Log '오류: -ResetStageLedger는 -Stage와 함께 사용하세요 (예: -Stage qa).' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ResetStageLedger requires Stage' }
        }
        if ([string]::IsNullOrWhiteSpace($ResetReason)) {
            Write-Log '오류: -ResetStageLedger는 -ResetReason으로 초기화 사유를 반드시 남기세요 (예: "구조적 원인 수정 완료 — BypassToolPermissions 적용").' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ResetStageLedger requires ResetReason' }
        }
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'StageLedger reset requested'; Action = 'resetStageLedger'; ActionStage = $Stage; ActionReason = $ResetReason }
    }

    # ── CFG043: 수동 완료/중단 (실행 대신 lease 종결) ──
    if ($ManualComplete -and $ManualAbort) {
        Write-Log '-ManualComplete와 -ManualAbort는 동시에 사용할 수 없습니다.' ERROR
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'Mutually exclusive manual complete/abort' }
    }
    if ($ManualComplete) {
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'ManualComplete requested'; Action = 'manualStageTermination'; ActionStage = $Stage; ActionComplete = $true; ActionReason = $Reason }
    }
    if ($ManualAbort) {
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'ManualAbort requested'; Action = 'manualStageTermination'; ActionStage = $Stage; ActionComplete = $false; ActionReason = $Reason }
    }

    # ── CFG083(CFG-BL-056): QA verdict treeHash 재봉인 (실행 대신 관리자 액션) ──
    if ($ResealQaVerdict) {
        if ($Chain) {
            Write-Log '오류: -ResealQaVerdict는 -Chain과 함께 사용할 수 없습니다 — -Stage qa 단일 실행으로만 재봉인합니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ResealQaVerdict cannot be combined with Chain' }
        }
        if ($Stage -ne 'qa') {
            Write-Log '오류: -ResealQaVerdict는 -Stage qa 와 함께 사용하세요.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ResealQaVerdict requires Stage qa' }
        }
        if ([string]::IsNullOrWhiteSpace($Reason)) {
            Write-Log '오류: -ResealQaVerdict는 -Reason으로 재봉인 사유를 반드시 남기세요 (예: "④-1 마이그레이션 원격 적용 커밋 반영").' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ResealQaVerdict requires Reason' }
        }
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'ResealQaVerdict requested'; Action = 'resealQaVerdict'; ActionStage = $Stage; ActionReason = $Reason }
    }

    # ── CFG091(CFG-BL-071 (b)): QA verdict 사후 봉인 (실행 대신 관리자 액션) ──
    if ($SealQaVerdict) {
        if ($Chain) {
            Write-Log '오류: -SealQaVerdict는 -Chain과 함께 사용할 수 없습니다 — -Stage qa 단일 실행으로만 봉인합니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'SealQaVerdict cannot be combined with Chain' }
        }
        if ($Stage -ne 'qa') {
            Write-Log '오류: -SealQaVerdict는 -Stage qa 와 함께 사용하세요.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'SealQaVerdict requires Stage qa' }
        }
        if ([string]::IsNullOrWhiteSpace($Reason)) {
            Write-Log '오류: -SealQaVerdict는 -Reason으로 사후 봉인 사유를 반드시 남기세요 (예: "비정상 종료 후 유효 verdict 사후 봉인").' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'SealQaVerdict requires Reason' }
        }
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 0; Reason = 'SealQaVerdict requested'; Action = 'sealQaVerdict'; ActionStage = $Stage; ActionReason = $Reason }
    }

    if ($Chain -and $Stage) {
        Write-Log '-Chain and -Stage are mutually exclusive.' ERROR
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'Chain and Stage mutually exclusive' }
    }
    if ($Chain -and $Prompt) {
        Write-Log '-Prompt is ignored in -Chain mode; using each stage default prompt.' WARN
    }
    if (-not $Chain -and $Stage -ne 'impl' -and $Model) {
        Write-Log "-Model is ignored for [$Stage]." WARN
    }
    if ($ChallengeReview) {
        # CFG109: 챌린지 리뷰 수행용 디스패치 제약 — 단일 Stage만, Chain·QA 관리자 액션과 조합 금지.
        if ($Chain) {
            Write-Log '오류: -ChallengeReview는 -Chain과 함께 사용할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ChallengeReview cannot be combined with Chain' }
        }
        if ($ResealQaVerdict -or $SealQaVerdict -or $ManualComplete -or $ManualAbort -or $MarkProviderCooldown -or $ClearProviderCooldown -or $ResetStageLedger -or $AcceptBlockedQaVerdict) {
            Write-Log '오류: -ChallengeReview는 다른 관리자 액션 스위치와 조합할 수 없습니다.' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ChallengeReview cannot be combined with admin-action switches' }
        }
        if (-not $Stage) {
            Write-Log '오류: -ChallengeReview는 -Stage impl|qa|integration 과 함께 사용하세요 (리뷰어 슬롯은 -Stage로 선택).' ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = 'ChallengeReview requires Stage' }
        }
        Write-Log 'CFG109: -ChallengeReview 디스패치 — Planning Challenge Review 게이트를 통과합니다(requested 상태에서 리뷰어 수행 허용).' INFO
    }

    if ($Model) {
        Assert-ModelIdentifier -Value $Model -Source '-Model'
    }

    # $StageConfig 불변성 보장을 위한 딥 복제(Clone)
    $resolvedStageConfig = @{}
    if ($StageConfig) {
        foreach ($k in $StageConfig.Keys) {
            $resolvedStageConfig[$k] = @{}
            foreach ($subKey in $StageConfig[$k].Keys) {
                $val = $StageConfig[$k][$subKey]
                if ($val -is [System.Array]) {
                    $resolvedStageConfig[$k][$subKey] = @($val)
                } else {
                    $resolvedStageConfig[$k][$subKey] = $val
                }
            }
        }
    }

    foreach ($configuredStage in $resolvedStageConfig.Keys) {
        if ($resolvedStageConfig[$configuredStage].ModelFallback) {
            foreach ($configuredModel in $resolvedStageConfig[$configuredStage].ModelFallback) {
                Assert-ModelIdentifier -Value $configuredModel -Source "StageConfig.$configuredStage.ModelFallback"
            }
        }
    }

    $packetMatches = @(Get-ChildItem -Path (Join-Path $RepoRoot '.agents\briefs\packets') -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue)
    $archiveMatches = @(Get-ChildItem -Path (Join-Path $RepoRoot '.agents\briefs\archive') -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue)
    if ($packetMatches.Count -eq 0 -and $archiveMatches.Count -eq 0) {
        Write-Log "작업 패킷을 찾지 못했습니다: $TaskId (저장소별 패킷 경로가 다를 수 있어 경고만 남기고 진행)" WARN
    }
    $checkPipelinePacket = if ($packetMatches.Count -eq 1) { $packetMatches[0].FullName } else { $null }

    # CFG041: 조건부 기획 챌린지 리뷰 게이트
    # CFG109: -ChallengeReview 디스패치(리뷰어 수행 그 자체)는 게이트를 통과시킨다 — requested 상태에서
    # 리뷰어를 하네스로 띄우면 "리뷰를 돌려야 completed인데 그 디스패치가 requested로 차단"되는
    # catch-22(WS013 실측)를 피하기 위함이다. 리뷰 완료(Decision: completed) 전 ② impl 등 일반
    # 디스패치는 여전히 fail-closed다.
    if ($checkPipelinePacket -and -not $ChallengeReview) {
        try {
            Assert-PlanningChallengeReviewReady -PacketPath $checkPipelinePacket | Out-Null
        } catch {
            Write-Log $_.Exception.Message ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = "PlanningChallengeReview not ready: $($_.Exception.Message)" }
        }
    }

    if ($ProfileModule -and (Test-Path -LiteralPath $ProfileModule)) {
        . $ProfileModule
    }
    # CFG121(C): model-profiles.local.json 오버레이 적용 사실을 로그·chain-summary에 드러낸다.
    $localOverrideList = @()
    $localOverrideRef = [ref]$localOverrideList
    $profileConfig = Read-ModelProfileConfig -CentralPath $ProfileConfigPath -LocalPath (Join-Path $RepoRoot 'model-profiles.local.json') -LocalOverrides $localOverrideRef
    $localOverrideList = @($localOverrideRef.Value | Where-Object { $_ })
    if ($localOverrideList.Count -gt 0) {
        Write-Log "[profile] 로컬 오버레이 적용 $($localOverrideList.Count)개: $($localOverrideList -join ', ')" INFO
    }
    # CFG124: 설정 기반 기획 담당 해석의 단일 지점. 유효한 패킷 Runtime Role Binding이 있으면
    # 아래에서 그 값이 우선한다(단계 경계 원칙 — 이미 작성된 패킷의 라우팅은 바뀌지 않는다).
    $configuredPlanning = Resolve-RoleProfile -Role planning -Config $profileConfig -LocalOverrides $localOverrideList -Now (Get-Date)
    $planningProfile = $configuredPlanning.Name
    Write-Log ("Planning profile: {0} {1}" -f $configuredPlanning.Name, (Format-PlanningQuotaSource -Resolution $configuredPlanning)) INFO
    $planningAdapter = $configuredPlanning.Adapter
    $runtimeRoleBinding = [pscustomobject]@{
        source = 'config'
        legacy = $false
        planningProfile = $planningProfile
        planningAdapter = $planningAdapter
    }
    $packetQaProfile = $null
    $packetQaAdapter = $null
    $packetIntegrationProfile = $null
    $packetIntegrationAdapter = $null
    $packetImplRoute = $null
    $packetRoleContentionAck = $null

    if ($checkPipelinePacket) {
        $runtimeBinding = Get-RuntimeRoleBinding -PacketPath $checkPipelinePacket
        if ($runtimeBinding.Valid) {
            $planningProfile = $runtimeBinding.PlanningProfile
            $planningAdapter = $runtimeBinding.PlanningAdapter
            $packetQaProfile = $runtimeBinding.QaProfile
            $packetQaAdapter = $runtimeBinding.QaAdapter
            $packetIntegrationProfile = $runtimeBinding.IntegrationProfile
            $packetIntegrationAdapter = $runtimeBinding.IntegrationAdapter
            $packetImplRoute = $runtimeBinding.ImplementationRoute
            $packetRoleContentionAck = $runtimeBinding.RoleContentionAck

            $runtimeRoleBinding = [pscustomobject]@{
                source = 'packet'
                legacy = $false
                planningProfile = $planningProfile
                planningAdapter = $planningAdapter
                qaProfile = $packetQaProfile
                qaAdapter = $packetQaAdapter
                integrationProfile = $packetIntegrationProfile
                integrationAdapter = $packetIntegrationAdapter
                implementationRoute = $packetImplRoute
                roleContentionAck = $packetRoleContentionAck
                fixedRoles = @($runtimeBinding.FixedRoles)
            }
            Write-Log ("Planning profile: {0} [source: packet Runtime Role Binding]" -f $planningProfile) INFO
        } elseif ($runtimeBinding.Error) {
            throw $runtimeBinding.Error
        } else {
            $runtimeRoleBinding = [pscustomobject]@{
                source = 'config'
                legacy = $true
                planningProfile = $planningProfile
                planningAdapter = $planningAdapter
            }
            Write-Log 'Runtime Role Binding missing; using configured planning profile for legacy packet.' WARN
        }
    }

    # CFG139 P2/P3/P4: 기획 담당도 P1 판정에 따라 팀이 바뀐다(패킷 담당은 사용자 고정이 아니면 변경 가능).
    $initialTeamReassignments = @()
    try {
        $preStateRoot = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.agents\harness-state' } else { Join-Path ([IO.Path]::GetTempPath()) 'agents-harness-state' }
        $preHealthPath = Join-Path $preStateRoot 'provider-health.json'
        $preDetails = Get-TeamQuotaStateDetails -Config $profileConfig -ClaudeQuotaPath (Get-QuotaTelemetryPath) -CodexSessionsRoot (Get-CodexQuotaSessionsRoot) -AgyQuotaPath (Get-AgyQuotaTelemetryPath) -ProviderHealthPath $preHealthPath -Now (Get-Date)
        $preStates = @{}
        foreach ($tk in @('claude', 'codex', 'gemini', 'opencode-go', 'opencode-free')) {
            if ($preDetails.ContainsKey($tk)) { $preStates[$tk] = [string]$preDetails[$tk].State }
        }
        $preDefaultImpl = Get-DefaultImplTeamFromRoute -Config $profileConfig
        $curPlanningTeam = Get-TeamIdFromProfileName $planningProfile
        $preFixed = @{}
        $preFixedRoles = @()
        if ($runtimeRoleBinding.PSObject.Properties['fixedRoles'] -and $null -ne $runtimeRoleBinding.fixedRoles) { $preFixedRoles = @($runtimeRoleBinding.fixedRoles) }
        if ($preFixedRoles -contains 'planning' -and $curPlanningTeam) { $preFixed.planning = $curPlanningTeam }
        $preCompleted = @{}
        if ($checkPipelinePacket -and (Get-Command Get-PacketPipelineStatus -ErrorAction SilentlyContinue)) {
            try {
                $preStatus = Get-PacketPipelineStatus -PacketPath $checkPipelinePacket
                if ($null -ne $preStatus -and $preStatus.HasPipelineStatus) {
                    $planningDone = @($preStatus.Items | Where-Object { [int]$_.Index -eq 1 -and $_.Checked }).Count -gt 0
                    if ($planningDone) {
                        # CFG139 P1: 이미 끝난 기획 단계의 실제 담당은 고정한다.
                        if ($curPlanningTeam) { $preCompleted.planning = @($curPlanningTeam) } else { $preCompleted.planning = @('completed') }
                    }
                }
            } catch { $preCompleted = @{} }
        }
        $prePlan = Resolve-QuotaTeamPlan -TeamStates $preStates -DefaultImplTeam $preDefaultImpl -CompletedStages $preCompleted -FixedAssignees $preFixed
        if ($prePlan.Stages.planning.Action -eq 'stop') {
            $preReason = "기획 담당 팀 확정 불가: $($prePlan.Stages.planning.Reason)"
            Write-Log "⛔ [team-plan] $preReason" ERROR
            return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = $preReason }
        }
        $curKey = if ($curPlanningTeam -eq 'opencode') { 'opencode-go' } else { $curPlanningTeam }
        $curState = if ($curKey -and $preStates.ContainsKey($curKey)) { ([string]$preStates[$curKey]).ToLowerInvariant() } else { 'unknown' }
        $keepCurrent = ($curState -in @('ok', 'unknown'))
        if ($curPlanningTeam -eq 'claude') {
            $ocState = if ($preStates.ContainsKey('opencode-go')) { ([string]$preStates['opencode-go']).ToLowerInvariant() } else { 'unknown' }
            $keepCurrent = $keepCurrent -or ($ocState -ne 'out')
        }
        if (-not $keepCurrent -and $preFixedRoles -notcontains 'planning') {
            $newPlanTeam = [string]$prePlan.Stages.planning.Team
            if ($newPlanTeam -and $newPlanTeam -ne $curPlanningTeam) {
                $newProfile = Resolve-TeamPlanProfileName -Team $newPlanTeam -Role planning
                if ($newProfile -and $profileConfig.profiles.$newProfile) {
                    $preReasonText = Get-TeamSwitchReasonText -Details $preDetails -Team $curPlanningTeam
                    Write-Log "쿼터 팀 전환: planning $curPlanningTeam → $newPlanTeam (profile $newProfile, $preReasonText)" INFO
                    $initialTeamReassignments += [ordered]@{ stage = 'planning'; from = $curPlanningTeam; to = $newPlanTeam; reason = $preReasonText }
                    $planningProfile = $newProfile
                    $planningAdapter = [string]$profileConfig.profiles.$newProfile.adapter
                    $runtimeRoleBinding | Add-Member -NotePropertyName planningProfile -NotePropertyValue $planningProfile -Force
                    $runtimeRoleBinding | Add-Member -NotePropertyName planningAdapter -NotePropertyValue $planningAdapter -Force
                }
            }
        }
    } catch {
        if (Get-Command Get-TeamQuotaStateDetails -ErrorAction SilentlyContinue) { Write-Log "쿼터 팀 기획 판정 실패(현행 기획 담당 유지): $($_.Exception.Message)" WARN }
    }

    $pipelineRouting = Resolve-PipelineRouting -Config $profileConfig -PlanningProfile $planningProfile -PlanningAdapter $planningAdapter -QaProfile $packetQaProfile -QaAdapter $packetQaAdapter -IntegrationProfile $packetIntegrationProfile -IntegrationAdapter $packetIntegrationAdapter -ImplementationRoute $packetImplRoute -AllowReassignment
    $resolvedStageConfig.impl.ModelFallback = @($pipelineRouting.ImplementationModels)
    $resolvedStageConfig.impl.ModelFallback = @(Resolve-ForceFreeModelChain -ModelFallback $resolvedStageConfig.impl.ModelFallback -ProfileConfig $profileConfig -ForceFreeModel $ForceFreeModel)

    $implAdapterMap = @{}
    $implModelMap = @{}
    foreach ($implSlot in @($resolvedStageConfig.impl.ModelFallback)) {
        $implMeta = $null
        if ($profileConfig.modelCatalog) { $implMeta = $profileConfig.modelCatalog.$implSlot }
        $implAdapterMap[$implSlot] = if ($implMeta -and $implMeta.adapter) { [string]$implMeta.adapter } else { 'opencode' }
        if ($implMeta -and $implMeta.invokeModel) { $implModelMap[$implSlot] = [string]$implMeta.invokeModel }
    }
    $resolvedStageConfig.impl.AdapterMap = $implAdapterMap
    $resolvedStageConfig.impl.ModelMap = $implModelMap
    $implFirstSlot = @($resolvedStageConfig.impl.ModelFallback)[0]
    if ($implFirstSlot -and $implAdapterMap.ContainsKey($implFirstSlot)) { $resolvedStageConfig.impl.Adapter = $implAdapterMap[$implFirstSlot] }
    if ($resolvedStageConfig.impl.Adapter -eq 'antigravity') { $resolvedStageConfig.impl.ProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepoRoot }

    $implFamilies = @($pipelineRouting.ImplementationModels | ForEach-Object {
        if ($profileConfig.modelCatalog.$_) { [string]$profileConfig.modelCatalog.$_.family }
    } | Where-Object { $_ -and $_ -ne 'unknown' } | Select-Object -Unique)

    # CFG142 R2: 팀 계획의 Go 대체 판정을 먼저 받은 뒤 최초 QA 후보 검사·경합 검사를 수행한다.
    # Resolve-DispatchPlan은 네트워크를 호출하지 않는다(캐시만 읽는다).
    $stateRoot = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.agents\harness-state' } else { Join-Path ([IO.Path]::GetTempPath()) 'agents-harness-state' }
    $providerHealthPath = Join-Path $stateRoot 'provider-health.json'
    $initialDefaultImplTeam = Get-DefaultImplTeamFromRoute -Config $profileConfig
    $initialPlanContext = $null
    $initialPlanObj = $null
    try {
        $initialPlanContext = Get-TeamQuotaPlanContext -PacketPath $checkPipelinePacket -ProfileConfig $profileConfig -StageConfig $resolvedStageConfig -ProviderHealthPath $providerHealthPath -RuntimeRoleBinding $runtimeRoleBinding -PlanningProfileName $planningProfile -QaProfileName $pipelineRouting.QaProfile.Name -IntegrationProfileName $pipelineRouting.IntegrationProfile.Name -DefaultImplTeam $initialDefaultImplTeam
        $initialPlanObj = $initialPlanContext.Plan
    } catch {
        if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "쿼터 팀 배정 계산 실패(캐시 기반 Go 판정 없이 진행): $($_.Exception.Message)" WARN }
        $initialPlanContext = $null
        $initialPlanObj = $null
    }
    $goQaSubstitute = ($null -ne $initialPlanObj -and $initialPlanObj.Stages.qa.Action -eq 'run' -and $initialPlanObj.Stages.qa.Reason -eq 'go-review-substitute')
    $qaFamilyExclusions = $implFamilies
    $qaChainNames = Resolve-ProfileChain -ProfileName $pipelineRouting.QaProfile.Name -Config $profileConfig
    if ($goQaSubstitute) {
        $qaReviewModels = @()
        if ($initialPlanObj.Stages.qa.PSObject.Properties['ReviewModels'] -and $null -ne $initialPlanObj.Stages.qa.ReviewModels -and @($initialPlanObj.Stages.qa.ReviewModels).Count -gt 0) {
            $qaReviewModels = @($initialPlanObj.Stages.qa.ReviewModels)
        } elseif ($initialPlanObj.Stages.qa.PSObject.Properties['ReviewModel'] -and -not [string]::IsNullOrWhiteSpace([string]$initialPlanObj.Stages.qa.ReviewModel)) {
            $qaReviewModels = @([string]$initialPlanObj.Stages.qa.ReviewModel)
        }
        $qaReviewProfiles = @(Get-GoReviewReviewProfileNames -ProfileConfig $profileConfig -ReviewModels $qaReviewModels)
        if ($qaReviewProfiles.Count -gt 0) {
            $qaChainNames = @()
            foreach ($qaRp in $qaReviewProfiles) {
                foreach ($qaCn in @(Resolve-ProfileChain -ProfileName $qaRp -Config $profileConfig)) {
                    if ($qaChainNames -notcontains $qaCn) { $qaChainNames += $qaCn }
                }
            }
        }
        $qaFamInfo = Get-GoReviewContributingFamilies -ProfileConfig $profileConfig -RuntimeImplEntry (Get-ChainRuntimeImplEntry)
        if ($qaFamInfo.Known -eq $true) { $qaFamilyExclusions = @($qaFamInfo.Families) } else { $qaFamilyExclusions = @() }
    }
    $qaSlots = Resolve-StageProfileSlots -ProfileNames $qaChainNames -Config $profileConfig -ImplementerFamilies $qaFamilyExclusions -Stage 'qa'
    if ($qaSlots.Count -eq 0) {
        $resolvedStageConfig.qa.ModelChain = @()
        $resolvedStageConfig.qa.ProfileChain = @()
        Write-Log "❌ [qa] 구현자와 family가 겹치지 않는 QA 후보가 없음 — 사람 개입 필요 (구현 family: $($qaFamilyExclusions -join ', '))" ERROR
    } else {
        $resolvedStageConfig.qa.ModelChain = @($qaSlots | ForEach-Object { $_.Model })
        $resolvedStageConfig.qa.AdapterChain = @($qaSlots | ForEach-Object { $_.Adapter })
        $resolvedStageConfig.qa.ProfileChain = @($qaSlots | ForEach-Object { $_.Name })
        $resolvedStageConfig.qa.Adapter = $qaSlots[0].Adapter
        $resolvedStageConfig.qa.Model = $qaSlots[0].Model
    }
    if ($resolvedStageConfig.qa.Adapter -eq 'antigravity') { $resolvedStageConfig.qa.ProjectId = Resolve-AntigravityProjectId -RepositoryRoot $RepoRoot }

    $integrationChainNames = Resolve-ProfileChain -ProfileName $pipelineRouting.IntegrationProfile.Name -Config $profileConfig
    $integrationSlots = Resolve-StageProfileSlots -ProfileNames $integrationChainNames -Config $profileConfig -Stage 'integration'
    if ($integrationSlots.Count -eq 0) {
        $resolvedStageConfig.integration.ModelChain = @()
        $resolvedStageConfig.integration.ProfileChain = @()
        Write-Log "❌ [integration] Integration 후보를 하나도 해석하지 못함 — 사람 개입 필요" ERROR
    } else {
        $resolvedStageConfig.integration.ModelChain = @($integrationSlots | ForEach-Object { $_.Model })
        $resolvedStageConfig.integration.AdapterChain = @($integrationSlots | ForEach-Object { $_.Adapter })
        $resolvedStageConfig.integration.ProfileChain = @($integrationSlots | ForEach-Object { $_.Name })
        $resolvedStageConfig.integration.Adapter = $integrationSlots[0].Adapter
        $resolvedStageConfig.integration.Model = $integrationSlots[0].Model
    }
    $resolvedStageConfig.integration.ReportFile = "$TaskLogPrefix-integration-last.md"

    if (Get-Command Get-TeamIdFromProfileName -ErrorAction SilentlyContinue) {
        if (-not $resolvedStageConfig.impl.ContainsKey('Team')) {
            $implTeamNominal = Get-TeamIdFromRouteName ([string]$pipelineRouting.ImplementationRoute)
            if (-not $implTeamNominal) { $implTeamNominal = 'opencode' }
            $resolvedStageConfig.impl.Team = $implTeamNominal
        }
        if (-not $resolvedStageConfig.qa.ContainsKey('Team')) {
            $qaTeamNominal = Get-TeamIdFromProfileName $pipelineRouting.QaProfile.Name
            if ($qaTeamNominal) { $resolvedStageConfig.qa.Team = $qaTeamNominal }
        }
        if (-not $resolvedStageConfig.integration.ContainsKey('Team')) {
            $intTeamNominal = Get-TeamIdFromProfileName $pipelineRouting.IntegrationProfile.Name
            if ($intTeamNominal) { $resolvedStageConfig.integration.Team = $intTeamNominal }
        }
    }

    # CFG139 R3: P1로 확정된 배정에 대해 구현·QA·최종 팀의 역할 경합을 검사한다(fail-closed).
    $initialPlanBlocked = $false
    $initialPlanBlockReason = $null
    try {
        if ($null -eq $initialPlanContext) {
            $initialDefaultImplTeam = Get-DefaultImplTeamFromRoute -Config $profileConfig
            $initialPlanContext = Get-TeamQuotaPlanContext -PacketPath $checkPipelinePacket -ProfileConfig $profileConfig -StageConfig $resolvedStageConfig -ProviderHealthPath $providerHealthPath -RuntimeRoleBinding $runtimeRoleBinding -PlanningProfileName $planningProfile -QaProfileName $pipelineRouting.QaProfile.Name -IntegrationProfileName $pipelineRouting.IntegrationProfile.Name -DefaultImplTeam $initialDefaultImplTeam
        }
        if ($null -eq $initialPlanObj) { $initialPlanObj = $initialPlanContext.Plan }
        foreach ($st in @('impl', 'qa', 'integration')) {
            $stPlan = $initialPlanObj.Stages.$st
            if ($null -ne $stPlan -and $stPlan.Action -eq 'stop' -and $stPlan.Reason -eq 'role-contention') {
                $initialPlanBlocked = $true
                $initialPlanBlockReason = "$st role-contention"
            }
            $initialStageApply = Set-StageTeamPlanConfig -Stage $st -TeamPlan $initialPlanObj -StageConfig $resolvedStageConfig -ProfileConfig $profileConfig -PipelineRouting $pipelineRouting -RepoRoot $RepoRoot -StateDetails $initialPlanContext.Details -ForceFreeModel:$ForceFreeModel
            if ($initialStageApply -and $initialStageApply.Reassignment) {
                $initialTeamReassignments += $initialStageApply.Reassignment
            }
        }
        $implSet = @()
        if ($initialPlanObj.Stages.impl.Teams -and @($initialPlanObj.Stages.impl.Teams).Count -gt 0) {
            $implSet = @($initialPlanObj.Stages.impl.Teams | ForEach-Object { [string]$_ })
        } elseif ($initialPlanObj.Stages.impl.Team) { $implSet = @([string]$initialPlanObj.Stages.impl.Team) }
        $qaTeamNominalCheck = if ($initialPlanObj.Stages.qa.Action -eq 'run') { [string]$initialPlanObj.Stages.qa.Team } else { $null }
        $finalTeamNominalCheck = if ($initialPlanObj.Stages.integration.Action -eq 'run') { [string]$initialPlanObj.Stages.integration.Team } else { $null }
        # CFG142 P4/R2: Go 대체 QA이고 실제 기여 계열과 리뷰 모델 계열이 다를 때만 구현·QA 같은 팀(principal)을 허용한다.
        $goQaSameTeamAllowed = $false
        $goQaImplFamilies = @()
        $goQaReviewFamilies = @()
        if ($goQaSubstitute) {
            $goFamInfo = Get-GoReviewContributingFamilies -ProfileConfig $profileConfig -RuntimeImplEntry (Get-ChainRuntimeImplEntry)
            if ($goFamInfo.Known -eq $true) {
                $goQaImplFamilies = @($goFamInfo.Families)
                $goReviewModelsForCheck = @()
                if ($initialPlanObj.Stages.qa.PSObject.Properties['ReviewModels'] -and $null -ne $initialPlanObj.Stages.qa.ReviewModels) { $goReviewModelsForCheck = @($initialPlanObj.Stages.qa.ReviewModels) }
                elseif ($initialPlanObj.Stages.qa.PSObject.Properties['ReviewModel']) { $goReviewModelsForCheck = @([string]$initialPlanObj.Stages.qa.ReviewModel) }
                foreach ($grm in $goReviewModelsForCheck) {
                    $grmMeta = $null
                    if ($profileConfig.modelCatalog) { $grmMeta = $profileConfig.modelCatalog.([string]$grm) }
                    if ($null -ne $grmMeta) {
                        $grmFam = ([string]$grmMeta.family).Trim().ToLowerInvariant()
                        if (-not [string]::IsNullOrWhiteSpace($grmFam) -and $grmFam -ne 'unknown' -and $goQaReviewFamilies -notcontains $grmFam) { $goQaReviewFamilies += $grmFam }
                    }
                }
                if ($goQaImplFamilies.Count -gt 0 -and $goQaReviewFamilies.Count -gt 0) {
                    $famOverlap = @($goQaImplFamilies | Where-Object { $goQaReviewFamilies -contains $_ })
                    if ($famOverlap.Count -eq 0) { $goQaSameTeamAllowed = $true }
                }
            }
        }
        $qaPrincipalCheck = if ($qaTeamNominalCheck) { ConvertTo-GoReviewTeamKey -Team $qaTeamNominalCheck } else { $null }
        $finalPrincipalCheck = if ($finalTeamNominalCheck) { ConvertTo-GoReviewTeamKey -Team $finalTeamNominalCheck } else { $null }
        $implPrincipalList = @()
        foreach ($implSetTeam in @($implSet)) {
            $ik = ConvertTo-GoReviewTeamKey -Team $implSetTeam
            if (-not [string]::IsNullOrWhiteSpace($ik) -and $implPrincipalList -notcontains $ik) { $implPrincipalList += $ik }
        }
        if ($implPrincipalList.Count -eq 0) { $implPrincipalList = @($null) }
        $planContentionDetails = @()
        foreach ($implPrincipalCheck in $implPrincipalList) {
            $planContentionCheck = Test-PipelineRoleContention -ImplPrincipal $implPrincipalCheck -QaPrincipal $qaPrincipalCheck -IntegrationPrincipal $finalPrincipalCheck -GoReviewSubstitute:$goQaSameTeamAllowed -ImplModelFamilies $goQaImplFamilies -QaModelFamilies $goQaReviewFamilies
            if ($planContentionCheck.Contention -and $planContentionDetails -notcontains [string]$planContentionCheck.Details) {
                $planContentionDetails += [string]$planContentionCheck.Details
            }
        }
        if ($planContentionDetails.Count -gt 0) {
            $initialPlanBlocked = $true
            if (-not $initialPlanBlockReason) { $initialPlanBlockReason = ($planContentionDetails -join '; ') }
        }
        $implFirstSlot = [string]@($resolvedStageConfig.impl.ModelFallback)[0]
    } catch {
        if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "쿼터 팀 배정 계산 실패(원래 배정으로 진행): $($_.Exception.Message)" WARN }
        # 팀 계산 없이 원래 배정으로 진행하므로 역할 경합을 직접 검사한다(fail-closed).
        $fallbackPrincipals = @{}
        foreach ($st in @('impl', 'qa', 'integration')) {
            # 모델 카탈로그(gemini)와 어댑터(antigravity) 이름이 달라 놓치지 않도록 같은 팀 이름으로 비교한다.
            $stTeam = [string]$resolvedStageConfig.$st.Team
            if ([string]::IsNullOrWhiteSpace($stTeam)) { $stTeam = [string]$resolvedStageConfig.$st.Adapter }
            $fallbackPrincipals[$st] = switch ($stTeam) { 'antigravity' { 'gemini' } 'opencode-free' { 'opencode' } default { $stTeam } }
        }
        $contentionCheck = Test-PipelineRoleContention -ImplPrincipal $fallbackPrincipals.impl -QaPrincipal $fallbackPrincipals.qa -IntegrationPrincipal $fallbackPrincipals.integration
        if ($contentionCheck.Contention) {
            if ([string]::IsNullOrWhiteSpace($packetRoleContentionAck)) {
                $initialPlanBlocked = $true
                $initialPlanBlockReason = [string]$contentionCheck.Details
            } else {
                Write-Log "⚠️ [role-contention] $($contentionCheck.Details) — Role Contention Ack 확인됨: $packetRoleContentionAck" WARN
            }
        }
    }
    if ($initialPlanBlocked) {
        $initialPlanMsg = "역할 경합 — 확정 배정에서 구현·QA·최종 팀이 겹칩니다: $initialPlanBlockReason"
        Write-Log "⛔ [role-contention] $initialPlanMsg" ERROR
        return [pscustomobject]@{ EarlyExit = $true; ExitCode = 1; Reason = $initialPlanMsg }
    }

    Write-Log "planner=$planningProfile/$planningAdapter impl-route=$($pipelineRouting.ImplementationRoute) impl=$implFirstSlot(adapter=$($resolvedStageConfig.impl.Adapter)) qa=$($resolvedStageConfig.qa.Adapter)/$($resolvedStageConfig.qa.Model) project=$($resolvedStageConfig.qa.ProjectId) integration=$($resolvedStageConfig.integration.Adapter)/$($resolvedStageConfig.integration.Model)" INFO

    return [pscustomobject]@{
        EarlyExit = $false
        ExitCode = 0
        Reason = $null
        TaskId = $TaskId
        Stage = $Stage
        Prompt = $Prompt
        Model = $Model
        Chain = [bool]$Chain
        DryRun = [bool]$DryRun
        SkipVerdictGate = [bool]$SkipVerdictGate
        SkipPreflightVerify = [bool]$SkipPreflightVerify
        ResealQaVerdict = [bool]$ResealQaVerdict
        AcceptBlockedQaVerdict = [bool]$AcceptBlockedQaVerdict
        CheckPipelinePacket = $checkPipelinePacket
        LocalOverrides = @($localOverrideList)
        ProfileConfig = $profileConfig
        RuntimeRoleBinding = $runtimeRoleBinding
        PipelineRouting = $pipelineRouting
        ResolvedStageConfig = $resolvedStageConfig
        ProviderHealthPath = $providerHealthPath
        PlanningProfile = $planningProfile
        PlanningAdapter = $planningAdapter
        ImplFirstSlot = $implFirstSlot
        TeamReassignments = @($initialTeamReassignments)
    }
}

# CFG134(R5/P4d): verdict에 기록된 userOverride 요약을 돌려준다(chain-summary qaVerdict 필드용).
function Get-QaVerdictOverrideSummary {
    param($VerdictObj)
    if ($null -eq $VerdictObj -or $VerdictObj.PSObject.Properties.Name -notcontains 'userOverride') { return $null }
    $uo = $VerdictObj.userOverride
    if ($null -eq $uo) { return $null }
    return @{
        reason = [string]$uo.reason
        at = [string]$uo.at
        previousVerdict = [string]$uo.previousVerdict
    }
}

# CFG134(P4d/R5): ⑤ Integration 프롬프트에 사용자 해제 사유 한 줄을 덧붙인다. 이미 붙어 있으면
# 중복하지 않는다. 리터럴 포함 검사(IndexOf Ordinal)를 써서 -Reason에 대괄호(`[AM4]`) 등 와일드카드
# 문자가 들어 있어도 -notlike 예외 없이 안전하게 덧붙인다. 반환: 덧붙였으면 $true.
function Add-QaOverrideNoticeToIntegrationPrompt {
    param($StageConfig)
    try {
        if (-not $StageConfig -or -not $StageConfig['qa'] -or -not $StageConfig['integration']) { return $false }
        $vf = Resolve-RepoPath $StageConfig['qa'].VerdictFile
        if ([string]::IsNullOrWhiteSpace($vf) -or -not (Test-Path -LiteralPath $vf)) { return $false }
        $v = Get-Content -LiteralPath $vf -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $v -or [string]$v.verdict -ne 'blocked' -or $v.PSObject.Properties.Name -notcontains 'userOverride' -or $null -eq $v.userOverride) { return $false }
        $reason = [string]$v.userOverride.reason
        if ([string]::IsNullOrWhiteSpace($reason)) { return $false }
        $notice = "QA blocked를 사용자가 해제함: $reason — 이 항목은 차단 사유로 삼지 않는다"
        $prompt = [string]$StageConfig['integration'].DefaultPrompt
        if ($prompt.IndexOf($notice, [System.StringComparison]::Ordinal) -lt 0) {
            $StageConfig['integration'].DefaultPrompt = $prompt + "`n$notice"
            Write-Log "⚠️ [integration] ⑤ 프롬프트에 QA 사용자 해제 사유를 덧붙였습니다 — $notice" WARN
            return $true
        }
        return $false
    } catch {
        Write-Log "⚠️ [integration] QA 사용자 해제 사유를 ⑤ 프롬프트에 덧붙이지 못했습니다: $($_.Exception.Message)" WARN
        return $false
    }
}

# CFG134(R5): qa를 건너뛰고 integration부터 시작하는 체인(또는 단독 ⑤)이 chain 요약을 채울 수 있게
# verdict 파일을 읽어 qaVerdict 요약(verdict·userOverride)을 구성한다. fresh는 항상 $false다 —
# 이 경로는 "이번 QA 실행이 막 끝난 것"이 아니므로 CFG085의 신선도 계약을 상속하지 않는다.
function Get-StaleQaVerdictSummary {
    param($StageConfig)
    $summary = $null
    try {
        if (-not $StageConfig -or -not $StageConfig['qa']) { return $null }
        $vfPath = Resolve-RepoPath $StageConfig['qa'].VerdictFile
        if ([string]::IsNullOrWhiteSpace($vfPath) -or -not (Test-Path -LiteralPath $vfPath)) { return $null }
        $vfJson = Get-Content -LiteralPath $vfPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $summary = @{
            verdict = [string]$vfJson.verdict
            fresh = $false
            synthetic = [bool]$vfJson.synthetic
            userOverride = Get-QaVerdictOverrideSummary -VerdictObj $vfJson
        }
    } catch { }
    return $summary
}

# CFG136(R5): Auto Push: false 패킷의 Integration 전후 push 감시.
# 감시 범위는 $RepoRoot 현재 브랜치의 @{u}뿐이다 — 패킷이 다루는 외부/공개 저장소나 타 브랜치의
# push는 이 PC의 현재 저장소 refs로는 보이지 않으므로 감지하지 못한다(런북·WARN에 한계 명시).
function Get-GitPushWatchState {
    param([string]$RepoRoot)
    $state = @{ Head = $null; Upstream = $null }
    if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot)) { return $state }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $headOut = @(& git -C $RepoRoot rev-parse HEAD 2>$null)
        if ($LASTEXITCODE -eq 0 -and $headOut.Count -gt 0) {
            $headValue = ([string]($headOut | Select-Object -First 1)).Trim()
            if (-not [string]::IsNullOrWhiteSpace($headValue)) { $state.Head = $headValue }
        }
        $global:LASTEXITCODE = 0
        $upstreamOut = @(& git -C $RepoRoot rev-parse '@{u}' 2>$null)
        if ($LASTEXITCODE -eq 0 -and $upstreamOut.Count -gt 0) {
            $upstreamValue = ([string]($upstreamOut | Select-Object -First 1)).Trim()
            if (-not [string]::IsNullOrWhiteSpace($upstreamValue)) { $state.Upstream = $upstreamValue }
        }
    } catch {
        # 업스트림이 없는 저장소·git 부재는 오류 없이 미탐지 상태로 둔다.
    } finally {
        $ErrorActionPreference = $prevEap
    }
    return $state
}

function Test-IntegrationPushDetected {
    # R5 판정식: afterUpstream 존재 + beforeUpstream != afterUpstream +
    # (beforeUpstream이 $null[git push -u 신규 업스트림] 또는 afterUpstream == afterHead[push로 원격이 현재 HEAD에 도달]).
    # 단순 git fetch로 타인 커밋이 들어온 경우(afterUpstream != afterHead)는 오탐하지 않는다.
    param($Before, $After)
    if ($null -eq $After) { return $false }
    $afterUpstream = [string]$After.Upstream
    if ([string]::IsNullOrWhiteSpace($afterUpstream)) { return $false }
    $beforeUpstream = if ($null -eq $Before) { $null } else { [string]$Before.Upstream }
    if ([string]::IsNullOrWhiteSpace($beforeUpstream)) { $beforeUpstream = $null }
    if ($beforeUpstream -eq $afterUpstream) { return $false }
    if ($null -eq $beforeUpstream) { return $true }
    $afterHead = [string]$After.Head
    return (-not [string]::IsNullOrWhiteSpace($afterHead) -and $afterUpstream -eq $afterHead)
}

function Get-IntegrationPushWarning {
    param($Before, $After, [string]$RepoRoot)
    $beforeUp = if ($null -eq $Before -or [string]::IsNullOrWhiteSpace([string]$Before.Upstream)) { '(없음)' } else { [string]$Before.Upstream }
    $afterUp = if ($null -eq $After -or [string]::IsNullOrWhiteSpace([string]$After.Upstream)) { '(없음)' } else { [string]$After.Upstream }
    $afterHead = if ($null -eq $After) { '(없음)' } else { [string]$After.Head }
    return "⚠️ [integration] Auto Push: false 패킷인데 push가 감지됐다 — @{u} before=$beforeUp after=$afterUp, afterHead=$afterHead, RepoRoot=$RepoRoot (감시 범위는 이 저장소 현재 브랜치 @{u}뿐이며 외부/공개 저장소·타 브랜치 push는 감지 범위 밖이다)"
}

function Invoke-IntegrationPushWatch {
    param($Before, [string]$RepoRoot)
    $warnings = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Before) { return @() }
    $after = Get-GitPushWatchState -RepoRoot $RepoRoot
    if (Test-IntegrationPushDetected -Before $Before -After $after) {
        $warning = Get-IntegrationPushWarning -Before $Before -After $after -RepoRoot $RepoRoot
        Write-Log $warning WARN
        $warnings.Add($warning)
    }
    return @($warnings)
}

function Invoke-DispatchChain {
    param(
        [Parameter(Mandatory=$true)][pscustomobject]$Plan
    )
    # CFG140(R3): implModelFallback 복원·완료/중단 안내. 호출자 환경 최소 mock에서도 동작하도록 지역 스크립트블록으로 둔다.
    $getRuntimeImplFallback = {
        $implFallbackValue = $null
        try {
            $rtValue = Read-ChainRuntime
            if ($null -ne $rtValue -and $null -ne $rtValue.stages -and $null -ne $rtValue.stages.impl) {
                $implEntryValue = $rtValue.stages.impl
                if ($implEntryValue -is [System.Collections.IDictionary]) {
                    if ($implEntryValue.Contains('implModelFallback')) { $implFallbackValue = $implEntryValue['implModelFallback'] }
                } elseif (@($implEntryValue.PSObject.Properties.Name) -contains 'implModelFallback') {
                    $implFallbackValue = $implEntryValue.implModelFallback
                }
            }
        } catch { $implFallbackValue = $null }
        return $implFallbackValue
    }
    $writeImplFallbackNotice = {
        param($FallbackValue)
        if ($null -eq $FallbackValue) { return }
        $usedModelText = ''
        if ($FallbackValue -is [System.Collections.IDictionary]) {
            if ($FallbackValue.Contains('usedModel')) { $usedModelText = [string]$FallbackValue['usedModel'] }
        } else {
            try { if ($FallbackValue.PSObject.Properties['usedModel']) { $usedModelText = [string]$FallbackValue.usedModel } } catch { }
        }
        if (-not [string]::IsNullOrWhiteSpace($usedModelText)) {
            Write-Log "유료 모델 사용 불가로 무료 모델($usedModelText)이 구현함 — 키·모델 상태 확인 필요" WARN
        } else {
            Write-Log '유료·무료 모델이 모두 실패함 — 키·모델 상태 확인 필요' WARN
        }
    }

    # 계획 단계가 표현한 상태 변경은 여기서만 실행한다. 계획 자체는 파일·프로세스 상태를 바꾸지 않는다.
    if ($Plan.EarlyExit) {
        if ($Plan.Action -eq 'resetStageLedger') {
            Reset-StageLedger -Stage $Plan.ActionStage -Reason $Plan.ActionReason
            return 0
        }
        if ($Plan.Action -eq 'manualStageTermination') {
            return (Invoke-ManualStageTermination -Stage $Plan.ActionStage -Complete:$Plan.ActionComplete -ReasonText $Plan.ActionReason)
        }
        if ($Plan.Action -eq 'resealQaVerdict') {
            return (Invoke-QaVerdictReseal -Stage $Plan.ActionStage -ReasonText $Plan.ActionReason)
        }
        if ($Plan.Action -eq 'sealQaVerdict') {
            return (Invoke-QaVerdictSeal -Stage $Plan.ActionStage -ReasonText $Plan.ActionReason)
        }
        if ($Plan.Action -eq 'acceptBlockedQaVerdict') {
            return (Invoke-QaVerdictAcceptBlocked -ReasonText $Plan.ActionReason)
        }
        if ($Plan.Action -eq 'markProviderCooldown') {
            Set-ProviderCooldown -Principal $Plan.ActionPrincipal -Until $Plan.ActionUntil -Reason $Plan.ActionReason
            return 0
        }
        if ($Plan.Action -eq 'clearProviderCooldown') {
            Clear-ProviderCooldown -Principal $Plan.ActionPrincipal
            return 0
        }
        if ($Plan.Action -eq 'clearFinalPending') {
            $cfpLogDir = if ([string]::IsNullOrWhiteSpace($LogDir)) { '.agents/briefs/logs' } else { $LogDir }
            $cfpPath = Resolve-RepoPath "$cfpLogDir/$($Plan.ActionTaskId)-final-pending.json"
            if (Test-Path -LiteralPath $cfpPath) {
                Remove-Item -LiteralPath $cfpPath -Force -ErrorAction SilentlyContinue
                Write-Log "🧹 최종 대기 표시 해제: $($Plan.ActionTaskId)" INFO
            } else {
                Write-Log "ℹ️ 최종 대기 표시가 없습니다: $($Plan.ActionTaskId)" INFO
            }
            return 0
        }
        return [int]$Plan.ExitCode
    }

    trap {
        Invoke-DispatcherCleanup
        break
    }

    try {
        $null = Register-ObjectEvent -InputObject ([Console]) -EventName CancelKeyPress -Action {
            $event.SourceEventArgs.Cancel = $true
            Invoke-DispatcherCleanup
        }
        $null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action { Invoke-DispatcherCleanup }
    } catch {
        Write-Log "⚠️ 종료 이벤트 등록 실패: $($_.Exception.Message)" WARN
    }

    $verifyGate = Join-Path $RepoRoot "scripts\verify.ps1"
    if (-not (Test-Path $verifyGate)) {
        Write-Log "저장소 루트로 판정된 경로에 scripts\verify.ps1 이 없습니다: $RepoRoot" ERROR
        Write-Log "각 프로젝트의 scripts\ 에 배포된 사본으로 실행하세요 — 중앙 저장소 harness\ 에서 직접 실행하면 루트가 어긋납니다." ERROR
        return 1
    }

    $script:BashExe = Resolve-BashExe
    if (-not $Plan.DryRun -and -not $script:BashExe) {
        Write-Log "bash를 찾을 수 없습니다 — Git Bash 설치/PATH를 확인하세요." ERROR
        return 1
    }

    $checkPipelinePacket = $Plan.CheckPipelinePacket
    $DryRun = $Plan.DryRun
    $chainImplModelFallback = $null

    if ($Plan.Chain) {
        Write-Log "📋 자동 연쇄 모드 시작 (TaskId: $($Plan.TaskId)): 패킷 첫 미완료 단계부터 수렴" INFO
        $chainPipelineBefore = Get-PacketPipelineStatus -PacketPath $checkPipelinePacket
        $chainEffectiveStage = Get-EffectivePipelineStage -PipelineStatus $chainPipelineBefore
        if ($chainEffectiveStage -in @('qa','integration')) { $chainImplModelFallback = & $getRuntimeImplFallback }
        $stagesToCheck = if ($chainEffectiveStage) { @($chainEffectiveStage) } else { @('impl','qa','integration') }
        try {
        $liveActivity = Test-LiveStageActivity -StagesToCheck $stagesToCheck
        if ($liveActivity) {
            Write-Log "⛔ 자동 연쇄/재개 중단 — 살아 있는 단계 실행이 있어 재개하지 않습니다: $liveActivity" ERROR
            Write-Log '살아 있는 lease·락·승인 대기를 보존한 채 종료합니다. 실행이 끝난 뒤 다시 재개하세요.' ERROR
            Write-ChainSummary -State 'blocked' -Stages @() -Warnings @("살아 있는 실행으로 인한 재개 보류 — $liveActivity") -StartedAt (Get-Date) -PipelineBefore $chainPipelineBefore -PipelineAfter $chainPipelineBefore -TreeBefore (Get-TreeState) -TreeAfter (Get-TreeState) -QaVerdict @{ verdict = $null; fresh = $false } -TeamReassignments @($Plan.TeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
            return 1
        }
        $chainStartedAt = Get-Date
        Set-CompletedStageApprovalsSuperseded -PipelineStatus $chainPipelineBefore -Evidence $checkPipelinePacket | Out-Null
        $chainTreeBefore = Get-TreeState
        $gateTier = Get-PacketGateTier -PacketPath $checkPipelinePacket
        $chainQaVerdict = @{ verdict = if ($gateTier -eq 'light') { 'skipped_light_tier' } else { $null }; fresh = $false }
        $chainIntegrationVerdict = $null
        $chainStages = @()
        $chainStageWarnings = New-Object System.Collections.Generic.List[string]
        $chainTeamReassignments = @()
        if ($Plan.PSObject.Properties['TeamReassignments'] -and $null -ne $Plan.TeamReassignments) {
            foreach ($seedReassign in @($Plan.TeamReassignments)) { if ($null -ne $seedReassign) { $chainTeamReassignments += $seedReassign } }
        }
        $pipelineEffectiveStage = Get-EffectivePipelineStage -PipelineStatus $chainPipelineBefore
        # CFG141(R3): 첫 미완료 단계 + 앞 단계 실패 마커 되감기 계산은 큐와 공용 규칙을 쓴다.
        # contracts 모듈을 로드하지 않고 Get-EffectivePipelineStage만 스텁하는 격리 테스트는 스텁 결과를 쓴다.
        if (Get-Command Resolve-PipelineStartStage -ErrorAction SilentlyContinue) {
            $effectiveStage = Resolve-PipelineStartStage -PipelineStatus $chainPipelineBefore -LogDirPath (Resolve-RepoPath $LogDir) -TaskId $TaskId
        } else {
            $effectiveStage = $pipelineEffectiveStage
        }
        if ($effectiveStage -and $effectiveStage -ne $pipelineEffectiveStage) {
            Write-Log "⚠️ [$effectiveStage] 체크박스는 완료로 표시되었으나 실패 마커가 해소되지 않음 — 이 단계부터 재개" WARN
        }
        $allStages = @('impl','qa','integration')
        $effectiveIndex = [array]::IndexOf($allStages, $effectiveStage)
        if ($effectiveIndex -lt 0) {
            Write-ChainSummary -State 'completed' -Stages @() -Warnings @('packet has no incomplete executable stage') -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter $chainPipelineBefore -TreeBefore $chainTreeBefore -TreeAfter $chainTreeBefore -QaVerdict $chainQaVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
            Write-Log '✅ 패킷에 미완료 실행 단계가 없습니다 — 재디스패치 없이 종료' SUCCESS
            if (Get-Command Remove-ImplPrestage -ErrorAction SilentlyContinue) { Remove-ImplPrestage -TaskId $TaskId }
            return 0
        }
        $stagesToRun = @($allStages[$effectiveIndex..($allStages.Count - 1)])
        Write-Log "유효 시작 단계: $effectiveStage (완료 단계 재디스패치 금지)" INFO
        if ($effectiveStage -in @('qa', 'integration')) {
            try {
                $preLoopDefaultImpl = Get-DefaultImplTeamFromRoute -Config $script:ProfileConfig
                $preLoopCtx = Get-TeamQuotaPlanContext -PacketPath $checkPipelinePacket -ProfileConfig $script:ProfileConfig -StageConfig $StageConfig -ProviderHealthPath $script:ProviderHealthPath -RuntimeRoleBinding $script:RuntimeRoleBinding -DefaultImplTeam $preLoopDefaultImpl -Now (Get-Date)
                if ($preLoopCtx.Plan.Stages.integration.Action -eq 'wait') {
                    if ($DryRun) { return 1 }
                    $fpExtra = [pscustomobject]@{ reason = 'final-pending'; teamStates = $preLoopCtx.States }
                    $null = Write-FinalPendingArtifact -TaskId $TaskId -LogDir $LogDir -Extra $fpExtra
                    Write-ChainSummary -State 'final_pending' -Stages $chainStages -Warnings @('최종 대기 — 최종 담당 팀 없음(final_pending)') -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -IntegrationVerdict $chainIntegrationVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                    Write-Log '⏸️ [final_pending] 최종 담당 팀이 없어 최종 대기 상태로 종료합니다 — 회복된 팀이 생기면 같은 작업을 다시 실행하세요.' WARN
                    return 1
                }
            } catch { if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "팀 배정 계산 실패(현행 배정 유지): $($_.Exception.Message)" WARN } }
        }
        # ── CFG121(B): 체인 프리플라이트 verify — 환경성 실패(하류 사본 드리프트 등)를 ② 스폰 전에
        # 차단한다. -Chain에서만 동작하며 -DryRun·-SkipPreflightVerify면 생략한다. 기본(캐시) 모드로
        # 1회 실행하고 단계 원장(ledger)·attempt 번호를 소비하지 않는다. 실패 마커는 $effectiveStage에
        # 남겨 재기동 시 자동 정리되게 한다(preflight 스테이지 금지 — 챌린지 f4).
        if (-not $DryRun -and -not $Plan.SkipPreflightVerify) {
            Write-Log "🔍 [preflight] 체인 시작 전 verify 프리플라이트 실행 (scripts/verify.ps1, 캐시 모드)" INFO
            $preflightResult = Invoke-VerifyGateCore -Stage 'preflight' -AttemptLabel ''
            if (-not $preflightResult.Success) {
                $preflightFailLines = @($preflightResult.Output | Where-Object { $_ -match '\[FAIL\]' })
                $preflightSteps = New-Object System.Collections.Generic.List[string]
                foreach ($pfLine in $preflightFailLines) {
                    $pfMatch = [regex]::Match([string]$pfLine, '\[FAIL\]\s+(.+?)\s+\(\d+(?:\.\d+)?s\)')
                    if ($pfMatch.Success -and -not $preflightSteps.Contains($pfMatch.Groups[1].Value)) {
                        $preflightSteps.Add($pfMatch.Groups[1].Value)
                    }
                }
                if ($preflightSteps.Count -gt 0) {
                    $preflightReason = "preflight verify 실패: $($preflightFailLines -join '; ')"
                } elseif ($preflightResult.FailureReason) {
                    $preflightReason = "preflight verify 실패: $($preflightResult.FailureReason)"
                } else {
                    $preflightReason = 'preflight verify 실패: 원인 미상(verify 출력 없음)'
                }
                $preflightWarnings = if ($preflightFailLines.Count -gt 0) { $preflightFailLines } else { @([string]$preflightResult.FailureReason) }
                Write-Log "❌ [preflight] $preflightReason" ERROR
                Write-FailureMarker -Stage $effectiveStage -Reason $preflightReason
                try { [System.Console]::Beep() } catch { }
                Write-ChainSummary -State 'failed' -Stages @() -Warnings $preflightWarnings -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter $chainPipelineBefore -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -Reason $preflightReason -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                return 1
            }
            Write-Log "✅ [preflight] 프리플라이트 verify 통과 — 체인 진행" SUCCESS
        }
        # A task can resume at QA or Integration after a prior chain invocation.
        # Preserve its per-stage runtime identities: resetting here would erase
        # the logical predecessor before the adjacency check runs.
        $existingRuntime = Read-ChainRuntime
        if (-not $existingRuntime.stages.planning -and $script:PipelineRouting) {
            $planningProfile = [string]$script:PipelineRouting.PlanningProfile
            $planningModel = ''
            if ($script:ProfileConfig.profiles.$planningProfile) { $planningModel = [string]$script:ProfileConfig.profiles.$planningProfile.model }
            Record-ChainRuntime -Stage 'planning' -Model $planningModel -Status 'success' -Reason 'Runtime Role Binding planning identity' -ProfileName $planningProfile
        }
        foreach ($stage in $stagesToRun) {
            try {
                $stageLoopDefaultImpl = Get-DefaultImplTeamFromRoute -Config $script:ProfileConfig
                $stageLoopCtx = Get-TeamQuotaPlanContext -PacketPath $checkPipelinePacket -ProfileConfig $script:ProfileConfig -StageConfig $StageConfig -ProviderHealthPath $script:ProviderHealthPath -RuntimeRoleBinding $script:RuntimeRoleBinding -DefaultImplTeam $stageLoopDefaultImpl -Now (Get-Date) -AllowGoReviewQuery:($stage -eq 'qa' -and -not $DryRun)
                $stageLoopPlan = $stageLoopCtx.Plan.Stages.$stage
                if ($stage -in @('qa', 'integration') -and $stageLoopCtx.Plan.Stages.integration.Action -eq 'wait') {
                    if ($DryRun) { return 1 }
                    $fpExtraLoop = [pscustomobject]@{ reason = 'final-pending'; teamStates = $stageLoopCtx.States }
                    $null = Write-FinalPendingArtifact -TaskId $TaskId -LogDir $LogDir -Extra $fpExtraLoop
                    Write-ChainSummary -State 'final_pending' -Stages $chainStages -Warnings @('최종 대기 — 최종 담당 팀 없음(final_pending)') -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -IntegrationVerdict $chainIntegrationVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                    Write-Log '⏸️ [final_pending] 최종 담당 팀이 없어 최종 대기 상태로 종료합니다 — 회복된 팀이 생기면 같은 작업을 다시 실행하세요.' WARN
                    return 1
                }
                if ($null -ne $stageLoopPlan -and $stageLoopPlan.Action -eq 'stop') {
                    $stageStopMsg = "팀 배정 중단(${stage}): $($stageLoopPlan.Reason)"
                    Write-Log "⛔ $stageStopMsg" ERROR
                    Write-FailureMarker -Stage $stage -Reason $stageStopMsg
                    Write-ChainSummary -State 'blocked' -Stages $chainStages -Warnings @($stageStopMsg) -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -IntegrationVerdict $chainIntegrationVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                    return 1
                }
                if (-not $DryRun -and $stage -eq 'qa' -and $null -ne $stageLoopPlan -and $stageLoopPlan.Action -eq 'skip' -and $stageLoopPlan.Reason -ne 'completed') {
                    $null = Set-PacketQaQuotaSkipEvidence -PacketPath $checkPipelinePacket -TaskId $TaskId -LogDir $LogDir -TeamStates $stageLoopCtx.States -ImplTeams @($stageLoopCtx.Plan.Stages.impl.Teams)
                    Write-Log '⚠️ [qa] QA 생략 — 쿼터 소진 (QA를 맡을 다른 팀 없음)' WARN
                    $chainQaVerdict = @{ verdict = 'skipped_quota'; reason = 'QA 생략 — 쿼터 소진'; fresh = $true }
                    $chainStages += [ordered]@{ stage = 'qa'; success = $true; failureReason = $null; verifyPassed = $true; logPath = $null; qaSkipped = $true }
                    $checkPipelinePacket = Resolve-PacketPathForPostProcessing -PacketPath $checkPipelinePacket -ProjectPath $RepoRoot
                    continue
                }
                if ($null -ne $stageLoopPlan -and $stageLoopPlan.Action -eq 'run') {
                    $stageApply = Set-StageTeamPlanConfig -Stage $stage -TeamPlan $stageLoopCtx.Plan -StageConfig $StageConfig -ProfileConfig $script:ProfileConfig -PipelineRouting $script:PipelineRouting -RepoRoot $RepoRoot -StateDetails $stageLoopCtx.Details -ForceFreeModel:([bool]$script:ForceFreeModel)
                    if ($stageApply.Blocked) {
                        Write-Log "⚠️ [${stage}] 팀 배정 적용 불가(원래 배정으로 진행): $($stageApply.Reason)" WARN
                    }
                    if ($stageApply.Reassignment) {
                        $chainTeamReassignments += $stageApply.Reassignment
                        Write-Log ("쿼터 팀 전환: {0} {1} → {2} ({3})" -f $stage, $stageApply.Reassignment.from, $stageApply.Reassignment.to, $stageApply.Reassignment.reason) INFO
                    }
                }
            } catch { if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "팀 배정 계산 실패(현행 배정 유지): $($_.Exception.Message)" WARN } }
            if ($stage -ne $stagesToRun[0]) {
                $adjCheck = Test-ChainAdjacency -Stage $stage
                if (-not $adjCheck.Allowed) {
                    $adjReason = "인접 단계 family 중복: [$($adjCheck.Predecessor)]($($adjCheck.PredecessorModel), family=$($adjCheck.PredecessorFamily)) → [$stage](family=$($adjCheck.CurrentFamily)) — 동일 family 연속 처리"
                    Write-Log "⛔ [$stage] $adjReason" ERROR
                    Write-Log "원칙 4: 동일 모델이 2단계 이상 연속 처리되지 않도록 해야 합니다. 사용자 지침을 받으세요." ERROR
                    Write-BlockedMarker -Stage $stage -Reason $adjReason -OwnerTaskId $TaskId -OwnerProcessId $PID
                    Record-ChainRuntime -Stage $stage -Model $adjCheck.CurrentModel -Status 'blocked_adjacency' -Reason $adjReason
                    Write-ChainBlockedMarker -Reason $adjReason -PredecessorStage $adjCheck.Predecessor -PredecessorModel $adjCheck.PredecessorModel -CurrentStage $stage -CurrentModel $adjCheck.CurrentModel -RecoverySteps @(
                        '패킷의 Runtime Role Binding을 변경해 다른 family의 팀으로 재배정'
                        'model-profiles.local.json의 roles 항목을 편집해 쿼터가 남은 프로필로 재배정'
                    )
                    try { [System.Console]::Beep(1000, 2000); [System.Console]::Beep(800, 2000) } catch { }
                    Write-ChainSummary -State 'blocked' -Stages $chainStages -Warnings @($adjReason) -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                    return 1
                }
            }
            if ($stage -eq 'integration' -and -not $DryRun -and $gateTier -eq 'light') {
                Write-Log 'ℹ️ 경량 게이트 등급(패킷 선언) — QA verdict 게이트 생략, ⑤ 그대로 진행' INFO
            } else {
                # CFG134(R5): qa를 건너뛰고 integration부터 시작하는 체인이라면 gate 전에 verdict 파일을
                # 읽어 qaVerdict 요약(verdict·userOverride)을 채운다 — chain-summary qaVerdict가
                # null로 남아 override가 기록되지 않는 누수(R5)를 막는다.
                if ($stage -eq 'integration' -and -not $DryRun -and $null -eq $chainQaVerdict.verdict) {
                    $loopSkipValid = $false
                    if (Get-Command Test-QaQuotaSkipEvidence -ErrorAction SilentlyContinue) {
                        $loopSkipValid = [bool](Test-QaQuotaSkipEvidence -TaskId $TaskId -LogDir $LogDir -PacketPath $checkPipelinePacket).Valid
                    }
                    if ($loopSkipValid) {
                        $chainQaVerdict = @{ verdict = 'skipped_quota'; reason = 'QA 생략 — 쿼터 소진'; fresh = $true }
                    } else {
                        $staleQaSummary = Get-StaleQaVerdictSummary -StageConfig $StageConfig
                        if ($null -ne $staleQaSummary) { $chainQaVerdict = $staleQaSummary }
                    }
                }
                $loopGateSkipValid = $false
                $partialSkip = $false
                if (Get-Command Test-QaQuotaSkipEvidence -ErrorAction SilentlyContinue) {
                    $proof = Test-QaQuotaSkipEvidence -TaskId $TaskId -LogDir $LogDir -PacketPath $checkPipelinePacket
                    $loopGateSkipValid = $proof.Valid
                    $partialSkip = $proof.PacketMarker -or $proof.FilePresent
                }
                if ($stage -eq 'integration' -and -not $DryRun -and -not $loopGateSkipValid -and ($partialSkip -or -not (Test-QaVerdict -QaDispatchedAt $null))) {
                    Write-FailureMarker -Stage 'integration' -Reason 'QA verdict 미통과 — ⑤ 진행 중단'
                    Write-ChainSummary -State 'blocked' -Stages $chainStages -Warnings @('QA verdict 미통과 — ⑤ 진행 중단') -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                    return 1
                }
            }
            if ($stage -eq 'integration' -and -not $DryRun) {
                # CFG134(R6e): 사용자 해제된 blocked는 pass와 같은 개별 로그로 구분해 출력한다.
                if ($chainQaVerdict -and $chainQaVerdict.userOverride) {
                    Write-Log "📌 [integration] QA verdict blocked — 사용자 결정으로 해제($($chainQaVerdict.userOverride.reason)) — 자동 연쇄 진행. 완료 정리는 검증 통과 후에만 허용" INFO
                    $null = Add-QaOverrideNoticeToIntegrationPrompt -StageConfig $StageConfig
                } else {
                    Write-Log '📌 [integration] QA verdict pass — 자동 연쇄 진행. 완료 정리는 검증 통과 후에만 허용' INFO
                }
            }
            $result = Invoke-StageWithLock -Stage $stage -PromptOverride '' -CheckPipelineBefore ($stage -eq 'impl') -CheckPipelinePacket $checkPipelinePacket
            if ($stage -eq 'impl' -and -not $DryRun) {
                # CFG140(R3): 새 구현 결과로 덮는다(폴백 없이 성공하면 null).
                $chainImplModelFallback = & $getRuntimeImplFallback
            }
            if ($result.FinalPending -and -not $DryRun) {
                $null = Write-FinalPendingArtifact -TaskId $TaskId -LogDir $LogDir
                Write-ChainSummary -State 'final_pending' -Stages $chainStages -Warnings @('최종 대기') -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                return 1
            }
            if (-not $DryRun -and $stage -eq 'integration' -and $result -and $result.Success) {
                try {
                    $fpSuccessPath = Resolve-RepoPath "$LogDir/$TaskId-final-pending.json"
                    if (Test-Path -LiteralPath $fpSuccessPath) { Remove-Item -LiteralPath $fpSuccessPath -Force -ErrorAction SilentlyContinue }
                } catch { }
            }
            if ($stage -eq 'qa' -and $result.Success -and -not $result.QaSkipped -and -not $DryRun -and (Get-Command Read-ChainRuntime -ErrorAction SilentlyContinue)) {
                $actualQa = (Read-ChainRuntime).stages.qa
                foreach ($change in @($chainTeamReassignments) + @($script:StageTeamReassignments)) {
                    if ($change.reason -eq 'go-review-substitute' -and $actualQa.model -like 'opencode-go/*') {
                        $change.reviewModel = [string]$actualQa.model
                    }
                }
            }
            if ($script:StageTeamReassignments) {
                foreach ($stageReassign in @($script:StageTeamReassignments)) {
                    if ($null -ne $stageReassign) { $chainTeamReassignments += $stageReassign }
                }
                $script:StageTeamReassignments = @()
            }
            # CFG136(R5): 단계 결과의 Warnings(예: Auto Push: false 위반 push 감지)를 체인 요약으로 전달한다.
            if ($null -ne $result) {
                $resultWarnings = @()
                if ($result -is [System.Collections.IDictionary]) {
                    if ($result.Contains('Warnings')) { $resultWarnings = @($result['Warnings']) }
                } elseif ($result.PSObject.Properties['Warnings']) {
                    $resultWarnings = @($result.Warnings)
                }
                foreach ($resultWarning in $resultWarnings) {
                    if (-not [string]::IsNullOrWhiteSpace([string]$resultWarning)) { $chainStageWarnings.Add([string]$resultWarning) }
                }
            }
            if ($stage -eq 'integration' -and -not $DryRun) {
                # CFG105/CFG131: 완료 정리가 패킷을 archive/로 옮겼거나 verdict 차단으로 실패한 경우에도
                # 체인 요약(pipelineStatus.after)과 P4 경고가 같은 패킷을 찾도록 성공·실패 무관하게 재해석한다.
                $checkPipelinePacket = Resolve-PacketPathForPostProcessing -PacketPath $checkPipelinePacket
            }
            $verifyPassedValue = [bool]$result.Success
            if ($result -is [System.Collections.IDictionary] -and $result.Contains('VerifyPassed') -and $null -ne $result['VerifyPassed']) {
                $verifyPassedValue = [bool]$result['VerifyPassed']
            }
            $stageSummaryEntry = [ordered]@{ stage = $stage; success = [bool]$result.Success; failureReason = $result.FailureReason; verifyPassed = $verifyPassedValue; logPath = $StageConfig[$stage].LogFile }
            $stageQuotaPreempted = $null
            if ($result -is [System.Collections.IDictionary]) {
                if ($result.Contains('QuotaPreempted')) { $stageQuotaPreempted = $result['QuotaPreempted'] }
            } elseif ($null -ne $result -and $result.PSObject.Properties['QuotaPreempted']) {
                $stageQuotaPreempted = $result.QuotaPreempted
            }
            if ($null -ne $stageQuotaPreempted) { $stageSummaryEntry.quotaPreempted = $stageQuotaPreempted }
            $chainStages += $stageSummaryEntry
            if ($stage -eq 'integration') {
                $chainIntegrationVerdict = $null
                if ($result -is [System.Collections.IDictionary] -and $result.Contains('IntegrationVerdict')) { $chainIntegrationVerdict = $result['IntegrationVerdict'] }
                if ($null -eq $chainIntegrationVerdict -and -not $DryRun -and $result -is [System.Collections.IDictionary] -and $result.Contains('CycleId') -and $null -ne $result['CycleId']) {
                    try {
                        $ivPath = Resolve-RepoPath ($StageConfig['integration'].VerdictFile)
                        if (Test-Path -LiteralPath $ivPath) {
                            $ivJson = Get-Content -LiteralPath $ivPath -Raw -Encoding UTF8 | ConvertFrom-Json
                            # CFG131(INT-001): 마지막 attempt 시작 이후에 쓴 파일만 fresh. 시작 시각을 모르면 확인 불가 → false.
                            $ivFresh = $false
                            if ($null -ne $script:LastStageAttemptStartedAt) {
                                $ivFresh = ((Get-Item -LiteralPath $ivPath).LastWriteTimeUtc -ge ([datetime]$script:LastStageAttemptStartedAt).ToUniversalTime())
                            }
                            $chainIntegrationVerdict = @{ verdict = [string]$ivJson.verdict; reason = [string]$ivJson.reason; fresh = $ivFresh }
                        }
                    } catch { }
                }
            }
            if (-not $result.Success) {
                $integrationBlocked = ($stage -eq 'integration' -and $result -is [System.Collections.IDictionary] -and $result.Contains('IntegrationVerdictBlocked') -and $result['IntegrationVerdictBlocked'])
                $chainState = if ($result.Outcome -eq 'approval_required') { 'approval_required' } elseif ($integrationBlocked) { 'blocked' } else { 'failed' }
                $chainWarnings = if ($result.Outcome -eq 'approval_required') { @("승인 대기 — 기록: $($result.ApprovalPath)") } else { @($result.FailureReason) }
                if ($chainStageWarnings.Count -gt 0) { $chainWarnings = @($chainWarnings) + @($chainStageWarnings) }
                if ($stage -eq 'qa') {
                    try {
                        $vfPath = Resolve-RepoPath ($StageConfig['qa'].VerdictFile)
                        if (Test-Path -LiteralPath $vfPath) {
                            $vfJson = Get-Content -LiteralPath $vfPath -Raw -Encoding UTF8 | ConvertFrom-Json
                            $chainQaVerdict = @{ verdict = [string]$vfJson.verdict; reason = [string]$vfJson.reason; fresh = $true; synthetic = [bool]$vfJson.synthetic; userOverride = Get-QaVerdictOverrideSummary -VerdictObj $vfJson }
                        }
                    } catch { }
                }
                Write-ChainSummary -State $chainState -Stages $chainStages -Warnings $chainWarnings -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -IntegrationVerdict $chainIntegrationVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                Write-Log "❌ [$stage] 파이프라인 중단 (상태: $chainState, 로그: $($StageConfig[$stage].LogFile))" ERROR
                return 1
            }
            if ($stage -eq 'qa' -and -not $DryRun -and -not $result.QaSkipped -and -not (Test-QaVerdict -QaDispatchedAt $result.QaDispatchedAt -ExpectedCycle $result.CycleId -SealReason $result.SealReason -AbnormalExitCode $result.AbnormalExitCode)) {
                $actualQaVerdict = $null
                try {
                    $vfPath = Resolve-RepoPath ($StageConfig['qa'].VerdictFile)
                    if (Test-Path -LiteralPath $vfPath) {
                        $vfJson = Get-Content -LiteralPath $vfPath -Raw -Encoding UTF8 | ConvertFrom-Json
                        $actualQaVerdict = @{ verdict = [string]$vfJson.verdict; reason = [string]$vfJson.reason; fresh = $true; synthetic = [bool]$vfJson.synthetic; userOverride = Get-QaVerdictOverrideSummary -VerdictObj $vfJson }
                    }
                } catch { }
                if ($actualQaVerdict) { $chainQaVerdict = $actualQaVerdict }
                Write-FailureMarker -Stage 'qa' -Reason 'QA verdict 미통과 — ⑤ 진행 중단'
                Write-ChainSummary -State 'blocked' -Stages $chainStages -Warnings @('QA verdict 미통과 — ⑤ 진행 중단') -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -IntegrationVerdict $chainIntegrationVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
                return 1
            }
            if ($stage -eq 'qa') {
                if ($result.QaSkipped) {
                    $chainQaVerdict = @{ verdict = 'skipped_quota'; reason = 'QA 생략 — 쿼터 소진'; fresh = $true }
                } else {
                    $actualQaVerdict = $null
                    try {
                        $vfPath = Resolve-RepoPath ($StageConfig['qa'].VerdictFile)
                        if (Test-Path -LiteralPath $vfPath) {
                            $vfJson = Get-Content -LiteralPath $vfPath -Raw -Encoding UTF8 | ConvertFrom-Json
                            $actualQaVerdict = @{ verdict = [string]$vfJson.verdict; fresh = $true; synthetic = [bool]$vfJson.synthetic; userOverride = Get-QaVerdictOverrideSummary -VerdictObj $vfJson }
                        }
                    } catch { }
                    $chainQaVerdict = if ($actualQaVerdict) { $actualQaVerdict } else { @{ verdict = 'pass'; fresh = $true } }
                }
            }
            if ($stage -eq 'qa' -and -not $DryRun -and $result.CycleId) { Resolve-ApprovalRecords -Stage 'qa' -ResolvingCycle $result.CycleId }
            Start-Sleep -Seconds 2
        }
        Write-ChainSummary -State 'completed' -Stages $chainStages -Warnings @($chainStageWarnings) -StartedAt $chainStartedAt -PipelineBefore $chainPipelineBefore -PipelineAfter (Get-PacketPipelineStatus $checkPipelinePacket) -TreeBefore $chainTreeBefore -TreeAfter (Get-TreeState) -QaVerdict $chainQaVerdict -IntegrationVerdict $chainIntegrationVerdict -TeamReassignments @($chainTeamReassignments) -LocalOverrides @($Plan.LocalOverrides) -ImplModelFallback $chainImplModelFallback | Out-Null
        Write-Log "🎉 파이프라인 완료 — impl/qa/integration 로그는 $LogDir 참조" SUCCESS
        # CFG105 Done When 2: integration 성공 종료 후 DONE 패킷이 packets/에 남았는지 관찰 경고(비차단).
        if (Get-Command Write-PostChainArchiveWarning -ErrorAction SilentlyContinue) {
            Write-PostChainArchiveWarning -RepoRoot $RepoRoot
        }
        if (Get-Command Remove-ImplPrestage -ErrorAction SilentlyContinue) { Remove-ImplPrestage -TaskId $TaskId }
        return 0
        } finally {
            & $writeImplFallbackNotice $chainImplModelFallback
        }
    } else {
        $singleStage = $Plan.Stage
        if (-not $singleStage) { Write-Log "오류: -Stage 또는 -Chain 옵션이 필요합니다." ERROR; return 1 }
        $standalonePipeline = Get-PacketPipelineStatus -PacketPath $checkPipelinePacket
        Set-CompletedStageApprovalsSuperseded -PipelineStatus $standalonePipeline -Evidence $checkPipelinePacket | Out-Null
        $effectiveStage = Get-EffectivePipelineStage -PipelineStatus $standalonePipeline
        if ($effectiveStage -and $effectiveStage -ne $singleStage) {
            $requestedIndexes = Get-StagePipelineIndexes -Stage $singleStage
            $requestedItems = @($standalonePipeline.Items | Where-Object { $requestedIndexes -contains $_.Index })
            if ($requestedItems.Count -gt 0 -and @($requestedItems | Where-Object { -not $_.Checked }).Count -eq 0) {
                Write-Log "✅ [$singleStage] 이미 완료됨 — 재디스패치하지 않고 첫 미완료 단계 [$effectiveStage]로 수렴" SUCCESS
                $singleStage = $effectiveStage
            }
        }
        $singlePrompt = $Plan.Prompt
        if ($singleStage -eq 'qa' -or $singleStage -eq 'integration') {
            try {
                $singleDefaultImpl = Get-DefaultImplTeamFromRoute -Config $script:ProfileConfig
                $singleCtx = Get-TeamQuotaPlanContext -PacketPath $checkPipelinePacket -ProfileConfig $script:ProfileConfig -StageConfig $StageConfig -ProviderHealthPath $script:ProviderHealthPath -RuntimeRoleBinding $script:RuntimeRoleBinding -DefaultImplTeam $singleDefaultImpl -Now (Get-Date) -AllowGoReviewQuery:($singleStage -eq 'qa' -and -not $DryRun)
                $singlePlanEntry = $singleCtx.Plan.Stages.$singleStage
                if ($singleCtx.Plan.Stages.integration.Action -eq 'wait') {
                    if ($DryRun) { return 1 }
                    $fpExtraSingle = [pscustomobject]@{ reason = 'final-pending'; teamStates = $singleCtx.States }
                    $null = Write-FinalPendingArtifact -TaskId $TaskId -LogDir $LogDir -Extra $fpExtraSingle
                    Write-Log '⏸️ [final_pending] 최종 담당 팀이 없어 최종 대기 상태로 기록합니다.' WARN
                    return 1
                }
                if ($null -ne $singlePlanEntry -and $singlePlanEntry.Action -eq 'stop') {
                    Write-Log "⛔ [팀 배정 중단] $($singlePlanEntry.Reason)" ERROR
                    return 1
                }
                if (-not $DryRun -and $singleStage -eq 'qa' -and $null -ne $singlePlanEntry -and $singlePlanEntry.Action -eq 'skip' -and $singlePlanEntry.Reason -ne 'completed') {
                    $null = Set-PacketQaQuotaSkipEvidence -PacketPath $checkPipelinePacket -TaskId $TaskId -LogDir $LogDir -TeamStates $singleCtx.States -ImplTeams @($singleCtx.Plan.Stages.impl.Teams)
                    Write-Log '⚠️ [qa] QA 생략 — 쿼터 소진 (단독 실행)' WARN
                    return 0
                }
                if ($null -ne $singlePlanEntry -and $singlePlanEntry.Action -eq 'run') {
                    $null = Set-StageTeamPlanConfig -Stage $singleStage -TeamPlan $singleCtx.Plan -StageConfig $StageConfig -ProfileConfig $script:ProfileConfig -PipelineRouting $script:PipelineRouting -RepoRoot $RepoRoot -StateDetails $singleCtx.Details -ForceFreeModel:([bool]$script:ForceFreeModel)
                }
            } catch { if (Get-Command Get-TeamQuotaPlanContext -ErrorAction SilentlyContinue) { Write-Log "팀 배정 계산 실패(현행 배정 유지): $($_.Exception.Message)" WARN } }
        }
        if ($singleStage -eq 'integration' -and -not $DryRun) {
            if ($Plan.SkipVerdictGate) {
                Write-Log 'WARNING: -SkipVerdictGate bypasses the standalone integration QA verdict gate.' WARN
            } elseif ((Get-PacketGateTier -PacketPath $checkPipelinePacket) -eq 'light') {
                Write-Log 'ℹ️ 경량 게이트 등급(패킷 선언) — QA verdict 게이트 생략, ⑤ 그대로 진행' INFO
            } else {
                $singleGateSkipValid = $false
                $partialSkip = $false
                if (Get-Command Test-QaQuotaSkipEvidence -ErrorAction SilentlyContinue) {
                    $proof = Test-QaQuotaSkipEvidence -TaskId $TaskId -LogDir $LogDir -PacketPath $checkPipelinePacket
                    $singleGateSkipValid = $proof.Valid
                    $partialSkip = $proof.PacketMarker -or $proof.FilePresent
                }
                if (-not $singleGateSkipValid -and ($partialSkip -or -not (Test-QaVerdict -QaDispatchedAt $null))) {
                    Write-FailureMarker -Stage 'integration' -Reason 'QA verdict 미통과 — ⑤ 진행 중단'
                    return 1
                }
                # CFG134(R5): 단독 ⑤는 chain-summary를 쓰지 않으므로 게이트 통과 뒤 blocked 사용자 해제가
                # 확인된 경우에만 WARN 로그로 남기고 ⑤ 프롬프트(DefaultPrompt 및 명시 -Prompt)에 사유 문구를 덧붙인다.
                $staleQaSummary = if (-not $singleGateSkipValid) { Get-StaleQaVerdictSummary -StageConfig $StageConfig }
                if ($null -ne $staleQaSummary -and $staleQaSummary.verdict -eq 'blocked' -and $staleQaSummary.userOverride -and -not [string]::IsNullOrWhiteSpace([string]$staleQaSummary.userOverride.reason)) {
                    $overrideReason = [string]$staleQaSummary.userOverride.reason
                    Write-Log "⚠️ [integration] 단독 ⑤ 실행 — QA verdict blocked를 사용자 결정으로 해제($overrideReason) — chain-summary 미작성 경로" WARN
                    $null = Add-QaOverrideNoticeToIntegrationPrompt -StageConfig $StageConfig
                    if (-not [string]::IsNullOrWhiteSpace($singlePrompt)) {
                        $notice = "QA blocked를 사용자가 해제함: $overrideReason — 이 항목은 차단 사유로 삼지 않는다"
                        if ($singlePrompt.IndexOf($notice, [System.StringComparison]::Ordinal) -lt 0) {
                            $singlePrompt = $singlePrompt + "`n$notice"
                        }
                    }
                }
            }
        }
        $result = Invoke-StageWithLock -Stage $singleStage -PromptOverride $singlePrompt -CheckPipelineBefore $true -CheckPipelinePacket $checkPipelinePacket
        $ok = $result.Success
        if ($result.FinalPending -and -not $DryRun) {
            $null = Write-FinalPendingArtifact -TaskId $TaskId -LogDir $LogDir
            return 1
        }
        if (-not $DryRun -and $ok -and $singleStage -eq 'integration') {
            try {
                $fpSinglePath = Resolve-RepoPath "$LogDir/$TaskId-final-pending.json"
                if (Test-Path -LiteralPath $fpSinglePath) { Remove-Item -LiteralPath $fpSinglePath -Force -ErrorAction SilentlyContinue }
            } catch { }
        }
        if ($ok -and $singleStage -eq 'qa' -and -not $DryRun -and -not $result.QaSkipped) {
            $ok = Test-QaVerdict -QaDispatchedAt $result.QaDispatchedAt -ExpectedCycle $result.CycleId -SealReason $result.SealReason -AbnormalExitCode $result.AbnormalExitCode
            if (-not $ok) { Write-FailureMarker -Stage 'qa' -Reason 'QA verdict 미통과 — ⑤ 진행 중단' }
            if ($ok -and $result.CycleId) { Resolve-ApprovalRecords -Stage 'qa' -ResolvingCycle $result.CycleId }
        }
        # CFG105 Done When 2: 단독 integration 성공 후에도 DONE 패킷 packets/ 잔존을 관찰 경고(비차단).
        if ($ok -and $singleStage -eq 'integration' -and -not $DryRun) {
            if (Get-Command Write-PostChainArchiveWarning -ErrorAction SilentlyContinue) {
                Write-PostChainArchiveWarning -RepoRoot $RepoRoot
            }
        }
        return [int](-not $ok)
    }
}


function Get-DispatchCycleStatePath {
    param([string]$Stage)
    return (Resolve-RepoPath "$LogDir/$TaskId-$Stage-cycles.json")
}

# 사이클 원자 할당(읽기-증가-쓰기, temp-file + Move-Item). 동일 단계는 Enter-DispatchLock 안에서만
# 호출되므로 같은 TaskId/Stage 사이클 번호가 동시에 두 프로세스에서 갈라지지 않는다.
# 상태 파일이 손상되면 로그 파일명에서 마지막 cycle을 재스캔해 복구한다(재사용 금지).
function New-DispatchCycle {
    param([string]$Stage)
    $path = Get-DispatchCycleStatePath $Stage
    $parent = Split-Path -Parent $path
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

    $existing = @()
    $nextId = 1
    if (Test-Path -LiteralPath $path) {
        try {
            $state = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $state -and $null -ne $state.cycles) {
                $existing = @($state.cycles | Where-Object { $null -ne $_.id })
                $ids = @($existing | ForEach-Object { try { [int]$_.id } catch { 0 } })
                if ($ids.Count -gt 0) { $nextId = ([int]($ids | Measure-Object -Maximum).Maximum) + 1 }
            }
        } catch {
            # 손상 상태는 조용히 1로 되돌리지 않는다 — 재사용을 막기 위해 attempt 로그명에서 마지막 cycle을 찾는다.
            Write-Log "⚠️ 디스패치 사이클 상태 파일 손상($path) — 로그에서 마지막 cycle 재스캔으로 복구합니다" WARN
            $existing = @()
            $lastKnown = 0
            $logDirAbs = Resolve-RepoPath $LogDir
            if (Test-Path $logDirAbs) {
                foreach ($f in @(Get-ChildItem -LiteralPath $logDirAbs -File -Filter "$TaskId-$Stage.cycle*.attempt*" -ErrorAction SilentlyContinue)) {
                    $m = [regex]::Match($f.Name, '\.cycle(?<id>\d+)\.attempt')
                    if ($m.Success) {
                        $cid = 0
                        if ([int]::TryParse($m.Groups['id'].Value, [ref]$cid) -and $cid -gt $lastKnown) { $lastKnown = $cid }
                    }
                }
            }
            $nextId = $lastKnown + 1
        }
    }

    $value = [ordered]@{
        schemaVersion = 1
        taskId = $TaskId
        stage = $Stage
        cycles = @($existing) + @([ordered]@{ id = $nextId; token = ('cycle{0:D4}' -f $nextId); allocatedAt = [datetime]::UtcNow.ToString('o') })
    }
    Write-AtomicJson -Path $path -Value $value -Depth 6
    return @{ Id = $nextId; Token = ('cycle{0:D4}' -f $nextId) }
}
