#Requires -Version 7.0

function New-BoxTop([int]$Width, [string]$Title, [string]$RightTag = '', $P) {
    $inner = [Math]::Max(2, $Width - 2)
    $leftStr = if ($Title) { "─ $Title " } else { '' }
    $rightStr = if ($RightTag) { " $RightTag ─" } else { '' }
    $visL = Get-VisibleLength $leftStr
    $visR = Get-VisibleLength $rightStr
    $fill = [Math]::Max(0, $inner - $visL - $visR)
    return "$($P.Border)╭$leftStr$($P.Border)" + ('─' * $fill) + "$rightStr$($P.Border)╮$($P.Reset)"
}

function New-BoxRow([int]$Width, [string]$Content, $P) {
    $inner = [Math]::Max(1, $Width - 2)
    $padded = Pad-AnsiRight $Content $inner
    return "$($P.Border)│$($P.Reset)$padded$($P.Border)│$($P.Reset)"
}

function New-BoxBottom([int]$Width, $P) {
    $inner = [Math]::Max(2, $Width - 2)
    return "$($P.Border)╰" + ('─' * $inner) + "╯$($P.Reset)"
}

function Get-VisibleRows {
    param($State, $Snap, $PersistStore)

    $q = $State.SearchQuery
    if ($State.ActiveTab -eq 'PROCESSES') {
        $list = $Snap.Processes
        if ($q) {
            $list = $list | Where-Object { $_.Name -like "*$q*" -or "$($_.Pid)" -like "*$q*" }
        }
        $sorted = switch ($State.SortBy) {
            'MEM'  { $list | Sort-Object -Property MemoryMB -Descending }
            'NET'  { $list | Sort-Object -Property { $_.NetRxBps + $_.NetTxBps } -Descending }
            'DISK' { $list | Sort-Object -Property { $_.DiskReadBps + $_.DiskWriteBps } -Descending }
            'PID'  { $list | Sort-Object -Property Pid }
            default { $list | Sort-Object -Property CpuPct, MemoryMB -Descending }
        }
        return @($sorted)
    }

    if ($State.ActiveTab -eq 'SOCKETS') {
        $list = $Snap.Connections
        if ($State.EstabOnly) {
            $list = $list | Where-Object { $_.State -eq 'ESTAB' }
        }
        if ($q) {
            $list = $list | Where-Object {
                $_.ProcessName -like "*$q*" -or $_.RemoteAddr -like "*$q*" -or $_.RemoteHost -like "*$q*" -or "$($_.Pid)" -like "*$q*"
            }
        }
        $sorted = $list | Sort-Object -Property { $_.NetRxBps + $_.NetTxBps }, ProcessName -Descending
        return @($sorted)
    }

    # PERSIST tab
    if ($State.AlertsOnly) {
        $rows = @($PersistStore.Alerts | ForEach-Object {
            @{ Type = $_.Type; Key = "[$($_.Time)] $($_.Key)"; Value = $_.Value; Status = $_.Action }
        })
    } else {
        $rows = @($PersistStore.Entries)
    }
    if ($q) {
        $rows = @($rows | Where-Object { $_.Key -like "*$q*" -or $_.Value -like "*$q*" -or $_.Type -like "*$q*" })
    }
    return $rows
}

