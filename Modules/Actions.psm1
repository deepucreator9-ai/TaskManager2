#Requires -Version 7.0

function Get-SelectedTargetPid {
    param($State, $VisibleRows)
    if ($null -eq $VisibleRows -or $VisibleRows.Count -eq 0) { return $null }
    if ($State.SelectedIdx -lt 0 -or $State.SelectedIdx -ge $VisibleRows.Count) { return $null }
    $row = $VisibleRows[$State.SelectedIdx]
    if ($State.ActiveTab -eq 'PROCESSES') {
        return @{ Pid = $row.Pid; Name = $row.Name }
    }
    if ($State.ActiveTab -eq 'SOCKETS') {
        return @{ Pid = $row.Pid; Name = $row.ProcessName }
    }
    return $null
}

function Invoke-TM2Input {
    param($State, $VisibleRows)

    $sortOrder = @('CPU', 'MEM', 'NET', 'DISK', 'PID')
    $tabs = @('PROCESSES', 'SOCKETS', 'PERSIST')

    while ([Console]::KeyAvailable) {
        $key = [Console]::ReadKey($true)

        # Live Search Input Mode
        if ($State.SearchMode) {
            switch ($key.Key) {
                'Escape' {
                    $State.SearchMode = $false
                    $State.SearchQuery = ''
                    $State.SelectedIdx = 0
                    $State.ScrollOffset = 0
                }
                'Enter' {
                    $State.SearchMode = $false
                }
                'Backspace' {
                    if ($State.SearchQuery.Length -gt 0) {
                        $State.SearchQuery = $State.SearchQuery.Substring(0, $State.SearchQuery.Length - 1)
                        $State.SelectedIdx = 0
                        $State.ScrollOffset = 0
                    }
                }
                default {
                    if (-not [char]::IsControl($key.KeyChar)) {
                        $State.SearchQuery += $key.KeyChar
                        $State.SelectedIdx = 0
                        $State.ScrollOffset = 0
                    }
                }
            }
            continue
        }

        # Slash enters Search Mode
        if ($key.KeyChar -eq '/') {
            $State.SearchMode = $true
            $State.StatusMsg = 'SEARCH MODE: Type to filter, Enter to lock, Esc to clear'
            continue
        }

        switch ($key.Key) {
            'Q' { $State.Running = $false }
            'Escape' {
                if ($State.SearchQuery) {
                    $State.SearchQuery = ''
                    $State.SelectedIdx = 0
                    $State.ScrollOffset = 0
                } else {
                    $State.InspectorOpen = $false
                }
            }
            'D1' { $State.ActiveTab = 'PROCESSES'; $State.SelectedIdx = 0; $State.ScrollOffset = 0 }
            'D2' { $State.ActiveTab = 'SOCKETS';   $State.SelectedIdx = 0; $State.ScrollOffset = 0 }
            'D3' { $State.ActiveTab = 'PERSIST';   $State.SelectedIdx = 0; $State.ScrollOffset = 0 }
            'Tab' {
                $idx = [Array]::IndexOf($tabs, $State.ActiveTab)
                $State.ActiveTab = $tabs[($idx + 1) % $tabs.Count]
                $State.SelectedIdx = 0
                $State.ScrollOffset = 0
            }
            'UpArrow' {
                if ($State.SelectedIdx -gt 0) { $State.SelectedIdx-- }
            }
            'DownArrow' {
                if ($State.SelectedIdx -lt ($VisibleRows.Count - 1)) { $State.SelectedIdx++ }
            }
            'PageUp' {
                $State.SelectedIdx = [Math]::Max(0, $State.SelectedIdx - 12)
            }
            'PageDown' {
                $State.SelectedIdx = [Math]::Min([Math]::Max(0, $VisibleRows.Count - 1), $State.SelectedIdx + 12)
            }
            'O' {
                $idx = [Array]::IndexOf($sortOrder, $State.SortBy)
                $State.SortBy = $sortOrder[($idx + 1) % $sortOrder.Count]
                $State.StatusMsg = "SORTED BY: $($State.SortBy)"
            }
            'F' {
                if ($State.ActiveTab -eq 'SOCKETS') {
                    $State.EstabOnly = -not $State.EstabOnly
                    $State.SelectedIdx = 0
                    $State.ScrollOffset = 0
                    $State.StatusMsg = if ($State.EstabOnly) { 'SOCKET FILTER: ESTAB ONLY' } else { 'SOCKET FILTER: ALL STATES' }
                } elseif ($State.ActiveTab -eq 'PERSIST') {
                    $State.AlertsOnly = -not $State.AlertsOnly
                    $State.SelectedIdx = 0
                    $State.ScrollOffset = 0
                }
            }
            'Enter' { $State.InspectorOpen = -not $State.InspectorOpen }
            'I'     { $State.InspectorOpen = -not $State.InspectorOpen }
            'U' {
                Request-PersistenceRescan
                $State.StatusMsg = 'PERSISTENCE RESCAN TRIGGERED...'
            }
            'S' {
                $t = Get-SelectedTargetPid -State $State -VisibleRows $VisibleRows
                if ($t) {
                    $ok = [TM2.TelemetryEngine]::SuspendProcess($t.Pid)
                    $State.StatusMsg = if ($ok) { "SUSPENDED $($t.Name) (PID $($t.Pid))" } else { "SUSPEND DENIED: PID $($t.Pid) (Protected or non-Admin)" }
                }
            }
            'R' {
                $t = Get-SelectedTargetPid -State $State -VisibleRows $VisibleRows
                if ($t) {
                    $ok = [TM2.TelemetryEngine]::ResumeProcess($t.Pid)
                    $State.StatusMsg = if ($ok) { "RESUMED $($t.Name) (PID $($t.Pid))" } else { "RESUME DENIED: PID $($t.Pid)" }
                }
            }
            'X' {
                $t = Get-SelectedTargetPid -State $State -VisibleRows $VisibleRows
                if ($t) {
                    try {
                        Stop-Process -Id $t.Pid -Force -ErrorAction Stop
                        $State.StatusMsg = "KILLED $($t.Name) (PID $($t.Pid))"
                    } catch {
                        $State.StatusMsg = "KILL FAILED PID $($t.Pid): $($_.Exception.Message)"
                    }
                }
            }
            'B' {
                $t = Get-SelectedTargetPid -State $State -VisibleRows $VisibleRows
                if ($t) {
                    if (-not $State.IsAdmin) {
                        $State.StatusMsg = 'FIREWALL BLOCK DENIED: Relaunch terminal as Administrator'
                    } else {
                        $exePath = [TM2.TelemetryEngine]::GetProcessPath($t.Pid)
                        if ($exePath) {
                            $ruleName = "TM2_Block_$($t.Name)_$($t.Pid)"
                            $null = & netsh advfirewall firewall add rule name="$ruleName" dir=out action=block program="$exePath" enable=yes 2>&1
                            $State.StatusMsg = "FIREWALL BLOCKED OUTBOUND: $exePath"
                        } else {
                            $State.StatusMsg = "CANNOT RESOLVE .EXE PATH FOR PID $($t.Pid)"
                        }
                    }
                }
            }
            'E' {
                $t = Get-SelectedTargetPid -State $State -VisibleRows $VisibleRows
                if ($t) {
                    $exePath = [TM2.TelemetryEngine]::GetProcessPath($t.Pid)
                    if ($exePath -and (Test-Path $exePath)) {
                        Start-Process explorer.exe -ArgumentList "/select,`"$exePath`""
                        $State.StatusMsg = "OPENED LOCATION: $exePath"
                    } else {
                        $State.StatusMsg = "PATH UNAVAILABLE FOR PID $($t.Pid)"
                    }
                }
            }
        }
    }
}

Export-ModuleMember -Function Invoke-TM2Input