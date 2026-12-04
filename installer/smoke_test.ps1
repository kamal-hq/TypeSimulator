<#
.SYNOPSIS
    Frozen-build smoke gate for TypeSimulator.exe.
.DESCRIPTION
    Launches the packaged executable, waits for its 127.0.0.1 loopback server,
    asserts HTTP 200 on GET /index.html, verifies the process stays alive and its
    main window does not report IsHungAppWindow for HoldSeconds (default 20s),
    then closes the window cleanly and verifies exit.
#>
param(
    [string]$ExePath = (Join-Path (Split-Path -Parent $PSScriptRoot) "dist\TypeSimulator\TypeSimulator.exe"),
    [int]$HoldSeconds = 20,
    [int]$StartupTimeoutSeconds = 20,
    [int]$CloseTimeoutSeconds = 8
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
    throw "Frozen executable not found at '$ExePath'."
}

if (-not ([System.Management.Automation.PSTypeName]'SmokeWin32').Type) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class SmokeWin32
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    private const uint GW_OWNER = 4;
    public const uint WM_CLOSE = 0x0010;

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool IsHungAppWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

    public static IntPtr FindVisibleMainWindow(int pid, string titlePrefix)
    {
        IntPtr found = IntPtr.Zero;
        EnumWindows((hWnd, lParam) =>
        {
            uint winPid = 0;
            GetWindowThreadProcessId(hWnd, out winPid);
            if ((int)winPid == pid && IsWindowVisible(hWnd) && GetWindow(hWnd, GW_OWNER) == IntPtr.Zero)
            {
                StringBuilder sb = new StringBuilder(256);
                GetWindowText(hWnd, sb, sb.Capacity);
                string title = sb.ToString();
                if (string.IsNullOrEmpty(titlePrefix) ||
                    title.StartsWith(titlePrefix, StringComparison.OrdinalIgnoreCase))
                {
                    found = hWnd;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
}

function Get-LoopbackListeners {
    $results = @()
    try {
        $conns = Get-NetTCPConnection -State Listen -LocalAddress "127.0.0.1" -ErrorAction SilentlyContinue
        if ($conns) {
            foreach ($c in $conns) {
                $results += [PSCustomObject]@{
                    Port = [int]$c.LocalPort
                    Pid  = [int]$c.OwningProcess
                }
            }
            return $results
        }
    } catch {
        # Fallback to netstat below
    }

    $lines = & netstat -ano -p tcp 2>$null
    foreach ($line in $lines) {
        if ($line -match "^\s*TCP\s+127\.0\.0\.1:(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$") {
            $results += [PSCustomObject]@{
                Port = [int]$Matches[1]
                Pid  = [int]$Matches[2]
            }
        }
    }
    return $results
}

$ResolvedExe = (Resolve-Path -LiteralPath $ExePath).Path
$WorkDir = Split-Path -Parent $ResolvedExe

$beforePorts = @{}
foreach ($entry in (Get-LoopbackListeners)) {
    $beforePorts[$entry.Port] = $true
}

Write-Host "Launching frozen build: $ResolvedExe" -ForegroundColor Cyan
$proc = Start-Process -FilePath $ResolvedExe -WorkingDirectory $WorkDir -PassThru
$port = $null
$hwnd = [IntPtr]::Zero
$rejectedPorts = @{}

try {
    # 1 & 2. Wait for TypeSimulator's loopback server and verify GET /index.html returns HTTP 200
    $swStartup = [System.Diagnostics.Stopwatch]::StartNew()
    while ($swStartup.Elapsed.TotalSeconds -lt $StartupTimeoutSeconds) {
        $proc.Refresh()
        if ($proc.HasExited) {
            throw "Frozen exe exited prematurely before binding loopback server (ExitCode=$($proc.ExitCode))."
        }

        $candidates = @(Get-LoopbackListeners | Where-Object {
            ($_.Pid -eq $proc.Id) -or ((-not $beforePorts.ContainsKey($_.Port)) -and ($_.Pid -in @(0, $proc.Id)))
        } | Sort-Object @{ Expression = { $_.Pid -eq $proc.Id }; Descending = $true })

        foreach ($cand in $candidates) {
            if ($rejectedPorts.ContainsKey($cand.Port)) {
                continue
            }
            $probeUrl = "http://127.0.0.1:$($cand.Port)/index.html"
            try {
                $resp = Invoke-WebRequest -Uri $probeUrl -UseBasicParsing -TimeoutSec 2
                $cspHeader = $resp.Headers["Content-Security-Policy-Report-Only"]
                if ($resp.StatusCode -eq 200 -and $resp.Content -match '<div id="root">' -and $resp.Content -match 'TypeSimulator' -and $cspHeader) {
                    $port = $cand.Port
                    break
                }
            } catch {
                if ($cand.Pid -eq 0) {
                    $rejectedPorts[$cand.Port] = $true
                }
            }
        }

        if ($port) {
            break
        }
        Start-Sleep -Milliseconds 250
    }

    if (-not $port) {
        throw "Timed out after ${StartupTimeoutSeconds}s waiting for 127.0.0.1 loopback server (PID=$($proc.Id))."
    }

    $indexUrl = "http://127.0.0.1:$port/index.html"
    $verifyResp = Invoke-WebRequest -Uri $indexUrl -UseBasicParsing -TimeoutSec 5
    if ($verifyResp.StatusCode -ne 200) {
        throw "GET $indexUrl returned HTTP $($verifyResp.StatusCode); expected 200."
    }
    Write-Host "Loopback HTTP check OK: GET $indexUrl -> 200" -ForegroundColor Green

    # 3. Wait for visible TypeSimulator main window HWND (ignoring UAC overlay windows)
    while ($swStartup.Elapsed.TotalSeconds -lt $StartupTimeoutSeconds) {
        $proc.Refresh()
        if ($proc.HasExited) {
            throw "Frozen exe exited prematurely while waiting for main window (ExitCode=$($proc.ExitCode))."
        }
        $candidate = [SmokeWin32]::FindVisibleMainWindow($proc.Id, "TypeSimulator")
        if ($candidate -ne [IntPtr]::Zero) {
            $hwnd = $candidate
            break
        }
        Start-Sleep -Milliseconds 250
    }
    if ($hwnd -eq [IntPtr]::Zero) {
        throw "Timed out after ${StartupTimeoutSeconds}s waiting for visible 'TypeSimulator' main window HWND (PID=$($proc.Id))."
    }
    Write-Host "Main window HWND acquired: $hwnd (PID=$($proc.Id)). Holding for ${HoldSeconds}s..." -ForegroundColor Cyan

    # 4. Stay alive & non-hung for HoldSeconds
    $swHold = [System.Diagnostics.Stopwatch]::StartNew()
    while ($swHold.Elapsed.TotalSeconds -lt $HoldSeconds) {
        $proc.Refresh()
        if ($proc.HasExited) {
            $elapsed = [Math]::Round($swHold.Elapsed.TotalSeconds, 2)
            throw "Frozen exe exited unexpectedly at ${elapsed}s/${HoldSeconds}s (ExitCode=$($proc.ExitCode))."
        }
        if (-not [SmokeWin32]::IsWindow($hwnd)) {
            $reacquired = [SmokeWin32]::FindVisibleMainWindow($proc.Id, "TypeSimulator")
            if ($reacquired -eq [IntPtr]::Zero) {
                $elapsed = [Math]::Round($swHold.Elapsed.TotalSeconds, 2)
                throw "Main window HWND became invalid at ${elapsed}s/${HoldSeconds}s."
            }
            $hwnd = $reacquired
        }
        if ([SmokeWin32]::IsHungAppWindow($hwnd)) {
            $elapsed = [Math]::Round($swHold.Elapsed.TotalSeconds, 2)
            throw "Main window reported hung (IsHungAppWindow=true) at ${elapsed}s/${HoldSeconds}s."
        }
        Start-Sleep -Milliseconds 500
    }

    # 5. Close cleanly and verify exit
    Write-Host "Closing main window cleanly (WM_CLOSE -> HWND $hwnd)..." -ForegroundColor Cyan
    [void][SmokeWin32]::PostMessage($hwnd, [SmokeWin32]::WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero)

    if (-not $proc.WaitForExit($CloseTimeoutSeconds * 1000)) {
        throw "Frozen exe did not exit cleanly within ${CloseTimeoutSeconds}s after WM_CLOSE (PID=$($proc.Id))."
    }

    Write-Host "SMOKE PASS: PID=$($proc.Id), port=$port, GET /index.html=200, alive & not hung for ${HoldSeconds}s, closed cleanly (ExitCode=$($proc.ExitCode))." -ForegroundColor Green
}
finally {
    if ($null -ne $proc) {
        try {
            $proc.Refresh()
            if (-not $proc.HasExited) {
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {
            # Ignore cleanup errors if process already terminated
        }
    }
}
