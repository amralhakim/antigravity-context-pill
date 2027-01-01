# Antigravity Context Pill v2 (Obsidian Glass WPF, zero external deps)
# - Exact input_tokens + cache_read_tokens + output_tokens from transcript.jsonl tail
# - Sparkline, cache hit %, burn rate, msgs-left estimate (scans recent chats), free space
# - Real Auto-Compact toggle (focus-safe paste of /compact into Antigravity.exe with 1s cancelable countdown)
# - Optional "Only over Antigravity" auto-hide toggle

# Single-instance guard so auto-launch never spawns duplicates
$createdNew = $false
$script:SingleMutex = New-Object System.Threading.Mutex($true, 'Local\AntigravityContextPill', [ref]$createdNew)
if (-not $createdNew) { exit 0 }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WinApi {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
}
"@

$BrainDir = Join-Path $env:USERPROFILE '.gemini\antigravity\brain'
$SidecarInfoPath = Join-Path $env:USERPROFILE '.gemini\antigravity\sidecar_data\context-monitor\server_info.json'
$CfgPaths = @(
    (Join-Path $env:USERPROFILE '.gemini\antigravity\sidecar_data\context-monitor\compact-helper.json'),
    (Join-Path $env:USERPROFILE '.gemini\hangar\context-pill\config.json')
)
$Ceiling = 256000
$script:ActiveCeiling = 256000
$script:SidecarPort = 0
$script:SidecarHost = '127.0.0.1'
$script:SidecarToken = ''
$script:SidecarInfoWrite = [datetime]::MinValue
$script:LastSidecarSig = ''
$script:Polling = $false
$script:MetricsCacheKey = ''
$script:MetricsCacheVal = $null
$script:ThresholdPct = 70
$script:AlertEnabled = $true
$script:AutoCompact = $true
$script:OnlyInAgy = $false
$script:Expanded = $false
$script:ActiveConvId = ''
$script:LastBytes = 0
$script:LastWrite = [datetime]::MinValue
$script:LastCompactAt = [datetime]::MinValue
$script:LastCompactedKey = ''
$script:CompactCount = 0
$script:CountdownSec = 0
$script:LastTotal = 0
$script:PendingKey = ''
$script:Dragging = $false
$script:GlobalAvgMsgTok = 0
$script:GlobalAvgUpdatedAt = [datetime]::MinValue

function Load-Config {
    foreach ($p in $CfgPaths) {
        if (Test-Path $p) {
            try {
                $raw = Get-Content $p -Raw | ConvertFrom-Json
                if ($null -ne $raw.thresholdPct) {
                    $script:ThresholdPct = [Math]::Max(40, [Math]::Min(90, [int]$raw.thresholdPct))
                }
                if ($null -ne $raw.alertEnabled) { $script:AlertEnabled = [bool]$raw.alertEnabled }
                if ($null -ne $raw.autoCompact)  { $script:AutoCompact  = [bool]$raw.autoCompact }
                if ($null -ne $raw.onlyInAgy)    { $script:OnlyInAgy    = [bool]$raw.onlyInAgy }
                return
            } catch {}
        }
    }
}

function Save-Config {
    $dir = Split-Path $CfgPaths[1] -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $obj = @{
        thresholdPct = $script:ThresholdPct
        alertEnabled = $script:AlertEnabled
        autoCompact  = $script:AutoCompact
        onlyInAgy    = $script:OnlyInAgy
    } | ConvertTo-Json
    [System.IO.File]::WriteAllText($CfgPaths[1], $obj, (New-Object System.Text.UTF8Encoding($false)))
    $syncDir = Split-Path $CfgPaths[0] -Parent
    if (Test-Path $syncDir) {
        try { [System.IO.File]::WriteAllText($CfgPaths[0], $obj, (New-Object System.Text.UTF8Encoding($false))) } catch {}
    }
}

function Get-ForegroundProcessName {
    try {
        $hwnd = [WinApi]::GetForegroundWindow()
        if ($hwnd -eq [IntPtr]::Zero) { return '' }
        $pidVal = [uint32]0
        [void][WinApi]::GetWindowThreadProcessId($hwnd, [ref]$pidVal)
        if ($pidVal -eq 0) { return '' }
        $p = Get-Process -Id $pidVal -ErrorAction SilentlyContinue
        if ($p) { return $p.ProcessName }
    } catch {}
    return ''
}

function Format-ModelName([string]$raw) {
    if (-not $raw) { return 'Unknown' }
    $s = $raw -replace '-', ' '
    $ti = (Get-Culture).TextInfo
    return $ti.ToTitleCase($s)
}

function Format-Ceiling([int]$c) {
    if ($c -ge 1000000) {
        $m = [Math]::Round($c / 1000000.0, 1)
        return "$(if ($m -eq [Math]::Floor($m)) { [int]$m } else { $m })M"
    }
    return "$([int][Math]::Round($c / 1000.0))K"
}

