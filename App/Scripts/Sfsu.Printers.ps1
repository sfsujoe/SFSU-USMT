# Dot-sourced by the engine. Printers are handled by category (D111):
#  - Network printers: driverless Windows IPP first (inbox Microsoft IPP Class
#    Driver, built from the device address), then a RAW/LPR queue that uses a
#    destination driver, or, as a last resort, the source's own driver package
#    saved at capture. A saved package only adds a missing driver; it never
#    replaces an installed one.
#  - WSD/IPP queues without a readable address: the technician can type the
#    address at capture; it then follows the network path above.
#  - USB/local devices: not recreated. Plug and Play installs them at the
#    destination; restore lists them as reminders.
#  - Print-server connections and the default printer are per-user. They are
#    read from the employee's hive and reported; the migrated user settings
#    carry them.
#  - Software printers stay excluded.
# Existing destination queues/ports/drivers are never replaced.
$script:SfsuPrinterResults=@()
$script:SfsuPrinterPackageVersion=3
$script:SfsuPrinterDriverLimit=400MB
$script:SfsuPrinterDriverFileLimit=3000

function Get-SfsuPrinterProperty($Object,[string]$Name,[string]$Default='') {
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return [string]$Object.$Name }
    $Default
}

function Test-SfsuSoftwarePrinter($Printer) {
    $driver=Get-SfsuPrinterProperty $Printer DriverName;$port=Get-SfsuPrinterProperty $Printer PortName
    $software='(?i)^(Microsoft (Print To PDF|XPS Document Writer|Office Document Image Writer|Shared Fax Driver)|Send to (Microsoft )?OneNote|OneNote|Adobe PDF|PDFCreator|PDF-XChange|CutePDF|Bullzip PDF|doPDF|Foxit.*PDF|Remote Desktop Easy Print)(\b|$)'
    $driver -match $software -or $driver -ieq 'Fax' -or $port -match '(?i)^(FILE:|PORTPROMPT:|NUL:|SHRFAX:|TS\d+)$'
}

function Get-SfsuPrinterUri([string]$Value) {
    $uri=$null
    if ($Value -and [Uri]::TryCreate($Value,[UriKind]::Absolute,[ref]$uri) -and
        $uri.Scheme -in @('http','https','ipp','ipps') -and $uri.Host -and -not $uri.UserInfo -and -not $uri.Query -and -not $uri.Fragment) { return $uri }
}

function Test-SfsuPrinterAddress([string]$Address) {
    $ip=$null
    if (-not $Address -or $Address.Length -gt 255 -or $Address -match '[\s/\\@?#]') { return $false }
    if ([Net.IPAddress]::TryParse($Address.Trim('[',']'),[ref]$ip)) {
        return -not ([Net.IPAddress]::IsLoopback($ip) -or $ip.Equals([Net.IPAddress]::Any) -or $ip.Equals([Net.IPAddress]::IPv6Any))
    }
    [Uri]::CheckHostName($Address) -eq [UriHostNameType]::Dns -and $Address.TrimEnd('.') -ine 'localhost'
}

function ConvertTo-SfsuPrinterProtocol([string]$Value) {
    switch ($Value.Trim().ToUpperInvariant()) { 'RAW' { '1' };'1' { '1' };'LPR' { '2' };'2' { '2' };default { $Value } }
}

function ConvertTo-SfsuWsdDeviceUUID([string]$Value) {
    $id=[guid]::Empty
    $value=$Value.Trim() -replace '^(?i:urn:uuid:|uuid:)',''
    if ([guid]::TryParse($value,[ref]$id) -and $id -ne [guid]::Empty) { 'urn:uuid:'+$id.ToString('D') }
}

function Get-SfsuWsdDeviceId([string]$PortName) { [Sfsu.Engine.PrinterDiscovery]::ReadDeviceId($PortName) }

function Get-SfsuIppQueueUri([string]$PrinterName) {
    # Optional modern Windows API (build 23504 and later), associated with this
    # exact installed queue. Windows 10 sources lack it; the technician can then
    # type the address during capture review instead.
    $type=[Windows.Devices.Printers.IppPrintDevice,Windows.Devices.Printers,ContentType=WindowsRuntime]
    if (-not $type.GetMethod('FromPrinterName',[type[]]@([string]))) { throw 'The IPP queue URI API is unavailable on this Windows version.' }
    $device=$type::FromPrinterName($PrinterName)
    if ($null -eq $device -or $null -eq $device.PrinterUri) { throw 'Windows did not expose an IPP URI for this queue.' }
    [string]$device.PrinterUri.AbsoluteUri
}

function Assert-SfsuNetworkIppUri([string]$Value) {
    $uri=Get-SfsuPrinterUri $Value
    if (-not $uri) { throw 'Windows returned an unsupported or credential-bearing IPP URI.' }
    $ip=$null
    if ($uri.IsLoopback -or ([Net.IPAddress]::TryParse($uri.DnsSafeHost.Trim('[',']'),[ref]$ip) -and
        ($ip.Equals([Net.IPAddress]::Any) -or $ip.Equals([Net.IPAddress]::IPv6Any)))) { throw 'The IPP URI is local to the source computer; manual setup is required.' }
    $uri
}

function Get-SfsuWsdLocation([string]$DeviceUUID) {
    # Match the port's device identity exactly; never join on editable queue labels.
    $DeviceUUID=ConvertTo-SfsuWsdDeviceUUID $DeviceUUID
    if (-not $DeviceUUID) { return '' }
    $key='HKLM:\SYSTEM\CurrentControlSet\Enum\SWD\DAFWSDProvider\'+$DeviceUUID
    if (Test-Path -LiteralPath $key) { Get-SfsuPrinterProperty (Get-ItemProperty -LiteralPath $key -Name LocationInformation -ErrorAction Stop) LocationInformation } else { '' }
}

function Get-SfsuPrinterPorts {
    $ports=@(Get-PrinterPort -ErrorAction Stop)
    # Win32 supplies RAW/LPR details on systems whose PrintManagement port view
    # omits Protocol, Queue or ByteCount. Failure is retained as missing evidence.
    $tcp=@();$tcpError=''
    if ($ports.Count) {
        try { $tcp=@(Get-CimInstance -ClassName Win32_TCPIPPrinterPort -ErrorAction Stop) } catch { $tcpError=$_.Exception.Message }
    }
    foreach ($port in $ports) {
        $record=[pscustomobject]@{
            PortName=[string]$port.Name;Monitor=(Get-SfsuPrinterProperty $port PortMonitor);Description=(Get-SfsuPrinterProperty $port Description)
            Address=(Get-SfsuPrinterProperty $port PrinterHostAddress);PortNumber=(Get-SfsuPrinterProperty $port PortNumber)
            Protocol=(Get-SfsuPrinterProperty $port Protocol);LprQueue=(Get-SfsuPrinterProperty $port LprQueueName)
            LprByteCounting=(Get-SfsuPrinterProperty $port LprByteCounting)
            DeviceURL=(Get-SfsuPrinterProperty $port DeviceURL);IppURL=(Get-SfsuPrinterProperty $port IppURL)
            DeviceUUID=(Get-SfsuPrinterProperty $port DeviceUUID);EndpointError=''
        }
        if (-not $record.Address) { $record.Address=Get-SfsuPrinterProperty $port LprHostAddress }
        $record.Protocol=ConvertTo-SfsuPrinterProtocol $record.Protocol
        $legacy=@($tcp | Where-Object Name -eq $record.PortName)
        if ($legacy.Count -eq 1) {
            foreach ($pair in @(@('Address','HostAddress'),@('Protocol','Protocol'),@('PortNumber','PortNumber'),@('LprQueue','Queue'),@('LprByteCounting','ByteCount'))) {
                if (-not $record.($pair[0]) -or ($pair[0] -eq 'Protocol' -and $record.Protocol -notin @('1','2'))) { $record.($pair[0])=Get-SfsuPrinterProperty $legacy[0] $pair[1] }
            }
        }
        $record.Protocol=ConvertTo-SfsuPrinterProtocol $record.Protocol
        if ($record.Monitor -match 'TCP' -and -not $record.Protocol) { $record.EndpointError=$tcpError }
        $modernIpp=$record.Description -match '^IPP\s+Port$'
        if (-not $modernIpp -and -not $record.DeviceURL -and ($record.Monitor -match 'WSD' -or $record.PortName -match '^WSD[-:]')) {
            try {
                $record.DeviceUUID=[string](ConvertTo-SfsuWsdDeviceUUID $record.DeviceUUID)
                if (-not $record.DeviceUUID) { $record.DeviceUUID=[string](ConvertTo-SfsuWsdDeviceUUID (Get-SfsuWsdDeviceId $record.PortName)) }
                if (-not $record.DeviceUUID) { $record.EndpointError='The WSD port did not expose a usable device identity.' }
            } catch { $record.EndpointError='WSD device identity unavailable: '+$_.Exception.Message }
        }
        if (-not $record.DeviceURL -and $record.DeviceUUID) {
            try { $record.DeviceURL=Get-SfsuWsdLocation $record.DeviceUUID } catch { $record.EndpointError=$_.Exception.Message }
        }
        if (-not $modernIpp -and ($record.Monitor -match 'WSD' -or $record.PortName -match '^WSD[-:]') -and -not $record.DeviceURL -and -not $record.EndpointError) { $record.EndpointError='No device location was available for the WSD port identity.' }
        $record
    }
}

