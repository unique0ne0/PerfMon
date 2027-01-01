param(
    [string]$ProjectRoot,
    [int]$MaxTotalBytes = 16384,
    # Start  = SessionStart: inject every unconsumed carry-over body (original behaviour).
    # Prompt = per-prompt hook (Claude/Codex UserPromptSubmit, Gemini BeforeAgent): stay
    #          silent unless another session added/changed/consumed a carry-over file since
    #          this session last looked, or the session resumes after IdleHours of no prompts.
    # List   = /0 command: print the numbered one-line pending list to stdout and exit
    #          (no session-state writes).
    [ValidateSet('Start', 'Prompt', 'List')][string]$Event = 'Start',
    # text   = plain stdout (Claude, Codex).  gemini = hookSpecificOutput.additionalContext JSON,
    #          because Gemini CLI rejects plain-text stdout.
    # claude = SessionStart JSON carrying both the user-facing "처리 대기 목록" (systemMessage)
    #          and the existing carry-over body (hookSpecificOutput.additionalContext).
    [ValidateSet('text', 'gemini', 'claude')][string]$Format = 'text',
    [double]$IdleHours = 2,
    # CFG128/CFG129 레인 필터(/0 전용).  Start/Prompt는 무시한다(-Lane을 넘기지 않는다).
    # 빈 문자열·'all' = 전체 보기.  이름 형식은 List 분기에서만 검증한다(무검증 바인딩 —
    # ValidatePattern을 걸면 잘못된 이름이 exit 1이 되어 /0 화면이 오류로 끊긴다).
    [string]$Lane = ''
)

$ErrorActionPreference = 'Stop'

# The SessionStart boundary must never be blocked by this hook (Done When 3).
function Exit-Silent { exit 0 }
trap { Exit-Silent }

# Korean carry-over text must survive the hook boundary: Windows PowerShell 5.1
# defaults stdout to the ANSI/OEM code page, while Claude Code decodes hook
# stdout as UTF-8.  Pin UTF-8 (no BOM) so the injected body is not mangled.
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::OutputEncoding = $utf8NoBom
    $OutputEncoding = $utf8NoBom
} catch { }

function Get-CarryoverSortTime {
    # Primary key: the filename timestamp (session-carryover-YYYYMMDD-HHMM.md).
    # Files whose name does not parse fall back to LastWriteTime so ordering is
    # still deterministic (challenge review: filename first, LastWriteTime fallback).
    param([System.IO.FileInfo]$File)
    if ($File.BaseName -match '^session-carryover-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})$') {
        try {
            return [datetime]::new([int]$matches[1], [int]$matches[2], [int]$matches[3], [int]$matches[4], [int]$matches[5], 0, [System.DateTimeKind]::Local)
        } catch { }
    }
    return $File.LastWriteTime
}

function Get-FileStamp {
    param([System.IO.FileInfo]$File)
    return "$($File.LastWriteTimeUtc.Ticks):$($File.Length)"
}

# ── 처리 대기 목록 (사용자 화면 systemMessage, CFG113) ────────────────────────
# carry-over 상태 태그(session-carryover SKILL.md).  태그는 미결 줄 끝의 대괄호
# 토큰이다: [다음순서], [사용자결정대기: …], [시간경과: …], [지금처리], [승인대기].
$script:CarryoverKnownTags = @('지금처리', '사용자결정대기', '승인대기', '시간경과', '다음순서', '관찰대기')

# 버킷 출력 순서(우선순위 높음 → 낮음).  지금처리=즉시 실행 대상이라 최상위,
# 승인대기는 사용자 응답을 기다리는 점에서 사용자결정대기 바로 뒤에 둔다.
$script:CarryoverBucketOrder = @(
    '지금처리', '사용자결정대기', '승인대기', '다음순서',
    '시간경과·도래', '시간경과·미도래', '시간경과·날짜 미상', '관찰대기',
    '기타', '태그 없음'
)

function Get-CarryoverItemId {
    param([string]$Line)
    $m = [regex]::Match($Line, 'CO-\d{4}-\d{4}-\d{2}')
    if ($m.Success) { return $m.Value }
    return $null
}

function Get-CarryoverTimeStatus {
    # [시간경과: 2026-10-14경] → 도래(오늘 포함)/미도래.  날짜가 없거나 잘못된
    # 날짜(예: 2026-02-31)면 날짜 미상.  예외가 훅 전체를 침묵시키지 않도록 try/catch.
    param([string]$Line)
    $m = [regex]::Match($Line, '\[시간경과[^\]]*?(\d{4})-(\d{2})-(\d{2})')
    if (-not $m.Success) { return '날짜 미상' }
    try {
        $date = [datetime]::new([int]$m.Groups[1].Value, [int]$m.Groups[2].Value, [int]$m.Groups[3].Value)
    } catch {
        return '날짜 미상'
    }
    if ($date -le (Get-Date).Date) { return '도래' }
    return '미도래'
}

function Get-CarryoverBucket {
    # 한 줄에 태그가 여럿이면 우선순위 지금처리 > 사용자결정대기 > 승인대기 >
    # 다음순서 > 시간경과 > 태그 없음으로 한 버킷에만 넣는다.
    param([string]$Line)
    $found = @()
    foreach ($m in [regex]::Matches($Line, '\[([^\]]*)\]')) {
        $name = ($m.Groups[1].Value -split '[:\(]', 2)[0].Trim()
        if (($script:CarryoverKnownTags -contains $name) -and ($found -notcontains $name)) { $found += $name }
    }
    if ($found -contains '지금처리') { return '지금처리' }
    if ($found -contains '사용자결정대기') { return '사용자결정대기' }
    if ($found -contains '승인대기') { return '승인대기' }
    if ($found -contains '다음순서') { return '다음순서' }
    if ($found -contains '시간경과') { return "시간경과·$(Get-CarryoverTimeStatus $Line)" }
    if ($found -contains '관찰대기') { return '관찰대기' }
    # 기타: CarryoverKnownTags의 모든 태그가 전용 버킷을 가져 현재는 도달 불가.
    # 향후 태그만 추가하고 분기를 빠뜨릴 때를 위한 안전망으로 유지한다.
    if ($found.Count -gt 0) { return '기타' }
    return '태그 없음'
}

# ── 레인(lane) — CFG128, CFG129 재정의 ─────────────────────────────────────
# 레인은 세션 상태가 아니라 항목(인계 미결 항목·패킷)의 업무 분류다.  이름은 소문자 정규화
# 후 비교하며, 인계 항목은 줄 끝 태그 영역의 `[lane:<이름>]`, 패킷은 `## Transition`의
# `- Lane:` 줄로 표기한다.  표기가 없거나 형식이 깨진 값은 shared(미분류)로 안전 폴백한다
# (훅 차단 금지).  `-Lane <x>` 필터는 엄격해서 shared를 숨기고 `— 미분류 N`으로 건수만 알린다.
# `shared`(미분류)·`all`(전체 보기)은 레인 이름으로 쓰지 않는다.
$script:LaneNamePattern = '^[a-z0-9][a-z0-9-]{0,15}$'
$script:LaneReservedNames = @('shared', 'all')

function Test-LaneName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    return ($Name -cmatch $script:LaneNamePattern)
}

function ConvertTo-LaneName {
    # 소문자 정규화 + 형식·예약어 검증.  위반은 $null(호출자가 폴백을 고른다).
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    $value = $Name.Trim().ToLowerInvariant()
    if (-not (Test-LaneName $value)) { return $null }
    if ($script:LaneReservedNames -contains $value) { return $null }
    return $value
}

