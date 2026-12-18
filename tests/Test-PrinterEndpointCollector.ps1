# Synthetic local endpoint diagnostics. No live printer, PnP or registry query.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repository=Split-Path $PSScriptRoot -Parent
$sourceCollector=Join-Path $repository 'tools/Collect-SfsuPrinterEndpoint.ps1'
$root=Join-Path $PSScriptRoot ('.work/endpoint-collector-'+[guid]::NewGuid().ToString('N').Substring(0,8))
[void][IO.Directory]::CreateDirectory($root)
Add-Type -TypeDefinition @'
namespace Sfsu.Tests {
 public class EndpointIppFixture {
  public System.Uri PrinterUri { get;set; }
  public static string LastName="",Mode="good";
  public static EndpointIppFixture FromPrinterName(string name) {
   LastName=name;
   if(Mode=="unsupported") throw new System.NotSupportedException("Synthetic IPP URI API unsupported");
   return new EndpointIppFixture { PrinterUri=new System.Uri("https://192.0.2.77:631/custom/printer") };
  }
 }
}
'@
$original=[IO.File]::ReadAllText($sourceCollector)
$typeName='[Windows.Devices.Printers.IppPrintDevice,Windows.Devices.Printers,ContentType=WindowsRuntime]'
if (-not $original.Contains($typeName)) { throw 'WinRT substitution boundary missing; test stopped before any OS operation.' }
$collector=Join-Path $root 'collector-under-test.ps1'
[IO.File]::WriteAllText($collector,$original.Replace($typeName,'[Sfsu.Tests.EndpointIppFixture]'))
$script:Assertions=0;$global:SfsuEndpointCollectorTest=@{PnpFailure=$false;Ambiguous=$false;Cycle=$false;PnpCalls=(New-Object 'Collections.Generic.List[string]')}