function Get-SidecarTelemetry {
    try {
        if (-not [System.IO.File]::Exists($SidecarInfoPath)) { return $null }
        $wt = [System.IO.File]::GetLastWriteTimeUtc($SidecarInfoPath)
        if ($wt -ne $script:SidecarInfoWrite -or $script:SidecarPort -le 0) {
            $info = Get-Content $SidecarInfoPath -Raw | ConvertFrom-Json
            if (-not $info -or -not $info.port -or -not $info.token) { return $null }
            $script:SidecarHost = if ($info.host) { [string]$info.host } else { '127.0.0.1' }
            $script:SidecarPort = [int]$info.port
            $script:SidecarToken = [string]$info.token
            $script:SidecarInfoWrite = $wt
        }
        $headers = @{
            'x-sidecar-token' = $script:SidecarToken
            'Authorization'   = "Bearer $($script:SidecarToken)"
        }
        $uri = "http://$($script:SidecarHost):$($script:SidecarPort)/api/telemetry"
        $res = Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 1 -ErrorAction Stop
        if (-not $res -or -not $res.context) { return $null }

        # Pick the chat with the newest lastUserViewTime (tie-break by lastModifiedTime)
        # so switching chats in Antigravity immediately switches the pill even without touching the sidecar tab.
        if ($res.sessions -and $res.sessions.Count -gt 0) {
            $best = $res.sessions |
                Where-Object { $_.cascadeId } |
                Sort-Object -Property @(
                    @{ Expression = { if ($_.lastUserViewTime) { [datetime]::Parse($_.lastUserViewTime).ToUniversalTime() } else { [datetime]::MinValue } }; Descending = $true },
                    @{ Expression = { if ($_.lastModifiedTime) { [datetime]::Parse($_.lastModifiedTime).ToUniversalTime() } else { [datetime]::MinValue } }; Descending = $true }
                ) |
                Select-Object -First 1
            $curId = if ($res.session -and $res.session.cascadeId) { [string]$res.session.cascadeId } else { '' }
            if ($best -and [string]$best.cascadeId -ne $curId) {
                $postHeaders = @{
                    'x-sidecar-token' = $script:SidecarToken
                    'Authorization'   = "Bearer $($script:SidecarToken)"
                    'Content-Type'    = 'application/json'
                }
                $body = @{ cascadeId = [string]$best.cascadeId } | ConvertTo-Json -Compress
                $res2 = Invoke-RestMethod -Method POST -Uri $uri -Headers $postHeaders -Body $body -TimeoutSec 1 -ErrorAction Stop
                if ($res2 -and $res2.context) { $res = $res2 }
            }
        }
        $cid = if ($res.session -and $res.session.cascadeId) { [string]$res.session.cascadeId } else { '' }
        $title = if ($res.session -and $res.session.title) { [string]$res.session.title } else { '' }
        $steps = if ($res.session -and $null -ne $res.session.stepCount) { [int]$res.session.stepCount } else { 0 }
        $tot = [int]$res.context.totalUsedTokens
        $ceil = if ([int]$res.context.ceilingTokens -gt 0) { [int]$res.context.ceilingTokens } else { $Ceiling }
        $ru = $res.context.rawUsage
        $inp = if ($ru -and $null -ne $ru.inputTokens) { [int]$ru.inputTokens } else { 0 }
        $cache = if ($ru -and $null -ne $ru.cacheReadTokens) { [int]$ru.cacheReadTokens } else { 0 }
        $out = if ($ru -and $null -ne $ru.outputTokens) { [int]$ru.outputTokens } else { 0 }
        $mlabel = if ($res.model -and $res.model.badgeLabel) { [string]$res.model.badgeLabel } elseif ($res.model -and $res.model.label) { [string]$res.model.label } else { '' }
        return @{
            cascadeId  = $cid
            title      = $title
            steps      = $steps
            total      = $tot
            ceiling    = $ceil
            input      = $inp
            cache      = $cache
            output     = $out
            modelLabel = $mlabel
        }
    } catch {
        return $null
    }
}

function Get-MsgDeltasFromLines($lines) {
    $deltas = New-Object System.Collections.Generic.List[double]
    $inMsg = $false
    $msgStartTok = -1
    $msgEndTok = -1
    $lastTok = -1
    foreach ($rawLn in $lines) {
        $ln = $rawLn.Trim()
        if (-not $ln.StartsWith('{')) { continue }
        if ($ln -match '"CHECKPOINT"') {
            if ($inMsg -and $msgStartTok -ge 0 -and $msgEndTok -gt $msgStartTok) {
                $d = [double]($msgEndTok - $msgStartTok)
                if ($d -gt 200 -and $d -lt 120000) { $deltas.Add($d) }
            }
            $inMsg = $false
            $msgStartTok = -1
            $msgEndTok = -1
            $lastTok = -1
            continue
        }
        if ($ln -match '"USER_INPUT"') {
            if ($inMsg -and $msgStartTok -ge 0 -and $msgEndTok -gt $msgStartTok) {
                $d = [double]($msgEndTok - $msgStartTok)
                if ($d -gt 200 -and $d -lt 120000) { $deltas.Add($d) }
            }
            $inMsg = $true
            $msgStartTok = $lastTok
            $msgEndTok = -1
            continue
        }
        if ($ln -notmatch '"input_tokens"') { continue }
        try {
            $obj = $ln | ConvertFrom-Json
            if ($null -ne $obj.input_tokens) {
                $inp = [int]$obj.input_tokens
                $cache = if ($null -ne $obj.cache_read_tokens) { [int]$obj.cache_read_tokens } else { 0 }
                $tot = $inp + $cache
                if ($tot -gt 0) {
                    if ($inMsg) {
                        if ($msgStartTok -lt 0) { $msgStartTok = $tot }
                        else { $msgEndTok = $tot }
                    }
                    $lastTok = $tot
                }
            }
        } catch {}
    }
    return $deltas
}

function Refresh-GlobalAvgMsgTok {
    if (([datetime]::UtcNow - $script:GlobalAvgUpdatedAt).TotalSeconds -lt 300 -and $script:GlobalAvgMsgTok -gt 0) {
        return
    }
    $script:GlobalAvgUpdatedAt = [datetime]::UtcNow
    if (-not (Test-Path $BrainDir)) { return }
    try {
        $files = New-Object System.Collections.Generic.List[object]
        foreach ($d in [System.IO.Directory]::EnumerateDirectories($BrainDir)) {
            $log = Join-Path $d '.system_generated\logs\transcript.jsonl'
            if ([System.IO.File]::Exists($log)) {
                $fi = New-Object System.IO.FileInfo $log
                if ($fi.Length -gt 500) {
                    $files.Add(@{ path = $log; wt = $fi.LastWriteTimeUtc; len = $fi.Length })
                }
            }
        }
        $topFiles = $files | Sort-Object { $_.wt } -Descending | Select-Object -First 8
        $allDeltas = New-Object System.Collections.Generic.List[double]
        foreach ($f in $topFiles) {
            $fs = $null
            try {
                $fs = [System.IO.File]::Open($f.path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                $readLen = [Math]::Min($fs.Length, 262144)
                $fs.Seek($fs.Length - $readLen, [System.IO.SeekOrigin]::Begin) | Out-Null
                $buf = New-Object byte[] $readLen
                $read = $fs.Read($buf, 0, $readLen)
                $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
                $lines = $text -split "`r?`n"
                $ds = Get-MsgDeltasFromLines $lines
                foreach ($x in $ds) { $allDeltas.Add($x) }
            } catch {}
            finally { if ($fs) { $fs.Dispose() } }
        }
        if ($allDeltas.Count -gt 0) {
            $script:GlobalAvgMsgTok = ($allDeltas | Measure-Object -Average).Average
        }
    } catch {}
}

function Get-TailMetrics($filePath) {
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $len = $fs.Length
        $readLen = [Math]::Min($len, 524288)
        if ($readLen -le 0) { return $null }
        $fs.Seek($len - $readLen, [System.IO.SeekOrigin]::Begin) | Out-Null
        $buf = New-Object byte[] $readLen
        $read = $fs.Read($buf, 0, $readLen)
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
        $lines = $text -split "`r?`n"
        $history = New-Object System.Collections.Generic.List[object]
        $latest = $null
        $totalSteps = 0
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $ln = $lines[$i].Trim()
            if (-not $ln.StartsWith('{')) { continue }
            if ($ln -notmatch '"input_tokens"') { continue }
            try {
                $obj = $ln | ConvertFrom-Json
                if ($null -ne $obj.input_tokens) {
                    $inp = [int]$obj.input_tokens
                    $cache = if ($null -ne $obj.cache_read_tokens) { [int]$obj.cache_read_tokens } else { 0 }
                    $out = if ($null -ne $obj.output_tokens) { [int]$obj.output_tokens } else { 0 }
                    $tot = $inp + $cache
                    $entry = @{
                        input  = $inp
                        cache  = $cache
                        output = $out
                        total  = $tot
                        model  = [string]$obj.model
                        step   = [int]$obj.step_index
                        ts     = [string]$obj.created_at
                    }
                    if (-not $latest) { $latest = $entry; $totalSteps = $entry.step }
                    if ($history.Count -lt 14) { $history.Add($entry) } else { break }
                }
            } catch {}
        }
        if (-not $latest) { return $null }
        $history.Reverse()
        $msgDeltas = Get-MsgDeltasFromLines $lines
        return @{
            latest    = $latest
            history   = $history
            msgDeltas = $msgDeltas
            steps     = $totalSteps
            bytes     = $len
        }
    } catch {}
    finally {
        if ($fs) { $fs.Dispose() }
    }
    return $null
}