function Get-CarryoverLineLane {
    # 줄 끝 태그 영역(`(\s*\[[^\]]*\])+\s*$`)의 `[lane:<값>]`만 본다 — 본문·굵은 제목 안의
    # 언급은 레인 표기가 아니다.  태그 없음·형식 위반·예약어는 shared.
    param([string]$Line)
    $tail = [regex]::Match($Line, '((?:\s*\[[^\]]*\])+)\s*$')
    if (-not $tail.Success) { return 'shared' }
    $m = [regex]::Match($tail.Groups[1].Value, '\[lane:([^\]]*)\]', 'IgnoreCase')
    if (-not $m.Success) { return 'shared' }
    $lane = ConvertTo-LaneName $m.Groups[1].Value
    if (-not $lane) { return 'shared' }
    return $lane
}

function Get-CarryoverPendingItems {
    # 미소비 인계 파일들에서 미체크 `- [ ]` 항목 줄만 추려 돌려준다.
    param([System.IO.FileInfo[]]$Files)

    $allFiles = @($Files)
    $resolvedIds = @{}
    $seenIds = @{}
    $items = New-Object System.Collections.ArrayList

    # 1차: 해결된 ID 수집(해결 기록 우선).  `- [x]`는 어디서든, `- CO-…` 줄은
    # `해결·폐기` 절 안에서만 해결로 본다.  코드 펜스 안은 제외한다.
    foreach ($file in $allFiles) {
        $lines = $null
        try { $lines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8) } catch { continue }
        $inFence = $false
        $inResolvedSection = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*```') { $inFence = -not $inFence; continue }
            if ($inFence) { continue }
            if ($line -match '^\s*#{1,6}\s') {
                $inResolvedSection = ($line -match '^\s*#{1,6}\s*해결')
                continue
            }
            $id = Get-CarryoverItemId $line
            if (($line -match '^\s*- \[x\]') -or ($inResolvedSection -and $id)) {
                if ($id) { $resolvedIds[$id] = $true }
            }
        }
    }

    # 2차: 미체크 항목 수집.  최상위 `- [ ]` 줄만, 코드 펜스·인용문(`>`) 제외,
    # 해결된 ID·중복 ID는 1회만.
    foreach ($file in $allFiles) {
        $lines = $null
        try { $lines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8) } catch { continue }
        $inFence = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*```') { $inFence = -not $inFence; continue }
            if ($inFence) { continue }
            if ($line -match '^\s*>') { continue }
            if ($line -notmatch '^- \[ \]') { continue }
            $id = Get-CarryoverItemId $line
            if ($id) {
                if ($resolvedIds.ContainsKey($id)) { continue }
                if ($seenIds.ContainsKey($id)) { continue }
                $seenIds[$id] = $true
            }
            [void]$items.Add($line)
        }
    }

    return ,$items
}

# ── 처리 대기 목록 단일 모델 (세션 시작 systemMessage · /0 공용) ──────────────────
# 4개 구역으로 묶고 통번호를 매긴다:  tt1. 제목 (id) + 다음 줄 요약
#   처리대상패킷 = 라우터 ACTIVE 패킷 + 인계 [지금처리]
#   사용자결정필요 = [사용자결정대기] [승인대기]
#   다음순서 = [다음순서] + 도래한 [시간경과] + 태그 없음·기타
#   관찰/보류 = 미도래·날짜 미상 [시간경과] + 라우터 WAITING·장기보류·기타 상태
#   개선후보 = backlog.md 미해결 표에서 summary가 `[개선]`으로 시작하는 행.  tt 대신 z1, z2…
$script:ListSectionOrder = @('처리대상패킷', '사용자결정필요', '개선후보', '다음순서', '관찰/보류')

function Get-CarryoverSection {
    param([string]$Bucket)
    switch ($Bucket) {
        '지금처리' { return '처리대상패킷' }
        '사용자결정대기' { return '사용자결정필요' }
        '승인대기' { return '사용자결정필요' }
        '시간경과·미도래' { return '관찰/보류' }
        '시간경과·날짜 미상' { return '관찰/보류' }
        '관찰대기' { return '관찰/보류' }
        default { return '다음순서' }
    }
}

function Get-PacketFile {
    # 패킷 파일 하나를 찾는다(packets → archive).  같은 ID 파일이 둘 이상이면 모호하므로 $null.
    param([string]$BriefsDir, [string]$TaskId)
    foreach ($dir in @((Join-Path $BriefsDir 'packets'), (Join-Path $BriefsDir 'archive'))) {
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $pk = @(Get-ChildItem -LiteralPath $dir -Filter "$TaskId-*.md" -File -ErrorAction SilentlyContinue)
        if ($pk.Count -eq 1) { return $pk[0] }
    }
    return $null
}

function Get-PacketTitleFromFile {
    # 대시보드(task-status.ps1 Get-PacketTitle)와 같은 규칙: 패킷 상단 40줄의 '- Title:' 줄,
    # 없으면 파일명 slug.  패킷을 못 찾으면 '-'.
    param([string]$BriefsDir, [string]$TaskId)
    $pk = Get-PacketFile -BriefsDir $BriefsDir -TaskId $TaskId
    if (-not $pk) { return '-' }
    $title = ''
    try {
        $head = @(Get-Content -LiteralPath $pk.FullName -Encoding UTF8 -TotalCount 40 | Where-Object { $_ -match '^\s*-\s*Title\s*:\s*\S' } | Select-Object -First 1)
        if ($head.Count -gt 0) { $title = ($head[0] -replace '^\s*-\s*Title\s*:\s*', '').Trim() }
    } catch { }
    if (-not $title) { $title = [regex]::Replace([System.IO.Path]::GetFileNameWithoutExtension($pk.Name), '^' + [regex]::Escape($TaskId) + '-', '') }
    return $title
}

function Get-PacketLaneFromFile {
    # 패킷의 `## Transition` 섹션 안 `- Lane:` 줄만 읽는다(Amendments·인용문·코드 펜스 무시, 줄 수 제한 없음).
    # 줄이 없거나 형식 위반이면 shared.  디스패처·verify·대시보드는 이 필드를 쓰지 않는다.
    param([string]$BriefsDir, [string]$TaskId)
    $pk = Get-PacketFile -BriefsDir $BriefsDir -TaskId $TaskId
    if (-not $pk) { return 'shared' }
    try {
        $inFence = $false
        $inTransition = $false
        foreach ($line in (Get-Content -LiteralPath $pk.FullName -Encoding UTF8)) {
            if ($line -match '^\s*```') { $inFence = -not $inFence; continue }
            if ($inFence) { continue }
            if ($line -match '^\s*#{1,6}\s') {
                if ($inTransition) { break }
                $inTransition = ($line -match '^\s*#{1,6}\s+Transition\s*$')
                continue
            }
            if (-not $inTransition) { continue }
            $m = [regex]::Match($line, '^\s*-\s*Lane\s*:\s*(.*)$', 'IgnoreCase')
            if (-not $m.Success) { continue }
            $lane = ConvertTo-LaneName $m.Groups[1].Value
            if ($lane) { return $lane }
            return 'shared'
        }
    } catch { }
    return 'shared'
}

