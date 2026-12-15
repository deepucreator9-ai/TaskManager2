#Requires -Version 7.0
param(
    [int]$TargetFps = 30,
    [int]$PollMs = 500,
    [int]$PersistIntervalSec = 10
)

$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot

# 1. Compile all native C# modules once per PowerShell session
if (-not ('TM2.TelemetryEngine' -as [type])) {
    $csFiles = @(
        (Join-Path $Root 'Native\Models.cs'),
        (Join-Path $Root 'Native\DnsResolver.cs'),
        (Join-Path $Root 'Native\EtwNetworkMonitor.cs'),
        (Join-Path $Root 'Native\TelemetryEngine.cs')
    )
    Add-Type -Path $csFiles -ErrorAction Stop
}

# 2. Import PowerShell modules (silences unapproved verb warnings)
Import-Module (Join-Path $Root 'Modules\Theme.psm1')       -Force -DisableNameChecking
Import-Module (Join-Path $Root 'Modules\Persistence.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Root 'Modules\Actions.psm1')     -Force -DisableNameChecking
Import-Module (Join-Path $Root 'Modules\UiRenderer.psm1')  -Force -DisableNameChecking

# 3. Initialize history buffers & UI state
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$coreCount = [Environment]::ProcessorCount
$histLen = 40

function New-ZeroQueue([int]$Len) {
    $q = [System.Collections.Generic.Queue[double]]::new($Len)
    for ($k = 0; $k -lt $Len; $k++) { $q.Enqueue(0.0) }
    Write-Output -NoEnumerate $q
}

$coreHist = [System.Collections.Generic.Queue[double][]]::new($coreCount)
for ($c = 0; $c -lt $coreCount; $c++) { $coreHist[$c] = New-ZeroQueue $histLen }
$State = @{
    Running       = $true
    IsAdmin       = $isAdmin
    ActiveTab     = 'PROCESSES' # PROCESSES | SOCKETS | PERSIST
    SortBy        = 'CPU'       # CPU | MEM | NET | DISK | PID
    EstabOnly     = $true
    AlertsOnly    = $false
    InspectorOpen = $false
    SearchMode    = $false
    SearchQuery   = ''
    SelectedIdx   = 0
    ScrollOffset  = 0
    FpsDisplay    = 0
    StatusMsg     = if ($isAdmin) { 'TASK MANAGER 2.0 READY [ELEVATED: ETW + WMI + FIREWALL ENABLED]' } else { 'RUNNING NON-ADMIN: Relaunch as Admin for ETW per-PID Net, WMI persistence & Firewall Block' }
    CoreHistory   = $coreHist
    DiskHistory   = New-ZeroQueue $histLen
    NetRxHistory  = New-ZeroQueue $histLen
    NetTxHistory  = New-ZeroQueue $histLen
}

# 4. Boot background engines
[TM2.DnsResolver]::Start(3)
[TM2.EtwNetworkMonitor]::Start()
[TM2.TelemetryEngine]::Start($PollMs)
$PersistStore = Start-PersistenceWatcher -IntervalSec $PersistIntervalSec

while ($null -eq [TM2.TelemetryEngine]::Latest) { Start-Sleep -Milliseconds 25 }

# 5. Double-buffered 30–60 FPS main loop
$e = "`e"
$frameBudgetMs = [int][Math]::Max(16, [Math]::Round(1000.0 / [Math]::Clamp($TargetFps, 10, 60)))
$lastTickId = -1
$frameCount = 0
$fpsTimer = [System.Diagnostics.Stopwatch]::StartNew()
$frameWatch = [System.Diagnostics.Stopwatch]::new()

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::Write("$e[?1049h$e[?25l")

    while ($State.Running) {
        $frameWatch.Restart()
        $snap = [TM2.TelemetryEngine]::Latest

        # Append sparkline samples only when native collector ticks
        if ($snap.TickId -ne $lastTickId) {
            $lastTickId = $snap.TickId
            for ($c = 0; $c -lt $coreCount; $c++) {
                [void]$State.CoreHistory[$c].Dequeue()
                $State.CoreHistory[$c].Enqueue($snap.CoreUsage[$c])
            }
            [void]$State.DiskHistory.Dequeue()
            $State.DiskHistory.Enqueue($snap.DiskReadMBs + $snap.DiskWriteMBs)
            [void]$State.NetRxHistory.Dequeue()
            $State.NetRxHistory.Enqueue($snap.NetRxKBs)
            [void]$State.NetTxHistory.Dequeue()
            $State.NetTxHistory.Enqueue($snap.NetTxKBs)
        }

        $visibleRows = @(Get-VisibleRows -State $State -Snap $snap -PersistStore $PersistStore)
        Invoke-TM2Input -State $State -VisibleRows $visibleRows
        if (-not $State.Running) { break }

        Render-TM2Frame -State $State -Snap $snap -PersistStore $PersistStore -VisibleRows $visibleRows

        $frameCount++
        if ($fpsTimer.ElapsedMilliseconds -ge 1000) {
            $State.FpsDisplay = $frameCount
            $frameCount = 0
            $fpsTimer.Restart()
        }

        $sleepMs = [int]($frameBudgetMs - $frameWatch.ElapsedMilliseconds)
        if ($sleepMs -gt 1) { [System.Threading.Thread]::Sleep($sleepMs) }
    }
}
finally {
    [TM2.TelemetryEngine]::Stop()
    [TM2.EtwNetworkMonitor]::Stop()
    [TM2.DnsResolver]::Stop()
    Stop-PersistenceWatcher
    [Console]::Write("$e[?25h$e[?1049l$e[0m")
}
