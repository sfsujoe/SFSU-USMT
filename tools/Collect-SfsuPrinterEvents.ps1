# Windows PowerShell 5.1. Standalone collector for the December 11 printer test.
# Reads existing local event logs and writes diagnostic copies to the desktop.
[CmdletBinding()]
param([switch]$Pause)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$collectorExitCode = 0
$pauseHere = [bool]$Pause

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = New-Object Security.Principal.WindowsPrincipal($identity)
        $isAdministrator = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } finally { $identity.Dispose() }

    if (-not $isAdministrator) {
        Write-Host 'Requesting administrator access to read the local event logs...'
        $arguments = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
        if ($Pause) { $arguments += ' -Pause' }
        $hostPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $child = Start-Process -FilePath $hostPath -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        $pauseHere = $false
        exit $child.ExitCode
    }

    # December 11, 2026, 1:50-1:54 PM Pacific (PST = UTC minus eight hours).
    # Use explicit UTC timestamps regardless of the destination's time zone.
    $startUtc = [DateTimeOffset]::Parse('2026-12-11T21:50:00Z').UtcDateTime
    $endUtc = [DateTimeOffset]::Parse('2026-12-11T21:54:00Z').UtcDateTime
    $query = "*[System[TimeCreated[@SystemTime>='2026-12-11T21:50:00.000Z' and @SystemTime<='2026-12-11T21:54:00.000Z']]]"
    $desktop = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($desktop)) { throw 'The current administrator account has no desktop folder.' }
    $folder = Join-Path $desktop ('PrinterEvents-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0,8))
    [void][IO.Directory]::CreateDirectory($folder)
    $wevtutil = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $results = New-Object 'Collections.Generic.List[object]'
    $logs = @('Application', 'System', 'Microsoft-Windows-PrintService/Admin')

    Write-Host 'Collecting December 11, 2026, 1:50-1:54 PM Pacific.'
    Write-Host ('Computer: ' + $env:COMPUTERNAME)
    Write-Host ('Output folder: ' + $folder)
    Write-Host ''

    foreach ($log in $logs) {
        $name = $log.Replace('/', '-')
        $file = Join-Path $folder ($name + '.evtx')
        $result = [ordered]@{Log=$log;Status='Failed';EventCount=0;FirstEventUtc='';LastEventUtc='';Error=''}
        try {
            $nativeOutput = @(& $wevtutil epl $log $file "/q:$query" 2>&1)
            if ($LASTEXITCODE -ne 0) { throw ('Event export failed: ' + ($nativeOutput -join [Environment]::NewLine)) }
            # Reopen the actual exported file, checking every event's timestamp.
            # Do not use file size as proof that the filter worked.
            $events = @()
            try { $events = @(Get-WinEvent -Path $file -Oldest -ErrorAction Stop) }
            catch { if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
            foreach ($event in $events) {
                if ($null -eq $event.TimeCreated) { throw 'An exported event has no timestamp; the time filter could not be verified.' }
                $time = $event.TimeCreated.ToUniversalTime()
                if ($time -lt $startUtc -or $time -gt $endUtc) { throw 'An exported event is outside the requested time window.' }
            }
            $result.EventCount = $events.Count
            if ($events.Count) {
                $times = @($events | ForEach-Object { $_.TimeCreated.ToUniversalTime() } | Sort-Object)
                $result.FirstEventUtc = $times[0].ToString('o')
                $result.LastEventUtc = $times[-1].ToString('o')
                $events | Format-List TimeCreated,ProviderName,Id,LevelDisplayName,Message |
                    Out-File -LiteralPath (Join-Path $folder ($name + '.txt')) -Encoding utf8 -Width 240
            }
            $result.Status = 'Verified'
            Write-Host ($log + ': ' + $events.Count + ' event(s); exported dates verified.')
        } catch {
            $result.Error = $_.Exception.Message
            $collectorExitCode = 2
            Write-Warning ($log + ': ' + $result.Error)
        }
        $results.Add([pscustomobject]$result)
    }

    $summary = [ordered]@{
        Computer=$env:COMPUTERNAME
        WindowPacific='2026-12-11 13:50:00 through 13:54:00 America/Los_Angeles'
        StartUtc=$startUtc.ToString('o');EndUtc=$endUtc.ToString('o')
        Results=$results.ToArray()
    }
    $summary | ConvertTo-Json -Depth 5 | Out-File -LiteralPath (Join-Path $folder 'CollectionSummary.json') -Encoding utf8
    $zipPath = $folder + '.zip'
    Compress-Archive -LiteralPath $folder -DestinationPath $zipPath -ErrorAction Stop
    Write-Host ''
    Write-Host ('Attach this ZIP: ' + $zipPath) -ForegroundColor Cyan
    if ($collectorExitCode -eq 2) { Write-Warning 'Some logs could not be collected or verified. The ZIP includes the details.' }
} catch {
    $collectorExitCode = 1
    Write-Host ('Collection failed: ' + $_.Exception.Message) -ForegroundColor Red
} finally {
    if ($pauseHere) { [void](Read-Host 'Press Enter to close') }
}

exit $collectorExitCode