function Get-RouterPacketEntries {
    # handoff-log.md 라우터 표에서 처리 중인 패킷을 뽑는다.  저장소마다 열 구성이 달라
    # (다음 단계/담당 분리 여부) 헤더 이름으로 열 위치를 찾는다.  DONE·빈 상태는 제외.
    param([string]$BriefsDir)
    $path = Join-Path $BriefsDir 'handoff-log.md'
    $entries = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $path)) { return ,$entries }
    $idx = @{}
    foreach ($line in (Get-Content -LiteralPath $path -Encoding UTF8)) {
        if ($line -notmatch '^\s*\|') { continue }
        $cells = @($line.Trim().Trim('|').Split('|') | ForEach-Object { $_.Trim() })
        if ($idx.Count -eq 0) {
            for ($i = 0; $i -lt $cells.Count; $i++) {
                if ($cells[$i] -match '^상태$') { $idx.Status = $i }
                elseif ($cells[$i] -match '^다음 단계') { $idx.Next = $i }
                elseif ($cells[$i] -match '^담당$') { $idx.Owner = $i }
                elseif ($cells[$i] -match '^Blocked') { $idx.Blocked = $i }
            }
            if (-not $idx.ContainsKey('Status')) { $idx = @{} }
            continue
        }
        if ($cells.Count -le $idx.Status) { continue }
        $id = ($cells[0] -replace '[*`]', '')
        if ($id -match '^\[([^\]]+)\]') { $id = $Matches[1] }
        if ($id -notmatch '^[A-Za-z]{1,10}-?\d{2,}$') { continue }
        $status = ($cells[$idx.Status] -replace '[*`]', '').Trim()
        if (-not $status -or $status -match '^(DONE|[-—])') { continue }
        $parts = New-Object System.Collections.ArrayList
        if ($status -notmatch '^ACTIVE\b') { [void]$parts.Add($status) }
        foreach ($k in 'Next', 'Owner', 'Blocked') {
            if ($idx.ContainsKey($k) -and $idx[$k] -lt $cells.Count -and $cells[$idx[$k]] -notmatch '^[-—]?$') {
                $label = @{ Next = '다음'; Owner = '담당'; Blocked = '차단' }[$k]
                [void]$parts.Add("${label}: $($cells[$idx[$k]])")
            }
        }
        $section = if ($status -match '^ACTIVE\b') { '처리대상패킷' } else { '관찰/보류' }
        [void]$entries.Add(@{ IsPacket = $true; Section = $section; Id = $id; Lane = (Get-PacketLaneFromFile -BriefsDir $BriefsDir -TaskId $id); Title = (Get-PacketTitleFromFile -BriefsDir $BriefsDir -TaskId $id); Desc = ($parts -join ' / ') })
    }
    return ,$entries
}

function Get-ImprovementBacklogEntries {
    # backlog.md `## 미해결` 표에서 summary가 `[개선]`으로 시작하는 행만 개선후보로 뽑는다.
    # 관찰 항목(태그 없음)은 대상이 아니다.  해결·승격된 행은 다른 표로 옮겨지므로 자연히 빠진다.
    param([string]$BriefsDir)
    $path = Join-Path $BriefsDir 'backlog.md'
    $entries = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $path)) { return ,$entries }
    $inOpen = $false
    foreach ($line in (Get-Content -LiteralPath $path -Encoding UTF8)) {
        if ($line -match '^##\s') { $inOpen = ($line -match '^##\s*미해결'); continue }
        if (-not $inOpen -or $line -notmatch '^\|\s*([A-Za-z]+-BL-\d+)\s*\|') { continue }
        $blId = $Matches[1]
        $s = [regex]::Match($line, '<summary>\s*\[개선\]\s*(.*?)</summary>')
        if (-not $s.Success) { continue }
        $text = $s.Groups[1].Value.Trim()
        $t = [regex]::Match($text, '^【(.+?)】\s*(.*)$')
        if ($t.Success) { $title = $t.Groups[1].Value; $desc = $t.Groups[2].Value.Trim() }
        else { $title = $text; $desc = '' }
        [void]$entries.Add(@{ IsImprovement = $true; Section = '개선후보'; Prefix = 'a'; Id = $blId; Lane = 'shared'; Title = $title; Desc = $desc })
    }
    return ,$entries
}

function Get-LaneLine {
    # 목록 첫 줄 레인 줄(P2).  레인 줄은 **필터 전** 전체 항목·패킷에서 계산한다(필터 후 0건이어도
    # 표시).  레인이 하나도 없고 필터도 없으면 $null(기존 출력과 바이트 동일).
    #   필터 보기: 선택한 레인 맨 앞([lane], 신규면 [lane](신규)) + 나머지 이름순 + 다른 레인 미결
    #              + ' — 미분류 N'(shared 건수, 0이면 생략).
    #   전체 보기: 이름순 + ' (전체 보기)'.  '다른 레인 미결'·'미분류'는 필터로 가려진 건수를
    #   알리는 값이므로 전체 보기(가려진 것 없음)에서는 붙이지 않는다.
    param([object[]]$Entries, [string]$Lane)
    $Entries = @($Entries)
    $lanes = @($Entries | Where-Object { $_.Lane -and $_.Lane -ne 'shared' } | ForEach-Object { $_.Lane } | Sort-Object -Unique)
    if ($Lane -eq 'all') {
        if ($lanes.Count -eq 0) { return $null }
        return "레인: $($lanes -join ' · ') (전체 보기)"
    }
    if ([string]::IsNullOrEmpty($Lane)) {
        # 기본 보기(인수 없는 /0·세션 시작, 2026-12-01 사용자 지시): 미분류만 출력하고
        # 레인 항목은 이름+건수로만 알린다.  레인이 없으면 $null(줄 생략).
        if ($lanes.Count -eq 0) { return $null }
        $parts = @($lanes | ForEach-Object { $ln = $_; "$ln $(@($Entries | Where-Object { $_.Lane -eq $ln }).Count)" })
        return "레인: $($parts -join ' · ') (전체는 /0 all)"
    }
    $head = "[$Lane]"
    if (-not ($lanes -contains $Lane)) { $head += '(신규)' }
    $others = @($lanes | Where-Object { $_ -ne $Lane })
    $line = "레인: $((@($head) + $others) -join ' · ')"
    $counts = New-Object System.Collections.ArrayList
    foreach ($other in $others) {
        $count = @($Entries | Where-Object { $_.Lane -eq $other }).Count
        if ($count -gt 0) { [void]$counts.Add("$other $count") }
    }
    if ($counts.Count -gt 0) { $line += " — 다른 레인 미결: $($counts -join ' · ')" }
    $sharedCount = @($Entries | Where-Object { $_.Lane -eq 'shared' }).Count
    if ($sharedCount -gt 0) { $line += " — 미분류 $sharedCount" }
    return $line
}