function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) };$script:Assertions++ }
function Assert-Throws([scriptblock]$Action,[string]$Message) { $failed=$false;try { &$Action | Out-Null } catch { $failed=$true };Assert-True $failed $Message }
function Get-FixtureHash([string]$Path) {
    $hash=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([IO.File]::ReadAllBytes($Path))) } finally { $hash.Dispose() }
}
# Refuse unexpected service commands before running the collector under mocks.
$tokens=$null;$parseErrors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile($sourceCollector,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count) { throw 'Collector syntax error.' }
$names=@($ast.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst]},$true) | ForEach-Object { $_.GetCommandName() })
$forbidden=@($names | Where-Object { $_ -match '^(Add-|Remove-|Restart-|Stop-|Start-|Invoke-|Set-Printer|New-Printer)' })
Assert-True ($forbidden.Count -eq 0) 'The collector contains no printer mutation, process-launch or discovery invocation command.'
function Get-Printer {
    $row=[pscustomobject]@{Name='Synthetic Xerox';DriverName='Microsoft IPP Class Driver';PortName='WSD-fixture';Type='Local'}
    if ($global:SfsuEndpointCollectorTest.Ambiguous) { $row;$row } else { $row }
}
function Get-PrinterPort { [pscustomobject]@{Name='WSD-fixture';PortMonitor='WSD Port Monitor';DeviceUUID='';DeviceURL=''} }
function Get-CimInstance {
    param($ClassName)
    if ($ClassName -ne 'Win32_Printer') { throw 'Unexpected CIM query' }
    [pscustomobject]@{Name='Synthetic Xerox';PNPDeviceID='SWD\PRINTENUM\{11111111-1111-1111-1111-111111111111}';PortName='WSD-fixture'}
}
function Test-Path {
    param($LiteralPath,$ErrorAction)
    if ($LiteralPath -like 'HKLM:*') { return $true }
    Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath
}
function Get-ItemProperty {
    param($LiteralPath,$ErrorAction)
    if ($LiteralPath -notlike 'HKLM:*') { throw 'Unexpected registry path' }
    [pscustomobject]@{FriendlyName='Synthetic hardware';LocationInformation='http://192.0.2.77/wsd/mex';DeviceURL='http://fixture-user:fixture-secret@192.0.2.77/wsd/mex?token=fixture-token#private';DeviceInstanceId='SWD\PRINTENUM\{11111111-1111-1111-1111-111111111111}';Password='Never export this synthetic secret';UserCode='Never export account data'}
}
function Get-ChildItem {
    param($LiteralPath,$ErrorAction)
    if ($LiteralPath -ne 'HKLM:\SYSTEM\CurrentControlSet\Enum\SWD\DAFWSDProvider') { throw 'Unexpected registry enumeration' }
    [pscustomobject]@{PSChildName='urn:uuid:22222222-2222-2222-2222-222222222222'}
}
function Get-PnpDevice {
    param($Class,$ErrorAction)
    [pscustomobject]@{FriendlyName='Synthetic Xerox';InstanceId='SWD\PRINTENUM\{11111111-1111-1111-1111-111111111111}'}
}
function Get-PnpDeviceProperty {
    param($InstanceId,$ErrorAction)
    $global:SfsuEndpointCollectorTest.PnpCalls.Add($InstanceId)
    if ($global:SfsuEndpointCollectorTest.PnpFailure) { throw 'Synthetic PnP read denied' }
    [pscustomobject]@{KeyName='DEVPKEY_Device_ContainerId';Type='Guid';Data='33333333-3333-3333-3333-333333333333'}
    [pscustomobject]@{KeyName='DEVPKEY_Device_LocationInfo';Type='String';Data='http://192.0.2.77/wsd/mex'}
    if ($InstanceId -like 'SWD\PRINTENUM\*') { [pscustomobject]@{KeyName='DEVPKEY_Device_Parent';Type='String';Data='SWD\IPP\33333333-3333-3333-3333-333333333333'} }
    if ($InstanceId -like 'SWD\IPP\*') {
        $parent=if ($global:SfsuEndpointCollectorTest.Cycle) { 'SWD\PRINTENUM\{11111111-1111-1111-1111-111111111111}' } else { 'ROOT\UNRELATED\0000' }
        [pscustomobject]@{KeyName='DEVPKEY_Device_Parent';Type='String';Data=$parent}
        [pscustomobject]@{KeyName='{44444444-4444-4444-4444-444444444444} 2';Type='String';Data='ipps://fixture-user:fixture-secret@192.0.2.77:631/ipp/secure?token=fixture-token'}
    }
    [pscustomobject]@{KeyName='DEVPKEY_Custom_UserSecret';Type='String';Data='Never export this synthetic secret'}
}
$output=& $collector -PrinterName '*Xerox*' -OutputDirectory $root
$files=@([IO.Directory]::GetFiles($root,'*.json'))
Assert-True ($files.Count -eq 1 -and $output -match 'diagnostic saved') 'The standalone collector creates one new diagnostic JSON in the chosen directory.'
$text=[IO.File]::ReadAllText($files[0]);$report=$text | ConvertFrom-Json
Assert-True ($report.Kind -eq 'SfsuPrinterEndpointDiagnostic' -and $report.Version -eq 2 -and $report.Queue.Name -eq 'Synthetic Xerox') 'Version-two diagnostics identify their purpose and selected queue.'
Assert-True ($report.Port.Count -eq 1 -and $report.Win32.Count -eq 1 -and $report.QueueRegistry.Count -eq 3) 'Port, Win32 association and bounded queue registry evidence are preserved.'
Assert-True ($report.QueuePnp.Count -eq 1 -and $report.WsdDevices.Count -eq 1 -and $report.WsdDevices[0].Registry.Values.LocationInformation -eq 'http://192.0.2.77/wsd/mex') 'Device/container and WSD candidate location evidence are retained without declaring a match.'
Assert-True ($global:SfsuEndpointCollectorTest.PnpCalls.Count -eq 3 -and $report.Errors.Count -eq 0) 'Only the deduplicated queue, recorded IPP parent and WSD candidate are queried; unrelated parents are not followed.'
Assert-True ($report.ParentPnp.Count -eq 1 -and $report.ParentPnp[0].Node.InstanceId -eq 'SWD\IPP\33333333-3333-3333-3333-333333333333') 'The actual queue-to-IPP parent relation is followed even when the port is named WSD.'
Assert-True ($report.IppApi.Uri -eq 'https://192.0.2.77:631/custom/printer' -and [Sfsu.Tests.EndpointIppFixture]::LastName -eq 'Synthetic Xerox') 'The IPP queue API is queried by exact installed queue name and preserves the full URI.'
Assert-True (@($report.ParentPnp[0].Node.Properties | Where-Object { $_.Data -eq 'ipps://192.0.2.77:631/ipp/secure' }).Count -eq 1) 'Protocol-specific URI properties are retained with credentials and queries removed.'
Assert-True ($text -notmatch 'Never export|UserCode|Password|DEVPKEY_Custom_UserSecret') 'Unapproved registry/PnP values and synthetic secrets are excluded.'
Assert-True ($text -notmatch 'fixture-user|fixture-secret|fixture-token|#private' -and $report.QueueRegistry[0].Values.DeviceURL -eq 'http://192.0.2.77/wsd/mex') 'URL credentials, queries and fragments are stripped while endpoint evidence remains.'
$originalPath=$files[0];$originalHash=Get-FixtureHash $originalPath
$global:SfsuEndpointCollectorTest.PnpFailure=$true
$null=& $collector -PrinterName '*Xerox*' -OutputDirectory $root
$files=@([IO.Directory]::GetFiles($root,'*.json'))
$reports=@($files | ForEach-Object { [IO.File]::ReadAllText($_) | ConvertFrom-Json })
Assert-True ($files.Count -eq 2 -and @($reports | Where-Object { $_.Errors -match 'Synthetic PnP read denied' }).Count -eq 1) 'Partial read failures remain visible while other diagnostics are saved.'
Assert-True ((Get-FixtureHash $originalPath) -eq $originalHash) 'A subsequent collection preserves the original diagnostic.'
$global:SfsuEndpointCollectorTest.PnpFailure=$false
[Sfsu.Tests.EndpointIppFixture]::Mode='unsupported'
$null=& $collector -PrinterName '*Xerox*' -OutputDirectory $root
$files=@([IO.Directory]::GetFiles($root,'*.json'))
$reports=@($files | ForEach-Object { [IO.File]::ReadAllText($_) | ConvertFrom-Json })
Assert-True (@($reports | Where-Object { $_.IppApi.Error -match 'Synthetic IPP URI API unsupported' -and $_.ParentPnp.Count -eq 1 }).Count -eq 1) 'Unavailable IPP API is recorded while parent-device diagnostics remain available.'
$global:SfsuEndpointCollectorTest.Cycle=$true;$global:SfsuEndpointCollectorTest.PnpCalls.Clear()
[Sfsu.Tests.EndpointIppFixture]::Mode='good'
$null=& $collector -PrinterName '*Xerox*' -OutputDirectory $root
Assert-True ($global:SfsuEndpointCollectorTest.PnpCalls.Count -eq 3) 'A cyclic parent relation cannot trigger repeated or unbounded device queries.'
$global:SfsuEndpointCollectorTest.Ambiguous=$true
Assert-Throws { & $collector -PrinterName '*Xerox*' -OutputDirectory $root } 'Ambiguous queue matching stops before choosing the wrong device.'
Assert-True ([IO.Directory]::GetFiles($root,'*.json').Count -eq 4) 'An ambiguous match creates no misleading report.'
Write-Output ('PASS: '+$script:Assertions+' endpoint-collector assertions; OS data is synthetic.')
Write-Output ('Validation artifacts: '+$root)


Remove-Variable -Name SfsuEndpointCollectorTest -Scope Global