function Get-SfsuPrinterInventory {
    $ports=@(Get-SfsuPrinterPorts)
    foreach ($printer in @(Get-Printer -ErrorAction Stop)) {
        $port=@($ports | Where-Object PortName -eq $printer.PortName)
        $detail=$null;if ($port.Count -eq 1) { $detail=$port[0] }
        $record=[pscustomobject]@{
            Name=[string]$printer.Name;DriverName=[string]$printer.DriverName;PortName=[string]$printer.PortName
            Monitor='';Address='';PortNumber='';Protocol='';LprQueue='';LprByteCounting=''
            DeviceURL='';IppURL='';DeviceUUID='';EndpointError='';ConnectionType='Unknown'
            Color='';DuplexingMode='';PaperSize='';Collate='';DefaultsError=''
            Type=[string]$printer.Type;Kind='Hardware';Reason='';Selected=$true
            AddressSource='';DriverPackage='';ManualAddress=''
        }
        foreach ($field in @('Monitor','Address','PortNumber','Protocol','LprQueue','LprByteCounting','DeviceURL','IppURL','DeviceUUID','EndpointError')) { $record.$field=Get-SfsuPrinterProperty $detail $field }
        foreach ($field in @('DeviceURL','IppURL')) { if (-not $record.$field) { $record.$field=Get-SfsuPrinterProperty $printer $field } }
        $portUri=Get-SfsuPrinterUri $record.PortName
        if (-not $record.IppURL -and $portUri -and $record.Monitor -notmatch 'WSD') { $record.IppURL=$portUri.AbsoluteUri }
        if ($record.IppURL -or $record.DriverName -ieq 'Microsoft IPP Class Driver' -or $record.Monitor -match 'IPP|Internet' -or (Get-SfsuPrinterProperty $detail Description) -match '^IPP\s+Port$') { $record.ConnectionType='IPP' }
        elseif ($record.Protocol -in @('1','2') -and $record.Address) { $record.ConnectionType='TCPIP' }
        elseif ($record.PortName -match '^WSD[-:]' -or $record.Monitor -match 'WSD') { $record.ConnectionType='WSD' }
        elseif ($record.PortName -match '(?i)^(USB\d+|DOT4_\d+|DOT4|LPT\d+:?|COM\d+:?)$' -or $record.Monitor -match '(?i)USB|Dot4') { $record.ConnectionType='Local' }
        $url=Get-SfsuPrinterUri $record.IppURL
        if (-not $url) { $url=Get-SfsuPrinterUri $record.DeviceURL }
        if (-not $record.Address -and $url) { $record.Address=$url.DnsSafeHost }
        if ($record.Type -eq 'Local' -and -not (Test-SfsuSoftwarePrinter $record) -and $record.ConnectionType -eq 'IPP' -and -not $record.IppURL) {
            $reportedUri=''
            try {
                $reportedUri=Get-SfsuIppQueueUri $record.Name
                $ipp=Assert-SfsuNetworkIppUri $reportedUri
                if ($record.Address -and $record.Address -ine $ipp.DnsSafeHost) { throw 'IPP queue URI and captured host disagree.' }
                $record.IppURL=$ipp.AbsoluteUri;$record.Address=$ipp.DnsSafeHost;$record.EndpointError=''
            } catch {
                if ($reportedUri) { $record.Address='';$record.IppURL='' }
                $record.EndpointError=($record.EndpointError+' IPP queue URI unavailable: '+$_.Exception.Message).Trim()
            }
        }
        if ($record.Address) { $record.AddressSource='Detected' }
        if (Test-SfsuSoftwarePrinter $record) { $record.Kind='Software';$record.Reason='Software printer';$record.Selected=$false }
        elseif ($record.Type -eq 'Connection') { $record.Kind='Connection';$record.ConnectionType='Connection';$record.Reason='Print-server connection of the signed-in technician; employee connections are read from the employee profile';$record.Selected=$false }
        elseif ($record.ConnectionType -eq 'Local') { $record.Kind='PlugAndPlay';$record.Reason='USB/local device: connect it to the new computer and Windows installs it';$record.Selected=$false }
        elseif ($record.ConnectionType -eq 'Unknown') { $record.Kind='Review';$record.Reason='Unrecognized connection; manual setup may be needed';$record.Selected=$false }
        if ($record.Kind -in @('Hardware','Review')) {
            try {
                $configuration=Get-PrintConfiguration -PrinterName $record.Name -ErrorAction Stop
                foreach ($field in @('Color','DuplexingMode','PaperSize','Collate')) { $record.$field=Get-SfsuPrinterProperty $configuration $field }
            } catch { $record.DefaultsError='Basic defaults unavailable: '+$_.Exception.Message }
        }
        $record
    }
}

function Test-SfsuPrinterNeedsAddress($Printer) {
    $Printer.Kind -in @('Hardware','Review') -and $Printer.ConnectionType -in @('IPP','WSD','Unknown') -and -not $Printer.Address
}

function Get-SfsuPrinterReview {
    try { [pscustomobject]@{Printers=@(Get-SfsuPrinterInventory);Error='';Reviewed=$false;SaveDrivers=$true} }
    catch { [pscustomobject]@{Printers=@();Error=('Printer inventory unavailable: '+$_.Exception.Message);Reviewed=$false;SaveDrivers=$false} }
}