function Get-PendingEntries {
    # 인계 미체크 항목 + 라우터 패킷 + 개선후보 백로그를 구역 순서대로 정렬한 항목 목록.  항목 =
    # @{ Section; Id; Lane; Title; Desc }.  구역 안 순서: 패킷 → 인계(태그 우선순위 순).
    # Lane 필터(엄격 — `Lane -eq <x>`만, shared는 숨김)는 해결·중복 정리(Get-CarryoverPendingItems)와
    # 레인 줄 계산이 끝난 **뒤**에 적용한다 — 필터가 해결 판정이나 가려진 레인 건수를 바꾸면 안 된다.
    # 반환 = @{ Entries = <정렬된 필터 후 항목>; LaneLine = <레인 줄 | $null> }.
    param([System.IO.FileInfo[]]$Files, [string]$BriefsDir, [string]$Lane = '')
    $all = New-Object System.Collections.ArrayList
    $packetEntries = Get-RouterPacketEntries -BriefsDir $BriefsDir
    foreach ($e in $packetEntries) { [void]$all.Add($e) }
    foreach ($e in (Get-ImprovementBacklogEntries -BriefsDir $BriefsDir)) { [void]$all.Add($e) }
    $items = Get-CarryoverPendingItems -Files @($Files)
    foreach ($key in $script:CarryoverBucketOrder) {
        foreach ($line in $items) {
            if ((Get-CarryoverBucket $line) -ne $key) { continue }
            $title = ''
            $m = [regex]::Match($line, '\*\*(.+?)\*\*')
            if ($m.Success) { $title = $m.Groups[1].Value }
            $rest = ''
            if ($m.Success) { $rest = $line.Substring($m.Index + $m.Length) }
            $rest = ($rest -replace '^\s*[—–-]\s*', '') -replace '(\s*\[[^\]]*\])+\s*$', ''
            $rest = ($rest -replace '`', '').Trim()
            if (-not $title) {
                # 굵은 제목이 없는 줄: 체크박스·ID·끝 태그를 뺀 본문을 제목으로 쓴다(아래에서 길이 정리).
                $title = (($line -replace '^- \[ \]\s*', '') -replace 'CO-\d{4}-\d{4}-\d{2}\s*', '') -replace '(\s*\[[^\]]*\])+\s*$', ''
                $title = $title.Trim()
            }
            # 긴 제목(30자 초과)은 첫 구분자(' — '·':'·'(')까지만 제목으로 쓰고 나머지는 요약 앞으로 넘긴다.
            if ($title.Length -gt 30) {
                $cut = [regex]::Match($title, '\s+[—–]\s+|\s*[:：]\s*|\s*[(（]')
                if ($cut.Success -and $cut.Index -ge 4 -and $cut.Index -le 30) {
                    $tail = $title.Substring($cut.Index + $cut.Length).Trim()
                    if ($cut.Value.Trim() -match '^[(（]') { $tail = '(' + $tail }
                    $title = $title.Substring(0, $cut.Index).Trim()
                } else {
                    $tail = $title.Substring(30).Trim()
                    $title = $title.Substring(0, 30).Trim() + '…'
                }
                $rest = (($tail + ' ' + $rest).Trim())
            }
            $id = Get-CarryoverItemId $line
            [void]$all.Add(@{ Section = (Get-CarryoverSection $key); Id = $(if ($id) { $id } else { '-' }); Lane = (Get-CarryoverLineLane $line); Title = $title; Desc = $rest })
        }
    }
    # 레인 줄은 필터 전 전체에서 계산한다(필터 후 0건이어도 레인 줄은 남는다).
    $laneLine = Get-LaneLine -Entries @($all) -Lane $Lane
    $ordered = New-Object System.Collections.ArrayList
    foreach ($sec in $script:ListSectionOrder) {
        foreach ($e in $all) {
            if ($e.Section -ne $sec) { continue }
            if ([string]::IsNullOrEmpty($Lane)) {
                if ($e.Lane -and $e.Lane -ne 'shared') { continue }   # 기본 보기 = 미분류만
            } elseif ($Lane -ne 'all' -and $e.Lane -ne $Lane) { continue }
            [void]$ordered.Add($e)
        }
    }
    # CFG130: 전체 보기(`-Lane all`)일 때만 미분류 블록 → 레인별 블록 구성(P1).
    # 기본 보기(미지정)·필터 보기(`-Lane <x>`)는 단일 목록이다.
    $groupByLane = ($Lane -eq 'all')
    return [pscustomobject]@{ Entries = $ordered; LaneLine = $laneLine; GroupByLane = $groupByLane }
}

function Get-DisplayWidth([string]$Text) {
    # 동아시아 전각(한글·CJK·전각 기호)은 2칸, 나머지는 1칸으로 센다.
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        $c = [int]$ch
        if (($c -ge 0x1100 -and $c -le 0x115F) -or ($c -ge 0x2E80 -and $c -le 0xA4CF) -or ($c -ge 0xAC00 -and $c -le 0xD7A3) -or ($c -ge 0xF900 -and $c -le 0xFAFF) -or ($c -ge 0xFF00 -and $c -le 0xFF60) -or ($c -ge 0xFFE0 -and $c -le 0xFFE6)) { $w += 2 } else { $w += 1 }
    }
    return $w
}

function Format-WrappedDesc {
    # 요약을 표시 폭 Width칸 단위로 줄바꿈한다(```text 블록은 자동 줄바꿈이 없어 횡스크롤이 생긴다, 2026-12-02 사용자 지시).
    # 공백에서 우선 끊고, 한 단어가 폭을 넘으면 글자 단위로 끊는다.  내용은 자르지 않는다.
    param([string]$Text, [int]$Width, [string]$Joiner)
    $lines = New-Object System.Collections.ArrayList
    $cur = ''
    foreach ($word in ($Text -split ' ')) {
        $candidate = if ($cur) { "$cur $word" } else { $word }
        if ((Get-DisplayWidth $candidate) -le $Width) { $cur = $candidate; continue }
        if ($cur) { [void]$lines.Add($cur); $cur = '' }
        while ((Get-DisplayWidth $word) -gt $Width) {
            $piece = ''
            foreach ($ch in $word.ToCharArray()) { if ((Get-DisplayWidth "$piece$ch") -gt $Width) { break }; $piece += $ch }
            [void]$lines.Add($piece); $word = $word.Substring($piece.Length)
        }
        $cur = $word
    }
    if ($cur) { [void]$lines.Add($cur) }
    return ($lines -join $Joiner)
}

function Format-OneLineDesc {
    # 목록에는 요약 한 줄만 보인다(2026-12-04 사용자 지시 — 긴 본문을 여러 줄로 펼치지 않는다, 2026-12-02 dg11 기각을 대체).
    # 표시 폭 Width칸 안에 들어가면 그대로, 넘치면 단어 경계에서 끊고 '…'를 붙인다.  상세는 인계 파일에 남는다.
    param([string]$Text, [int]$Width)
    if ((Get-DisplayWidth $Text) -le $Width) { return $Text }
    $first = (Format-WrappedDesc -Text $Text -Width ($Width - 1) -Joiner "`n") -split "`n" | Select-Object -First 1
    return ($first.TrimEnd() + '…')
}

