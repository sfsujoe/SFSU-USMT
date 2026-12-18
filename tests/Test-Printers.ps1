# Synthetic PrintManagement services only. No real printer query, driver/port/
# queue mutation, print job, network access, employee data or migration runs.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
trap { [Console]::Error.WriteLine($_.ScriptStackTrace);break }
$repository=Split-Path $PSScriptRoot -Parent
$root=Join-Path $PSScriptRoot ('.work/printers-powershell-'+[guid]::NewGuid().ToString('N').Substring(0,8))
[void][IO.Directory]::CreateDirectory($root)
$module=Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Engine.psm1') -Force -PassThru
Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Logging.psm1')
Add-Type -TypeDefinition @'
namespace Sfsu.Tests {
 public class IppQueueUriFixture {
  public System.Uri PrinterUri { get;set; }
  public static string Mode="good",LastName="";
  public static System.Collections.Generic.Dictionary<string,string> QueueUris=new System.Collections.Generic.Dictionary<string,string>(System.StringComparer.OrdinalIgnoreCase);
  public static IppQueueUriFixture FromPrinterName(string name) {
   LastName=name;
   if(Mode=="unsupported") throw new System.NotSupportedException("Synthetic Windows IPP API unsupported");
   if(Mode=="missing") return new IppQueueUriFixture();
   string uri=Mode=="loopback" ? "http://127.0.0.1:631/ipp/print" : Mode=="credentials" ? "https://user:secret@192.0.2.44/ipp/print" : "https://192.0.2.44:631/ipp/custom-resource";
   if(Mode=="good" && QueueUris.ContainsKey(name)) uri=QueueUris[name];
   return new IppQueueUriFixture { PrinterUri=new System.Uri(uri) };
  }
 }
}
'@
& $module {
    $definition=${function:Get-SfsuIppQueueUri}.ToString()
    $typeName='[Windows.Devices.Printers.IppPrintDevice,Windows.Devices.Printers,ContentType=WindowsRuntime]'
    if (-not $definition.Contains($typeName)) { throw 'IPP API substitution boundary missing; no live query allowed.' }
    ${function:Get-SfsuIppQueueUri}=[scriptblock]::Create($definition.Replace($typeName,'[Sfsu.Tests.IppQueueUriFixture]'))
}
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) };$script:Assertions++ }
function Assert-Throws([scriptblock]$Action,[string]$Message) { $failed=$false;try { &$Action | Out-Null } catch { $failed=$true };Assert-True $failed $Message }
& $module {
    $script:PrinterRows=@(
        [pscustomobject]@{Name='Office & Lab';DriverName='Vendor PCL';PortName='Misleading_10.9.9.9';Type='Local'},
        [pscustomobject]@{Name='IPP custom';DriverName='Microsoft IPP Class Driver';PortName='https://ipp.example.test:631/custom/resource';Type='Local'},
        [pscustomobject]@{Name='WSD device';DriverName='Vendor WSD';PortName='WSD-fixture';Type='Local'},
        [pscustomobject]@{Name='USB device';DriverName='Vendor USB';PortName='USB001';Type='Local'},
        [pscustomobject]@{Name='Renamed virtual';DriverName='Microsoft Print To PDF';PortName='PORTPROMPT:';Type='Local'},
        [pscustomobject]@{Name='User connection';DriverName='Vendor PCL';PortName='\\synthetic.invalid\printer';Type='Connection'},
        [pscustomobject]@{Name='Unknown';DriverName='Unknown';PortName='CustomPort';Type='Local'},
        [pscustomobject]@{Name='LPR queue';DriverName='Vendor PCL';PortName='LPR_fixture';Type='Local'},
        [pscustomobject]@{Name='WSD no endpoint';DriverName='Vendor WSD';PortName='WSD-unknown';Type='Local'}
    )
    $script:PortRows=@(
        [pscustomobject]@{Name='Misleading_10.9.9.9';PortMonitor='TCPMON.DLL';PrinterHostAddress='192.0.2.11';PortNumber=9100;Protocol='RAW'},
        [pscustomobject]@{Name='https://ipp.example.test:631/custom/resource';PortMonitor='Internet Port'},
        [pscustomobject]@{Name='WSD-fixture';PortMonitor='WSD Port Monitor';DeviceUUID='';DeviceURL=''},
        [pscustomobject]@{Name='WSD-unknown';PortMonitor='WSD Port Monitor';DeviceUUID='';DeviceURL=''},
        [pscustomobject]@{Name='LPR_fixture';PortMonitor='Standard TCP/IP Port';LprHostAddress='lpr.example.test'}
    )
    $script:TcpRows=@([pscustomobject]@{Name='LPR_fixture';HostAddress='lpr.example.test';Protocol=2;Queue='Accounting';ByteCount=$false})
    function script:Get-Printer { $script:PrinterRows }
    function script:Get-PrinterPort { $script:PortRows }
    function script:Get-CimInstance { param($ClassName) if ($ClassName -ne 'Win32_TCPIPPrinterPort') { throw 'Unexpected CIM query' };$script:TcpRows }
    $script:WsdPortQueries=New-Object 'Collections.Generic.List[string]'
    function script:Get-SfsuWsdDeviceId {
        param($PortName)
        $script:WsdPortQueries.Add($PortName)
        if ($PortName -eq 'WSD-fixture') { 'uuid:12345678-1234-1234-1234-123456789abc' }
    }
    function script:Get-SfsuWsdLocation { param($DeviceUUID) if ($DeviceUUID -eq 'urn:uuid:12345678-1234-1234-1234-123456789abc') { 'http://192.0.2.30:3910/wsd/mex' } }
    $script:Configs=@{}
    function script:Get-PrintConfiguration {
        param($PrinterName)
        if ($script:Configs.ContainsKey($PrinterName)) { return $script:Configs[$PrinterName] }
        [pscustomobject]@{Color=$false;DuplexingMode='TwoSidedLongEdge';PaperSize='A4';Collate=$false}
    }
    function script:Get-SfsuMigrationHost { [pscustomobject]@{Architecture=$script:Architecture} }
    $script:Architecture='amd64'
    $script:CommandInvoker=${function:Invoke-SfsuPrinterCommand}
    $script:IppSupport=$true
    function script:Test-SfsuPrinterIppSupport { $script:IppSupport }
    $script:Calls=New-Object 'Collections.Generic.List[object]'
    $script:DriverRows=@()
    function script:Get-PrinterDriver { $script:DriverRows }
    function script:Invoke-SfsuPrinterCommand($Command,$Parameters,$Control) {
        Test-SfsuMigrationCancellation $Control
        $script:Calls.Add([pscustomobject]@{Command=$Command;Parameters=$Parameters.Clone()})
        if ($script:CancelCommand) { throw [OperationCanceledException]::new('Synthetic cancellation') }
        if ($script:FailCommand -eq $Command) { throw 'Synthetic service failure' }
        switch ($Command) {
            'Add-Printer' {
                if ($Parameters.ContainsKey('IppURL')) {
                    if ($script:IppMode -eq 'unavailable') { throw 'Synthetic IPP unsupported/offline' }
                    if ($script:IppMode -eq 'noqueue') { return }
                    $url=$Parameters.IppURL
                    if (-not (Get-SfsuPrinterUri $url)) { $url='http://'+$url+'/ipp/print' }
                    if ($script:IppMode -eq 'wronghost') { $url='http://192.0.2.99/ipp/print' }
                    $port='WSD-created-'+$Parameters.Name
                    [Sfsu.Tests.IppQueueUriFixture]::QueueUris[$Parameters.Name]=$url
                    $script:PortRows+=@([pscustomobject]@{Name=$port;PortMonitor='WSD Port Monitor';Description='IPP Port'})
                    $script:PrinterRows+=@([pscustomobject]@{Name=$Parameters.Name;DriverName='Microsoft IPP Class Driver';PortName=$port;Type='Local'})
                    if ($script:IppMode -eq 'partial') { throw 'Synthetic IPP partial failure' }
                } else { $script:PrinterRows+=@([pscustomobject]@{Name=$Parameters.Name;DriverName=$Parameters.DriverName;PortName=$Parameters.PortName;Type='Local'}) }
            }
            'Add-PrinterDriver' {
                if (-not $script:DriverAvailable) { throw 'Synthetic destination driver not in store' }
                $script:DriverRows+=@([pscustomobject]@{Name=$Parameters.Name;PrinterEnvironment=$Parameters.PrinterEnvironment})
            }
            'Add-PrinterPort' {
                $row=[pscustomobject]@{Name=$Parameters.Name;PortMonitor='Standard TCP/IP Port';PrinterHostAddress='';PortNumber='';Protocol='';LprQueueName='';LprByteCounting=''}
                if ($Parameters.ContainsKey('PrinterHostAddress')) { $row.PrinterHostAddress=$Parameters.PrinterHostAddress;$row.PortNumber=[string]$Parameters.PortNumber;$row.Protocol='1' }
                else { $row.PrinterHostAddress=$Parameters.LprHostAddress;$row.Protocol='2';$row.LprQueueName=$Parameters.LprQueueName;$row.LprByteCounting=[string]$Parameters.LprByteCounting }
                if ($script:WrongPort) { $row.PrinterHostAddress='192.0.2.98' }
                $script:PortRows+=@($row)
            }
            'Set-PrintConfiguration' {
                if ($script:WrongDefaults) { $script:Configs[$Parameters.PrinterName]=[pscustomobject]@{Color=$true;DuplexingMode='OneSided';PaperSize='Letter';Collate=$true};return }
                $script:Configs[$Parameters.PrinterName]=[pscustomobject]@{Color=$Parameters.Color;DuplexingMode=$Parameters.DuplexingMode;PaperSize=$Parameters.PaperSize;Collate=$Parameters.Collate}
            }
            default { throw 'Unexpected command' }
        }
    }
    $script:IppMode='success';$script:DriverAvailable=$true;$script:CancelCommand=$false;$script:FailCommand='';$script:WrongPort=$false;$script:WrongDefaults=$false
}
$review=& $module { Get-SfsuPrinterReview }
Assert-True (-not $review.Error -and $review.Printers.Count -eq 9) 'Inventory includes supported connections and explicit exclusions.'
$raw=($review.Printers | Where-Object Name -eq 'Office & Lab')
$ipp=($review.Printers | Where-Object Name -eq 'IPP custom')
$lpr=($review.Printers | Where-Object Name -eq 'LPR queue')
$wsd=($review.Printers | Where-Object Name -eq 'WSD device')
Assert-True ($raw.Address -eq '192.0.2.11' -and $raw.ConnectionType -eq 'TCPIP') 'The actual endpoint is captured independently of a misleading queue/port label.'
Assert-True ($raw.Protocol -eq '1' -and $raw.Monitor -eq 'TCPMON.DLL') 'The observed RAW enum label is normalized before TCP/IP classification.'
Assert-True ($ipp.IppURL -ceq 'https://ipp.example.test:631/custom/resource' -and $ipp.Address -eq 'ipp.example.test') 'IPP scheme, port and resource path are retained.'
Assert-True ($wsd.Address -eq '192.0.2.30' -and $wsd.ConnectionType -eq 'WSD' -and -not $wsd.IppURL) 'A device-identity WSD URL supplies its host without being mistaken for an IPP resource.'
Assert-True ($wsd.DeviceUUID -eq 'urn:uuid:12345678-1234-1234-1234-123456789abc' -and (& $module { $script:WsdPortQueries.Contains('WSD-fixture') })) 'Missing WSD properties use the actual port device identity instead of the port-name suffix.'
Assert-True (($review.Printers | Where-Object Name -eq 'WSD no endpoint').EndpointError -match 'device identity') 'Missing WSD identity remains explicit diagnostic evidence.'
foreach ($value in @('urn:uuid:12345678-1234-1234-1234-123456789abc','uuid:12345678-1234-1234-1234-123456789abc','{12345678-1234-1234-1234-123456789abc}')) {
    Assert-True ((& $module { param($v) ConvertTo-SfsuWsdDeviceUUID $v } $value) -eq 'urn:uuid:12345678-1234-1234-1234-123456789abc') 'Valid Windows WSD identity spellings normalize to one exact registry identity.'
}
Assert-True (-not (& $module { ConvertTo-SfsuWsdDeviceUUID '../../unrelated' })) 'Unrecognized identities cannot form registry paths.'
& $module {
    $script:OriginalPorts=$script:PortRows;$script:OriginalTcp=$script:TcpRows
    $script:PortRows=@([pscustomobject]@{Name='LocalizedFixture';PortMonitor='Localized monitor';Protocol=0})
    $script:TcpRows=@([pscustomobject]@{Name='LocalizedFixture';HostAddress='192.0.2.55';Protocol=2;Queue='ExactQueue';ByteCount=$false})
}
try {
    $ports=@(& $module { Get-SfsuPrinterPorts })
    Assert-True ($ports.Count -eq 1 -and $ports[0].Address -eq '192.0.2.55' -and $ports[0].Protocol -eq '2' -and $ports[0].LprQueue -ceq 'ExactQueue') 'Win32 protocol/endpoint fallback does not depend on an English monitor label or a blank protocol.'
} finally { & $module { $script:PortRows=$script:OriginalPorts;$script:TcpRows=$script:OriginalTcp } }
& $module {
    $script:OriginalPrinterRows=$script:PrinterRows;$script:OriginalModernPorts=$script:PortRows
    $script:PrinterRows=@([pscustomobject]@{Name='Modern IPP fixture';DriverName='Microsoft IPP Class Driver';PortName='WSD-modern-fixture';Type='Local'})
    $script:PortRows=@([pscustomobject]@{Name='WSD-modern-fixture';PortMonitor='WSD Port Monitor';Description='IPP Port'})
}
try {
    $modern=@(& $module { Get-SfsuPrinterInventory })[0]
    Assert-True ($modern.ConnectionType -eq 'IPP' -and $modern.Address -eq '192.0.2.44' -and $modern.IppURL -ceq 'https://192.0.2.44:631/ipp/custom-resource' -and -not $modern.EndpointError) 'A modern IPP queue with WSD-shaped port gets its full network URI by exact queue name.'
    Assert-True ([Sfsu.Tests.IppQueueUriFixture]::LastName -eq 'Modern IPP fixture' -and -not (& $module { $script:WsdPortQueries.Contains('WSD-modern-fixture') })) 'IPP-described ports avoid unsupported WSD monitor queries and use the queue association API.'
    foreach ($mode in @('unsupported','missing','loopback','credentials')) {
        [Sfsu.Tests.IppQueueUriFixture]::Mode=$mode
        $modern=@(& $module { Get-SfsuPrinterInventory })[0]
        Assert-True (-not $modern.Address -and -not $modern.IppURL -and $modern.EndpointError -match 'IPP queue URI unavailable') ('Unsupported, missing or unsafe API results remain unresolved: '+$mode)
    }
    [Sfsu.Tests.IppQueueUriFixture]::Mode='good'
    & $module { $script:PortRows[0] | Add-Member NoteProperty PrinterHostAddress '192.0.2.45' }
    $modern=@(& $module { Get-SfsuPrinterInventory })[0]
    Assert-True (-not $modern.Address -and $modern.EndpointError -match 'disagree') 'Conflicting queue/port endpoint evidence cannot produce an automatic destination configuration.'
    foreach ($uri in @('http://[::1]/ipp/print','http://0.0.0.0/ipp/print','http://[::]/ipp/print')) {
        Assert-Throws { & $module { param($uri) Assert-SfsuNetworkIppUri $uri } $uri } 'Source-local/unspecified IPP endpoints cannot be used as destination network printers.'
    }
    [Sfsu.Tests.IppQueueUriFixture]::LastName='Not queried'
    & $module {
        $script:PrinterRows=@([pscustomobject]@{Name='Excluded connection';DriverName='Microsoft IPP Class Driver';PortName='WSD-modern-fixture';Type='Connection'},[pscustomobject]@{Name='Excluded file queue';DriverName='Microsoft IPP Class Driver';PortName='FILE:';Type='Local'})
    }
    $excluded=@(& $module { Get-SfsuPrinterInventory })
    Assert-True ([Sfsu.Tests.IppQueueUriFixture]::LastName -eq 'Not queried' -and @($excluded | Where-Object Kind -in @('Software','Connection')).Count -eq 2) 'Excluded software queues and user connections never enter the new IPP URI reader.'
} finally {
    [Sfsu.Tests.IppQueueUriFixture]::Mode='good'
    & $module { $script:PrinterRows=$script:OriginalPrinterRows;$script:PortRows=$script:OriginalModernPorts }
}
Assert-True ($lpr.Protocol -eq '2' -and $lpr.LprQueue -ceq 'Accounting' -and $lpr.LprByteCounting -eq 'False') 'Win32 fills LPR protocol, queue and false byte-counting data.'
Assert-True (-not ($review.Printers | Where-Object Kind -eq 'Software').Selected -and -not ($review.Printers | Where-Object Kind -eq 'Connection').Selected) 'Software and per-user connection exclusions are retained.'
Assert-True (-not ($review.Printers | Where-Object Name -eq 'Unknown').Selected -and ($review.Printers | Where-Object Name -eq 'USB device').Selected) 'Unknown ports start unchecked; hardware remains selectable.'
$run=New-SfsuLogRun -PackageRoot $root -Operation Backup -Steps @(@{Id='printers';Title='Printers'})
Start-SfsuLogStep $run printers
function New-Backup([string]$Name) {
    $folder=Join-Path $root ('Backups/'+$Name);[void][IO.Directory]::CreateDirectory($folder)
    [pscustomobject]@{Path=$folder;Manifest=@{HasMigrationData=$true}}
}
function Capture([object[]]$Backups,[object[]]$Selection) {
    foreach ($printer in $review.Printers) { $printer.Selected=$printer.Name -in $Selection };$review.Reviewed=$true
    & $module { param($review,$backups,$run) Save-SfsuPrinterCapture @([pscustomobject]@{PrinterReview=$review}) $backups $run $null } $review $Backups $run
}
function New-Plan($Backup,[string[]]$Names) {
    [pscustomobject]@{Path=$Backup.Path;Manifest=([IO.File]::ReadAllText((Join-Path $Backup.Path 'backup.json')) | ConvertFrom-Json);PrinterSelection=$Names}
}
function Reset-Destination {
    & $module {
        $script:PrinterRows=@();$script:PortRows=@();$script:TcpRows=@();$script:Configs=@{};$script:Calls.Clear()
        $script:DriverRows=@([pscustomobject]@{Name='Vendor PCL';PrinterEnvironment='Windows x64'})
        [Sfsu.Tests.IppQueueUriFixture]::QueueUris.Clear()
        $script:IppMode='success';$script:DriverAvailable=$true;$script:CancelCommand=$false;$script:FailCommand='';$script:WrongPort=$false;$script:WrongDefaults=$false;$script:Architecture='amd64';$script:IppSupport=$true
    }
}
function Restore([object[]]$Plans) { & $module { param($plans,$run) Restore-SfsuPrinters $plans $run $null } $Plans $run }
function Calls([string]$Command) { ,@(& $module { param($command) $script:Calls | Where-Object Command -eq $command } $Command) }
function Results { @(& $module { $script:SfsuPrinterResults }) }
$backups=@((New-Backup One),(New-Backup Two))
Assert-True ((Capture $backups @($raw.Name,$ipp.Name,$wsd.Name,$lpr.Name,'USB device','WSD no endpoint')) -and $backups[0].Manifest.Printers.Status -eq 'CapturedWithWarnings') 'Missing selected network endpoints are reported during capture while all inventory evidence is preserved.'
$plans=@(foreach ($backup in $backups) { New-Plan $backup @($raw.Name) })
$saved=@(& $module { param($plan) Get-SfsuSavedPrinters $plan } $plans[0])
Assert-True ($saved.Count -eq 6 -and $plans[0].Manifest.Printers.Version -eq 2 -and -not $plans[0].Manifest.Printers.PSObject.Properties['Printers']) 'Version two uses a checked, self-contained connections.json inventory.'
Assert-True ((Get-FileHash (Join-Path $backups[0].Path 'Printers/connections.json')).Hash -ceq (Get-FileHash (Join-Path $backups[1].Path 'Printers/connections.json')).Hash) 'Multiple employee backups receive identical connection inventories.'
Assert-True ((Calls 'Add-Printer').Count -eq 0 -and @(Get-ChildItem $root -Recurse -Filter '*.printerExport').Count -eq 0) 'Capture makes no printer changes and produces no PrintBRM archives.'
# Review drift produces partial evidence while retaining other selected devices.
$raw.Address='192.0.2.19'
$partial=New-Backup Partial
Assert-True ((Capture @($partial) @($raw.Name,$ipp.Name)) -and $partial.Manifest.Printers.Status -eq 'CapturedWithWarnings') 'Changed source details do not invalidate other selected printer captures or USMT data.'
$partialPlan=New-Plan $partial @($ipp.Name)
Assert-True (@(& $module { param($p) Get-SfsuSavedPrinters $p } $partialPlan).Count -eq 1 -and $partial.Manifest.HasMigrationData) 'Only unchanged selected records are saved, preserving employee-data evidence.'
$raw.Address='192.0.2.11'
$empty=New-Backup Empty
Assert-True (-not (Capture @($empty) @()) -and $empty.Manifest.Printers.Status -eq 'NotSelected' -and -not (Test-Path (Join-Path $empty.Path 'Printers'))) 'Clear-all captures no printer package and no warning.'
& $module {
    $script:PrinterWriter=${function:Write-SfsuAtomicText}
    function script:Write-SfsuAtomicText($Path,$Text) {
        if ($Path -like '*Denied*connections.json') { throw [UnauthorizedAccessException]::new('Synthetic share denial') }
        & $script:PrinterWriter $Path $Text
        if ($Path -like '*Corrupt*connections.json') { [IO.File]::AppendAllText($Path,' ') }
    }
}
try {
    foreach ($case in @('Denied','Corrupt')) {
        $badBackup=New-Backup $case
        # Only the first path is denied/corrupted by the fixture.
        $goodBackup=New-Backup ('Good-'+[guid]::NewGuid().ToString('N'))
        Assert-True ((Capture @($badBackup,$goodBackup) @($raw.Name)) -and $badBackup.Manifest.Printers.Status -eq 'Failed' -and $goodBackup.Manifest.Printers.Status -eq 'Captured' -and $badBackup.Manifest.HasMigrationData) 'Save denial/corruption affects that printer inventory while preserving USMT data and other backup copies.'
    }
} finally { & $module { ${function:Write-SfsuAtomicText}=$script:PrinterWriter } }
Reset-Destination
Assert-True (-not (Restore $plans) -and (Calls 'Add-Printer').Count -eq 1 -and (Calls 'Add-Printer')[0].Parameters.IppURL -eq '192.0.2.11') 'Windows IPP directed discovery is preferred and duplicate selected records restore once.'
Assert-True (@(Results | Where-Object Status -eq Configured).Count -eq 1 -and (Calls 'Add-PrinterDriver').Count -eq 0 -and (Calls 'Add-PrinterPort').Count -eq 0) 'IPP uses the destination class driver without importing source drivers or creating RAW ports.'
Assert-True ((Calls 'Set-PrintConfiguration')[0].Parameters.Color -is [bool] -and -not (Calls 'Set-PrintConfiguration')[0].Parameters.Color -and -not (Calls 'Set-PrintConfiguration')[0].Parameters.Collate) 'False defaults remain false Boolean parameters.'
& $module { $script:Calls.Clear() }
Assert-True (-not (Restore $plans) -and (Calls 'Add-Printer').Count -eq 0 -and @(Results | Where-Object Status -eq Reused).Count -eq 1) 'An equivalent destination IPP queue is reused without changes.'
& $module { $script:PrinterRows[0].DriverName='Different driver' }
Assert-True ((Restore $plans) -and (Calls 'Add-Printer').Count -eq 0 -and @(Results | Where-Object Status -eq Conflict).Count -eq 1) 'Conflicting queues are preserved.'
Reset-Destination
& $module { $script:IppMode='unavailable' }
Assert-True (-not (Restore $plans) -and (Calls 'Add-Printer').Count -eq 2 -and (Calls 'Add-PrinterPort').Count -eq 1) 'A TCP/IP source falls back after IPP discovery fails with no resulting queue.'
Assert-True ((Calls 'Add-Printer')[1].Parameters.DriverName -eq 'Vendor PCL' -and (Calls 'Add-PrinterDriver').Count -eq 0) 'A matching already installed native driver is reused without replacement or downgrade.'
& $module { $script:Calls.Clear() }
Assert-True (-not (Restore $plans) -and (Calls 'Add-Printer').Count -eq 0) 'An equivalent TCP/IP destination queue is reused on repeat.'
Reset-Destination
& $module { $script:IppMode='unavailable';$script:DriverRows=@() }
Assert-True (-not (Restore $plans) -and (Calls 'Add-PrinterDriver').Count -eq 1 -and (Calls 'Add-PrinterDriver')[0].Parameters.PrinterEnvironment -eq 'Windows x64') 'The exact model may be registered from the destination driver store.'
Reset-Destination
& $module { $script:IppMode='unavailable';$script:DriverRows=@();$script:DriverAvailable=$false }
Assert-True ((Restore $plans) -and (Calls 'Add-PrinterPort').Count -eq 0 -and @(Results | Where-Object Status -eq ManualSetup).Count -eq 1) 'Missing destination driver requires manual setup before port or queue creation.'
Reset-Destination
& $module { $script:IppMode='unavailable';$script:Architecture='arm64';$script:DriverAvailable=$false }
Assert-True ((Restore $plans) -and (Calls 'Add-PrinterPort').Count -eq 0 -and (Calls 'Add-PrinterDriver')[0].Parameters.PrinterEnvironment -eq 'Windows ARM64') 'An x64 driver cannot be reused as an ARM64 destination driver.'
Reset-Destination
& $module { $script:IppSupport=$false }
Assert-True (-not (Restore $plans) -and (Calls 'Add-Printer').Count -eq 1 -and -not (Calls 'Add-Printer')[0].Parameters.ContainsKey('IppURL')) 'Older cmdlet capability falls back directly to supported TCP/IP.'
foreach ($mode in @('wronghost','partial')) {
    Reset-Destination;& $module { param($mode) $script:IppMode=$mode } $mode
    Assert-True ((Restore $plans) -and (Calls 'Add-Printer').Count -eq 1 -and (Calls 'Add-PrinterPort').Count -eq 0) 'Unverifiable/partial IPP queues are preserved without a second fallback mutation.'
}
Reset-Destination
& $module { $script:IppMode='unavailable';$script:PortRows=@([pscustomobject]@{Name='Misleading_10.9.9.9';PortMonitor='Standard TCP/IP Port';PrinterHostAddress='192.0.2.99';Protocol=1;PortNumber=9100}) }
Assert-True ((Restore $plans) -and (Calls 'Add-PrinterPort').Count -eq 0 -and (Calls 'Add-Printer').Count -eq 1) 'Conflicting unused ports are preserved before creating a TCP/IP queue.'
Reset-Destination
& $module { $script:IppMode='unavailable';$script:WrongPort=$true }
Assert-True ((Restore $plans) -and (Calls 'Add-Printer').Count -eq 1) 'The actual created TCP/IP endpoint is verified before attaching a queue.'
Reset-Destination
& $module { $script:WrongDefaults=$true }
Assert-True ((Restore $plans) -and @(Results | Where-Object Status -eq Configured).Count -eq 0) 'Wrong paper/duplex/color defaults cannot be reported configured.'
Reset-Destination
& $module { $script:FailCommand='Set-PrintConfiguration' }
Assert-True ((Restore $plans) -and @(Results | Where-Object Status -eq Configured).Count -eq 0) 'Defaults service failures remain real printer problems.'
Reset-Destination
$special=New-Plan $backups[0] @($ipp.Name)
Assert-True (-not (Restore @($special)) -and (Calls 'Add-Printer')[0].Parameters.IppURL -ceq $ipp.IppURL) 'Custom IPP URLs are used intact, without guessed paths or RAW fallback.'
Reset-Destination
$special.PrinterSelection=@($wsd.Name)
Assert-True (-not (Restore @($special)) -and (Calls 'Add-Printer')[0].Parameters.IppURL -eq '192.0.2.30') 'WSD source devices with known endpoints may move to Windows IPP by host discovery.'
Reset-Destination
$special.PrinterSelection=@($lpr.Name);& $module { $script:IppMode='unavailable' }
Assert-True (-not (Restore @($special)) -and (Calls 'Add-PrinterPort')[0].Parameters.LprQueueName -ceq 'Accounting' -and -not (Calls 'Add-PrinterPort')[0].Parameters.LprByteCounting) 'LPR fallback retains the actual case-sensitive queue and byte-counting setting.'
Reset-Destination
$special.PrinterSelection=@('USB device','WSD no endpoint')
Assert-True ((Restore @($special)) -and (Calls 'Add-Printer').Count -eq 0 -and @(Results | Where-Object Status -eq ManualSetup).Count -eq 2) 'USB and unresolved network endpoints require manual setup rather than guessed addresses.'
Assert-True (@(Results | Where-Object { $_.Status -eq 'ManualSetup' -and $_.Details -match 'Saved Address=""; ConnectionType=' }).Count -eq 2) 'Endpoint failures retain the actual saved classification and missing-host evidence in the report.'