Load-Config

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Antigravity Context Pill"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ResizeMode="NoResize"
        SizeToContent="WidthAndHeight"
        UseLayoutRounding="True">
    <Window.Resources>
        <Style x:Key="PillBtn" TargetType="Button">
            <Setter Property="Foreground" Value="#E2E8F0"/>
            <Setter Property="Background" Value="#1EFFFFFF"/>
            <Setter Property="BorderBrush" Value="#24FFFFFF"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="FontFamily" Value="Segoe UI"/>
            <Setter Property="FontSize" Value="10.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="b" Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="8" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="b" Property="Opacity" Value="0.86"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="b" Property="Opacity" Value="0.72"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="ThreshChip" TargetType="Button" BasedOn="{StaticResource PillBtn}">
            <Setter Property="Padding" Value="6,2,6,2"/>
            <Setter Property="FontSize" Value="10"/>
            <Setter Property="Margin" Value="0,0,4,0"/>
        </Style>
    </Window.Resources>

    <StackPanel Orientation="Vertical" Margin="8">
        <!-- Main Floating Pill -->
        <Border x:Name="PillBorder"
                CornerRadius="16"
                BorderBrush="#36FFFFFF"
                BorderThickness="1"
                Padding="10,4,7,4">
            <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                    <GradientStop Color="#F2161A24" Offset="0"/>
                    <GradientStop Color="#EB0D1017" Offset="1"/>
                </LinearGradientBrush>
            </Border.Background>
            <Border.Effect>
                <DropShadowEffect BlurRadius="16" ShadowDepth="3" Opacity="0.55" Color="#000000"/>
            </Border.Effect>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <Ellipse x:Name="StatusDot" Width="7.5" Height="7.5" Fill="#22C55E" Margin="0,0,7,0" VerticalAlignment="Center"/>
                <TextBlock x:Name="PillPct" Text="--%" Foreground="#F8FAFC" FontFamily="Segoe UI" FontSize="11.5" FontWeight="Bold" VerticalAlignment="Center" Margin="0,0,5,0"/>
                <TextBlock x:Name="PillTok" Text="0K/256K" Foreground="#94A3B8" FontFamily="Consolas" FontSize="10.5" VerticalAlignment="Center" Margin="0,0,6,0"/>
                <TextBlock x:Name="PillMsgs" Text="~--m" Foreground="#34D399" FontFamily="Consolas" FontSize="10" FontWeight="SemiBold" VerticalAlignment="Center" Margin="0,0,7,0"
                           ToolTip="Estimated user messages left before auto-compact"/>

                <!-- Progress Track with Threshold Tick -->
                <Grid Width="54" Height="6" VerticalAlignment="Center" Margin="0,0,8,0">
                    <Border CornerRadius="3" Background="#24FFFFFF" Height="5" VerticalAlignment="Center"/>
                    <Border x:Name="ProgressFill" CornerRadius="3" Background="#22C55E" Height="5" Width="10" HorizontalAlignment="Left" VerticalAlignment="Center"/>
                    <Rectangle x:Name="ThreshTick" Width="1.5" Height="8" Fill="#D9F8FAFC" HorizontalAlignment="Left" Margin="37,0,0,0" VerticalAlignment="Center" Opacity="0.7"/>
                </Grid>

                <!-- Auto Badge -->
                <Button x:Name="AutoPillBtn" Content="AUTO" Style="{StaticResource PillBtn}"
                        Padding="6,2,6,2" FontSize="9.5" Margin="0,0,4,0"
                        ToolTip="Toggle automatic /compact when Antigravity is focused"/>

                <!-- One-click Compact -->
                <Button x:Name="CompactBtn" Content="/compact" Style="{StaticResource PillBtn}"
                        Padding="7,2,7,2" FontSize="10.5" Margin="0,0,3,0"
                        ToolTip="Copy &amp; trigger /compact"/>

                <!-- Expand/Collapse -->
                <Button x:Name="ExpandBtn" Content="▾"
                        Foreground="#94A3B8" Background="Transparent" BorderThickness="0"
                        FontFamily="Segoe UI" FontSize="11" Padding="4,0,3,0" Cursor="Hand"/>
            </StackPanel>
        </Border>

        <!-- Countdown Toast (appears only during 1s auto-compact countdown) -->
        <Border x:Name="CountdownBar"
                Visibility="Collapsed"
                Margin="0,5,0,0"
                CornerRadius="10"
                Background="#F53A2607"
                BorderBrush="#CCF59E0B"
                BorderThickness="1"
                Padding="10,5,8,5">
            <Grid>
                <TextBlock x:Name="CountdownText" Text="Auto-compacting in 1s…" Foreground="#FDE68A" FontFamily="Segoe UI" FontSize="10.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                <Button x:Name="CancelCountdownBtn" Content="Cancel" HorizontalAlignment="Right"
                        Style="{StaticResource PillBtn}" Padding="7,1,7,1" FontSize="10"
                        Background="#33F59E0B" BorderBrush="#88F59E0B" Foreground="#FEF3C7"/>
            </Grid>
        </Border>

        <!-- Expanded Obsidian Glass Drawer -->
        <Border x:Name="DrawerBorder"
                Visibility="Collapsed"
                Margin="0,6,0,0"
                CornerRadius="14"
                BorderBrush="#32FFFFFF"
                BorderThickness="1"
                Padding="14,12,14,12"
                Width="352">
            <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                    <GradientStop Color="#F6161A24" Offset="0"/>
                    <GradientStop Color="#F20C0F16" Offset="1"/>
                </LinearGradientBrush>
            </Border.Background>
            <Border.Effect>
                <DropShadowEffect BlurRadius="20" ShadowDepth="4" Opacity="0.6" Color="#000000"/>
            </Border.Effect>
            <StackPanel>
                <!-- Header -->
                <Grid Margin="0,0,0,8">
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <TextBlock Text="Context Monitor" Foreground="#F8FAFC" FontFamily="Segoe UI" FontSize="12.5" FontWeight="Bold"/>
                        <Border CornerRadius="6" Background="#1F3B82F6" Padding="5,1,5,1" Margin="7,0,0,0" VerticalAlignment="Center">
                            <TextBlock x:Name="DetailModelBadge" Text="Gemini" Foreground="#93C5FD" FontFamily="Segoe UI" FontSize="9.5" FontWeight="SemiBold"/>
                        </Border>
                    </StackPanel>
                    <Button x:Name="CloseBtn" Content="×" HorizontalAlignment="Right"
                            Foreground="#94A3B8" Background="Transparent" BorderThickness="0"
                            FontSize="14" Padding="4,0,0,0" Cursor="Hand" Margin="0,-3,0,0" ToolTip="Close pill"/>
                </Grid>

                <!-- Hero KPI Row -->
                <Grid Margin="0,0,0,8">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <Border Grid.Column="0" Background="#12FFFFFF" CornerRadius="8" Padding="6,6,6,6" Margin="0,0,3,0">
                        <StackPanel>
                            <TextBlock Text="USED" Foreground="#64748B" FontSize="8" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiUsed" Text="0K" Foreground="#F8FAFC" FontFamily="Consolas" FontSize="12" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiFree" Text="256K free" Foreground="#64748B" FontSize="8.5"/>
                        </StackPanel>
                    </Border>
                    <Border Grid.Column="1" Background="#12FFFFFF" CornerRadius="8" Padding="6,6,6,6" Margin="2,0,2,0">
                        <StackPanel>
                            <TextBlock Text="CACHE HIT" Foreground="#64748B" FontSize="8" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiCache" Text="0%" Foreground="#34D399" FontFamily="Consolas" FontSize="12" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiCacheSub" Text="in 0 · out 0" Foreground="#64748B" FontSize="8.5"/>
                        </StackPanel>
                    </Border>
                    <Border Grid.Column="2" Background="#12FFFFFF" CornerRadius="8" Padding="6,6,6,6" Margin="2,0,2,0">
                        <StackPanel>
                            <TextBlock Text="BURN / TURN" Foreground="#64748B" FontSize="8" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiBurn" Text="+0K" Foreground="#E2E8F0" FontFamily="Consolas" FontSize="12" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiEta" Text="— turns" Foreground="#64748B" FontSize="8.5"/>
                        </StackPanel>
                    </Border>
                    <Border Grid.Column="3" Background="#1822C55E" BorderBrush="#4422C55E" BorderThickness="1" CornerRadius="8" Padding="6,5,6,5" Margin="3,0,0,0" x:Name="KpiMsgsCard">
                        <StackPanel>
                            <TextBlock Text="MSGS LEFT" Foreground="#94A3B8" FontSize="8" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiMsgs" Text="~--" Foreground="#34D399" FontFamily="Consolas" FontSize="12" FontWeight="Bold"/>
                            <TextBlock x:Name="KpiMsgsSub" Text="avg —/msg" Foreground="#94A3B8" FontSize="8.5"/>
                        </StackPanel>
                    </Border>
                </Grid>

                <!-- Sparkline History -->
                <Border Background="#10FFFFFF" CornerRadius="8" Padding="8,6,8,6" Margin="0,0,0,9">
                    <StackPanel>
                        <Grid Margin="0,0,0,4">
                            <TextBlock Text="RECENT GROWTH (last 14 turns)" Foreground="#64748B" FontSize="8.5" FontWeight="Bold"/>
                            <TextBlock x:Name="SparkRange" Text="0K → 0K" HorizontalAlignment="Right" Foreground="#94A3B8" FontFamily="Consolas" FontSize="9"/>
                        </Grid>
                        <Canvas x:Name="SparkCanvas" Height="36" Width="306" ClipToBounds="True">
                            <Line x:Name="SparkThreshLine" X1="0" X2="306" Y1="12" Y2="12" Stroke="#66F59E0B" StrokeThickness="1" StrokeDashArray="3,2"/>
                            <Polygon x:Name="SparkArea" Fill="#2622C55E"/>
                            <Polyline x:Name="SparkLine" Stroke="#22C55E" StrokeThickness="1.8"/>
                        </Canvas>
                    </StackPanel>
                </Border>

                <!-- Meta Line -->
                <Grid Margin="0,0,0,9">
                    <TextBlock x:Name="DetailMeta" Text="Chat — · step 0" Foreground="#64748B" FontFamily="Consolas" FontSize="9.5"/>
                    <TextBlock x:Name="DetailAutoCount" Text="Auto-compacts: 0" HorizontalAlignment="Right" Foreground="#94A3B8" FontSize="9.5"/>
                </Grid>

                <!-- Threshold Chips -->
                <StackPanel Orientation="Horizontal" Margin="0,0,0,9">
                    <TextBlock Text="Compact at:" Foreground="#94A3B8" FontSize="10" VerticalAlignment="Center" Margin="0,0,7,0"/>
                    <Button x:Name="Chip50" Content="50%" Style="{StaticResource ThreshChip}" Tag="50"/>
                    <Button x:Name="Chip60" Content="60%" Style="{StaticResource ThreshChip}" Tag="60"/>
                    <Button x:Name="Chip70" Content="70%" Style="{StaticResource ThreshChip}" Tag="70"/>
                    <Button x:Name="Chip80" Content="80%" Style="{StaticResource ThreshChip}" Tag="80"/>
                    <Button x:Name="Chip90" Content="90%" Style="{StaticResource ThreshChip}" Tag="90"/>
                </StackPanel>

                <!-- Toggles Row -->
                <Grid Margin="0,0,0,10">
                    <CheckBox x:Name="AutoCheck" Content="Auto-send /compact" Foreground="#CBD5E1" FontSize="10.5" VerticalAlignment="Center"/>
                    <CheckBox x:Name="OnlyAgyCheck" Content="Only over Antigravity" HorizontalAlignment="Right" Foreground="#94A3B8" FontSize="10" VerticalAlignment="Center"/>
                </Grid>

                <!-- Action Buttons -->
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <Button x:Name="DrawerCopyBtn" Grid.Column="0" Content="Copy /compact" Style="{StaticResource PillBtn}"
                            Height="28" Margin="0,0,4,0"/>
                    <Button x:Name="DrawerCompactNowBtn" Grid.Column="1" Content="Compact Now" Style="{StaticResource PillBtn}"
                            Height="28" Margin="4,0,0,0"
                            Background="#F59E0B" BorderBrush="#F59E0B" Foreground="#11141B"/>
                </Grid>
            </StackPanel>
        </Border>
    </StackPanel>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# Grab named controls
