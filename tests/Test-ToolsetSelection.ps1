# Selection fixtures and read-only vendor inspection. Never starts USMT, reads
# employee profiles, contacts AD/shares or creates Windows accounts.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
trap { [Console]::Error.WriteLine($_.ScriptStackTrace); break }
$repository=Split-Path $PSScriptRoot -Parent
$root=Join-Path $PSScriptRoot ('.work/toolsets-'+[guid]::NewGuid().ToString('N').Substring(0,8))
$module=Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Engine.psm1') -Force -PassThru
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) }; $script:Assertions++ }
function Assert-Throws([scriptblock]$Action,[string]$Pattern,[string]$Message) {
    $failure=''; try { & $Action | Out-Null } catch { $failure=$_.Exception.Message }
    Assert-True ($failure -match $Pattern) ($Message+'; actual: '+$failure)
}
foreach ($family in @('Windows10','Windows11')) {
    foreach ($architecture in @('amd64','arm64')) { [void][IO.Directory]::CreateDirectory((Join-Path $root ('App/User State Migration Tool/'+$family+'/'+$architecture))) }
}
$cases=@(
    @{Build=19041;Operation='Backup';Family='Windows10'},
    @{Build=19044;Operation='Backup';Family='Windows10'},
    @{Build=19045;Operation='Backup';Family='Windows10'},
    @{Build=22000;Operation='Backup';Family='Windows11'},
    @{Build=22631;Operation='Backup';Family='Windows11'},
    @{Build=26100;Operation='Backup';Family='Windows11'},
    @{Build=22000;Operation='Restore';Family='Windows11'},
    @{Build=26100;Operation='Restore';Family='Windows11'},
    @{Build=28000;Operation='Restore';Family='Windows11'}
)
foreach ($case in $cases) {
    foreach ($architecture in @('amd64','arm64')) {
        $actual=& $module { param($root,$arch,$op,$build) Get-SfsuToolsetDirectory $root $arch $op $build } $root $architecture $case.Operation $case.Build
        $expected=Join-Path $root ('App/User State Migration Tool/'+$case.Family+'/'+$architecture)
        Assert-True ($actual -eq $expected) ($case.Operation+' on '+$case.Build+'/'+$architecture+' selects '+$case.Family+'.')
    }
}
Assert-Throws { & $module { param($root) Get-SfsuToolsetDirectory $root amd64 Restore 19045 } $root } 'restore requires Windows 11' 'Restore on Windows 10 is refused before choosing a payload.'
Assert-Throws { & $module { param($root) Get-SfsuToolsetDirectory $root amd64 Backup 9600 } $root } 'Windows 10 or later' 'Pre-Windows-10 capture remains unsupported.'
Assert-Throws { & $module { param($root) Get-SfsuToolsetDirectory $root x86 Backup 19045 } $root } 'Unsupported native architecture' 'Presence of x86 payload does not enable x86 migration.'
Assert-Throws { & $module { param($root) Get-SfsuToolsetDirectory $root amd64 Apply 26100 } $root } 'Backup or Restore' 'Unknown operations cannot accidentally select tools.'
Assert-Throws { & $module { param($root) Get-SfsuToolsetDirectory $root amd64 Backup 0 } $root } 'Windows 10 or later' 'Missing host build cannot silently select a family.'
# Delete only this exact empty fixture folder; leave another OS package and the
# obsolete flat layout present to establish that neither is a fallback.
$missing=Join-Path $root 'App/User State Migration Tool/Windows10/arm64'
[IO.Directory]::Delete($missing,$false)
[void][IO.Directory]::CreateDirectory((Join-Path $root 'App/User State Migration Tool/arm64'))
Assert-Throws { & $module { param($root) Get-SfsuToolsetDirectory $root arm64 Backup 19045 } $root } 'Windows10.*missing.*Windows10[\\/]arm64' 'Missing selected package reports its path instead of using Windows 11 or a flat package.'

# Inspect installed tools when supplied. Fresh source clones can still exercise
# every selection fixture without shipping vendor payload in Git.
foreach ($family in @('Windows10','Windows11')) {
    foreach ($architecture in @('amd64','arm64')) {
        $directory=Join-Path $repository ('App/User State Migration Tool/'+$family+'/'+$architecture)
        if (-not (Test-Path -LiteralPath $directory)) { Write-Output ('SKIP: separately supplied '+$family+'/'+$architecture+' payload is absent.'); continue }
        $build=19045; if ($family -eq 'Windows11') { $build=26100 }
        $tools=& $module { param($root,$arch,$build) Get-SfsuToolset $root $arch Backup $build } $repository $architecture $build
        Assert-True ($tools.Directory -eq $directory -and $tools.Architecture -eq $architecture) ('Real '+$family+'/'+$architecture+' toolset passes required-file, executable signature/version and PE checks without execution.')
        Assert-True ($tools.Version -match '^\d+\.\d+\.\d+\.\d+$' -and $tools.Files.Count -ge 10) 'Selected vendor build and hashes are available for journaling.'
    }
}
$win10=Join-Path $repository 'App/User State Migration Tool/Windows10/amd64/scanstate.exe'
$win11=Join-Path $repository 'App/User State Migration Tool/Windows11/amd64/loadstate.exe'
if ((Test-Path -LiteralPath $win10) -and (Test-Path -LiteralPath $win11)) {
    $mixed=Join-Path $root 'App/User State Migration Tool/Windows10/amd64'
    Copy-Item -LiteralPath $win10 -Destination (Join-Path $mixed 'scanstate.exe')
    Copy-Item -LiteralPath $win11 -Destination (Join-Path $mixed 'loadstate.exe')
    $captureVersion=& $module { param($path) Get-SfsuExecutableVersion $path } $win10
    $restoreVersion=& $module { param($path) Get-SfsuExecutableVersion $path } $win11
    if ($captureVersion -ne $restoreVersion) {
        Assert-Throws { & $module { param($root) Get-SfsuToolset $root amd64 Backup 19045 } $root } 'same ADK build' 'Mixing executables inside one toolset is still refused, independently of cross-operation build selection.'
    }
}
Write-Output ("PASS: $script:Assertions toolset-selection assertions on PowerShell "+$PSVersionTable.PSVersion)
Write-Output ('Validation artifacts: '+$root)