function Format-PendingList {
    # 항목을 `ttN. 제목 (id)` + 다음 줄(4칸) 요약 한 줄 통번호 목록으로 만든다.  요약은 96칸을 넘으면 '…'로 끊는다(2026-12-04).  MaxBytes > 0이면 줄 단위로만 자르고
    # `…외 N건`을 붙인다(UTF-8 코드포인트·항목 분할 금지).  0건이면 $null(레인 줄만 있는 경우는
    # 호출자가 처리한다).  LaneLine이 있으면 목록 첫 줄에 그대로 둔다.
    # CFG130: -GroupByLane(전체 보기 전용)이고 shared가 아닌 레인 항목이 1건 이상일 때만
    # "미분류 블록(구역순) → 레인 이름순 블록 × 구역순"으로 렌더링하고, 그 밖(필터 보기·무레인)은
    # 기존 단일 목록 경로 그대로다.  블록 경계는 `Lane` 변화 감지가 아니라 이 스위치로만 정한다.
    param([object[]]$Entries, [int]$FileCount, [int]$PacketCount, [int]$MaxBytes = 0, [string]$Nl = "`n", [int]$DescMax = 70, [string]$LaneLine = '', [switch]$GroupByLane)
    $Entries = @($Entries)
    if ($Entries.Count -eq 0) { return $null }
    $sharedEntries = @($Entries | Where-Object { -not $_.Lane -or $_.Lane -eq 'shared' })
    $laneEntries = @($Entries | Where-Object { $_.Lane -and $_.Lane -ne 'shared' })
    $laneNames = @($laneEntries | ForEach-Object { $_.Lane } | Sort-Object -Unique)
    $isLaneGrouped = ($GroupByLane.IsPresent -and $laneEntries.Count -gt 0)
    $blocks = New-Object System.Collections.ArrayList   # @{ Text; IsEntry; Lane }
    if (-not [string]::IsNullOrEmpty($LaneLine)) { [void]$blocks.Add(@{ Text = $LaneLine; IsEntry = $false; Lane = $null }) }
    $impCount = @($Entries | Where-Object { $_.IsImprovement }).Count
    $impNote = if ($impCount -gt 0) { " · 개선후보 ${impCount}건" } else { '' }
    [void]$blocks.Add(@{ Text = "== 처리 대기 목록: 인계 파일 ${FileCount}개 · 미체크 $($Entries.Count - $PacketCount - $impCount)건 · 패킷 ${PacketCount}건${impNote} =="; IsEntry = $false; Lane = $null })
    # 그룹 = 미분류 블록(헤더 없음) 또는 레인 블록(헤더 있음).  블록 안은 4구역 순서를 다시 돈다.
    $groups = New-Object System.Collections.ArrayList
    if ($isLaneGrouped) {
        if ($sharedEntries.Count -gt 0) { [void]$groups.Add(@{ Entries = $sharedEntries; IsLane = $false; Lane = $null }) }
        foreach ($laneName in $laneNames) {
            [void]$groups.Add(@{ Entries = @($laneEntries | Where-Object { $_.Lane -eq $laneName }); IsLane = $true; Lane = $laneName })
        }
    } else {
        [void]$groups.Add(@{ Entries = $Entries; IsLane = $false; Lane = $null })
    }
    $n = 0
    $a = 0
    foreach ($g in $groups) {
        if ($g.IsLane) { [void]$blocks.Add(@{ Text = "$Nl── 레인: $($g.Lane) ──"; IsEntry = $false; Lane = $g.Lane }) }
        foreach ($sec in $script:ListSectionOrder) {
            $inSec = @($g.Entries | Where-Object { $_.Section -eq $sec })
            if ($inSec.Count -eq 0) { continue }
            # 구역 제목 앞 빈 줄 1개(사용자 지시 2026-12-01 — 첫 == 줄 아래 빈 줄도 이것으로 생긴다)
            [void]$blocks.Add(@{ Text = "$Nl[$sec]"; IsEntry = $false; Lane = $null })
            foreach ($e in $inSec) {
                # 개선후보는 미결 목록 번호와 섞이지 않게 z1, z2… 로 따로 센다(`z`는 개선후보 전용 시스템 부호 — 전역 7항)(개선후보는 항상 미분류 블록).
                # 목록은 ```text 블록 안에 표시하므로 마크다운 장치(**·.·끝 공백 2칸)를 쓰지 않는다(2026-12-02 사용자 지시)
                if ($e.IsImprovement) { $a++; $label = "z$a" } else { $n++; $label = "tt$n" }
                if ($e.Desc) {
                    $text = "$label. $($e.Title) ($($e.Id))$Nl    $(Format-OneLineDesc -Text $e.Desc -Width 96)"
                } else {
                    $text = "$label. $($e.Title) ($($e.Id))"
                }
                [void]$blocks.Add(@{ Text = $text; IsEntry = $true; Lane = $e.Lane })
            }
        }
    }
    if ($MaxBytes -le 0) { return (@($blocks | ForEach-Object { $_.Text }) -join $Nl) }

    $total = $Entries.Count
    # 예약 바이트: 레인 블록 경로가 아니면 현행 그대로(무레인·필터 보기 바이트 동일).  레인 블록
    # 경로에서는 생략분 내역 접미의 상한(모든 건이 생략된 경우)을 예약해 4096을 넘지 않게 한다.
    $reserveText = "${Nl}…외 ${total}건"
    if ($isLaneGrouped) {
        $reserveParts = New-Object System.Collections.ArrayList
        if ($sharedEntries.Count -gt 0) { [void]$reserveParts.Add("미분류 $($sharedEntries.Count)") }
        foreach ($laneName in $laneNames) {
            [void]$reserveParts.Add("$laneName $(@($laneEntries | Where-Object { $_.Lane -eq $laneName }).Count)")
        }
        if ($reserveParts.Count -gt 0) { $reserveText += " (" + ($reserveParts -join ' · ') + ")" }
    }
    $reserve = $utf8NoBom.GetByteCount($reserveText)
    $kept = New-Object System.Collections.ArrayList
    $used = 0
    $fitsAll = $true
    foreach ($b in $blocks) {
        $add = $utf8NoBom.GetByteCount($b.Text)
        if ($kept.Count -gt 0) { $add += $utf8NoBom.GetByteCount($Nl) }
        if (($used + $add) -gt ($MaxBytes - $reserve)) { $fitsAll = $false; break }
        [void]$kept.Add($b)
        $used += $add
    }
    if ($fitsAll) { return (@($kept | ForEach-Object { $_.Text }) -join $Nl) }
    while ($kept.Count -gt 0 -and -not $kept[$kept.Count - 1].IsEntry) { [void]$kept.RemoveAt($kept.Count - 1) }
    $keptEntries = @($kept | Where-Object { $_.IsEntry }).Count
    $omitted = $total - $keptEntries
    if ($omitted -lt 1) { return (@($kept | ForEach-Object { $_.Text }) -join $Nl) }
    $suffix = "${Nl}…외 ${omitted}건"
    if ($isLaneGrouped) {
        # $kept에 들어가지 못한 접미 구간의 IsEntry 블록에서 레인별 생략 건수를 센다.
        $omittedShared = 0
        $omittedLanes = @{}
        for ($bi = $kept.Count; $bi -lt $blocks.Count; $bi++) {
            $b = $blocks[$bi]
            if (-not $b.IsEntry) { continue }
            if ($b.Lane -and $b.Lane -ne 'shared') {
                if ($omittedLanes.ContainsKey($b.Lane)) { $omittedLanes[$b.Lane] = $omittedLanes[$b.Lane] + 1 } else { $omittedLanes[$b.Lane] = 1 }
            } else {
                $omittedShared++
            }
        }
        $omittedLaneTotal = 0
        foreach ($laneName in $laneNames) { if ($omittedLanes.ContainsKey($laneName)) { $omittedLaneTotal += $omittedLanes[$laneName] } }
        if ($omittedLaneTotal -gt 0) {
            $suffixParts = New-Object System.Collections.ArrayList
            if ($omittedShared -gt 0) { [void]$suffixParts.Add("미분류 $omittedShared") }
            foreach ($laneName in $laneNames) {
                if ($omittedLanes.ContainsKey($laneName)) { [void]$suffixParts.Add("$laneName $($omittedLanes[$laneName])") }
            }
            $suffix = "${Nl}…외 ${omitted}건 (" + ($suffixParts -join ' · ') + ")"
        }
        # 블록 헤더만 남을 만큼 좁으면 선행 개행 없이 접미만 낸다.
        if ($kept.Count -eq 0) { return $suffix.Substring($Nl.Length) }
    }
    return ((@($kept | ForEach-Object { $_.Text }) -join $Nl) + $suffix)
}

