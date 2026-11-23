# verify-step-guard.ps1 — verify 단계가 띄운 자식·손자 프로세스 정리 + 단계 타임아웃 (CFG127)
#
# dot-source 전용 헬퍼다. verify.ps1이 최상위에서 1회 dot-source 하고, Invoke-Step이 단계
# 경계에서 아래 함수를 호출한다. 이 파일 자신은 아무 단계도 실행하지 않는다.
#
# 왜 Job Object인가:
#   - ParentProcessId 재귀(CIM)는 중간 부모가 먼저 죽으면 손자를 못 찾는다(WorldSaju bun→node 실측).
#     Job Object는 중간 부모가 죽어도 구성원이 유지되므로 손자까지 잡힌다.
#   - Get-CimInstance Win32_Process는 샌드박스에서 CimException으로 실패한다. 여기서는 Win32 API만 쓴다.
#   - KILL_ON_JOB_CLOSE는 설정하지 않는다 — verify 종료가 외부(에이전트·VSCode)에 영향을 주면 안 된다.
#
# 한계:
#   - 순수 PowerShell 블로킹(외부 프로세스 없이 Start-Sleep 반복 등)은 이 가드로 풀 수 없다.
#     가드는 "자식 프로세스를 죽여 블로킹을 푸는" 방식이므로 외부 명령을 쓰는 단계에만 유효하다.
#   - Job 할당이 실패하면(중첩 Job 미지원 등) 경고 1줄 후 가드를 끄고 기존 동작으로 돌아간다.

