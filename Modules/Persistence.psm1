#Requires -Version 7.0

$script:WorkerPs = $null
$script:WorkerHandle = $null
$script:SharedStore = $null

function Start-PersistenceWatcher {
    param([int]$IntervalSec = 10)

    Stop-PersistenceWatcher

    $script:SharedStore = [hashtable]::Synchronized(@{
        Stop        = $false
        ForceRescan = $true
        Scanning    = $true
        LastScan    = 'Scanning...'
        Entries     = @()   # Array of @{ Type; Key; Value; Status }
        Alerts      = @()   # Array of @{ Time; Action; Type; Key; Value }
        WmiAccess   = 'Pending'
    })

    $workerScript = {
        param($Store, $Interval)

        function Get-AllPersistenceItems {
            $map = [ordered]@{}

            # 1. Registry Run & RunOnce (HKCU, HKLM, WOW6432Node)
            $regPaths = @(
                'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
                'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
                'HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
            )
            foreach ($p in $regPaths) {
                if (Test-Path $p) {
                    try {
                        $props = (Get-ItemProperty $p -ErrorAction Stop).PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }
                        $short = $p -replace ':\\Software\\Microsoft\\Windows\\CurrentVersion\\', '\' -replace ':\\Software\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\', '\WOW64\'
                        foreach ($pr in $props) {
                            $id = "REG|$short\$($pr.Name)"
                            $map[$id] = @{ Type = 'REG'; Key = "$short\$($pr.Name)"; Value = [string]$pr.Value }
                        }
                    } catch { }
                }
            }

            # 2. Startup Folders (User + All Users)
            $startupDirs = @(
                [Environment]::GetFolderPath('Startup'),
                [Environment]::GetFolderPath('CommonStartup')
            ) | Where-Object { $_ -and (Test-Path $_) }

            foreach ($dir in $startupDirs) {
                $scope = if ($dir -like '*ProgramData*') { 'ALLUSERS' } else { 'USER' }
                Get-ChildItem -Path $dir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' } | ForEach-Object {
                    $id = "STARTUP|$scope\$($_.Name)"
                    $map[$id] = @{ Type = 'START'; Key = "$scope\$($_.Name)"; Value = $_.FullName }
                }
            }

            # 3. Non-Microsoft Scheduled Tasks
            try {
                $tasks = Get-ScheduledTask -ErrorAction Stop | Where-Object {
                    $_.TaskPath -notlike '\Microsoft\*' -and $_.State -ne 'Disabled'
                }
                foreach ($t in $tasks) {
                    $act = ($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join '; '
                    $id = "TASK|$($t.TaskPath)$($t.TaskName)"
                    $map[$id] = @{ Type = 'TASK'; Key = "$($t.TaskPath)$($t.TaskName)"; Value = $act }
                }
            } catch { }

            # 4. WMI Permanent Event Consumers (Admin required for root\subscription)
            try {
                $filters = Get-CimInstance -Namespace root\subscription -ClassName __EventFilter -ErrorAction Stop
                foreach ($f in $filters) {
                    $id = "WMI|Filter:$($f.Name)"
                    $map[$id] = @{ Type = 'WMI'; Key = "Filter:$($f.Name)"; Value = [string]$f.Query }
                }
                $consumers = Get-CimInstance -Namespace root\subscription -ClassName CommandLineEventConsumer -ErrorAction Stop
                foreach ($c in $consumers) {
                    $id = "WMI|Cmd:$($c.Name)"
                    $map[$id] = @{ Type = 'WMI'; Key = "Cmd:$($c.Name)"; Value = "$($c.ExecutablePath) $($c.CommandLineTemplate)".Trim() }
                }
                $Store.WmiAccess = 'OK'
            } catch {
                $Store.WmiAccess = 'ADMIN REQ'
            }

            return $map
        }

        $baseline = $null
        $alertList = [System.Collections.Generic.List[hashtable]]::new()
        $lastRun = [DateTime]::MinValue

        while (-not $Store.Stop) {
            $elapsed = ([DateTime]::UtcNow - $lastRun).TotalSeconds
            if ($Store.ForceRescan -or $elapsed -ge $Interval) {
                $Store.Scanning = $true
                $Store.ForceRescan = $false
                $lastRun = [DateTime]::UtcNow

                $curr = Get-AllPersistenceItems
                $nowStr = Get-Date -Format 'HH:mm:ss'

                if ($null -eq $baseline) {
                    $baseline = $curr
                } else {
                    foreach ($k in $curr.Keys) {
                        if (-not $baseline.Contains($k)) {
                            $alertList.Insert(0, @{ Time = $nowStr; Action = 'NEW'; Type = $curr[$k].Type; Key = $curr[$k].Key; Value = $curr[$k].Value })
                            $baseline[$k] = $curr[$k]
                        } elseif ($baseline[$k].Value -ne $curr[$k].Value) {
                            $alertList.Insert(0, @{ Time = $nowStr; Action = 'MOD'; Type = $curr[$k].Type; Key = $curr[$k].Key; Value = $curr[$k].Value })
                            $baseline[$k] = $curr[$k]
                        }
                    }
                    foreach ($oldKey in @($baseline.Keys)) {
                        if (-not $curr.Contains($oldKey)) {
                            $alertList.Insert(0, @{ Time = $nowStr; Action = 'DEL'; Type = $baseline[$oldKey].Type; Key = $baseline[$oldKey].Key; Value = $baseline[$oldKey].Value })
                            $baseline.Remove($oldKey)
                        }
                    }
                }

                $alertLookup = @{}
                foreach ($a in $alertList) { $alertLookup["$($a.Type)|$($a.Key)"] = $a.Action }

                $rows = foreach ($k in $curr.Keys) {
                    $item = $curr[$k]
                    $tag = $alertLookup["$($item.Type)|$($item.Key)"]
                    @{
                        Type   = $item.Type
                        Key    = $item.Key
                        Value  = $item.Value
                        Status = if ($tag) { $tag } else { 'OK' }
                    }
                }

                $Store.Entries = @($rows)
                $Store.Alerts = @($alertList.ToArray())
                $Store.LastScan = $nowStr
                $Store.Scanning = $false
            }
            Start-Sleep -Milliseconds 250
        }
    }

    $script:WorkerPs = [PowerShell]::Create()
    [void]$script:WorkerPs.AddScript($workerScript).AddArgument($script:SharedStore).AddArgument($IntervalSec)
    $script:WorkerHandle = $script:WorkerPs.BeginInvoke()
    return $script:SharedStore
}

function Request-PersistenceRescan {
    if ($null -ne $script:SharedStore) {
        $script:SharedStore.ForceRescan = $true
    }
}

function Stop-PersistenceWatcher {
    if ($null -ne $script:SharedStore) {
        $script:SharedStore.Stop = $true
    }
    if ($null -ne $script:WorkerPs) {
        try { $script:WorkerPs.Stop() } catch { }
        try { $script:WorkerPs.Dispose() } catch { }
        $script:WorkerPs = $null
        $script:WorkerHandle = $null
    }
}

Export-ModuleMember -Function Start-PersistenceWatcher, Request-PersistenceRescan, Stop-PersistenceWatcher