function Get-CarryoverPendingMessage {
    # 사용자 화면용 목록(systemMessage).  항목이 0건이면 $null을 돌려 systemMessage 키 자체를
    # 만들지 않는다.  실패는 호출자가 삼킨다(세션 시작을 막지 않는다).  Start에는 -Lane을
    # 넘기지 않으므로 기본 보기(인수 없는 /0과 동일 — 미분류만 + 레인 이름·건수 줄)다.
    param([System.IO.FileInfo[]]$Files, [string]$BriefsDir, [int]$MaxBytes = 4096)
    $result = Get-PendingEntries -Files $Files -BriefsDir $BriefsDir
    $entries = @($result.Entries)
    $packets = @($entries | Where-Object { $_.IsPacket }).Count
    $text = Format-PendingList -Entries $entries -FileCount @($Files).Count -PacketCount $packets -MaxBytes $MaxBytes -Nl "`r`n" -LaneLine $result.LaneLine -GroupByLane:$result.GroupByLane
    # 미분류 0건이어도 레인 항목이 있으면 레인 줄은 알린다(레인 항목이 세션 시작에서 통째로 사라지지 않게).
    if ($null -eq $text -and -not [string]::IsNullOrEmpty($result.LaneLine)) { return "$($result.LaneLine)`r`n처리 대기 항목이 없습니다." }
    return $text
}

function Get-CarryoverCompactList {
    # /0 명령용.  상한 없이 전문을 보여 준다.  항목이 없으면 안내 문구.
    # 레인 필터 후 0건이어도 레인 줄이 있으면 그 줄 + 안내 문구를 낸다(R2).
    param([System.IO.FileInfo[]]$Files, [string]$BriefsDir, [string]$Lane = '')
    $result = Get-PendingEntries -Files $Files -BriefsDir $BriefsDir -Lane $Lane
    $entries = @($result.Entries)
    $packets = @($entries | Where-Object { $_.IsPacket }).Count
    $text = Format-PendingList -Entries $entries -FileCount @($Files).Count -PacketCount $packets -LaneLine $result.LaneLine -GroupByLane:$result.GroupByLane
    if ($null -eq $text) {
        if (-not [string]::IsNullOrEmpty($result.LaneLine)) { return "$($result.LaneLine)`n처리 대기 항목이 없습니다." }
        return '처리 대기 항목이 없습니다.'
    }
    return $text
}

# ── VSCode 확장 첫 응답 표시 지시 (CFG115) ───────────────────────────────────
function Test-CarryoverExtensionMode {
    # The VSCode extension does not render SessionStart systemMessage, so the model
    # is told to print the pending list itself.  Detection uses CLAUDE_CODE_ENTRYPOINT
    # alone: a VSCode integrated-terminal CLI can also expose VSCODE_PID, which would
    # cause a false positive.  Scope is the Claude SessionStart path only.
    # NOTE: whether the hook process inherits CLAUDE_CODE_ENTRYPOINT is UNVERIFIED;
    # Save-SessionState records diag.entrypoint as objective evidence for a later
    # check.  Any failure here degrades silently to the terminal (non-extension) output.
    param([string]$Event, [string]$Format)
    if ($Event -ne 'Start' -or $Format -ne 'claude') { return $false }
    try {
        $value = [Environment]::GetEnvironmentVariable('CLAUDE_CODE_ENTRYPOINT')
        if ([string]::IsNullOrWhiteSpace($value)) { return $false }
        return ($value.Trim().ToLowerInvariant() -eq 'claude-vscode')
    } catch { return $false }
}

function Get-CarryoverDisplayInstruction {
    # Instruction appended to additionalContext in extension mode, telling the model
    # to show the pending list verbatim at the top of its first response.  The block
    # is NEVER truncated (the model must receive it whole); the caller reserves its
    # exact UTF-8 size out of the carry-over body budget.  A leading CRLF separates it
    # from the body.
    param([string]$PendingMessage)
    $nl = "`r`n"
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append($nl)
    [void]$sb.Append('=== 처리 대기 목록 표시 지시 ==='); [void]$sb.Append($nl)
    [void]$sb.Append('이 클라이언트(VSCode 확장)는 SessionStart의 사용자 표시 메시지를 보여 주지 못한다. 세션 첫 응답에서 반드시, 아래 처리 대기 목록을 요약·변형 없이 원문 그대로 ```text 코드 블록 안에 넣어(마크다운 렌더링으로 간격이 바뀌지 않게) 사용자에게 보여 주고, 이어서 /0 명령(0.md)의 후미 규칙대로 파이프라인 줄·[차기권장우선순위]·개선후보 안내를 덧붙인 뒤(파이프라인 줄은 0.md의 pipeline-settings.ps1 명령으로 받는다) 사용자의 요청에 답한다. 전역 지침(응답 시각 접두, 한국어 존댓말)은 그대로 적용하고, 시각 접두는 응답 맨 앞에 둔다.'); [void]$sb.Append($nl)
    [void]$sb.Append($PendingMessage); [void]$sb.Append($nl)
    [void]$sb.Append('=== End 처리 대기 목록 표시 지시 ==='); [void]$sb.Append($nl)
    return $sb.ToString()
}

function Write-HookOutput {
    param([string]$Text, [string]$PendingMessage)
    if ([string]::IsNullOrEmpty($Text) -and [string]::IsNullOrEmpty($PendingMessage)) { return }
    if ($Format -eq 'gemini') {
        $eventName = if ($Event -eq 'Start') { 'SessionStart' } else { 'BeforeAgent' }
        $payload = @{ hookSpecificOutput = @{ hookEventName = $eventName; additionalContext = $Text } }
        [Console]::Out.Write(($payload | ConvertTo-Json -Depth 4 -Compress))
    } elseif ($Format -eq 'claude') {
        # SessionStart 사용자 표시용 처리 대기 목록은 systemMessage로, 인계 전문은
        # hookSpecificOutput.additionalContext로 내보낸다.  대기 항목이 0건이면
        # systemMessage 키를 아예 두지 않는다(스키마 유지, 소음 방지).
        $eventName = if ($Event -eq 'Start') { 'SessionStart' } else { 'BeforeAgent' }
        $hookOutput = @{ hookEventName = $eventName; additionalContext = $Text }
        if ([string]::IsNullOrEmpty($PendingMessage)) {
            $payload = @{ hookSpecificOutput = $hookOutput }
        } else {
            $payload = @{ systemMessage = $PendingMessage; hookSpecificOutput = $hookOutput }
        }
        [Console]::Out.Write(($payload | ConvertTo-Json -Depth 4 -Compress))
    } else {
        [Console]::Out.Write($Text)
    }
}

# Per-session view of the carry-over files, kept under the gitignored
# .agents\briefs\logs (same place as session-health-hook state).  One file per
# session so concurrent sessions never rewrite each other's state.
function Get-SessionStatePath {
    param([string]$LogsDir, [string]$SessionId)
    $safeId = ($SessionId -replace '[^A-Za-z0-9_-]', '_')
    if ([string]::IsNullOrWhiteSpace($safeId)) { return $null }
    return Join-Path (Join-Path $LogsDir 'carryover-sessions') "$safeId.json"
}