if (-not ('VerifyStepGuard.VerifyJob' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

namespace VerifyStepGuard
{
    public sealed class StepTimer : IDisposable
    {
        private Timer timer;
        private readonly VerifyJob job;
        private readonly Dictionary<int, long> baseline;
        private readonly int[] exclude;
        private readonly object gate = new object();
        private bool running;
        private bool disposedFlag;
        public volatile bool TimedOut;

        internal StepTimer(VerifyJob owner, IDictionary baselineMap, int[] excludePids, int seconds)
        {
            job = owner;
            baseline = CopyBaseline(baselineMap);
            exclude = excludePids == null ? new int[0] : excludePids;
            timer = new Timer(OnTick, null, Math.Max(1, seconds) * 1000, Timeout.Infinite);
        }

        internal static Dictionary<int, long> CopyBaseline(IDictionary baselineMap)
        {
            Dictionary<int, long> copy = new Dictionary<int, long>();
            if (baselineMap == null) { return copy; }
            foreach (DictionaryEntry entry in baselineMap)
            {
                try { copy[Convert.ToInt32(entry.Key)] = Convert.ToInt64(entry.Value); }
                catch { }
            }
            return copy;
        }

        private void OnTick(object state)
        {
            lock (gate)
            {
                if (disposedFlag) { return; }
                running = true;
                TimedOut = true;
            }

            try
            {
                job.TerminateNewProcesses(baseline, exclude);
            }
            catch { }
            finally
            {
                lock (gate)
                {
                    running = false;
                    Monitor.PulseAll(gate);
                }
            }
        }

        public void Dispose()
        {
            Timer current = Interlocked.Exchange(ref timer, null);
            if (current != null)
            {
                try { current.Dispose(); }
                catch { }
            }

            // 이미 시작된 콜백이 정리 루프를 마칠 때까지 기다린다. 기다리지 않으면 단계가 끝난 뒤에도
            // 콜백이 Job을 훑어 그 사이 새로 생긴(다른 단계의) 프로세스를 baseline 밖이라는 이유로
            // 죽인다 — CFG127 자체 테스트에서 실측된 오살 원인.
            lock (gate)
            {
                disposedFlag = true;
                DateTime deadline = DateTime.UtcNow.AddSeconds(5);
                while (running)
                {
                    int remaining = (int)(deadline - DateTime.UtcNow).TotalMilliseconds;
                    if (remaining <= 0) { break; }
                    Monitor.Wait(gate, remaining);
                }
            }
        }
    }

    public sealed class VerifyJob : IDisposable
    {
        private static class Native
        {
            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            internal static extern IntPtr CreateJobObject(IntPtr attributes, string name);

            [DllImport("kernel32.dll", SetLastError = true)]
            internal static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

            [DllImport("kernel32.dll", SetLastError = true)]
            internal static extern bool QueryInformationJobObject(IntPtr job, int infoClass, IntPtr info, int length, IntPtr returnLength);

            [DllImport("kernel32.dll", SetLastError = true)]
            internal static extern bool CloseHandle(IntPtr handle);
        }

        private const int JobObjectBasicProcessIdList = 3;
        private const int PidCapacity = 4096;
        private IntPtr handle;
        private bool disposed;

        public bool Assigned { get; private set; }
        public string LastError { get; private set; }

        public VerifyJob()
        {
            handle = Native.CreateJobObject(IntPtr.Zero, null);
            if (handle == IntPtr.Zero)
            {
                LastError = "CreateJobObject failed (win32 " + Marshal.GetLastWin32Error() + ")";
                return;
            }

            Process self = Process.GetCurrentProcess();
            try
            {
                if (Native.AssignProcessToJobObject(handle, self.Handle)) { Assigned = true; }
                else
                {
                    LastError = "AssignProcessToJobObject failed (win32 " + Marshal.GetLastWin32Error() + ")";
                    Native.CloseHandle(handle);
                    handle = IntPtr.Zero;
                }
            }
            finally
            {
                self.Dispose();
            }
        }

        public int[] GetProcessIds()
        {
            if (handle == IntPtr.Zero) { return new int[0]; }

            int size = 8 + PidCapacity * IntPtr.Size;
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                if (!Native.QueryInformationJobObject(handle, JobObjectBasicProcessIdList, buffer, size, IntPtr.Zero))
                {
                    // ERROR_MORE_DATA(234): 버퍼에 채워진 NumberOfProcessIdsInList 만큼은 유효하다.
                    if (Marshal.GetLastWin32Error() != 234) { return new int[0]; }
                }

                int count = Marshal.ReadInt32(buffer, 4);
                if (count < 0) { count = 0; }
                if (count > PidCapacity) { count = PidCapacity; }

                int[] pids = new int[count];
                for (int i = 0; i < count; i++)
                {
                    pids[i] = unchecked((int)Marshal.ReadIntPtr(buffer, 8 + i * IntPtr.Size).ToInt64());
                }
                return pids;
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }

        public string[] TerminateNewProcesses(IDictionary baselineMap, int[] excludePids)
        {
            List<string> killed = new List<string>();
            if (handle == IntPtr.Zero) { return killed.ToArray(); }

            Dictionary<int, long> baseline = StepTimer.CopyBaseline(baselineMap);
            HashSet<int> protectedPids = new HashSet<int>();
            HashSet<int> reportedPids = new HashSet<int>();
            if (excludePids != null)
            {
                foreach (int pid in excludePids) { protectedPids.Add(pid); }
            }
            using (Process self = Process.GetCurrentProcess())
            {
                protectedPids.Add(self.Id);
            }

            for (int pass = 0; pass < 5; pass++)
            {
                int[] pids = GetProcessIds();
                if (pids.Length == 0) { break; }

                bool terminatedAny = false;
                foreach (int pid in pids)
                {
                    if (pid <= 0) { continue; }
                    if (protectedPids.Contains(pid)) { continue; }

                    long startTicks;
                    if (!TryGetStartTicks(pid, out startTicks)) { continue; }

                    long knownTicks;
                    if (baseline.TryGetValue(pid, out knownTicks) && knownTicks == startTicks) { continue; }

                    string name = TryGetProcessName(pid);
                    if (TerminateTree(pid, protectedPids))
                    {
                        if (reportedPids.Add(pid))
                        {
                            killed.Add(name + "(" + pid + ")");
                        }
                        terminatedAny = true;
                    }
                }

                if (!terminatedAny) { break; }
                Thread.Sleep(100);
            }

            return killed.ToArray();
        }

        public StepTimer StartTimeout(int seconds, IDictionary baseline, int[] excludePids)
        {
            return new StepTimer(this, baseline, excludePids, seconds);
        }

        public void Dispose()
        {
            if (disposed) { return; }
            disposed = true;
            if (handle != IntPtr.Zero)
            {
                try { Native.CloseHandle(handle); }
                catch { }
                handle = IntPtr.Zero;
            }
        }

        private static bool TryGetStartTicks(int pid, out long ticks)
        {
            ticks = 0;
            try
            {
                using (Process proc = Process.GetProcessById(pid))
                {
                    ticks = proc.StartTime.ToUniversalTime().Ticks;
                    return true;
                }
            }
            catch
            {
                return false;
            }
        }

        private static string TryGetProcessName(int pid)
        {
            try
            {
                using (Process proc = Process.GetProcessById(pid))
                {
                    return proc.ProcessName;
                }
            }
            catch
            {
                return "?";
            }
        }

        private static bool IsProcessAlive(int pid)
        {
            try
            {
                using (Process proc = Process.GetProcessById(pid))
                {
                    return !proc.HasExited;
                }
            }
            catch
            {
                return false;
            }
        }

        private static bool TerminateTree(int pid, HashSet<int> protectedPids)
        {
            Process killer = null;
            try
            {
                ProcessStartInfo psi = new ProcessStartInfo("taskkill", "/PID " + pid + " /T /F");
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                killer = new Process();
                killer.StartInfo = psi;
                // 비동기 드레인: 동기 ReadToEnd() 두 개를 순차 호출하면 stderr 버퍼가 가득 찰 때
                // taskkill과 교착되어 WaitForExit(2000)에 도달하지 못한다.
                killer.OutputDataReceived += delegate { };
                killer.ErrorDataReceived += delegate { };
                if (!killer.Start()) { return false; }

                // taskkill 자신도 이 Job의 구성원이므로 다음 pass에서 자기 자신을 죽이지 않도록 보호한다.
                protectedPids.Add(killer.Id);
                killer.BeginOutputReadLine();
                killer.BeginErrorReadLine();
                bool exited = killer.WaitForExit(2000);
                if (!exited)
                {
                    try { killer.Kill(); }
                    catch { }
                    return false;
                }
                int rc = killer.ExitCode;
                if (rc == 0) { return true; }
                // 128 = 이미 종료돼 찾을 수 없음(중복 집계 방지). 그 외 부분 오류에서 대상 PID가 실제로 종료됐으면 true.
                return (rc != 128) && !IsProcessAlive(pid);
            }
            catch
            {
                return false;
            }
            finally
            {
                if (killer != null) { killer.Dispose(); }
            }
        }
    }
}
'@
}

function New-VerifyStepGuard {
    # 현재 powershell 프로세스를 Job Object에 할당한다. 실패하면 경고 1줄 후 $null(가드 비활성).
    try {
        $guard = New-Object VerifyStepGuard.VerifyJob
        if (-not $guard.Assigned) {
            Write-Host ('  [warn] verify step guard 비활성 — Job Object 할당 실패: {0} (기존 동작으로 진행)' -f $guard.LastError) -ForegroundColor Yellow
            $guard.Dispose()
            return $null
        }
        return $guard
    } catch {
        Write-Host ('  [warn] verify step guard 비활성 — {0} (기존 동작으로 진행)' -f $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
}

function Get-StepJobProcessIds {
    # Job Object 구성원 PID 목록. CIM(Win32_Process)을 쓰지 않는다 — 샌드박스에서 CimException.
    param($Guard)
    if ($null -eq $Guard) { return }
    try {
        foreach ($processId in @($Guard.GetProcessIds())) {
            if ($processId -gt 0) { [int]$processId }
        }
    } catch {
        return
    }
}

function Get-StepJobBaseline {
    # 단계 시작 시점 스냅샷: PID → 프로세스 시작 시각(Ticks). PID 재사용을 구분하기 위해 시각을 함께 둔다.
    param($Guard)
    $baseline = @{}
    if ($null -eq $Guard) { return $baseline }
    foreach ($processId in @(Get-StepJobProcessIds -Guard $Guard)) {
        $proc = $null
        try {
            $proc = [System.Diagnostics.Process]::GetProcessById([int]$processId)
            $baseline[[int]$processId] = $proc.StartTime.ToUniversalTime().Ticks
        } catch {
            # 종료됐거나 시작 시각 조회 권한이 없다 — 이 PID는 종료 대상에서 제외된다(안전 우선).
        } finally {
            if ($proc) { $proc.Dispose() }
        }
    }
    return $baseline
}

function Stop-StepJobProcesses {
    # Baseline에 없거나 시작 시각이 다른(PID 재사용) Job 구성원만 종료한다. 정리 목록은 Write-Host로만
    # 출력한다 — 파이프라인에 값을 내보내면 호출부(Invoke-Step)의 출력·캐시 판정을 오염시킨다.
    param(
        $Guard,
        [System.Collections.IDictionary]$Baseline,
        [int[]]$ExcludePid = @()
    )
    if ($null -eq $Guard) { return }
    try {
        $cleaned = @($Guard.TerminateNewProcesses($Baseline, $ExcludePid))
        if ($cleaned.Count -gt 0) {
            Write-Host ('  cleaned: {0}' -f ($cleaned -join ', ')) -ForegroundColor DarkGray
        }
    } catch {
        Write-Host ('  [warn] 단계 프로세스 정리 실패: {0}' -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

function Start-StepTimeout {
    # 시간 초과 시 C# 타이머 콜백이 Baseline 밖 Job 프로세스를 종료하고 TimedOut 플래그를 세운다.
    # PowerShell 스크립트블록 콜백은 PS 5.1에서 런스페이스가 없어 크래시하므로 반드시 C# 측 타이머를 쓴다.
    param(
        $Guard,
        [System.Collections.IDictionary]$Baseline,
        [int]$TimeoutSec = 0,
        [int[]]$ExcludePid = @()
    )
    if ($null -eq $Guard -or $TimeoutSec -le 0) { return $null }
    try {
        return $Guard.StartTimeout($TimeoutSec, $Baseline, $ExcludePid)
    } catch {
        Write-Host ('  [warn] 단계 타임아웃 타이머 시작 실패: {0}' -f $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
}

function Stop-StepTimeout {
    param($Timer)
    if ($null -eq $Timer) { return }
    try { $Timer.Dispose() } catch { }
}