$PillBorder          = $window.FindName('PillBorder')
$StatusDot           = $window.FindName('StatusDot')
$PillPct             = $window.FindName('PillPct')
$PillTok             = $window.FindName('PillTok')
$PillMsgs            = $window.FindName('PillMsgs')
$ProgressFill        = $window.FindName('ProgressFill')
$ThreshTick          = $window.FindName('ThreshTick')
$AutoPillBtn         = $window.FindName('AutoPillBtn')
$CompactBtn          = $window.FindName('CompactBtn')
$ExpandBtn           = $window.FindName('ExpandBtn')
$CountdownBar        = $window.FindName('CountdownBar')
$CountdownText       = $window.FindName('CountdownText')
$CancelCountdownBtn  = $window.FindName('CancelCountdownBtn')
$DrawerBorder        = $window.FindName('DrawerBorder')
$CloseBtn            = $window.FindName('CloseBtn')
$DetailModelBadge    = $window.FindName('DetailModelBadge')
$KpiUsed             = $window.FindName('KpiUsed')
$KpiFree             = $window.FindName('KpiFree')
$KpiCache            = $window.FindName('KpiCache')
$KpiCacheSub         = $window.FindName('KpiCacheSub')
$KpiBurn             = $window.FindName('KpiBurn')
$KpiEta              = $window.FindName('KpiEta')
$KpiMsgs             = $window.FindName('KpiMsgs')
$KpiMsgsSub          = $window.FindName('KpiMsgsSub')
$KpiMsgsCard         = $window.FindName('KpiMsgsCard')
$SparkRange          = $window.FindName('SparkRange')
$SparkThreshLine     = $window.FindName('SparkThreshLine')
$SparkArea           = $window.FindName('SparkArea')
$SparkLine           = $window.FindName('SparkLine')
$DetailMeta          = $window.FindName('DetailMeta')
$DetailAutoCount     = $window.FindName('DetailAutoCount')
$AutoCheck           = $window.FindName('AutoCheck')
$OnlyAgyCheck        = $window.FindName('OnlyAgyCheck')
$DrawerCopyBtn       = $window.FindName('DrawerCopyBtn')
$DrawerCompactNowBtn = $window.FindName('DrawerCompactNowBtn')
$Chips = @('Chip50','Chip60','Chip70','Chip80','Chip90') | ForEach-Object { $window.FindName($_) }