function Read-SfsuUserPrinterKeys($Hive,$Result) {
    $key=$Hive.OpenSubKey('Printers\Connections')
    if ($key) { try {
        $Result.Connections=@($key.GetSubKeyNames() | Select-Object -First 100 | ForEach-Object {
            # Stored as ,,server,queue
            $parts=$_.TrimStart(',').Split(',',2)
            if ($parts.Count -eq 2 -and $parts[0] -and $parts[1] -and $parts[0] -notmatch '[\x00-\x1f\\/]' -and $parts[1] -notmatch '[\x00-\x1f]') { '\\'+$parts[0]+'\'+$parts[1] }
        })
    } finally { $key.Dispose() } }
    $windows=$Hive.OpenSubKey('Software\Microsoft\Windows NT\CurrentVersion\Windows')
    if ($windows) { try {
        $device=[string]$windows.GetValue('Device','')
        if ($device -and $device -notmatch '[\x00-\x1f]') { $Result.DefaultPrinter=($device -split ',')[0].Trim() }
    } finally { $windows.Dispose() } }
}

function Invoke-SfsuRegExe([string[]]$Arguments) {
    $reg=Join-Path $env:SystemRoot 'System32\reg.exe'
    $quoted=@($Arguments | ForEach-Object { if ($_ -match '\s') { '"'+$_+'"' } else { $_ } })
    $process=Start-Process -FilePath $reg -ArgumentList $quoted -WindowStyle Hidden -PassThru
    if (-not $process.WaitForExit(60000)) { try { $process.Kill() } catch {};throw 'reg.exe did not finish within one minute.' }
    $process.ExitCode
}

function Get-SfsuUserPrinterSettings($Profile) {
    # Per-user print-server connections and default printer, read-only, from the
    # employee's own hive:
    #  1. HKU\<SID> when Windows still has the profile hive loaded.
    #  2. Otherwise a temporary mount under HKU\SFSU_PRN_<guid> (reg.exe load,
    #     the same mechanism USMT uses), read and unloaded immediately.
    # RegLoadAppKey is not used here: it requires every key in the hive to share
    # one security descriptor, which real NTUSER.DAT files do not, and it fails
    # with Windows error 1009 on such hives.
    $result=[pscustomobject]@{Connections=@();DefaultPrinter='';Error=''}
    $hive=$null;$mount=''
    try {
        $hive=[Microsoft.Win32.Registry]::Users.OpenSubKey($Profile.ProfileSid)
        if ($null -eq $hive) {
            $hivePath=Join-Path $Profile.ProfilePath 'NTUSER.DAT'
            $inspection=Get-Item -LiteralPath $hivePath -Force -ErrorAction Stop
            if ($inspection.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked user hive.' }
            $name='SFSU_PRN_'+[guid]::NewGuid().ToString('N')
            $code=Invoke-SfsuRegExe @('load',('HKU\'+$name),$inspection.FullName)
            if ($code -ne 0) { throw ('reg.exe could not mount the signed-out profile hive (exit code '+$code+'). It may be in use by another process.') }
            $mount=$name
            $hive=[Microsoft.Win32.Registry]::Users.OpenSubKey($mount)
            if ($null -eq $hive) { throw 'The mounted profile hive could not be opened.' }
        }
        Read-SfsuUserPrinterKeys $hive $result
    } catch { $result.Error='Employee printer settings unavailable: '+$_.Exception.Message }
    finally {
        if ($hive) { $hive.Dispose() }
        if ($mount) {
            # Every handle into the hive must be closed before it can unload.
            [GC]::Collect();[GC]::WaitForPendingFinalizers()
            $unloaded=$false
            for ($attempt=0;$attempt -lt 5 -and -not $unloaded;$attempt++) {
                try { $unloaded=((Invoke-SfsuRegExe @('unload',('HKU\'+$mount))) -eq 0) } catch { $unloaded=$false }
                if (-not $unloaded) { Start-Sleep -Milliseconds 500 }
            }
            if (-not $unloaded) { $result.Error=('Employee printer settings were read, but the temporary hive HKU\'+$mount+' could not be unloaded. Restart Windows before capturing this profile again. '+$result.Error).Trim() }
        }
    }
    $result
}

function Assert-SfsuPrinterCapabilities {
    foreach ($name in @('Get-Printer','Get-PrinterPort','Get-PrintConfiguration','Get-PrinterDriver','Add-Printer','Add-PrinterPort','Add-PrinterDriver','Set-PrintConfiguration')) { $null=Get-Command $name -ErrorAction Stop }
}

function Test-SfsuPrinterIppSupport { (Get-Command Add-Printer -ErrorAction Stop).Parameters.ContainsKey('IppURL') }

function Invoke-SfsuPrinterCommand([string]$Command,[hashtable]$Parameters,$Control,[int]$TimeoutSeconds=120) {
    if ($Command -notin @('Add-Printer','Add-PrinterPort','Add-PrinterDriver','Set-PrintConfiguration')) { throw 'Unsupported printer operation.' }
    Test-SfsuMigrationCancellation $Control
    $job=$null;$deadline=[DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    try {
        $job=& $Command @Parameters -AsJob -ErrorAction Stop
        while ($job.State -in @('NotStarted','Running','Blocked')) {
            Test-SfsuMigrationCancellation $Control
            if ([DateTime]::UtcNow -gt $deadline) { throw [TimeoutException]($Command+' exceeded its '+$TimeoutSeconds+'-second limit. An in-flight Windows printing request may still finish.') }
            Start-Sleep -Milliseconds 200
        }
        Test-SfsuMigrationCancellation $Control
        if ($job.State -ne 'Completed') {
            $null=Receive-Job -Job $job -ErrorAction Stop
            throw ($Command+' did not complete.')
        }
        $null=Receive-Job -Job $job -ErrorAction Stop
    } finally { if ($job) { if ($job.State -in @('NotStarted','Running','Blocked')) { Stop-Job -Job $job -ErrorAction SilentlyContinue };Remove-Job -Job $job -Force -ErrorAction SilentlyContinue } }
}

function Write-SfsuPrinterResult($Run,[string]$Name,[string]$Status,[string]$Details='') {
    $severity='INFO';if ($Status -in @('Failed','Conflict','Unavailable','ManualSetup','Deferred')) { $severity='WARNING' }
    $script:SfsuPrinterResults+=@([pscustomobject]@{Name=$Name;Status=$Status;Details=$Details})
    Write-SfsuLogEvent $Run -StepId printers -Severity $severity -Message ($Name+': '+$Status+'.') -Details $Details
}

function Get-SfsuPrinterKey($Printer) {
    # Detected evidence only: a technician-typed address is applied after this check.
    ConvertTo-Json -InputObject @(@('DriverName','PortName','Monitor','Address','PortNumber','Protocol','LprQueue','LprByteCounting','DeviceURL','IppURL','DeviceUUID','ConnectionType','Color','DuplexingMode','PaperSize','Collate') | ForEach-Object {
        if ($_ -eq 'Address' -and (Get-SfsuPrinterProperty $Printer AddressSource) -eq 'Technician') { '' } else { (Get-SfsuPrinterProperty $Printer $_).ToLowerInvariant() }
    }) -Compress
}

function Assert-SfsuSavedPrinter($Printer) {
    foreach ($field in @('Name','DriverName','PortName','Monitor','Address','PortNumber','Protocol','LprQueue','LprByteCounting','DeviceURL','IppURL','DeviceUUID','EndpointError','ConnectionType','Color','DuplexingMode','PaperSize','Collate','DefaultsError','Type','Kind','Reason','AddressSource','DriverPackage')) {
        if (-not $Printer.PSObject.Properties[$field] -or $Printer.$field -isnot [string] -or $Printer.$field.Length -gt 4096 -or $Printer.$field -match '[\x00-\x1f]') { throw ('Invalid saved printer field: '+$field) }
    }
    if (-not $Printer.Name -or -not $Printer.DriverName -or -not $Printer.PortName -or $Printer.Kind -notin @('Hardware','Review') -or $Printer.Type -ne 'Local' -or (Test-SfsuSoftwarePrinter $Printer)) { throw 'Invalid or excluded saved printer.' }
    if ($Printer.ConnectionType -notin @('TCPIP','IPP','WSD','Unknown')) { throw 'Unrecognized printer connection type.' }
    if ($Printer.AddressSource -notin @('','Detected','Technician') -or ($Printer.Address -and -not $Printer.AddressSource)) { throw 'Invalid printer address source.' }
    if ($Printer.DriverPackage -and $Printer.DriverPackage -notmatch '^d\d{1,3}$') { throw 'Invalid printer driver package reference.' }
    if ($Printer.Address -and -not (Test-SfsuPrinterAddress $Printer.Address)) { throw 'Invalid printer host address.' }
    foreach ($field in @('IppURL','DeviceURL')) { if ($Printer.$field -and -not (Get-SfsuPrinterUri $Printer.$field)) { throw 'Unsupported printer URL; credentials, queries and fragments cannot be saved.' } }
    foreach ($field in @('Color','Collate','LprByteCounting')) { if ($Printer.$field -and $Printer.$field -notin @('True','False')) { throw 'Invalid printer Boolean default.' } }
    if ($Printer.DuplexingMode -and $Printer.DuplexingMode -notin @('OneSided','TwoSidedLongEdge','TwoSidedShortEdge')) { throw 'Invalid duplex default.' }
    if ($Printer.ConnectionType -eq 'TCPIP' -and ($Printer.Protocol -notin @('1','2') -or
        ($Printer.Protocol -eq '1' -and ($Printer.PortNumber -notmatch '^\d{1,5}$' -or [int]$Printer.PortNumber -notin 1..65535)) -or
        ($Printer.Protocol -eq '2' -and (-not $Printer.LprQueue -or $Printer.LprByteCounting -notin @('True','False'))))) { throw 'Incomplete RAW/LPR printer connection.' }
    $url=$null;if ($Printer.IppURL) { $url=Assert-SfsuNetworkIppUri $Printer.IppURL }
    if ($url -and $Printer.Address -and $url.DnsSafeHost -ine $Printer.Address) { throw 'IPP URL and saved host differ.' }
}

function Get-SfsuPrinterEnvironment([string]$Architecture) {
    switch ($Architecture) { amd64 { 'Windows x64' };arm64 { 'Windows ARM64' };default { throw 'Unsupported printer architecture.' } }
}

function Get-SfsuPrinterDriverSource([string]$DriverName,[string]$Environment) {
    # The staged driver-store package of an installed third-party driver. Inbox
    # drivers and the IPP class driver are never copied.
    if ($DriverName -ieq 'Microsoft IPP Class Driver') { throw 'Driverless IPP; no package needed.' }
    $driver=@(Get-PrinterDriver -Name $DriverName -PrinterEnvironment $Environment -ErrorAction Stop)
    if ($driver.Count -ne 1) { throw 'The installed driver could not be identified.' }
    $inf=Get-SfsuPrinterProperty $driver[0] InfPath
    $store=[IO.Path]::GetFullPath((Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository')).TrimEnd('\')+'\'
    if (-not $inf -or -not [IO.Path]::GetFullPath($inf).StartsWith($store,[StringComparison]::OrdinalIgnoreCase)) { throw 'The driver has no driver-store package.' }
    $leaf=Split-Path $inf -Leaf
    if (Test-Path -LiteralPath (Join-Path $env:SystemRoot ('INF\'+$leaf))) { throw 'Inbox Windows driver; the destination provides its own.' }
    $folder=Split-Path ([IO.Path]::GetFullPath($inf)) -Parent
    $files=@(Get-ChildItem -LiteralPath $folder -Recurse -Force -File -ErrorAction Stop)
    $size=($files | Measure-Object Length -Sum).Sum
    if ($files.Count -gt $script:SfsuPrinterDriverFileLimit -or $size -gt $script:SfsuPrinterDriverLimit) { throw 'The driver package exceeds the size limit for backup.' }
    if (@(Get-ChildItem -LiteralPath $folder -Recurse -Force -ErrorAction Stop | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count) { throw 'Linked files in the driver package are not supported.' }
    [pscustomobject]@{Folder=$folder;Inf=$leaf;Files=$files;Size=$size}
}

function Get-SfsuFileSha256([string]$Path) {
    $sha=[Security.Cryptography.SHA256]::Create();$stream=$null
    try { $stream=[IO.File]::Open($Path,'Open','Read','Read');[BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') }
    finally { if ($stream) { $stream.Dispose() };$sha.Dispose() }
}

function Copy-SfsuDriverPackage($Source,[string]$Destination,$Control) {
    # Source: trusted system driver store (read normally). Destination: fresh,
    # link-checked backup folder written through the safe-file helpers.
    [Sfsu.SafeFiles]::ReserveDirectory($Destination)
    $records=@();$created=@{}
    foreach ($file in @($Source.Files | Sort-Object FullName)) {
        Test-SfsuMigrationCancellation $Control
        $parts=@($file.FullName.Substring($Source.Folder.Length) -split '[\\/]' | Where-Object { $_ })
        $relative=$parts -join '\';$current=$Destination
        for ($i=0;$i -lt $parts.Count-1;$i++) {
            $current=Join-Path $current $parts[$i]
            if (-not $created.ContainsKey($current)) { [Sfsu.SafeFiles]::ReserveDirectory($current);$created[$current]=$true }
        }
        $target=Join-Path $current $parts[-1]
        $sourceStream=[IO.File]::Open($file.FullName,'Open','Read','Read');$output=$null
        try { $output=[Sfsu.SafeFiles]::Open($target,$true,$true);$sourceStream.CopyTo($output);$output.Flush($true) }
        finally { if ($output) { $output.Dispose() };$sourceStream.Dispose() }
        $hash=Get-SfsuFileSha256 $file.FullName
        if ((Get-SfsuFileSha256 $target) -cne $hash) { throw 'A copied driver file differs from the source.' }
        $records+=@([ordered]@{Path=$relative;Sha256=$hash;Length=[string]$file.Length})
    }
    $records
}

function Save-SfsuPrinterCapture($Reviews,$Backups,$Run,$Control) {
    $script:SfsuPrinterResults=@()
    $review=$null;if ($Reviews[0].PSObject.Properties['PrinterReview']) { $review=$Reviews[0].PrinterReview }
    if ($null -eq $review) { return $false }
    $warning=$false
    try {
        if (-not $review.Reviewed) { throw 'Printer selection was not reviewed.' }
        if ($review.Error) { throw $review.Error }
        $selected=@($review.Printers | Where-Object Selected);$captured=@();$names=@{}
        $reminders=@()
        foreach ($printer in @($review.Printers | Where-Object { -not $_.Selected })) {
            Write-SfsuPrinterResult $Run $printer.Name Excluded $printer.Reason
            if ($printer.Kind -eq 'PlugAndPlay') { $reminders+=@([ordered]@{Name=[string]$printer.Name;Kind='PlugAndPlay';DriverName=[string]$printer.DriverName}) }
        }
        $inventory=@();if ($selected.Count) { $inventory=@(Get-SfsuPrinterInventory) }
        $done=0
        foreach ($printer in $selected) {
            Test-SfsuMigrationCancellation $Control
            Set-SfsuWorkflowPart $Control Printers ($done/$selected.Count);$done++
            try {
                $current=@($inventory | Where-Object Name -eq $printer.Name)
                if ($current.Count -ne 1 -or (Get-SfsuPrinterKey $printer) -cne (Get-SfsuPrinterKey $current[0])) { throw 'Printer changed since review; refresh and select it again.' }
                if ($printer.ManualAddress) {
                    if ($printer.Address -and $printer.AddressSource -ne 'Technician') { throw 'A technician address was supplied for a printer whose address was already detected.' }
                    if (-not (Test-SfsuPrinterAddress $printer.ManualAddress)) { throw 'The typed printer address is not a valid IP address or hostname.' }
                    $printer.Address=$printer.ManualAddress;$printer.AddressSource='Technician';$printer.EndpointError=''
                }
                $record=$printer | Select-Object Name,DriverName,PortName,Monitor,Address,PortNumber,Protocol,LprQueue,LprByteCounting,DeviceURL,IppURL,DeviceUUID,EndpointError,ConnectionType,Color,DuplexingMode,PaperSize,Collate,DefaultsError,Type,Kind,Reason,AddressSource,DriverPackage
                foreach ($property in $record.PSObject.Properties) { $property.Value=[string]$property.Value }
                Assert-SfsuSavedPrinter $record
                if ($names.ContainsKey($record.Name)) { throw 'Duplicate selected printer name.' };$names[$record.Name]=$true
                $captured+=@($record)
                $detail='';if ($record.AddressSource -eq 'Technician') { $detail='Address typed by the technician: '+$record.Address }
                Write-SfsuPrinterResult $Run $record.Name Captured $detail
                if ($record.ConnectionType -in @('TCPIP','IPP','WSD') -and -not $record.Address) {
                    $warning=$true;Write-SfsuPrinterResult $Run $record.Name Unavailable ('Network endpoint was not captured and no address was typed. Port: '+$record.PortName+'. '+$record.EndpointError)
                }
                if ($record.DefaultsError) { Write-SfsuPrinterResult $Run $record.Name Captured ('Basic defaults were not readable and will not be applied. '+$record.DefaultsError) }
            } catch { if ($_.Exception -is [OperationCanceledException]) { throw };$warning=$true;Write-SfsuPrinterResult $Run $printer.Name Failed $_.Exception.Message }
        }
        # Driver packages: fallback for network printers that may not support
        # driverless IPP. Only third-party, driver-store packages are copied.
        $driverSources=@();$environment=Get-SfsuPrinterEnvironment (Get-SfsuMigrationHost).Architecture
        if ($review.SaveDrivers) {
            foreach ($record in @($captured | Where-Object { $_.Address -and $_.DriverName -ine 'Microsoft IPP Class Driver' })) {
                Test-SfsuMigrationCancellation $Control
                $existing=@($driverSources | Where-Object { $_.Name -ieq $record.DriverName })
                if ($existing.Count) { $record.DriverPackage=$existing[0].Id;continue }
                try {
                    $source=Get-SfsuPrinterDriverSource $record.DriverName $environment
                    $id='d'+($driverSources.Count+1)
                    $driverSources+=@([pscustomobject]@{Id=$id;Name=$record.DriverName;Environment=$environment;Source=$source})
                    $record.DriverPackage=$id
                } catch { Write-SfsuPrinterResult $Run $record.Name Captured ('Driver package not saved: '+$_.Exception.Message) }
            }
        }
        $status='NotSelected';if ($selected.Count) { $status='Captured';if ($warning) { $status='CapturedWithWarnings' };if (-not $captured.Count) { $status='Failed' } }
        foreach ($backup in $Backups) {
            Test-SfsuMigrationCancellation $Control
            $sid=[string]$backup.Manifest.Engine.SourceSid
            $owner=@($Reviews | Where-Object { $_.Profile.ProfileSid -eq $sid } | Select-Object -First 1)
            $userPrinters=[ordered]@{Connections=@();DefaultPrinter='';Error=''}
            if ($owner.Count -and $owner[0].PSObject.Properties['UserPrinters'] -and $owner[0].UserPrinters) { $userPrinters=[ordered]@{Connections=@($owner[0].UserPrinters.Connections);DefaultPrinter=[string]$owner[0].UserPrinters.DefaultPrinter;Error=[string]$owner[0].UserPrinters.Error} }
            foreach ($connection in $userPrinters.Connections) { Write-SfsuPrinterResult $Run $connection Captured 'Employee print-server connection; carried in the migrated user settings and listed at restore.' }
            if ($userPrinters.Error) { Write-SfsuPrinterResult $Run 'Employee printer settings' Unavailable $userPrinters.Error;$warning=$true }
            try {
                $metadata=@{Version=$script:SfsuPrinterPackageVersion;Status=$status;Sha256='';UserPrinters=$userPrinters}
                if ($captured.Count -or $reminders.Count) {
                    $folder=Join-Path $backup.Path 'Printers';[Sfsu.SafeFiles]::ReserveDirectory($folder)
                    $drivers=@()
                    if ($driverSources.Count) {
                        $driverRoot=Join-Path $folder 'Drivers';[Sfsu.SafeFiles]::ReserveDirectory($driverRoot)
                        foreach ($entry in $driverSources) {
                            try {
                                Set-SfsuMigrationProgress $Control ('Saving driver package for '+$entry.Name)
                                $files=@(Copy-SfsuDriverPackage $entry.Source (Join-Path $driverRoot $entry.Id) $Control)
                                $drivers+=@([ordered]@{Id=$entry.Id;Name=$entry.Name;Environment=$entry.Environment;Inf=$entry.Source.Inf;Files=$files})
                            } catch {
                                if ($_.Exception -is [OperationCanceledException]) { throw }
                                Write-SfsuPrinterResult $Run $entry.Name Unavailable ('Driver package could not be saved; restore will rely on driverless IPP or an installed driver. '+$_.Exception.Message)
                            }
                        }
                    }
                    $saved=@($captured | ForEach-Object {
                        $copy=$_ | Select-Object *
                        if ($copy.DriverPackage -and -not @($drivers | Where-Object { $_.Id -eq $copy.DriverPackage }).Count) { $copy.DriverPackage='' }
                        $copy
                    })
                    $json=ConvertTo-Json -InputObject ([ordered]@{Version=$script:SfsuPrinterPackageVersion;SourceArchitecture=(Get-SfsuMigrationHost).Architecture;Printers=@($saved);Drivers=@($drivers);Reminders=@($reminders)}) -Depth 8
                    $sha=[Security.Cryptography.SHA256]::Create()
                    try { $expectedHash=[BitConverter]::ToString($sha.ComputeHash(([Text.UTF8Encoding]::new($false)).GetBytes($json))).Replace('-','') }
                    finally { $sha.Dispose() }
                    $file=Join-Path $folder 'connections.json';Write-SfsuAtomicText $file $json
                    $metadata.Sha256=$expectedHash
                    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash -cne $expectedHash) { throw 'Saved printer inventory differs from the captured connection details.' }
                    $probe=[pscustomobject]@{Path=$backup.Path;Manifest=[pscustomobject]@{Printers=[pscustomobject]$metadata}}
                    if (@((Get-SfsuSavedPrinterPackage $probe).Printers).Count -ne $captured.Count) { throw 'Saved printer inventory verification failed.' }
                }
                $backup.Manifest['Printers']=$metadata;Save-SfsuEngineManifest $backup.Path $backup.Manifest
            } catch {
                if ($_.Exception -is [OperationCanceledException]) { throw }
                $warning=$true;Write-SfsuPrinterResult $Run 'Printer inventory save' Failed $_.Exception.Message
                $backup.Manifest['Printers']=@{Version=$script:SfsuPrinterPackageVersion;Status='Failed';Sha256='';UserPrinters=$userPrinters};Save-SfsuEngineManifest $backup.Path $backup.Manifest
            }
        }
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { throw }
        $warning=$true;Write-SfsuPrinterResult $Run 'Printer capture' Failed $_.Exception.Message
        foreach ($backup in $Backups) { $backup.Manifest['Printers']=@{Version=$script:SfsuPrinterPackageVersion;Status='Failed';Sha256=''};Save-SfsuEngineManifest $backup.Path $backup.Manifest }
    }
    $warning
}

function Get-SfsuSavedPrinterPackage($Plan) {
    $empty=[pscustomobject]@{Printers=@();Drivers=@();Reminders=@();SourceArchitecture='';Folder=(Join-Path $Plan.Path 'Printers');UserPrinters=$null}
    if (-not $Plan.Manifest.PSObject.Properties['Printers']) { return $empty }
    $data=$Plan.Manifest.Printers
    if ($data.PSObject.Properties['UserPrinters']) { $empty.UserPrinters=$data.UserPrinters }
    if ($data.Version -notin @(2,3)) { throw 'Earlier printer-test archives are unsupported. Employee data can still be restored; set up those printers manually or capture a new inventory.' }
    if ($data.Status -notin @('Captured','CapturedWithWarnings','NotSelected','Pending','Failed')) { throw 'Unrecognized saved printer capture status.' }
    if (-not $data.Sha256) {
        if ($data.Status -in @('Captured','CapturedWithWarnings')) { throw 'Missing printer inventory hash.' }
        return $empty
    }
    if ($data.Sha256 -notmatch '^[a-fA-F0-9]{64}$') { throw 'Missing printer inventory hash.' }
    $file=Join-Path $Plan.Path 'Printers/connections.json';$guard=Enter-SfsuPathGuard $file;$stream=$null;$reader=$null;$sha=$null
    try {
        $stream=[Sfsu.SafeFiles]::Open($file,$false,$false)
        if ($stream.Length -gt 8MB) { throw 'Printer inventory exceeds its size limit.' }
        $sha=[Security.Cryptography.SHA256]::Create();$hash=[BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','')
        if ($hash -cne $data.Sha256) { throw 'The saved printer inventory changed or is damaged.' }
        $stream.Position=0;$reader=New-Object IO.StreamReader($stream);$package=ConvertFrom-Json ($reader.ReadToEnd()) -ErrorAction Stop
        if ($package.Version -notin @(2,3) -or @($package.Printers).Count -gt 200) { throw 'Invalid printer inventory version or count.' }
        if ($package.Version -eq 2 -and @($package.Printers).Count -eq 0) { throw 'Invalid printer inventory version or count.' }
        $names=@{};$printers=@()
        foreach ($printer in @($package.Printers)) {
            # Version-two records predate address source and driver packages.
            foreach ($field in @('AddressSource','DriverPackage')) { if (-not $printer.PSObject.Properties[$field]) { $printer | Add-Member NoteProperty $field '' } }
            if ($package.Version -eq 2 -and $printer.Address) { $printer.AddressSource='Detected' }
            # Interpret the Windows protocol enum from earlier version-two
            # inventories after checking the original file hash. No file is changed.
            if ($printer.PSObject.Properties['Protocol'] -and $printer.Protocol -is [string]) { $printer.Protocol=ConvertTo-SfsuPrinterProtocol $printer.Protocol }
            if ((Get-SfsuPrinterProperty $printer ConnectionType) -eq 'Unknown' -and (Get-SfsuPrinterProperty $printer Monitor) -match 'TCP' -and
                (Get-SfsuPrinterProperty $printer Address) -and (Get-SfsuPrinterProperty $printer Protocol) -in @('1','2')) {
                $printer.ConnectionType='TCPIP';$printer.Kind='Hardware';$printer.Reason=''
            }
            Assert-SfsuSavedPrinter $printer
            if ($names.ContainsKey($printer.Name)) { throw 'Duplicate saved printer name.' }
            $names[$printer.Name]=$true;$printers+=@($printer)
        }
        $drivers=@()
        if ($package.Version -eq 3) {
            if ($package.SourceArchitecture -notin @('amd64','arm64')) { throw 'Invalid saved source architecture.' }
            foreach ($driver in @($package.Drivers)) {
                if ($driver.Id -notmatch '^d\d{1,3}$' -or -not $driver.Name -or $driver.Inf -notmatch '^[^\\/:*?"<>|\x00-\x1f]{1,200}\.inf$' -or $driver.Environment -notin @('Windows x64','Windows ARM64')) { throw 'Invalid saved driver package record.' }
                $files=@($driver.Files)
                if (-not $files.Count -or $files.Count -gt $script:SfsuPrinterDriverFileLimit) { throw 'Invalid saved driver package file list.' }
                foreach ($entry in $files) {
                    if ($entry.Path -isnot [string] -or $entry.Path -match '(^|\\)\.\.(\\|$)|^[\\/]|:|[\x00-\x1f/]' -or $entry.Sha256 -notmatch '^[A-F0-9]{64}$') { throw 'Invalid saved driver file record.' }
                }
                if (-not @($files | Where-Object { $_.Path -ieq $driver.Inf }).Count) { throw 'Saved driver package has no INF file.' }
                $drivers+=@($driver)
            }
            foreach ($printer in $printers) { if ($printer.DriverPackage -and -not @($drivers | Where-Object Id -eq $printer.DriverPackage).Count) { throw 'A printer refers to a missing driver package.' } }
            foreach ($reminder in @($package.Reminders)) { if ($reminder.Kind -ne 'PlugAndPlay' -or -not $reminder.Name -or $reminder.Name -match '[\x00-\x1f]') { throw 'Invalid saved printer reminder.' } }
            $empty.Reminders=@($package.Reminders);$empty.SourceArchitecture=[string]$package.SourceArchitecture
        }
        $empty.Printers=$printers;$empty.Drivers=$drivers
        $empty
    } finally { if ($reader) { $reader.Dispose() } elseif ($stream) { $stream.Dispose() };if ($sha) { $sha.Dispose() };$guard.Dispose() }
}

function Get-SfsuSavedPrinters($Plan) { @((Get-SfsuSavedPrinterPackage $Plan).Printers) }

function Test-SfsuPrinterDefaults($Actual,$Expected) {
    foreach ($field in @('Color','DuplexingMode','PaperSize','Collate')) {
        $value=Get-SfsuPrinterProperty $Expected $field
        if ($value -and $value -ine (Get-SfsuPrinterProperty $Actual $field)) { return $false }
    }
    $true
}

function Test-SfsuTcpPort($Actual,$Expected) {
    if ((Get-SfsuPrinterProperty $Actual Address) -ine $Expected.Address -or (Get-SfsuPrinterProperty $Actual Protocol) -ne $Expected.Protocol) { return $false }
    if ($Expected.Protocol -eq '1') { return (Get-SfsuPrinterProperty $Actual PortNumber) -eq $Expected.PortNumber }
    (Get-SfsuPrinterProperty $Actual LprQueue) -ceq $Expected.LprQueue -and (Get-SfsuPrinterProperty $Actual LprByteCounting) -ieq $Expected.LprByteCounting
}

function Test-SfsuPrinterEquivalent($Actual,$Expected) {
    # Connection identity only: same device host, and either driverless IPP or the
    # recorded RAW/LPR port. Driver defaults are applied best-effort and reported
    # separately, because vendor values do not always map onto another driver.
    if ($Actual.Kind -notin @('Hardware','Review') -or -not $Expected.Address -or $Actual.Address -ine $Expected.Address) { return $false }
    if ($Actual.DriverName -ieq 'Microsoft IPP Class Driver' -and $Actual.ConnectionType -eq 'IPP') { return $true }
    $Expected.ConnectionType -eq 'TCPIP' -and $Actual.ConnectionType -eq 'TCPIP' -and $Actual.DriverName -ieq $Expected.DriverName -and (Test-SfsuTcpPort $Actual $Expected)
}

function Set-SfsuPrinterDefaults($Printer,$Control) {
    $parameters=@{PrinterName=$Printer.Name}
    foreach ($field in @('Color','Collate')) { if ($Printer.$field) { $parameters[$field]=[bool]::Parse($Printer.$field) } }
    foreach ($field in @('DuplexingMode','PaperSize')) { if ($Printer.$field) { $parameters[$field]=$Printer.$field } }
    if ($parameters.Count -gt 1) { Invoke-SfsuPrinterCommand 'Set-PrintConfiguration' $parameters $Control }
}

function Test-SfsuPrinterReachable([string]$Address,[int]$Port,[int]$Milliseconds=2500) {
    $client=New-Object Net.Sockets.TcpClient
    try {
        $attempt=$client.BeginConnect($Address.Trim('[',']'),$Port,$null,$null)
        if (-not $attempt.AsyncWaitHandle.WaitOne($Milliseconds)) { return $false }
        $client.EndConnect($attempt);$true
    } catch { $false } finally { $client.Close() }
}

function Test-SfsuIppEndpoint([string]$Url,[int]$Milliseconds=10000) {
    # Minimal IPP Get-Printer-Attributes request (RFC 8011) over plain HTTP, so a
    # device that accepts TCP on 631 but does not answer IPP is skipped quickly
    # instead of stalling Add-Printer. HTTPS endpoints are not probed.
    $uri=[Uri]$Url
    if ($uri.Scheme -ne 'http') { return $true }
    $printerUri='ipp://'+$uri.Authority+$uri.AbsolutePath
    $body=New-Object IO.MemoryStream
    $write={ param([byte[]]$b) $body.Write($b,0,$b.Length) }
    $attribute={ param([byte]$tag,[string]$name,[string]$value)
        $n=[Text.Encoding]::ASCII.GetBytes($name);$v=[Text.Encoding]::UTF8.GetBytes($value)
        & $write @($tag,[byte]($n.Length -shr 8),[byte]($n.Length -band 255));& $write $n
        & $write @([byte]($v.Length -shr 8),[byte]($v.Length -band 255));& $write $v }
    & $write @(2,0,0,0x0B,0,0,0,1,1)
    & $attribute 0x47 'attributes-charset' 'utf-8'
    & $attribute 0x48 'attributes-natural-language' 'en'
    & $attribute 0x45 'printer-uri' $printerUri
    & $attribute 0x44 'requested-attributes' 'printer-state'
    & $write @(3)
    $bytes=$body.ToArray();$response=$null
    try {
        $request=[Net.HttpWebRequest]::Create($uri);$request.Method='POST';$request.ContentType='application/ipp';$request.Proxy=$null
        $request.Timeout=$Milliseconds;$request.ReadWriteTimeout=$Milliseconds;$request.ContentLength=$bytes.Length
        $stream=$request.GetRequestStream();try { $stream.Write($bytes,0,$bytes.Length) } finally { $stream.Dispose() }
        $response=$request.GetResponse();$reader=$response.GetResponseStream();$head=New-Object byte[] 4;$read=0
        while ($read -lt 4) { $count=$reader.Read($head,$read,4-$read);if ($count -le 0) { break };$read+=$count }
        # Any well-formed IPP reply (version 1.x or 2.x) shows an IPP service.
        $read -eq 4 -and $head[0] -in @(1,2)
    } catch { $false } finally { if ($response) { $response.Dispose() } }
}

function Get-SfsuIppCandidates($Printer) {
    # Captured queue URL first, then the standard IPP Everywhere/Mopria
    # endpoints on the device address: IPP and IPP over TLS on port 631, then
    # IPP over TLS on the HTTPS port (443), which some devices or networks
    # allow when 631 is closed or filtered.
    $hostPart=$Printer.Address;if ($hostPart -match ':' -and $hostPart -notmatch '^\[') { $hostPart='['+$hostPart+']' }
    $list=@()
    if ($Printer.IppURL) { $list+=([string](Get-SfsuPrinterUri $Printer.IppURL)) }
    $list+=@(('http://'+$hostPart+':631/ipp/print'),('https://'+$hostPart+':631/ipp/print'),('https://'+$hostPart+'/ipp/print'))
    @($list | Select-Object -Unique)
}

function Get-SfsuIppCandidatePort([string]$Url) {
    # TCP port a candidate URL connects to. ipp/ipps without a port use 631
    # (RFC 8010, RFC 7472); http/https use their standard ports.
    $uri=[Uri]$Url
    if ($uri.Port -gt 0) { return $uri.Port }
    631
}

function Get-SfsuFallbackConnection($Printer) {
    # RAW/LPR connection used with a vendor driver. Recorded TCP/IP details win;
    # other network printers with an address use standard RAW port 9100.
    $copy=$Printer | Select-Object *
    if ($Printer.ConnectionType -ne 'TCPIP') {
        $copy.ConnectionType='TCPIP';$copy.Protocol='1';$copy.PortNumber='9100';$copy.LprQueue='';$copy.LprByteCounting=''
        $copy.PortName='IP_'+$Printer.Address
    }
    $copy
}

function Install-SfsuSavedDriverPackage($Package,$Driver,$Control) {
    # Stage the source's own package into the destination driver store. Adds a
    # missing driver only; pnputil /add-driver never removes or downgrades an
    # installed one, and no device install (/install) is requested.
    $local=Join-Path ([IO.Path]::GetTempPath()) ('sfsu-printer-driver-'+[guid]::NewGuid().ToString('N'))
    [Sfsu.SafeFiles]::ReserveDirectory($local)
    try {
        $sourceRoot=Join-Path (Join-Path $Package.Folder 'Drivers') $Driver.Id;$created=@{}
        foreach ($entry in @($Driver.Files)) {
            Test-SfsuMigrationCancellation $Control
            $parts=$entry.Path.Split('\');$current=$local
            for ($i=0;$i -lt $parts.Count-1;$i++) {
                $current=Join-Path $current $parts[$i]
                if (-not $created.ContainsKey($current)) { [Sfsu.SafeFiles]::ReserveDirectory($current);$created[$current]=$true }
            }
            $source=Join-Path $sourceRoot $entry.Path;$target=Join-Path $local $entry.Path
            $guard=Enter-SfsuPathGuard $source;$sourceStream=$null;$output=$null
            try { $sourceStream=[Sfsu.SafeFiles]::Open($source,$false,$false);$output=[Sfsu.SafeFiles]::Open($target,$true,$true);$sourceStream.CopyTo($output);$output.Flush($true) }
            finally { if ($output) { $output.Dispose() };if ($sourceStream) { $sourceStream.Dispose() };$guard.Dispose() }
            if ((Get-SfsuFileSha256 $target) -cne $entry.Sha256) { throw 'A saved driver file changed or is damaged.' }
        }
        $pnputil=Join-Path $env:SystemRoot 'System32\pnputil.exe'
        $process=Start-Process -FilePath $pnputil -ArgumentList @('/add-driver',('"'+(Join-Path $local $Driver.Inf)+'"')) -WindowStyle Hidden -PassThru
        $deadline=[DateTime]::UtcNow.AddMinutes(5)
        while (-not $process.HasExited) {
            Test-SfsuMigrationCancellation $Control
            if ([DateTime]::UtcNow -gt $deadline) { throw 'Staging the saved driver package exceeded its five-minute limit.' }
            Start-Sleep -Milliseconds 250
        }
        if ($process.ExitCode -notin @(0,259,3010)) { throw ('Windows did not accept the saved driver package (pnputil exit code '+$process.ExitCode+'). Windows protected print mode or driver signing policy can block third-party drivers.') }
    } finally { Remove-Item -LiteralPath $local -Recurse -Force -ErrorAction SilentlyContinue }
}

function Resolve-SfsuPrinterDriver($Printer,$Package,$Control) {
    $environment=Get-SfsuPrinterEnvironment (Get-SfsuMigrationHost).Architecture
    $find={ @(Get-PrinterDriver -ErrorAction Stop | Where-Object { $_.Name -ieq $Printer.DriverName -and $_.PrinterEnvironment -ieq $environment }) }
    $drivers=@(& $find)
    if ($drivers.Count -eq 1) { return 'installed' }
    # 1. Windows resolves this exact model from the destination driver store.
    try { Invoke-SfsuPrinterCommand 'Add-PrinterDriver' @{Name=$Printer.DriverName;PrinterEnvironment=$environment} $Control } catch { if ($_.Exception -is [OperationCanceledException]) { throw } }
    $drivers=@(& $find)
    if ($drivers.Count -eq 1) { return 'destination driver store' }
    # 2. The source's own package saved at capture (same architecture only).
    $saved=@();if ($Printer.DriverPackage) { $saved=@($Package.Drivers | Where-Object Id -eq $Printer.DriverPackage) }
    if (-not $saved.Count) { throw 'No compatible driver is installed and no driver package was saved. Install a driver for this model and configure the printer manually.' }
    if ($saved[0].Environment -ine $environment) { throw ('The saved driver package is for '+$saved[0].Environment+'; this computer needs '+$environment+'. Install a compatible driver manually.') }
    Install-SfsuSavedDriverPackage $Package $saved[0] $Control
    try { Invoke-SfsuPrinterCommand 'Add-PrinterDriver' @{Name=$Printer.DriverName;PrinterEnvironment=$environment} $Control } catch { if ($_.Exception -is [OperationCanceledException]) { throw };throw ('The saved driver package was staged, but Windows could not install the printer driver: '+$_.Exception.Message) }
    $drivers=@(& $find)
    if ($drivers.Count -ne 1) { throw 'The saved driver package did not provide a matching printer driver.' }
    'saved source package'
}

function Add-SfsuTcpPrinter($Printer,$Package,$Control) {
    if (-not $Printer.Address -or $Printer.DriverName -ieq 'Microsoft IPP Class Driver') { throw 'Driverless IPP did not succeed and no vendor driver is recorded for a RAW/LPR fallback. Manual setup is needed.' }
    $connection=Get-SfsuFallbackConnection $Printer
    $ports=@(Get-SfsuPrinterPorts | Where-Object PortName -eq $connection.PortName)
    if ($ports.Count -and ($ports.Count -ne 1 -or -not (Test-SfsuTcpPort $ports[0] $connection))) { throw 'An existing destination port has different settings; it was preserved.' }
    $source=Resolve-SfsuPrinterDriver $Printer $Package $Control
    if (-not $ports.Count) {
        # No -SNMP: it enables SNMP with an index, and 0 without a community is
        # rejected as an invalid value on Windows 11.
        $parameters=@{Name=$connection.PortName}
        if ($connection.Protocol -eq '1') { $parameters.PrinterHostAddress=$connection.Address;$parameters.PortNumber=[uint32]$connection.PortNumber }
        else { $parameters.LprHostAddress=$connection.Address;$parameters.LprQueueName=$connection.LprQueue;$parameters.LprByteCounting=[bool]::Parse($connection.LprByteCounting) }
        Invoke-SfsuPrinterCommand 'Add-PrinterPort' $parameters $Control
    }
    # Recheck unused ports too, and recheck after creation before attaching a queue.
    $ports=@(Get-SfsuPrinterPorts | Where-Object PortName -eq $connection.PortName)
    if ($ports.Count -ne 1 -or -not (Test-SfsuTcpPort $ports[0] $connection)) { throw 'Destination port could not be verified; no queue was attached.' }
    if (@(Get-Printer -ErrorAction Stop | Where-Object Name -eq $Printer.Name).Count) { throw 'A destination queue appeared during setup; it was preserved.' }
    Invoke-SfsuPrinterCommand 'Add-Printer' @{Name=$Printer.Name;DriverName=$Printer.DriverName;PortName=$connection.PortName} $Control
    [pscustomobject]@{Connection=$connection;DriverSource=$source}
}

function Write-SfsuPrinterReminders($Plans,$Run) {
    # Report-only items that belong to the employee or to the physical device.
    $seen=@{}
    foreach ($plan in $Plans) {
        $package=$null
        try { $package=Get-SfsuSavedPrinterPackage $plan } catch { continue }
        foreach ($reminder in @($package.Reminders)) {
            if ($seen.ContainsKey('usb:'+$reminder.Name)) { continue };$seen['usb:'+$reminder.Name]=$true
            Write-SfsuPrinterResult $Run $reminder.Name Reminder 'USB/local printer on the old computer. Connect it to this computer; Windows installs it automatically (driverless IPP over USB on most current models).'
        }
        $user=$package.UserPrinters;if (-not $user) { continue }
        $who=[string]$plan.DisplayName
        foreach ($connection in @($user.Connections)) {
            if (-not $connection -or $seen.ContainsKey('conn:'+$who+$connection)) { continue };$seen['conn:'+$who+$connection]=$true
            Write-SfsuPrinterResult $Run $connection Reminder ('Print-server printer for '+$who+'. It is carried in the migrated user settings and reconnects at sign-in when the server is reachable. Confirm it appears after the employee signs in.')
        }
        if ($user.DefaultPrinter) { Write-SfsuPrinterResult $Run $user.DefaultPrinter Reminder ('Default printer for '+$who+' on the old computer.') }
    }
}

function Restore-SfsuPrinters($Plans,$Run,$Control) {
    $script:SfsuPrinterResults=@();$warning=$false;$savedPlans=@();$configurations=@{};$conflicts=@{};$seen=@{}
    try {
        Write-SfsuPrinterReminders $Plans $Run
        # Validate the complete selected batch before creating any printer.
        foreach ($plan in $Plans) {
            if (-not $plan.PSObject.Properties['PrinterSelection'] -or $null -eq $plan.PrinterSelection -or @($plan.PrinterSelection).Count -eq 0) { continue }
            try { $package=Get-SfsuSavedPrinterPackage $plan }
            catch { $warning=$true;Write-SfsuPrinterResult $Run 'Printer inventory' Failed $_.Exception.Message;continue }
            $saved=@($package.Printers)
            $savedPlans+=@([pscustomobject]@{Plan=$plan;Printers=$saved;Package=$package})
            foreach ($printer in @($saved | Where-Object { $_.Name -in $plan.PrinterSelection })) {
                $key=Get-SfsuPrinterKey $printer
                if ($configurations.ContainsKey($printer.Name) -and $configurations[$printer.Name] -cne $key) { $conflicts[$printer.Name]=$true }
                $configurations[$printer.Name]=$key
            }
        }
        $ippSupported=$false;try { $ippSupported=Test-SfsuPrinterIppSupport } catch { $ippSupported=$false }
        $printerTotal=@($savedPlans | ForEach-Object { @($_.Plan.PrinterSelection) } | Select-Object -Unique).Count;$printerDone=0
        foreach ($entry in $savedPlans) {
            foreach ($printer in @($entry.Printers | Where-Object { $_.Name -notin $entry.Plan.PrinterSelection })) { Write-SfsuPrinterResult $Run $printer.Name Excluded 'Not selected for this restore.' }
            foreach ($name in @($entry.Plan.PrinterSelection)) {
                Test-SfsuMigrationCancellation $Control
                if ($seen.ContainsKey($name)) { continue };$seen[$name]=$true
                if ($printerTotal) { Set-SfsuWorkflowPart $Control Printers ($printerDone/$printerTotal) };$printerDone++
                if ($conflicts.ContainsKey($name)) { $warning=$true;Write-SfsuPrinterResult $Run $name Conflict 'Selected backups contain different connection details or defaults; no version was applied.';continue }
                $matches=@($entry.Printers | Where-Object Name -eq $name)
                if ($matches.Count -ne 1) { $warning=$true;Write-SfsuPrinterResult $Run $name Failed 'Printer is not in the saved selection.';continue }
                $printer=$matches[0]
                try {
                    Set-SfsuMigrationProgress $Control ('Configuring '+$name)
                    $existing=@(Get-SfsuPrinterInventory | Where-Object Name -eq $name)
                    if ($existing.Count) {
                        if ($existing.Count -eq 1 -and $printer.Address -and ((Test-SfsuPrinterEquivalent $existing[0] $printer) -or (Test-SfsuPrinterEquivalent $existing[0] (Get-SfsuFallbackConnection $printer)))) { Write-SfsuPrinterResult $Run $name Reused 'Existing queue connects to the same device.';continue }
                        $warning=$true;Write-SfsuPrinterResult $Run $name Conflict 'An existing destination queue has different or unverifiable settings; it was preserved.';continue
                    }
                    if (-not $printer.Address -or $printer.ConnectionType -notin @('TCPIP','IPP','WSD','Unknown')) {
                        throw ('No network address was captured or typed. Manual setup is needed. Saved ConnectionType='+$printer.ConnectionType+'; Port='+$printer.PortName+'. '+$printer.EndpointError)
                    }
                    $expected=$printer;$method='';$ippError=''
                    # Check each candidate URL on its own port; a device can be
                    # reachable on 443 while 631 is closed or filtered.
                    $candidates=@(Get-SfsuIppCandidates $printer);$portState=@{}
                    foreach ($candidate in $candidates) {
                        $port=Get-SfsuIppCandidatePort $candidate
                        if (-not $portState.ContainsKey($port)) { $portState[$port]=[bool](Test-SfsuPrinterReachable $printer.Address $port) }
                    }
                    $openPorts=@($portState.Keys | Where-Object { $portState[$_] } | Sort-Object)
                    $ippReachable=$openPorts.Count -gt 0
                    $ippPortList=(@($portState.Keys | Sort-Object) -join ', ')
                    if (-not $ippSupported) { $ippError='This Windows PrintManagement module has no IppURL support.' }
                    elseif (-not $ippReachable) { $ippError=('The device did not answer on any IPP port ('+$ippPortList+').') }
                    else {
                        $timedOut=$false
                        foreach ($candidate in $candidates) {
                            if ($timedOut) { break }
                            if (-not $portState[(Get-SfsuIppCandidatePort $candidate)]) { $ippError=($ippError+' '+$candidate+': port not reachable.').Trim();continue }
                            if (-not (Test-SfsuIppEndpoint $candidate)) { $ippError=($ippError+' '+$candidate+': the device did not answer an IPP request within 10 seconds.').Trim();continue }
                            $attemptError=''
                            try { Invoke-SfsuPrinterCommand 'Add-Printer' @{Name=$name;IppURL=$candidate} $Control 90 }
                            catch {
                                if ($_.Exception -is [OperationCanceledException]) { throw }
                                $attemptError=$_.Exception.Message
                                if ($_.Exception -is [TimeoutException] -or $_.Exception.InnerException -is [TimeoutException]) {
                                    # One stalled IPP setup is enough: further URLs to the same
                                    # device usually stall too. Give a late Windows request a
                                    # short chance to finish before choosing the fallback.
                                    $timedOut=$true
                                    for ($wait=0;$wait -lt 15 -and -not @(Get-Printer -ErrorAction SilentlyContinue | Where-Object Name -eq $name).Count;$wait++) { Test-SfsuMigrationCancellation $Control;Start-Sleep -Seconds 2 }
                                }
                            }
                            $created=@(Get-SfsuPrinterInventory | Where-Object Name -eq $name)
                            if ($created.Count) {
                                if ($created.Count -ne 1 -or $created[0].DriverName -ine 'Microsoft IPP Class Driver' -or $created[0].ConnectionType -ne 'IPP' -or $created[0].Address -ine $printer.Address) { throw 'IPP setup left a queue that could not be verified. It was preserved for manual setup.' }
                                if ($attemptError -and -not $timedOut) { throw ('IPP setup did not finish cleanly; the resulting queue was preserved. '+$attemptError) }
                                $method='driverless IPP ('+$candidate+')';break
                            }
                            if (-not $attemptError) { $attemptError='Windows did not create a queue.' }
                            $ippError=($ippError+' '+$candidate+': '+$attemptError).Trim()
                        }
                    }
                    if (-not $method) {
                        $rawPort=9100;if ($printer.ConnectionType -eq 'TCPIP') { if ($printer.Protocol -eq '1') { $rawPort=[int]$printer.PortNumber } else { $rawPort=515 } }
                        $rawReachable=Test-SfsuPrinterReachable $printer.Address $rawPort
                        Write-SfsuLogEvent $Run -StepId printers -Message ($name+': driverless IPP unavailable; trying a driver-based queue.') -Details $ippError
                        try {
                            $fallback=Add-SfsuTcpPrinter $printer $entry.Package $Control
                            $expected=$fallback.Connection;$method='RAW/LPR queue with '+$fallback.DriverSource+' driver'
                            if (-not $ippReachable -and -not $rawReachable) { $method+='; device was not reachable during setup' }
                        } catch {
                            if ($_.Exception -is [OperationCanceledException]) { throw }
                            if (-not $ippReachable -and -not $rawReachable -and -not @(Get-Printer -ErrorAction SilentlyContinue | Where-Object Name -eq $name).Count) {
                                $warning=$true;Write-SfsuPrinterResult $Run $name Deferred ('The printer did not answer from this computer (offline, off-site or on another network), and no driver-based queue could be created. The saved record is kept; set it up where the printer is reachable. Address '+$printer.Address+'; ports tried: '+$ippPortList+' (IPP), '+$rawPort+' (RAW/LPR). '+$_.Exception.Message);continue
                            }
                            $message=$_.Exception.Message;if ($ippError) { $message+=' Driverless IPP: '+$ippError }
                            throw $message
                        }
                    }
                    $defaultsNote=''
                    try { Set-SfsuPrinterDefaults $printer $Control } catch { if ($_.Exception -is [OperationCanceledException]) { throw };$defaultsNote=' Basic defaults were not applied: '+$_.Exception.Message }
                    $after=@(Get-SfsuPrinterInventory | Where-Object Name -eq $name)
                    if ($after.Count -ne 1 -or -not (Test-SfsuPrinterEquivalent $after[0] $expected)) { throw 'The resulting endpoint or destination driver could not be verified. The queue was preserved for manual setup.' }
                    if (-not $defaultsNote -and -not (Test-SfsuPrinterDefaults $after[0] $printer)) { $defaultsNote=' Some basic defaults differ on the destination driver.' }
                    Write-SfsuPrinterResult $Run $name Configured ('Connection verified using '+$method+'; destination driver: '+$after[0].DriverName+'.'+$defaultsNote)
                } catch {
                    if ($_.Exception -is [OperationCanceledException]) { throw }
                    $warning=$true;Write-SfsuPrinterResult $Run $name ManualSetup $_.Exception.Message
                }
            }
        }
    } catch { if ($_.Exception -is [OperationCanceledException]) { throw };$warning=$true;Write-SfsuPrinterResult $Run 'Printer restore' Failed $_.Exception.Message }
    $warning
}