function Render-TM2Frame {
    param($State, $Snap, $PersistStore, $VisibleRows)

    $P = Get-TM2Palette
    $E = "`e"
    $W = [Math]::Max(96, [Console]::WindowWidth)
    $H = [Math]::Max(24, [Console]::WindowHeight)

    $sb = [System.Text.StringBuilder]::new(16384)
    [void]$sb.Append("$E[H")

    # ── 1. TOP HEADER BAR ────────────────────────────────────────────────────
    $alertCount = $PersistStore.Alerts.Count
    $t1 = if ($State.ActiveTab -eq 'PROCESSES') { "$($P.TabActive) 1 PROCESSES $($P.Reset)" } else { "$($P.TabIdle) 1 PROCESSES $($P.Reset)" }
    $t2 = if ($State.ActiveTab -eq 'SOCKETS')   { "$($P.TabActive) 2 SOCKETS $($P.Reset)" }   else { "$($P.TabIdle) 2 SOCKETS $($P.Reset)" }
    $pLabel = if ($alertCount -gt 0) { " 3 PERSIST [$alertCount!] " } else { " 3 PERSIST " }
    $t3 = if ($State.ActiveTab -eq 'PERSIST') {
        "$($P.TabActive)$pLabel$($P.Reset)"
    } elseif ($alertCount -gt 0) {
        "$($P.AlertBadge)$pLabel$($P.Reset)"
    } else {
        "$($P.TabIdle)$pLabel$($P.Reset)"
    }

    $etwBadge = if ($Snap.EtwActive) { "$($P.Green)● ETW$($P.Reset)" } else { "$($P.Amber)○ $($Snap.EtwStatus)$($P.Reset)" }
    $admBadge = if ($State.IsAdmin) { "$($P.Cyan)ADMIN$($P.Reset)" } else { "$($P.Dim)USER$($P.Reset)" }
    $rightHdr = "$etwBadge $($P.Dim)│$($P.Reset) $admBadge $($P.Dim)│ FPS:$($State.FpsDisplay) │ $(Get-Date -Format 'HH:mm:ss')$($P.Reset)"
    $leftHdr  = "$($P.Title)◆ TASK MANAGER 2.0$($P.Reset)  $t1 $t2 $t3"
    $gap = [Math]::Max(1, $W - (Get-VisibleLength $leftHdr) - (Get-VisibleLength $rightHdr))
    [void]$sb.Append("$leftHdr$(' ' * $gap)$rightHdr$E[K`n")

    # ── 2. TELEMETRY DECK (SPLIT LEFT: CPU+RAM | RIGHT: DISK+NET) ────────────
    $leftW  = [int][Math]::Floor($W * 0.58)
    $rightW = $W - $leftW

    $coreCount = $State.CoreHistory.Count
    $coreRows  = [Math]::Min(4, [int][Math]::Ceiling($coreCount / 2.0))
    $deckBodyRows = [Math]::Max(5, $coreRows + 1) # cores + RAM bar

    $cpuTitle = "$($P.Title)CPU & MEMORY$($P.Reset)"
    $cpuRight = "$($P.Text)TOTAL $(Get-HeatColor $Snap.TotalCpu)$('{0,5:N1}%' -f $Snap.TotalCpu)$($P.Reset)"
    $ioTitle  = "$($P.Title)DISK & NET I/O$($P.Reset)"
    $ioRight  = "$($P.Dim)$($Snap.DiskSource) / $($Snap.EtwStatus)$($P.Reset)"

    [void]$sb.Append((New-BoxTop $leftW $cpuTitle $cpuRight $P) + (New-BoxTop $rightW $ioTitle $ioRight $P) + "$E[K`n")

   # Prepare right panel lines (Disk Read/Write + Net RX/TX sparklines)
    $sparkW = [Math]::Max(10, $rightW - 22)
    $diskPeak = 20.0
    foreach ($v in $State.DiskHistory) { if ($v -gt $diskPeak) { $diskPeak = $v } }
    $netPeak = 50.0
    foreach ($v in $State.NetRxHistory) { if ($v -gt $netPeak) { $netPeak = $v } }
    foreach ($v in $State.NetTxHistory) { if ($v -gt $netPeak) { $netPeak = $v } }

    $diskSpark = Format-Sparkline -Queue $State.DiskHistory -MaxValue $diskPeak
    $rxSpark   = Format-Sparkline -Queue $State.NetRxHistory -MaxValue $netPeak
    $txSpark   = Format-Sparkline -Queue $State.NetTxHistory -MaxValue $netPeak
    if ($diskSpark.Length -gt $sparkW) { $diskSpark = $diskSpark.Substring($diskSpark.Length - $sparkW) }
    if ($rxSpark.Length -gt $sparkW)   { $rxSpark   = $rxSpark.Substring($rxSpark.Length - $sparkW) }
    if ($txSpark.Length -gt $sparkW)   { $txSpark   = $txSpark.Substring($txSpark.Length - $sparkW) }

    $rightLines = @(
        " $($P.Cyan)DSK R:$($P.Text)$('{0,6:N1}' -f $Snap.DiskReadMBs) MB/s  $($P.Amber)W:$($P.Text)$('{0,6:N1}' -f $Snap.DiskWriteMBs) MB/s$($P.Reset)",
        " $($P.Dim)IO  $($P.Cyan)$diskSpark$($P.Reset)",
        " $($P.Green)NET ↓:$($P.Text)$('{0,7:N1}' -f $Snap.NetRxKBs) KB/s $($P.Green)$rxSpark$($P.Reset)",
        " $($P.Magenta)NET ↑:$($P.Text)$('{0,7:N1}' -f $Snap.NetTxKBs) KB/s $($P.Magenta)$txSpark$($P.Reset)",
        " $($P.Dim)PROCS:$($P.Text) $($Snap.Processes.Count)  $($P.Dim)SOCKETS:$($P.Text) $($Snap.Connections.Count)  $($P.Dim)PERSIST:$($P.Text) $($PersistStore.Entries.Count)$($P.Reset)"
    )

    $colSparkW = [Math]::Max(8, [int][Math]::Floor(($leftW - 24) / 2))
    for ($r = 0; $r -lt $deckBodyRows; $r++) {
        $lContent = ''
        if ($r -lt $coreRows) {
            $c1 = $r * 2
            $c2 = $c1 + 1
            $s1 = ''
            $s2 = ''
            if ($c1 -lt $coreCount) {
                $u1 = $Snap.CoreUsage[$c1]
                $sp1 = Format-Sparkline -Queue $State.CoreHistory[$c1] -MaxValue 100.0
                if ($sp1.Length -gt $colSparkW) { $sp1 = $sp1.Substring($sp1.Length - $colSparkW) }
                $s1 = " $($P.Dim)C$('{0:D2}' -f $c1)$(Get-HeatColor $u1)$('{0,5:N1}%' -f $u1) $sp1$($P.Reset)"
            }
            if ($c2 -lt $coreCount) {
                $u2 = $Snap.CoreUsage[$c2]
                $sp2 = Format-Sparkline -Queue $State.CoreHistory[$c2] -MaxValue 100.0
                if ($sp2.Length -gt $colSparkW) { $sp2 = $sp2.Substring($sp2.Length - $colSparkW) }
                $s2 = " $($P.Border)│ $($P.Dim)C$('{0:D2}' -f $c2)$(Get-HeatColor $u2)$('{0,5:N1}%' -f $u2) $sp2$($P.Reset)"
            }
            $lContent = "$s1$s2"
        } elseif ($r -eq $coreRows) {
            $barW = [Math]::Max(12, $leftW - 36)
            $filled = [int][Math]::Round(($Snap.RamLoadPct / 100.0) * $barW)
            $bar = (Get-HeatColor $Snap.RamLoadPct) + ('█' * $filled) + $P.Dim + ('░' * ($barW - $filled)) + $P.Reset
            $lContent = " $($P.Accent)RAM$($P.Reset) [$bar] $(Get-HeatColor $Snap.RamLoadPct)$('{0,3}%' -f $Snap.RamLoadPct)$($P.Dim) ($('{0:N1}' -f $Snap.RamUsedGB)/$('{0:N1}' -f $Snap.RamTotalGB)G)$($P.Reset)"
        }

        $rContent = if ($r -lt $rightLines.Count) { $rightLines[$r] } else { '' }
        [void]$sb.Append((New-BoxRow $leftW $lContent $P) + (New-BoxRow $rightW $rContent $P) + "$E[K`n")
    }

    [void]$sb.Append((New-BoxBottom $leftW $P) + (New-BoxBottom $rightW $P) + "$E[K`n")

    # ── 3. MAIN TABLE PANEL ──────────────────────────────────────────────────
    $inspectorHeight = if ($State.InspectorOpen -and $State.ActiveTab -ne 'PERSIST') { 5 } else { 0 }
    $headerAndDeckLines = 1 + 2 + $deckBodyRows
    $footerLines = 2
    $tableBoxHeight = [Math]::Max(6, $H - $headerAndDeckLines - $inspectorHeight - $footerLines)
    $listHeight = $tableBoxHeight - 3 # top border + col header + bottom border

    if ($VisibleRows.Count -eq 0) { $State.SelectedIdx = 0 }
    elseif ($State.SelectedIdx -ge $VisibleRows.Count) { $State.SelectedIdx = $VisibleRows.Count - 1 }
    if ($State.SelectedIdx -lt $State.ScrollOffset) { $State.ScrollOffset = $State.SelectedIdx }
    if ($State.SelectedIdx -ge ($State.ScrollOffset + $listHeight)) { $State.ScrollOffset = $State.SelectedIdx - $listHeight + 1 }

    $searchBadge = if ($State.SearchMode) {
        "$($P.Amber)[/$($State.SearchQuery)_]$($P.Reset)"
    } elseif ($State.SearchQuery) {
        "$($P.Cyan)[FILTER: $($State.SearchQuery)]$($P.Reset)"
    } else { '' }

    $innerW = $W - 2

    if ($State.ActiveTab -eq 'PROCESSES') {
        $tblTitle = "$($P.Title)PROCESS EXPLORER$($P.Reset) $searchBadge"
        $tblRight = "$($P.Dim)SORT:$($P.Cyan)$($State.SortBy)$($P.Dim) │ ROWS:$($VisibleRows.Count)$($P.Reset)"
        [void]$sb.Append((New-BoxTop $W $tblTitle $tblRight $P) + "$E[K`n")

        $colHdr = " $($P.Accent)$('{0,-7} {1,-22} {2,7} {3,9} {4,9} {5,9} {6,9} {7,9} {8,5} {9,-6}' -f 'PID', 'PROCESS', 'CPU%', 'RAM MB', 'DSK R/s', 'DSK W/s', 'NET ↓RX', 'NET ↑TX', 'THR', 'STATE')$($P.Reset)"
        [void]$sb.Append((New-BoxRow $W $colHdr $P) + "$E[K`n")

        for ($i = 0; $i -lt $listHeight; $i++) {
            $idx = $State.ScrollOffset + $i
            if ($idx -lt $VisibleRows.Count) {
                $row = $VisibleRows[$idx]
                $st = if ($row.IsSuspended) { 'SUSP' } else { 'RUN' }
                $linePlain = " {0,-7} {1,-22} {2,6:N1}% {3,8:N1}M {4,9} {5,9} {6,9} {7,9} {8,5} {9,-6}" -f `
                    $row.Pid,
                    (Clamp-Plain $row.Name 22),
                    $row.CpuPct,
                    $row.MemoryMB,
                    (Format-RateBps $row.DiskReadBps),
                    (Format-RateBps $row.DiskWriteBps),
                    (Format-RateBps $row.NetRxBps),
                    (Format-RateBps $row.NetTxBps),
                    $row.Threads,
                    $st
                if ($idx -eq $State.SelectedIdx) {
                    $styled = "$($P.SelBg)" + (Clamp-Plain $linePlain $innerW).PadRight($innerW) + "$($P.Reset)"
                } elseif ($row.IsSuspended) {
                    $styled = "$($P.Amber)$linePlain$($P.Reset)"
                } elseif (($row.NetRxBps + $row.NetTxBps) -gt 51200) {
                    $styled = "$($P.Green)$linePlain$($P.Reset)"
                } else {
                    $styled = "$($P.Text)$linePlain$($P.Reset)"
                }
                [void]$sb.Append((New-BoxRow $W $styled $P) + "$E[K`n")
            } else {
                [void]$sb.Append((New-BoxRow $W '' $P) + "$E[K`n")
            }
        }
    } elseif ($State.ActiveTab -eq 'SOCKETS') {
        $fMode = if ($State.EstabOnly) { 'ESTAB' } else { 'ALL' }
        $tblTitle = "$($P.Title)LIVE SOCKET MAP$($P.Reset) $searchBadge"
        $tblRight = "$($P.Dim)MODE:$($P.Cyan)$fMode$($P.Dim) │ SOCKETS:$($VisibleRows.Count)$($P.Reset)"
        [void]$sb.Append((New-BoxTop $W $tblTitle $tblRight $P) + "$E[K`n")

        $hostW = [Math]::Max(14, $innerW - 78)
        $colHdr = " $($P.Accent)$("{0,-7} {1,-16} {2,-21} {3,-$hostW} {4,-7} {5,9} {6,9}" -f 'PID', 'PROCESS', 'REMOTE IP:PORT', 'HOSTNAME (rDNS)', 'STATE', 'PID ↓RX', 'PID ↑TX')$($P.Reset)"
        [void]$sb.Append((New-BoxRow $W $colHdr $P) + "$E[K`n")

        for ($i = 0; $i -lt $listHeight; $i++) {
            $idx = $State.ScrollOffset + $i
            if ($idx -lt $VisibleRows.Count) {
                $row = $VisibleRows[$idx]
                $rem = "$($row.RemoteAddr):$($row.RemotePort)"
                $linePlain = " {0,-7} {1,-16} {2,-21} {3,-$hostW} {4,-7} {5,9} {6,9}" -f `
                    $row.Pid,
                    (Clamp-Plain $row.ProcessName 16),
                    (Clamp-Plain $rem 21),
                    (Clamp-Plain $row.RemoteHost $hostW),
                    $row.State,
                    (Format-RateBps $row.NetRxBps),
                    (Format-RateBps $row.NetTxBps)

                if ($idx -eq $State.SelectedIdx) {
                    $styled = "$($P.SelBg)" + (Clamp-Plain $linePlain $innerW).PadRight($innerW) + "$($P.Reset)"
                } elseif ($row.State -eq 'ESTAB') {
                    $styled = "$($P.Text)$linePlain$($P.Reset)"
                } else {
                    $styled = "$($P.Dim)$linePlain$($P.Reset)"
                }
                [void]$sb.Append((New-BoxRow $W $styled $P) + "$E[K`n")
            } else {
                [void]$sb.Append((New-BoxRow $W '' $P) + "$E[K`n")
            }
        }
    } else {
        $pFilter = if ($State.AlertsOnly) { 'ALERTS ONLY' } else { 'ALL SURFACES' }
        $scanTag = if ($PersistStore.Scanning) { "$($P.Amber)SCANNING...$($P.Reset)" } else { "$($P.Dim)LAST:$($PersistStore.LastScan)$($P.Reset)" }
        $tblTitle = "$($P.Title)PERSISTENCE WATCHER$($P.Reset) $searchBadge"
        $tblRight = "$scanTag $($P.Dim)│ WMI:$($PersistStore.WmiAccess) │ $pFilter$($P.Reset)"
        [void]$sb.Append((New-BoxTop $W $tblTitle $tblRight $P) + "$E[K`n")

        $valW = [Math]::Max(20, $innerW - 46)
        $colHdr = " $($P.Accent)$("{0,-6} {1,-6} {2,-30} {3,-$valW}" -f 'STAT', 'TYPE', 'PERSISTENCE KEY / TASK', 'COMMAND / TARGET')$($P.Reset)"
        [void]$sb.Append((New-BoxRow $W $colHdr $P) + "$E[K`n")

        for ($i = 0; $i -lt $listHeight; $i++) {
            $idx = $State.ScrollOffset + $i
            if ($idx -lt $VisibleRows.Count) {
                $row = $VisibleRows[$idx]
                $linePlain = " {0,-6} {1,-6} {2,-30} {3,-$valW}" -f `
                    $row.Status,
                    $row.Type,
                    (Clamp-Plain $row.Key 30),
                    (Clamp-Plain $row.Value $valW)

                if ($idx -eq $State.SelectedIdx) {
                    $styled = "$($P.SelBg)" + (Clamp-Plain $linePlain $innerW).PadRight($innerW) + "$($P.Reset)"
                } elseif ($row.Status -ne 'OK') {
                    $styled = "$($P.Red)$linePlain$($P.Reset)"
                } else {
                    $styled = "$($P.Text)$linePlain$($P.Reset)"
                }
                [void]$sb.Append((New-BoxRow $W $styled $P) + "$E[K`n")
            } else {
                [void]$sb.Append((New-BoxRow $W '' $P) + "$E[K`n")
            }
        }
    }

    [void]$sb.Append((New-BoxBottom $W $P) + "$E[K`n")

    # ── 4. OPTIONAL INSPECTOR DRAWER (ENTER / I) ─────────────────────────────
    if ($inspectorHeight -gt 0) {
        $selPid = $null
        $selName = ''
        if ($VisibleRows.Count -gt 0 -and $State.SelectedIdx -lt $VisibleRows.Count) {
            $sel = $VisibleRows[$State.SelectedIdx]
            $selPid = $sel.Pid
            $selName = if ($State.ActiveTab -eq 'PROCESSES') { $sel.Name } else { $sel.ProcessName }
        }

        [void]$sb.Append((New-BoxTop $W "$($P.Cyan)INSPECTOR: $selName (PID $selPid)$($P.Reset)" "$($P.Dim)Press I/Enter to close$($P.Reset)" $P) + "$E[K`n")
        if ($null -ne $selPid) {
            $exePath = [TM2.TelemetryEngine]::GetProcessPath($selPid)
            if (-not $exePath) { $exePath = '<Protected System Process or Exited>' }
            $pidSocks = @($Snap.Connections | Where-Object { $_.Pid -eq $selPid -and $_.State -eq 'ESTAB' })
            $sockPreview = if ($pidSocks.Count -gt 0) {
                ($pidSocks | Select-Object -First 3 | ForEach-Object { "$($_.RemoteAddr):$($_.RemotePort) ($($_.RemoteHost))" }) -join ' │ '
            } else { 'No active ESTABLISHED IPv4 sockets' }

            [void]$sb.Append((New-BoxRow $W " $($P.Accent)EXE PATH:$($P.Text) $exePath$($P.Reset)" $P) + "$E[K`n")
            [void]$sb.Append((New-BoxRow $W " $($P.Accent)ENDPOINTS ($($pidSocks.Count)):$($P.Text) $sockPreview$($P.Reset)" $P) + "$E[K`n")
            [void]$sb.Append((New-BoxRow $W " $($P.Dim)ACTIONS: [S] Suspend  [R] Resume  [X] Kill  [B] Block Outbound in Firewall  [E] Reveal in Explorer$($P.Reset)" $P) + "$E[K`n")
        } else {
            [void]$sb.Append((New-BoxRow $W " $($P.Dim)No process selected.$($P.Reset)" $P) + "$E[K`n")
            [void]$sb.Append((New-BoxRow $W '' $P) + "$E[K`n")
            [void]$sb.Append((New-BoxRow $W '' $P) + "$E[K`n")
        }
        [void]$sb.Append((New-BoxBottom $W $P) + "$E[K`n")
    }

    # ── 5. STATUS & HOTKEY FOOTER (NO TRAILING NEWLINE TO PREVENT SCROLL) ────
    [void]$sb.Append(" $($P.Amber)▸ $(Clamp-Plain $State.StatusMsg ($W - 3))$($P.Reset)$E[K`n")
    $keys = "$($P.KeyCap) 1-3/Tab $($P.Dim)View $($P.KeyCap) ↑↓ $($P.Dim)Nav $($P.KeyCap) / $($P.Dim)Find $($P.KeyCap) O $($P.Dim)Sort $($P.KeyCap) F $($P.Dim)Filter $($P.KeyCap) I $($P.Dim)Inspect $($P.KeyCap) S/R $($P.Dim)Susp/Res $($P.KeyCap) X $($P.Dim)Kill $($P.KeyCap) B $($P.Dim)FW-Block $($P.KeyCap) E $($P.Dim)Exe $($P.KeyCap) U $($P.Dim)Rescan $($P.KeyCap) Q $($P.Dim)Quit$($P.Reset)"
    [void]$sb.Append((Pad-AnsiRight " $keys" ($W - 1)) + "$E[K")

    [Console]::Write($sb.ToString())
}

Export-ModuleMember -Function Get-VisibleRows, Render-TM2Frame