$bc = New-Object System.Windows.Media.BrushConverter
$bGreen     = $bc.ConvertFromString('#22C55E')
$bGreenArea = $bc.ConvertFromString('#2622C55E')
$bAmber     = $bc.ConvertFromString('#F59E0B')
$bAmberArea = $bc.ConvertFromString('#26F59E0B')
$bRed       = $bc.ConvertFromString('#EF4444')
$bRedArea   = $bc.ConvertFromString('#26EF4444')
$bBorderOk   = $bc.ConvertFromString('#36FFFFFF')
$bBorderWarn = $bc.ConvertFromString('#D9F59E0B')
$bBorderRed  = $bc.ConvertFromString('#D9EF4444')
$bBtnOk     = $bc.ConvertFromString('#1EFFFFFF')
$bBtnAutoOn = $bc.ConvertFromString('#2622C55E')
$bAutoBrdOn = $bc.ConvertFromString('#7722C55E')
$bLight     = $bc.ConvertFromString('#E2E8F0')
$bDark      = $bc.ConvertFromString('#11141B')
$bEmerald   = $bc.ConvertFromString('#34D399')
$bMuted     = $bc.ConvertFromString('#94A3B8')

$bMsgsBgOk  = $bc.ConvertFromString('#1822C55E')
$bMsgsBrdOk = $bc.ConvertFromString('#4422C55E')
$bMsgsBgW   = $bc.ConvertFromString('#22F59E0B')
$bMsgsBrdW  = $bc.ConvertFromString('#55F59E0B')
$bMsgsBgR   = $bc.ConvertFromString('#24EF4444')
$bMsgsBrdR  = $bc.ConvertFromString('#66EF4444')

# Initial position: top-center right under the Windhawk notch
$screenW = [System.Windows.SystemParameters]::PrimaryScreenWidth
$window.Top = 52
$window.Left = [Math]::Max(0, ($screenW / 2) - 185)

function Sync-Controls {
    $AutoCheck.IsChecked = $script:AutoCompact
    $OnlyAgyCheck.IsChecked = $script:OnlyInAgy
    if ($script:AutoCompact) {
        $AutoPillBtn.Content = 'AUTO'
        $AutoPillBtn.Background = $bBtnAutoOn
        $AutoPillBtn.BorderBrush = $bAutoBrdOn
        $AutoPillBtn.Foreground = $bEmerald
    } else {
        $AutoPillBtn.Content = 'MANUAL'
        $AutoPillBtn.Background = $bBtnOk
        $AutoPillBtn.BorderBrush = $bBorderOk
        $AutoPillBtn.Foreground = $bMuted
    }
    foreach ($c in $Chips) {
        $v = [int]$c.Tag
        if ($v -eq $script:ThresholdPct) {
            $c.Background = $bAmber
            $c.BorderBrush = $bAmber
            $c.Foreground = $bDark
        } else {
            $c.Background = $bBtnOk
            $c.BorderBrush = $bBorderOk
            $c.Foreground = $bLight
        }
    }
    $tickX = [Math]::Max(2, [Math]::Min(52, ($script:ThresholdPct / 100.0) * 54))
    $ThreshTick.Margin = New-Object System.Windows.Thickness($tickX, 0, 0, 0)
}

