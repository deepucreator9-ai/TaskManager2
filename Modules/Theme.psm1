#Requires -Version 7.0

$script:E = "`e"
$script:AnsiRegex = [regex]::new('\x1b\[[0-9;]*m', [System.Text.RegularExpressions.RegexOptions]::Compiled)
$script:SparkGlyphs = @(' ', '▁', '▂', '▃', '▄', '▅', '▆', '▇', '█')

$script:Palette = @{
    Reset      = "$E[0m"
    Bold       = "$E[1m"
    Dim        = "$E[38;2;100;112;130m"
    Border     = "$E[38;2;64;78;98m"
    BorderHi   = "$E[38;2;0;215;255m"
    Title      = "$E[1;38;2;0;235;255m"
    Text       = "$E[38;2;222;230;240m"
    Accent     = "$E[38;2;130;170;255m"
    Cyan       = "$E[38;2;56;224;255m"
    Green      = "$E[38;2;64;235;155m"
    Amber      = "$E[38;2;255;196;64m"
    Red        = "$E[38;2;255;82;104m"
    Magenta    = "$E[38;2;214;118;255m"
    SelBg      = "$E[48;2;26;56;92m$E[1;38;2;255;255;255m"
    TabActive  = "$E[48;2;0;185;220m$E[1;38;2;10;14;20m"
    TabIdle    = "$E[48;2;28;34;44m$E[38;2;160;175;195m"
    KeyCap     = "$E[48;2;42;52;68m$E[1;38;2;230;240;255m"
    AlertBadge = "$E[48;2;210;42;68m$E[1;38;2;255;255;255m"
}

function Get-TM2Palette { return $script:Palette }

function Get-HeatColor([double]$Pct) {
    if ($Pct -ge 80) { return $script:Palette.Red }
    if ($Pct -ge 50) { return $script:Palette.Amber }
    return $script:Palette.Green
}

function Format-Sparkline {
    param(
        [System.Collections.Generic.Queue[double]]$Queue,
        [double]$MaxValue = 100.0
    )
    if ($MaxValue -le 0.001) { $MaxValue = 1.0 }
    $sb = [System.Text.StringBuilder]::new($Queue.Count)
    foreach ($val in $Queue) {
        $norm = [Math]::Clamp($val / $MaxValue, 0.0, 1.0)
        $idx = [int][Math]::Round($norm * 8)
        [void]$sb.Append($script:SparkGlyphs[$idx])
    }
    return $sb.ToString()
}

function Format-RateBps([double]$Bps) {
    if ($Bps -lt 1)          { return '      -' }
    if ($Bps -lt 1024)       { return ("{0,5:N0} B" -f $Bps) }
    if ($Bps -lt 1048576)    { return ("{0,5:N1} K" -f ($Bps / 1024.0)) }
    if ($Bps -lt 1073741824) { return ("{0,5:N1} M" -f ($Bps / 1048576.0)) }
    return ("{0,5:N1} G" -f ($Bps / 1073741824.0))
}

function Clamp-Plain([string]$Text, [int]$MaxLen) {
    if ($MaxLen -le 0 -or [string]::IsNullOrEmpty($Text)) { return '' }
    if ($Text.Length -le $MaxLen) { return $Text }
    if ($MaxLen -eq 1) { return '…' }
    return $Text.Substring(0, $MaxLen - 1) + '…'
}

function Get-VisibleLength([string]$AnsiText) {
    if ([string]::IsNullOrEmpty($AnsiText)) { return 0 }
    return $script:AnsiRegex.Replace($AnsiText, '').Length
}

function Pad-AnsiRight([string]$AnsiText, [int]$TargetWidth) {
    $vis = Get-VisibleLength $AnsiText
    if ($vis -lt $TargetWidth) {
        return $AnsiText + (' ' * ($TargetWidth - $vis))
    }
    if ($vis -eq $TargetWidth) { return $AnsiText }

    # Truncate visually while keeping escape sequences intact
    $sb = [System.Text.StringBuilder]::new($AnsiText.Length)
    $shown = 0
    $i = 0
    $len = $AnsiText.Length
    while ($i -lt $len -and $shown -lt $TargetWidth) {
        if ($AnsiText[$i] -eq [char]27 -and ($i + 1) -lt $len -and $AnsiText[$i + 1] -eq '[') {
            $end = $AnsiText.IndexOf('m', $i)
            if ($end -gt $i) {
                [void]$sb.Append($AnsiText.Substring($i, $end - $i + 1))
                $i = $end + 1
                continue
            }
        }
        [void]$sb.Append($AnsiText[$i])
        $shown++
        $i++
    }
    [void]$sb.Append($script:Palette.Reset)
    return $sb.ToString()
}

Export-ModuleMember -Function Get-TM2Palette, Get-HeatColor, Format-Sparkline, Format-RateBps, Clamp-Plain, Get-VisibleLength, Pad-AnsiRight