# A repository could commit a symlink/junction at .agents\briefs\logs (gitignore
# does not stop a committed link) and redirect these writes outside the project.
# Refuse to write through any reparse point.
function Assert-NotReparsePoint {
    param([string]$Path)
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "reparse point refused: $Path"
    }
}

function Save-SessionState {
    param([string]$Path, [hashtable]$Seen, [datetime]$NowUtc)
    if (-not $Path) { return }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Assert-NotReparsePoint $dir
    Assert-NotReparsePoint $Path
    # CFG115 design 4: whether the hook process actually inherits CLAUDE_CODE_ENTRYPOINT
    # is UNVERIFIED.  Record value-only diagnostic signals (no secrets) so the mode can
    # be judged objectively from this file after the next /clear in VSCode.  This write
    # is best-effort and never blocks the hook.
    $diag = @{
        entrypoint  = [Environment]::GetEnvironmentVariable('CLAUDE_CODE_ENTRYPOINT')
        vscodePid   = [bool]([Environment]::GetEnvironmentVariable('VSCODE_PID'))
        termProgram = [Environment]::GetEnvironmentVariable('TERM_PROGRAM')
    }
    $body = @{ lastSeenUtc = $NowUtc.ToString('o'); seen = $Seen; diag = $diag } | ConvertTo-Json -Depth 4
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    [System.IO.File]::WriteAllText($tmp, $body, $utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# Activity days (session-carryover retention): one local date per line, any
# tool, any session.  Days with no prompt in this project are never recorded,
# so idle periods do not count toward the 7-activity-day retention.
function Add-ActivityDay {
    param([string]$LogsDir)
    $path = Join-Path $LogsDir 'carryover-activity.log'
    Assert-NotReparsePoint $path
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if (Test-Path -LiteralPath $path) {
        $known = @([System.IO.File]::ReadAllLines($path))
        if ($known -contains $today) { return }
    }
    [System.IO.File]::AppendAllText($path, "$today`r`n", $utf8NoBom)
}

try {
    # 목록(/0)은 ProjectRoot를 받으면 stdin을 쓰지 않는다. 호출 셸이 stdin을 닫지 않으면
    # EOF를 끝없이 기다리므로 읽지 않는다. 훅(Start/Prompt)과 cwd 탐색이 필요한 List만 읽는다.
    $stdinText = ''
    if ($Event -ne 'List' -or [string]::IsNullOrWhiteSpace($ProjectRoot)) { $stdinText = [Console]::In.ReadToEnd() }
    $hookPayload = $null
    if (-not [string]::IsNullOrWhiteSpace($stdinText)) {
        try { $hookPayload = $stdinText | ConvertFrom-Json } catch { $hookPayload = $null }
    }

    # CFG128: -Lane 검증은 List 분기에서만 하고, briefs 디렉터리 확인보다 **먼저** 한다
    # (프로젝트 밖에서 `/0 bad!`를 쳐도 같은 오류 한 줄을 받는다).  형식 위반·예약어
    # `shared`는 오류 한 줄 + exit 0 — 목록을 내지 않고 세션을 막지도 않는다.
    # 빈 값 = 기본 보기(미분류만 + 레인 건수), `all` = 전체 보기.  Start/Prompt는 -Lane을 무시한다.
    $laneFilter = ''
    if ($Event -eq 'List' -and -not [string]::IsNullOrWhiteSpace($Lane)) {
        $laneValue = $Lane.Trim().ToLowerInvariant()
        if ($laneValue -ne 'all') {
            if (-not (Test-LaneName $laneValue) -or $laneValue -eq 'shared') {
                [Console]::Out.Write("레인 이름 형식 오류: $($Lane.Trim())")
                exit 0
            }
            $laneFilter = $laneValue
        } else { $laneFilter = 'all' }
    }

    $isExplicitProjectRoot = -not [string]::IsNullOrWhiteSpace($ProjectRoot)
    if (-not $isExplicitProjectRoot) {
        # Same upward .agents\briefs search as session-health-hook.ps1 (CFG095),
        # so a session started in a subdirectory still finds the project root.
        $searchDir = $null
        if ($hookPayload -and $hookPayload.cwd) { $searchDir = [string]$hookPayload.cwd }
        if ([string]::IsNullOrWhiteSpace($searchDir)) { Exit-Silent }

        $foundRoot = $null
        $curr = $searchDir
        while (-not [string]::IsNullOrWhiteSpace($curr)) {
            $candidate = Join-Path $curr '.agents\briefs'
            if (Test-Path -LiteralPath $candidate) {
                $foundRoot = $curr
                break
            }
            $parent = Split-Path -Path $curr -Parent
            if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $curr) {
                break
            }
            $curr = $parent
        }
        if (-not $foundRoot) { Exit-Silent }
        $ProjectRoot = $foundRoot
    }

    $briefsDir = Join-Path $ProjectRoot '.agents\briefs'
    if (-not (Test-Path -LiteralPath $briefsDir)) { Exit-Silent }

    # Unconsumed carry-over files only.  The consumed/ folder is a directory, so
    # -File excludes it; the hook never moves, edits, or deletes carry-over files.
    $files = @(Get-ChildItem -LiteralPath $briefsDir -Filter 'session-carryover-*.md' -File -ErrorAction SilentlyContinue)

    if ($Event -eq 'List') {
        [Console]::Out.Write((Get-CarryoverCompactList -Files @($files | Sort-Object -Property @{ Expression = { Get-CarryoverSortTime $_ } }) -BriefsDir $briefsDir -Lane $laneFilter))
        exit 0
    }

    $nowUtc = [datetime]::UtcNow
    $currentSeen = @{}
    foreach ($f in $files) { $currentSeen[$f.Name] = Get-FileStamp $f }

    # Session bookkeeping is best-effort: a failure here must never block the
    # injection itself, so it is isolated from the outer catch.
    $statePath = $null
    $prevState = $null
    try {
        $logsDir = Join-Path $briefsDir 'logs'
        if (-not (Test-Path -LiteralPath $logsDir)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
        Assert-NotReparsePoint $logsDir
        Add-ActivityDay $logsDir
        if ($hookPayload -and $hookPayload.session_id) {
            $statePath = Get-SessionStatePath $logsDir ([string]$hookPayload.session_id)
            if ($statePath -and (Test-Path -LiteralPath $statePath)) {
                $prevState = [System.IO.File]::ReadAllText($statePath, $utf8NoBom) | ConvertFrom-Json
            }
        }
    } catch { $statePath = $null; $prevState = $null }

    $idleLine = $null
    if ($prevState -and $prevState.lastSeenUtc) {
        try {
            $last = [datetime]::Parse([string]$prevState.lastSeenUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            $idleHoursObserved = ($nowUtc - $last).TotalHours
            if ($idleHoursObserved -ge $IdleHours) {
                $idleLine = "이 세션은 $([math]::Round($idleHoursObserved, 1))시간 idle 후 재개되었다. 그 사이 다른 세션이 저장소·라우터·락을 바꿨을 수 있으므로 판단 전에 git log·락·라우터를 다시 조회한다."
            }
        } catch { }
    }

    if ($Event -eq 'Prompt') {
        if (-not $statePath) { Exit-Silent }
        try { Save-SessionState $statePath $currentSeen $nowUtc } catch { }
        # First prompt of a session that predates this hook: baseline silently.
        if (-not $prevState) { Exit-Silent }

        $prevSeen = @{}
        if ($prevState.seen) { foreach ($p in @($prevState.seen.psobject.Properties)) { $prevSeen[$p.Name] = [string]$p.Value } }
        $changed = @($files | Where-Object { $prevSeen[$_.Name] -ne $currentSeen[$_.Name] } | Sort-Object -Property @{ Expression = { Get-CarryoverSortTime $_ } })
        $removed = @($prevSeen.Keys | Where-Object { -not $currentSeen.ContainsKey($_) } | Sort-Object)
        if ($changed.Count -eq 0 -and $removed.Count -eq 0 -and -not $idleLine) { Exit-Silent }

        # Paths only, not bodies: the session's own freshly written carry-over
        # shows up here too, and re-injecting it every time would waste context.
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('=== Session Carry-over 갱신 ===')
        if ($idleLine) { [void]$sb.AppendLine($idleLine) }
        if ($changed.Count -gt 0 -or $removed.Count -gt 0) {
            [void]$sb.AppendLine('이 세션이 마지막으로 확인한 뒤 인계 파일이 바뀌었다(동시 세션). 이 세션이 직접 쓰거나 옮긴 것이 아니면 Read로 읽고, 결정·금지사항·미결이 지금 판단과 충돌하는지 확인한 뒤 진행한다. 해결 기록은 미결보다 우선한다(session-carryover 스킬).')
            foreach ($f in $changed) { [void]$sb.AppendLine("- 추가·수정: $($f.FullName) ($($f.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))") }
            foreach ($n in $removed) { [void]$sb.AppendLine("- 소비됨(병합 완료): $n") }
        } else {
            [void]$sb.AppendLine('인계 파일 변동은 없다.')
        }
        [void]$sb.AppendLine('=== End Session Carry-over 갱신 ===')
        Write-HookOutput $sb.ToString()
        exit 0
    }

    if ($statePath) { try { Save-SessionState $statePath $currentSeen $nowUtc } catch { } }
    if ($files.Count -eq 0) {
        if ($idleLine) { Write-HookOutput "=== Session Carry-over ===`r`n$idleLine`r`n=== End Session Carry-over ===`r`n" }
        Exit-Silent
    }

    $sorted = @($files | Sort-Object -Property @{ Expression = { Get-CarryoverSortTime $_ }; Ascending = $true })

    # CFG115: the user-facing pending list (systemMessage) and, in VSCode-extension
    # mode, its display-instruction block are built once here — BEFORE the carry-over
    # body loop so their exact UTF-8 size can be reserved out of the body budget.
    # The block must never be truncated by the body.  List-generation failure degrades
    # to context injection only (never blocks the session).
    $pendingMessage = $null
    if ($Format -eq 'claude') {
        try { $pendingMessage = Get-CarryoverPendingMessage -Files $sorted -BriefsDir $briefsDir } catch { $pendingMessage = $null }
    }
    $displayBlock = $null
    if (-not [string]::IsNullOrEmpty($pendingMessage) -and (Test-CarryoverExtensionMode -Event $Event -Format $Format)) {
        $displayBlock = Get-CarryoverDisplayInstruction -PendingMessage $pendingMessage
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('=== Session Carry-over ===')
    if ($idleLine) { [void]$sb.AppendLine($idleLine) }
    [void]$sb.AppendLine('아래는 이 프로젝트의 미소비 인계 파일이다. 미해결 항목을 한 줄씩 확인하고, 사용자 재확인 없이 결정을 번복하지 않는다. 시작 시에는 파일을 옮기지 않는다. 세션 종료 시 그 시점의 미소비 파일 전부를 항목 ID 기준으로 병합(해결 기록 우선, 원문 승계)해 새 인계 파일을 쓴 뒤 병합한 원본만 .agents/briefs/session-carryover-consumed/ 로 옮긴다(session-carryover 스킬). remember 플러그인·auto-memory로 대체하지 않는다.')
    [void]$sb.AppendLine('')

    # Keep a bounded reserve for the truncation notice, omitted-file paths, and
    # closing wrapper.  The final whole-payload guard below remains necessary
    # when an unusual number of paths exceeds this reserve.
    $trailerReserveBytes = 1024
    $budget = $MaxTotalBytes - $utf8NoBom.GetByteCount($sb.ToString()) - $trailerReserveBytes
    # Reserve the display-instruction block up front so the body loop cannot consume
    # its space (extension mode only).  This shrinks the carry-over body budget in
    # extension mode (accepted trade-off); the terminal CLI (env unset) is unaffected.
    if ($displayBlock) { $budget -= $utf8NoBom.GetByteCount($displayBlock) }
    $skippedNames = @()
    $budgetExhausted = $false

    foreach ($file in $sorted) {
        if ($budgetExhausted) { $skippedNames += $file.Name; continue }

        $fileHeader = "--- $($file.Name) ---"
        $headerBytes = $utf8NoBom.GetByteCount($fileHeader) + 2
        if ($headerBytes -gt $budget) {
            $budgetExhausted = $true
            $skippedNames += $file.Name
            continue
        }

        $bodyLines = $null
        try {
            $bodyLines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8)
        } catch {
            # A per-file read failure must not abort the whole injection.
            $skippedNames += $file.Name
            continue
        }

        [void]$sb.AppendLine($fileHeader)
        $budget -= $headerBytes

        $truncated = $false
        foreach ($bodyLine in $bodyLines) {
            $lineBytes = $utf8NoBom.GetByteCount($bodyLine) + 2
            if ($lineBytes -gt $budget) { $truncated = $true; break }
            [void]$sb.AppendLine($bodyLine)
            $budget -= $lineBytes
        }
        [void]$sb.AppendLine('')
        $budget -= 2

        if ($truncated) {
            # Line-based truncation (never mid-line, so UTF-8 code points and code
            # fences stay intact).  Remaining files are listed by path only.
            [void]$sb.AppendLine("[... 본문이 용량 한도로 잘렸다. 나머지는 이 파일에서 확인: $($file.FullName)]")
            $budgetExhausted = $true
        }
    }

    if ($skippedNames.Count -gt 0) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('--- 용량 초과로 본문을 생략한 인계 파일 (직접 확인) ---')
        foreach ($skippedName in $skippedNames) {
            [void]$sb.AppendLine("- $(Join-Path $briefsDir $skippedName)")
        }
    }

    [void]$sb.AppendLine('=== End Session Carry-over ===')

    # The body budget above deliberately leaves room for the truncation notice,
    # omitted-file list, and closing wrapper.  Those variable-length additions
    # can nevertheless push the final payload over MaxTotalBytes.  Enforce the
    # cap on the complete UTF-8 payload too, retaining whole lines only so a
    # multibyte character or a Markdown line is never split at the boundary.
    # The reserved display block is excluded from this cap and appended after it,
    # so body+block stays within MaxTotalBytes without ever truncating the block.
    $output = $sb.ToString()
    $outputCap = $MaxTotalBytes
    if ($displayBlock) { $outputCap -= $utf8NoBom.GetByteCount($displayBlock) }
    if ($utf8NoBom.GetByteCount($output) -gt $outputCap) {
        $bounded = New-Object System.Text.StringBuilder
        foreach ($outputLine in ($output -split "`r?`n")) {
            $candidate = $bounded.ToString() + $outputLine + [Environment]::NewLine
            if ($utf8NoBom.GetByteCount($candidate) -gt $outputCap) { break }
            [void]$bounded.AppendLine($outputLine)
        }
        $output = $bounded.ToString()
    }
    if ($displayBlock) { $output += $displayBlock }

    Write-HookOutput -Text $output -PendingMessage $pendingMessage
} catch {
    Exit-Silent
}

exit 0