function Copy-CompactText {
    try {
        [System.Windows.Clipboard]::SetText('/compact')
        $CompactBtn.Content = 'Copied!'
        $flashTimer.Stop()
        $flashTimer.Start()
    } catch {}
}

function Send-AutoCompact {
    $fg = Get-ForegroundProcessName
    if ($fg -ne 'Antigravity') {
        Copy-CompactText
        return $false
    }
    try {
        [System.Windows.Clipboard]::SetText('/compact')
        Start-Sleep -Milliseconds 80
        [System.Windows.Forms.SendKeys]::SendWait('^v')
        # Antigravity opens a slash-command popup on /compact:
        # 1st Enter selects the /compact command, 2nd Enter submits it.
        Start-Sleep -Milliseconds 220
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        Start-Sleep -Milliseconds 180
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        $script:CompactCount += 1
        $script:LastCompactAt = [datetime]::UtcNow
        $script:LastCompactedKey = $script:PendingKey
        $DetailAutoCount.Text = "Auto-compacts: $($script:CompactCount)"
        $CompactBtn.Content = 'Sent!'
        $flashTimer.Stop()
        $flashTimer.Start()
        return $true
    } catch {
        Copy-CompactText
        return $false
    }
}

$flashTimer = New-Object System.Windows.Threading.DispatcherTimer
$flashTimer.Interval = [TimeSpan]::FromMilliseconds(1600)
$flashTimer.Add_Tick({
    $flashTimer.Stop()
    $CompactBtn.Content = '/compact'
})

$countdownTimer = New-Object System.Windows.Threading.DispatcherTimer
$countdownTimer.Interval = [TimeSpan]::FromSeconds(1)
$countdownTimer.Add_Tick({
    $script:CountdownSec -= 1
    if ($script:CountdownSec -le 0) {
        $countdownTimer.Stop()
        $CountdownBar.Visibility = [System.Windows.Visibility]::Collapsed
        [void](Send-AutoCompact)
    } else {
        $CountdownText.Text = "Auto-compacting in $($script:CountdownSec)s…"
    }
})

# Drag support
$PillBorder.Add_MouseLeftButtonDown({
    if ($_.OriginalSource -isnot [System.Windows.Controls.Button] -and $_.OriginalSource.TemplatedParent -isnot [System.Windows.Controls.Button]) {
        try { $window.DragMove() } catch {}
    }
})

$CompactBtn.Add_Click({ Copy-CompactText })
$DrawerCopyBtn.Add_Click({ Copy-CompactText })
$DrawerCompactNowBtn.Add_Click({
    $countdownTimer.Stop()
    $CountdownBar.Visibility = [System.Windows.Visibility]::Collapsed
    $fg = Get-ForegroundProcessName
    if ($fg -eq 'Antigravity') {
        [void](Send-AutoCompact)
    } else {
        Copy-CompactText
    }
})

$AutoPillBtn.Add_Click({
    $script:AutoCompact = -not $script:AutoCompact
    if (-not $script:AutoCompact) {
        $countdownTimer.Stop()
        $CountdownBar.Visibility = [System.Windows.Visibility]::Collapsed
    }
    Save-Config
    Sync-Controls
})

$AutoCheck.Add_Click({
    $script:AutoCompact = [bool]$AutoCheck.IsChecked
    if (-not $script:AutoCompact) {
        $countdownTimer.Stop()
        $CountdownBar.Visibility = [System.Windows.Visibility]::Collapsed
    }
    Save-Config
    Sync-Controls
})

$OnlyAgyCheck.Add_Click({
    $script:OnlyInAgy = [bool]$OnlyAgyCheck.IsChecked
    Save-Config
})

foreach ($chip in $Chips) {
    $chip.Add_Click({
        $script:ThresholdPct = [int]$this.Tag
        $script:LastCompactedKey = ''
        Save-Config
        Sync-Controls
        Update-Context -Force
    })
}

$CancelCountdownBtn.Add_Click({
    $countdownTimer.Stop()
    $CountdownBar.Visibility = [System.Windows.Visibility]::Collapsed
    $script:LastCompactedKey = $script:PendingKey
})

$ExpandBtn.Add_Click({
    $script:Expanded = -not $script:Expanded
    $DrawerBorder.Visibility = if ($script:Expanded) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
    $ExpandBtn.Content = if ($script:Expanded) { '▴' } else { '▾' }
})

$CloseBtn.Add_Click({ $window.Close() })

function Update-Sparkline($history, $strokeBrush, $areaBrush) {
    $w = 306.0
    $h = 34.0
    $n = $history.Count
    if ($n -lt 2) {
        $SparkLine.Points.Clear()
        $SparkArea.Points.Clear()
        return
    }
    $vals = @($history | ForEach-Object { [double]$_.total })
    $curCeil = if ($script:ActiveCeiling -gt 0) { $script:ActiveCeiling } else { $Ceiling }
    $maxV = [Math]::Max(([double]$curCeil * ($script:ThresholdPct / 100.0) * 1.08), (($vals | Measure-Object -Maximum).Maximum * 1.08))
    if ($maxV -le 0) { $maxV = $curCeil }
    $pts = New-Object System.Windows.Media.PointCollection
    $areaPts = New-Object System.Windows.Media.PointCollection
    $areaPts.Add((New-Object System.Windows.Point(0, $h)))
    for ($i = 0; $i -lt $n; $i++) {
        $x = ($i / ($n - 1)) * $w
        $y = $h - [Math]::Max(2, [Math]::Min($h - 1, ($vals[$i] / $maxV) * $h))
        $p = New-Object System.Windows.Point($x, $y)
        $pts.Add($p)
        $areaPts.Add($p)
    }
    $areaPts.Add((New-Object System.Windows.Point($w, $h)))
    $SparkLine.Points = $pts
    $SparkLine.Stroke = $strokeBrush
    $SparkArea.Points = $areaPts
    $SparkArea.Fill = $areaBrush
    $ty = $h - [Math]::Max(2, [Math]::Min($h - 1, (($curCeil * ($script:ThresholdPct / 100.0)) / $maxV) * $h))
    $SparkThreshLine.Y1 = $ty
    $SparkThreshLine.Y2 = $ty
    $firstK = [Math]::Round($vals[0] / 1000, 1)
    $lastK = [Math]::Round($vals[$n - 1] / 1000, 1)
    $SparkRange.Text = "${firstK}K → ${lastK}K"
}