# Earlier version-two Windows enum labels are interpreted after hash verification.
# The captured bytes and hashes stay unchanged; no source address is inferred.
$enumBackup=New-Backup EnumLabels
$enumFolder=Join-Path $enumBackup.Path 'Printers';[void][IO.Directory]::CreateDirectory($enumFolder)
$enumFile=Join-Path $enumFolder 'connections.json'
$enumPackage=[IO.File]::ReadAllText((Join-Path $backups[0].Path 'Printers/connections.json')) | ConvertFrom-Json
foreach ($printer in @($enumPackage.Printers | Where-Object Name -in @($raw.Name,$lpr.Name))) {
    $printer.Protocol=if ($printer.Name -eq $raw.Name) { 'RAW' } else { 'LPR' }
    $printer.ConnectionType='Unknown';$printer.Monitor='TCPMON.DLL';$printer.Kind='Review'
}
[IO.File]::WriteAllText($enumFile,(ConvertTo-Json $enumPackage -Depth 6))
$enumHash=(Get-FileHash $enumFile).Hash
$enumBackup.Manifest.Printers=@{Version=2;Status='Captured';Sha256=$enumHash}
& $module { param($b) Save-SfsuEngineManifest $b.Path $b.Manifest } $enumBackup
$enumPlan=New-Plan $enumBackup @($raw.Name,$lpr.Name)
$enumSaved=@(& $module { param($p) Get-SfsuSavedPrinters $p } $enumPlan)
Assert-True (@($enumSaved | Where-Object { $_.Name -in @($raw.Name,$lpr.Name) -and $_.ConnectionType -eq 'TCPIP' -and $_.Protocol -in @('1','2') }).Count -eq 2) 'The observed saved RAW/LPR and Unknown/TCPMON.DLL records become validated TCP/IP records in memory.'
Assert-True ((Get-FileHash $enumFile).Hash -ceq $enumHash -and ([IO.File]::ReadAllText($enumFile) -match '"RAW"')) 'Reading an earlier inventory does not alter its original bytes or hash.'
Reset-Destination
& $module { $script:IppMode='unavailable' }
Assert-True (-not (Restore @($enumPlan)) -and @(Results | Where-Object Status -eq Configured).Count -eq 2) 'Saved enum-label records can reach validated RAW/LPR destination fallback without recapturing employee data.'
# Rehash a second inventory with conflicting selected details; hashing the entire
# package is deliberately not the deduplication identity.
$conflictBackup=New-Backup Conflict
$folder=Join-Path $conflictBackup.Path 'Printers';[void][IO.Directory]::CreateDirectory($folder)
$source=Join-Path $backups[0].Path 'Printers/connections.json';$file=Join-Path $folder 'connections.json'
$package=[IO.File]::ReadAllText($source) | ConvertFrom-Json
($package.Printers | Where-Object Name -eq $raw.Name).Address='192.0.2.22'
[IO.File]::WriteAllText($file,(ConvertTo-Json $package -Depth 6))
$conflictBackup.Manifest.Printers=@{Version=2;Status='Captured';Sha256=(Get-FileHash $file).Hash}
& $module { param($b) Save-SfsuEngineManifest $b.Path $b.Manifest } $conflictBackup
$conflictPlan=New-Plan $conflictBackup @($raw.Name)
Reset-Destination
Assert-True ((Restore @($plans[0],$conflictPlan)) -and (Calls 'Add-Printer').Count -eq 0) 'Cross-backup name conflicts are detected before any queue is added.'
Reset-Destination
& $module { $script:CancelCommand=$true }
Assert-Throws { Restore $plans } 'Cancellation is propagated rather than downgraded to a printer warning.'
$damaged=Join-Path $backups[1].Path 'Printers/connections.json';[IO.File]::AppendAllText($damaged,'damage')
Assert-Throws { & $module { param($p) Get-SfsuSavedPrinters $p } $plans[1] } 'Changed inventory hashes are refused before setup.'
Assert-True (@(& $module { Get-SfsuSavedPrinters ([pscustomobject]@{Manifest=[pscustomobject]@{}}) }).Count -eq 0) 'Backups without the optional printer inventory still work.'
Assert-Throws { & $module { Get-SfsuSavedPrinters ([pscustomobject]@{Manifest=[pscustomobject]@{Printers=[pscustomobject]@{Version=1;Status='Captured'}}}) } } 'Old printer-test archives are explicitly unsupported.'
foreach ($value in @('https://user:secret@printer.example.test/ipp','https://printer.example.test/ipp?token=secret','file:///C:/fixture','http://printer.example.test/#fragment')) {
    Assert-True (-not (& $module { param($v) Get-SfsuPrinterUri $v } $value)) 'Unsafe/nonprinting URL formats are not accepted or executed.'
}
$unsafe=$raw.PSObject.Copy();$unsafe.PortNumber='70000'
Assert-Throws { & $module { param($p) Assert-SfsuSavedPrinter $p } $unsafe } 'Out-of-range TCP ports are rejected.'
$unsafe=$raw.PSObject.Copy();$unsafe.Color='maybe'
Assert-Throws { & $module { param($p) Assert-SfsuSavedPrinter $p } $unsafe } 'Malformed basic defaults cannot reach service commands.'
$unsafe=$raw.PSObject.Copy();$unsafe.Address='127.0.0.1'
Assert-Throws { & $module { param($p) Assert-SfsuSavedPrinter $p } $unsafe } 'An earlier inventory cannot migrate a source-local loopback address as a network printer.'
# Exercise the real asynchronous command boundary with harmless local jobs only.
& $module {
    function script:Add-Printer { param($Name,[switch]$AsJob) if (-not $AsJob) { throw 'Job required' };Start-Job { 'Synthetic result' } }
    & $script:CommandInvoker 'Add-Printer' @{Name='Never a real queue'} $null
}
Assert-True $true 'The actual command adapter receives and cleans a harmless completed job.'
Assert-Throws { & $module { & $script:CommandInvoker 'Remove-Printer' @{} $null } } 'The command boundary rejects destructive operations.'
& $module {
    function script:Add-Printer { param($Name,[switch]$AsJob) Start-Job { throw 'Synthetic job failure' } }
}
Assert-Throws { & $module { & $script:CommandInvoker 'Add-Printer' @{Name='Never a real queue'} $null } } 'Actual job failures propagate.'
Complete-SfsuLogStep $run printers Passed 'Synthetic checks complete.'
Complete-SfsuLogRun $run Completed 'Synthetic printer tests only.' | Out-Null
$events=Get-Content -LiteralPath (Join-Path $run.RunDirectory 'events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json }
Assert-True (@($events | Where-Object { $_.Severity -eq 'WARNING' -and $_.Message -match '(?i)test.page|untested|unconfirmed' }).Count -eq 0) 'No routine test-page/unconfirmed-output warning is logged.'
Write-Output ('PASS: '+$script:Assertions+' printer assertions; synthetic services and harmless jobs only.')
Write-Output ('Validation artifacts: '+$root)