function Update-Context([switch]$Force) {
    if ($script:Polling -and -not $Force) { return }
    $script:Polling = $true
    try {
    # Optional visibility guard (only toggle after window is loaded so WPF never exits)
    if ($window.IsLoaded) {
        if ($script:OnlyInAgy) {
            $fg = Get-ForegroundProcessName
            $isSelf = ($fg -eq 'powershell' -or $fg -eq 'Antigravity')
            $window.Visibility = if ($isSelf) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Hidden }
        } elseif ($window.Visibility -ne [System.Windows.Visibility]::Visible) {
            $window.Visibility = [System.Windows.Visibility]::Visible
        }
    }

    $prevConvId = $script:ActiveConvId
    # Primary: exact live telemetry from Antigravity Context Monitor sidecar (exact active chat + exact ceiling)
    $sc = Get-SidecarTelemetry
    $latestFile = $null
    $latestTime = [datetime]::MinValue
    $latestId = ''
    $chatTitle = ''
    $m = $null

    if ($sc -and $sc.cascadeId) {
        $latestId = $sc.cascadeId
        $chatTitle = $sc.title
        $candidate = Join-Path $BrainDir "$latestId\.system_generated\logs\transcript.jsonl"
        $sig = "$latestId|$($sc.total)|$($sc.ceiling)|$($sc.steps)|$($script:ThresholdPct)"
        if (-not $Force -and $sig -eq $script:LastSidecarSig) { return }
        $script:LastSidecarSig = $sig
        if ([System.IO.File]::Exists($candidate)) {
            $latestFile = $candidate
            $fi = New-Object System.IO.FileInfo $candidate
            $latestTime = $fi.LastWriteTimeUtc
            $mKey = "$latestId|$($fi.Length)|$($latestTime.Ticks)"
            if ($mKey -eq $script:MetricsCacheKey -and $script:MetricsCacheVal) {
                $m = $script:MetricsCacheVal
            } else {
                $m = Get-TailMetrics $candidate
                if ($m) {
                    $script:MetricsCacheKey = $mKey
                    $script:MetricsCacheVal = $m
                }
            }
        }
        $ceil = $sc.ceiling
        $total = $sc.total
        $uInp = $sc.input
        $uCache = $sc.cache
        $uOut = $sc.output
        $steps = $sc.steps
        $modelLabel = if ($sc.modelLabel) { $sc.modelLabel } elseif ($m) { Format-ModelName $m.latest.model } else { 'Active Model' }
        $hist = if ($m) { $m.history } else { New-Object System.Collections.Generic.List[object] }
        $msgDeltas = if ($m) { $m.msgDeltas } else { $null }
        $script:ActiveConvId = $latestId
        $script:LastWrite = $latestTime
    } else {
        # Fallback: latest written transcript.jsonl
        if (-not (Test-Path $BrainDir)) { return }
        foreach ($d in [System.IO.Directory]::EnumerateDirectories($BrainDir)) {
            $log = Join-Path $d '.system_generated\logs\transcript.jsonl'
            if ([System.IO.File]::Exists($log)) {
                $wt = [System.IO.File]::GetLastWriteTimeUtc($log)
                if ($wt -gt $latestTime) {
                    $latestTime = $wt
                    $latestFile = $log
                    $latestId = Split-Path $d -Leaf
                }
            }
        }
        if (-not $latestFile) { return }
        $len = (New-Object System.IO.FileInfo $latestFile).Length
        if (-not $Force -and $latestId -eq $script:ActiveConvId -and $latestTime -eq $script:LastWrite -and $len -eq $script:LastBytes) {
            return
        }
        $m = Get-TailMetrics $latestFile
        if (-not $m) { return }
        $script:ActiveConvId = $latestId
        $script:LastWrite = $latestTime
        $script:LastBytes = $len
        $u = $m.latest
        $ceil = if ($script:ActiveCeiling -gt 0) { $script:ActiveCeiling } else { $Ceiling }
        $total = [int]$u.total
        $uInp = $u.input
        $uCache = $u.cache
        $uOut = $u.output
        $steps = $m.steps
        $modelLabel = Format-ModelName $u.model
        $hist = $m.history
        $msgDeltas = $m.msgDeltas
    }

    $script:ActiveCeiling = $ceil
    $ceilFmt = Format-Ceiling $ceil
    $prevTotal = $script:LastTotal
    $script:LastTotal = $total

    $pct = if ($ceil -gt 0) { [Math]::Round(($total / $ceil) * 100, 1) } else { 0 }
    $pctInt = [int][Math]::Round($pct)
    $kTotal = [Math]::Round($total / 1000, 1)
    $kFree = [Math]::Max(0, [Math]::Round(($ceil - $total) / 1000, 1))
    $rawSum = $uInp + $uCache
    $cachePct = if ($rawSum -gt 0) { [Math]::Round(($uCache / $rawSum) * 100, 0) } else { 0 }

    # Burn rate over last 5 turns (ignoring compaction drops)
    $deltas = @()
    for ($i = [Math]::Max(1, $hist.Count - 6); $i -lt $hist.Count; $i++) {
        $diff = [double]$hist[$i].total - [double]$hist[$i - 1].total
        if ($diff -gt 0 -and $diff -lt 60000) { $deltas += $diff }
    }
    $avgBurn = if ($deltas.Count -gt 0) { ($deltas | Measure-Object -Average).Average } else { 0 }
    $burnK = [Math]::Round($avgBurn / 1000, 1)
    $targetTok = $ceil * ($script:ThresholdPct / 100.0)
    $leftToTarget = [Math]::Max(0, $targetTok - $total)
    $etaStr = if ($avgBurn -gt 100 -and $leftToTarget -gt 0) { "~$([int][Math]::Ceiling($leftToTarget / $avgBurn)) turns left" } elseif ($leftToTarget -le 0) { "at limit" } else { "steady" }

    # Estimate messages left from active chat's real USER_INPUT deltas, with global recent-chat fallback
    Refresh-GlobalAvgMsgTok
    $localAvgMsg = if ($msgDeltas -and $msgDeltas.Count -gt 0) { ($msgDeltas | Measure-Object -Average).Average } else { 0 }
    if ($msgDeltas -and $msgDeltas.Count -ge 2) {
        $avgMsgTok = $localAvgMsg
        $msgSrc = "this chat ($($msgDeltas.Count) msgs)"
    } elseif ($localAvgMsg -gt 0 -and $script:GlobalAvgMsgTok -gt 0) {
        $avgMsgTok = ($localAvgMsg + $script:GlobalAvgMsgTok) / 2.0
        $msgSrc = "blended w/ history"
    } elseif ($script:GlobalAvgMsgTok -gt 0) {
        $avgMsgTok = $script:GlobalAvgMsgTok
        $msgSrc = "recent chats avg"
    } elseif ($avgBurn -gt 200) {
        $avgMsgTok = $avgBurn * 2.0
        $msgSrc = "est. from burn"
    } else {
        $avgMsgTok = 0
        $msgSrc = "collecting data"
    }
    $leftToCeil = [Math]::Max(0, $ceil - $total)
    if ($avgMsgTok -gt 200) {
        $msgsLeft = [int][Math]::Floor($leftToTarget / $avgMsgTok)
        $msgsLeftCeil = [int][Math]::Floor($leftToCeil / $avgMsgTok)
        $avgMsgK = [Math]::Round($avgMsgTok / 1000, 1)
        $pillMsgStr = if ($leftToTarget -le 0) { "0m" } else { "~${msgsLeft}m" }
        $kpiMsgStr = if ($leftToTarget -le 0) { "0" } else { "~$msgsLeft" }
        $kpiMsgSubStr = "avg ${avgMsgK}K/msg"
        $msgTip = "Avg ${avgMsgK}K tokens/msg ($msgSrc)`n~$msgsLeft msgs to $($script:ThresholdPct)% · ~$msgsLeftCeil msgs to $ceilFmt"
    } else {
        $pillMsgStr = "~--m"
        $kpiMsgStr = "~--"
        $kpiMsgSubStr = "scanning…"
        $msgTip = "Scanning recent transcripts for average tokens/message…"
    }

    # Pill updates
    $PillPct.Text = "$pctInt%"
    $PillTok.Text = "${kTotal}K/$ceilFmt"
    $PillMsgs.Text = $pillMsgStr
    $PillMsgs.ToolTip = $msgTip
    $fillW = [Math]::Max(3, [Math]::Min(54, ($pct / 100.0) * 54))
    $ProgressFill.Width = $fillW

    # Drawer KPIs
    $DetailModelBadge.Text = $modelLabel
    $KpiUsed.Text = "${kTotal}K"
    $KpiFree.Text = "${kFree}K free"
    $KpiCache.Text = "${cachePct}%"
    $KpiCacheSub.Text = "in $([Math]::Round($uInp/1000,1))K · out $uOut"
    $KpiBurn.Text = "+${burnK}K"
    $KpiEta.Text = $etaStr
    $KpiMsgs.Text = $kpiMsgStr
    $KpiMsgsSub.Text = $kpiMsgSubStr
    $KpiMsgsCard.ToolTip = $msgTip
    $metaName = if ($chatTitle) { if ($chatTitle.Length -gt 22) { $chatTitle.Substring(0,22) + '…' } else { $chatTitle } } else { "Chat $($latestId.Substring(0,8))…" }
    $DetailMeta.Text = "$metaName · step $steps"

    $isDanger = $pct -ge 85
    $isWarn = $pct -ge $script:ThresholdPct

    if ($isDanger) {
        $StatusDot.Fill = $bRed
        $ProgressFill.Background = $bRed
        $PillBorder.BorderBrush = $bBorderRed
        $PillMsgs.Foreground = $bRed
        $KpiMsgs.Foreground = $bRed
        $KpiMsgsCard.Background = $bMsgsBgR
        $KpiMsgsCard.BorderBrush = $bMsgsBrdR
        $CompactBtn.Background = $bRed
        $CompactBtn.Foreground = $bLight
        Update-Sparkline $hist $bRed $bRedArea
    } elseif ($isWarn) {
        $StatusDot.Fill = $bAmber
        $ProgressFill.Background = $bAmber
        $PillBorder.BorderBrush = $bBorderWarn
        $PillMsgs.Foreground = $bAmber
        $KpiMsgs.Foreground = $bAmber
        $KpiMsgsCard.Background = $bMsgsBgW
        $KpiMsgsCard.BorderBrush = $bMsgsBrdW
        $CompactBtn.Background = $bAmber
        $CompactBtn.Foreground = $bDark
        Update-Sparkline $hist $bAmber $bAmberArea
    } else {
        $StatusDot.Fill = $bGreen
        $ProgressFill.Background = $bGreen
        $PillBorder.BorderBrush = $bBorderOk
        $PillMsgs.Foreground = $bEmerald
        $KpiMsgs.Foreground = $bEmerald
        $KpiMsgsCard.Background = $bMsgsBgOk
        $KpiMsgsCard.BorderBrush = $bMsgsBrdOk
        $CompactBtn.Background = $bBtnOk
        $CompactBtn.Foreground = $bLight
        Update-Sparkline $hist $bGreen $bGreenArea
    }

    # Auto-compact trigger check (focus-safe, cooldown 90s, once per threshold crossing)
    $key = "${latestId}:$($script:ThresholdPct)"
    if ($pct -lt ($script:ThresholdPct - 8)) {
        if ($script:LastCompactedKey -eq $key) { $script:LastCompactedKey = '' }
    }
    $cooldownOk = (([datetime]::UtcNow - $script:LastCompactAt).TotalSeconds -ge 90)
    $sameConv = ($latestId -eq $prevConvId)
    $justIncreased = ($sameConv -and ($total -gt $prevTotal -or $Force))
    if ($script:AutoCompact -and $isWarn -and $cooldownOk -and $script:LastCompactedKey -ne $key -and -not $countdownTimer.IsEnabled -and $justIncreased) {
        $fg = Get-ForegroundProcessName
        if ($fg -eq 'Antigravity') {
            $script:PendingKey = $key
            $script:CountdownSec = 1
            $CountdownText.Text = "Auto-compacting in 1s…"
            $CountdownBar.Visibility = [System.Windows.Visibility]::Visible
            $countdownTimer.Start()
        }
    }
    } finally {
        $script:Polling = $false
    }
}

Sync-Controls
Update-Context -Force

$pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$pollTimer.Interval = [TimeSpan]::FromMilliseconds(450)
$pollTimer.Add_Tick({ Update-Context })
$pollTimer.Start()

$window.Add_Closed({
    $pollTimer.Stop()
    $countdownTimer.Stop()
    if ($script:SingleMutex) {
        try { $script:SingleMutex.ReleaseMutex() } catch {}
        $script:SingleMutex.Dispose()
    }
    [System.Windows.Threading.Dispatcher]::ExitAllFrames()
})

$window.Show()
[System.Windows.Threading.Dispatcher]::Run()
