# Dot-sourced by the engine. Connection metadata only; no source driver packages
# or spooler archives are copied. Existing destination objects are never replaced.
$script:SfsuPrinterResults=@()

function Get-SfsuPrinterProperty($Object,[string]$Name,[string]$Default='') {
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return [string]$Object.$Name }
    $Default
}

function Test-SfsuSoftwarePrinter($Printer) {
    $driver=Get-SfsuPrinterProperty $Printer DriverName;$port=Get-SfsuPrinterProperty $Printer PortName
    $software='(?i)^(Microsoft (Print To PDF|XPS Document Writer|Office Document Image Writer|Shared Fax Driver)|Send to (Microsoft )?OneNote|OneNote|Adobe PDF|PDFCreator|PDF-XChange|CutePDF|Bullzip PDF|doPDF|Foxit.*PDF|Remote Desktop Easy Print)(\b|$)'
    $driver -match $software -or $driver -ieq 'Fax' -or $port -match '(?i)^(FILE:|PORTPROMPT:|NUL:|SHRFAX:)$'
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
    # Optional modern Windows API, associated with this exact installed queue.
    # Read only PrinterUri; do not refresh capabilities or request attributes.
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
        }
        foreach ($field in @('Monitor','Address','PortNumber','Protocol','LprQueue','LprByteCounting','DeviceURL','IppURL','DeviceUUID','EndpointError')) { $record.$field=Get-SfsuPrinterProperty $detail $field }
        foreach ($field in @('DeviceURL','IppURL')) { if (-not $record.$field) { $record.$field=Get-SfsuPrinterProperty $printer $field } }
        $portUri=Get-SfsuPrinterUri $record.PortName
        if (-not $record.IppURL -and $portUri -and $record.Monitor -notmatch 'WSD') { $record.IppURL=$portUri.AbsoluteUri }
        if ($record.IppURL -or $record.DriverName -ieq 'Microsoft IPP Class Driver' -or $record.Monitor -match 'IPP|Internet' -or (Get-SfsuPrinterProperty $detail Description) -match '^IPP\s+Port$') { $record.ConnectionType='IPP' }
        elseif ($record.Protocol -in @('1','2') -and $record.Address) { $record.ConnectionType='TCPIP' }
        elseif ($record.PortName -match '^WSD[-:]' -or $record.Monitor -match 'WSD') { $record.ConnectionType='WSD' }
        elseif ($record.PortName -match '^(USB\d+|DOT4|LPT\d+:?|COM\d+:?)') { $record.ConnectionType='Local' }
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
        if (Test-SfsuSoftwarePrinter $record) { $record.Kind='Software';$record.Reason='Software printer';$record.Selected=$false }
        elseif ($record.Type -eq 'Connection') { $record.Kind='Connection';$record.ConnectionType='Connection';$record.Reason='Per-user server connection; outside computer-level recreation';$record.Selected=$false }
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

function Get-SfsuPrinterReview {
    try { [pscustomobject]@{Printers=@(Get-SfsuPrinterInventory);Error='';Reviewed=$false} }
    catch { [pscustomobject]@{Printers=@();Error=('Printer inventory unavailable: '+$_.Exception.Message);Reviewed=$false} }
}

function Assert-SfsuPrinterCapabilities {
    foreach ($name in @('Get-Printer','Get-PrinterPort','Get-PrintConfiguration','Get-PrinterDriver','Add-Printer','Add-PrinterPort','Add-PrinterDriver','Set-PrintConfiguration')) { $null=Get-Command $name -ErrorAction Stop }
}

function Test-SfsuPrinterIppSupport { (Get-Command Add-Printer -ErrorAction Stop).Parameters.ContainsKey('IppURL') }

function Invoke-SfsuPrinterCommand([string]$Command,[hashtable]$Parameters,$Control) {
    if ($Command -notin @('Add-Printer','Add-PrinterPort','Add-PrinterDriver','Set-PrintConfiguration')) { throw 'Unsupported printer operation.' }
    Test-SfsuMigrationCancellation $Control
    $job=$null;$deadline=[DateTime]::UtcNow.AddMinutes(2)
    try {
        $job=& $Command @Parameters -AsJob -ErrorAction Stop
        while ($job.State -in @('NotStarted','Running','Blocked')) {
            Test-SfsuMigrationCancellation $Control
            if ([DateTime]::UtcNow -gt $deadline) { throw ($Command+' exceeded its two-minute limit. An in-flight Windows printing request may still finish.') }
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
    $severity='INFO';if ($Status -in @('Failed','Conflict','Unavailable','ManualSetup')) { $severity='WARNING' }
    $script:SfsuPrinterResults+=@([pscustomobject]@{Name=$Name;Status=$Status;Details=$Details})
    Write-SfsuLogEvent $Run -StepId printers -Severity $severity -Message ($Name+': '+$Status+'.') -Details $Details
}

function Get-SfsuPrinterKey($Printer) {
    ConvertTo-Json -InputObject @(@('DriverName','PortName','Monitor','Address','PortNumber','Protocol','LprQueue','LprByteCounting','DeviceURL','IppURL','DeviceUUID','ConnectionType','Color','DuplexingMode','PaperSize','Collate') | ForEach-Object { (Get-SfsuPrinterProperty $Printer $_).ToLowerInvariant() }) -Compress
}

function Assert-SfsuSavedPrinter($Printer) {
    foreach ($field in @('Name','DriverName','PortName','Monitor','Address','PortNumber','Protocol','LprQueue','LprByteCounting','DeviceURL','IppURL','DeviceUUID','EndpointError','ConnectionType','Color','DuplexingMode','PaperSize','Collate','DefaultsError','Type','Kind','Reason')) {
        if (-not $Printer.PSObject.Properties[$field] -or $Printer.$field -isnot [string] -or $Printer.$field.Length -gt 4096 -or $Printer.$field -match '[\x00-\x1f]') { throw ('Invalid saved printer field: '+$field) }
    }
    if (-not $Printer.Name -or -not $Printer.DriverName -or -not $Printer.PortName -or $Printer.Kind -notin @('Hardware','Review') -or $Printer.Type -ne 'Local' -or (Test-SfsuSoftwarePrinter $Printer)) { throw 'Invalid or excluded saved printer.' }
    if ($Printer.ConnectionType -notin @('TCPIP','IPP','WSD','Local','Unknown')) { throw 'Unrecognized printer connection type.' }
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

function Save-SfsuPrinterCapture($Reviews,$Backups,$Run,$Control) {
    $script:SfsuPrinterResults=@()
    $review=$null;if ($Reviews[0].PSObject.Properties['PrinterReview']) { $review=$Reviews[0].PrinterReview }
    if ($null -eq $review) { return $false }
    $warning=$false
    try {
        if (-not $review.Reviewed) { throw 'Printer selection was not reviewed.' }
        if ($review.Error) { throw $review.Error }
        $selected=@($review.Printers | Where-Object Selected);$captured=@();$names=@{}
        foreach ($printer in @($review.Printers | Where-Object { -not $_.Selected })) { Write-SfsuPrinterResult $Run $printer.Name Excluded $printer.Reason }
        $inventory=@();if ($selected.Count) { $inventory=@(Get-SfsuPrinterInventory) }
        foreach ($printer in $selected) {
            Test-SfsuMigrationCancellation $Control
            try {
                Assert-SfsuSavedPrinter $printer
                if ($names.ContainsKey($printer.Name)) { throw 'Duplicate selected printer name.' };$names[$printer.Name]=$true
                $current=@($inventory | Where-Object Name -eq $printer.Name)
                if ($current.Count -ne 1 -or (Get-SfsuPrinterKey $printer) -cne (Get-SfsuPrinterKey $current[0])) { throw 'Printer changed since review; refresh and select it again.' }
                $captured+=@($printer)
                Write-SfsuPrinterResult $Run $printer.Name Captured
                if ($printer.ConnectionType -in @('TCPIP','IPP','WSD') -and -not $printer.Address) {
                    $warning=$true;Write-SfsuPrinterResult $Run $printer.Name Unavailable ('Network endpoint was not captured. Port: '+$printer.PortName+'. '+$printer.EndpointError)
                }
                if ($printer.DefaultsError) { $warning=$true;Write-SfsuPrinterResult $Run $printer.Name Unavailable $printer.DefaultsError }
            } catch { if ($_.Exception -is [OperationCanceledException]) { throw };$warning=$true;Write-SfsuPrinterResult $Run $printer.Name Failed $_.Exception.Message }
        }
        $status='NotSelected';if ($selected.Count) { $status='Captured';if ($warning) { $status='CapturedWithWarnings' };if (-not $captured.Count) { $status='Failed' } }
        $json=ConvertTo-Json -InputObject ([ordered]@{Version=2;Printers=@($captured)}) -Depth 6
        $sha=[Security.Cryptography.SHA256]::Create()
        try { $expectedHash=[BitConverter]::ToString($sha.ComputeHash(([Text.UTF8Encoding]::new($false)).GetBytes($json))).Replace('-','') }
        finally { $sha.Dispose() }
        foreach ($backup in $Backups) {
            Test-SfsuMigrationCancellation $Control
            try {
                $metadata=@{Version=2;Status=$status;Sha256=''}
                if ($captured.Count) {
                    $folder=Join-Path $backup.Path 'Printers';[Sfsu.SafeFiles]::ReserveDirectory($folder)
                    $file=Join-Path $folder 'connections.json';Write-SfsuAtomicText $file $json
                    $metadata.Sha256=$expectedHash
                    if ((Get-FileHash -LiteralPath $file -Algorithm SHA256 -ErrorAction Stop).Hash -cne $expectedHash) { throw 'Saved printer inventory differs from the captured connection details.' }
                    $probe=[pscustomobject]@{Path=$backup.Path;Manifest=[pscustomobject]@{Printers=[pscustomobject]$metadata}}
                    if (@(Get-SfsuSavedPrinters $probe).Count -ne $captured.Count) { throw 'Saved printer inventory verification failed.' }
                }
                $backup.Manifest['Printers']=$metadata;Save-SfsuEngineManifest $backup.Path $backup.Manifest
            } catch {
                if ($_.Exception -is [OperationCanceledException]) { throw }
                $warning=$true;Write-SfsuPrinterResult $Run 'Printer inventory save' Failed $_.Exception.Message
                $backup.Manifest['Printers']=@{Version=2;Status='Failed';Sha256=''};Save-SfsuEngineManifest $backup.Path $backup.Manifest
            }
        }
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { throw }
        $warning=$true;Write-SfsuPrinterResult $Run 'Printer capture' Failed $_.Exception.Message
        foreach ($backup in $Backups) { $backup.Manifest['Printers']=@{Version=2;Status='Failed';Sha256=''};Save-SfsuEngineManifest $backup.Path $backup.Manifest }
    }
    $warning
}

function Get-SfsuSavedPrinters($Plan) {
    if (-not $Plan.Manifest.PSObject.Properties['Printers']) { return }
    $data=$Plan.Manifest.Printers
    if ($data.Version -ne 2) { throw 'Earlier printer-test archives are unsupported. Employee data can still be restored; set up those printers manually or capture a new inventory.' }
    if ($data.Status -notin @('Captured','CapturedWithWarnings','NotSelected','Pending','Failed')) { throw 'Unrecognized saved printer capture status.' }
    if ($data.Status -notin @('Captured','CapturedWithWarnings')) { return }
    if ($data.Sha256 -notmatch '^[a-fA-F0-9]{64}$') { throw 'Missing printer inventory hash.' }
    $file=Join-Path $Plan.Path 'Printers/connections.json';$guard=Enter-SfsuPathGuard $file;$stream=$null;$reader=$null;$sha=$null
    try {
        $stream=[Sfsu.SafeFiles]::Open($file,$false,$false)
        if ($stream.Length -gt 512KB) { throw 'Printer inventory exceeds its size limit.' }
        $sha=[Security.Cryptography.SHA256]::Create();$hash=[BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','')
        if ($hash -cne $data.Sha256) { throw 'The saved printer inventory changed or is damaged.' }
        $stream.Position=0;$reader=New-Object IO.StreamReader($stream);$package=ConvertFrom-Json ($reader.ReadToEnd()) -ErrorAction Stop
        if ($package.Version -ne 2 -or @($package.Printers).Count -eq 0 -or @($package.Printers).Count -gt 200) { throw 'Invalid printer inventory version or count.' }
        $names=@{}
        foreach ($printer in @($package.Printers)) {
            # Interpret the Windows protocol enum from earlier version-two
            # inventories after checking the original file hash. No file is changed.
            if ($printer.PSObject.Properties['Protocol'] -and $printer.Protocol -is [string]) { $printer.Protocol=ConvertTo-SfsuPrinterProtocol $printer.Protocol }
            if ((Get-SfsuPrinterProperty $printer ConnectionType) -eq 'Unknown' -and (Get-SfsuPrinterProperty $printer Monitor) -match 'TCP' -and
                (Get-SfsuPrinterProperty $printer Address) -and (Get-SfsuPrinterProperty $printer Protocol) -in @('1','2')) {
                $printer.ConnectionType='TCPIP';$printer.Kind='Hardware';$printer.Reason=''
            }
            Assert-SfsuSavedPrinter $printer
            if ($names.ContainsKey($printer.Name)) { throw 'Duplicate saved printer name.' }
            $names[$printer.Name]=$true;$printer
        }
    } finally { if ($reader) { $reader.Dispose() } elseif ($stream) { $stream.Dispose() };if ($sha) { $sha.Dispose() };$guard.Dispose() }
}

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
    if ($Actual.Kind -notin @('Hardware','Review') -or -not $Expected.Address -or $Actual.Address -ine $Expected.Address -or -not (Test-SfsuPrinterDefaults $Actual $Expected)) { return $false }
    if ($Actual.DriverName -ieq 'Microsoft IPP Class Driver' -and $Actual.ConnectionType -eq 'IPP') {
        # An explicit IPP resource path identifies a particular queue, not just a host.
        if ($Expected.IppURL) { return $Actual.IppURL -and ([string](Get-SfsuPrinterUri $Actual.IppURL)) -ceq ([string](Get-SfsuPrinterUri $Expected.IppURL)) }
        return $true
    }
    $Expected.ConnectionType -eq 'TCPIP' -and $Actual.ConnectionType -eq 'TCPIP' -and $Actual.DriverName -ieq $Expected.DriverName -and (Test-SfsuTcpPort $Actual $Expected)
}

function Set-SfsuPrinterDefaults($Printer,$Control) {
    $parameters=@{PrinterName=$Printer.Name}
    foreach ($field in @('Color','Collate')) { if ($Printer.$field) { $parameters[$field]=[bool]::Parse($Printer.$field) } }
    foreach ($field in @('DuplexingMode','PaperSize')) { if ($Printer.$field) { $parameters[$field]=$Printer.$field } }
    if ($parameters.Count -gt 1) { Invoke-SfsuPrinterCommand 'Set-PrintConfiguration' $parameters $Control }
}

function Add-SfsuTcpPrinter($Printer,$Control) {
    if ($Printer.ConnectionType -ne 'TCPIP' -or -not $Printer.Address -or $Printer.DriverName -ieq 'Microsoft IPP Class Driver') { throw 'No supported TCP/IP fallback is recorded. Manual setup is needed.' }
    $ports=@(Get-SfsuPrinterPorts | Where-Object PortName -eq $Printer.PortName)
    if ($ports.Count -and ($ports.Count -ne 1 -or -not (Test-SfsuTcpPort $ports[0] $Printer))) { throw 'An existing destination port has different settings; it was preserved.' }
    $environment=switch ((Get-SfsuMigrationHost).Architecture) { amd64 { 'Windows x64' };arm64 { 'Windows ARM64' };default { throw 'Unsupported destination printer architecture.' } }
    $drivers=@(Get-PrinterDriver -ErrorAction Stop | Where-Object { $_.Name -ieq $Printer.DriverName -and $_.PrinterEnvironment -ieq $environment })
    if ($drivers.Count -eq 0) {
        # Windows resolves this exact model from its destination driver store.
        # No source INF, vendor executable, download or older driver is supplied.
        Invoke-SfsuPrinterCommand 'Add-PrinterDriver' @{Name=$Printer.DriverName;PrinterEnvironment=$environment} $Control
        $drivers=@(Get-PrinterDriver -ErrorAction Stop | Where-Object { $_.Name -ieq $Printer.DriverName -and $_.PrinterEnvironment -ieq $environment })
    }
    if ($drivers.Count -ne 1) { throw 'A matching native-architecture destination driver is unavailable. Install a compatible driver and configure this printer manually.' }
    if (-not $ports.Count) {
        $parameters=@{Name=$Printer.PortName;SNMP=[uint32]0}
        if ($Printer.Protocol -eq '1') { $parameters.PrinterHostAddress=$Printer.Address;$parameters.PortNumber=[uint32]$Printer.PortNumber }
        else { $parameters.LprHostAddress=$Printer.Address;$parameters.LprQueueName=$Printer.LprQueue;$parameters.LprByteCounting=[bool]::Parse($Printer.LprByteCounting) }
        Invoke-SfsuPrinterCommand 'Add-PrinterPort' $parameters $Control
    }
    # Recheck unused ports too, and recheck after creation before attaching a queue.
    $ports=@(Get-SfsuPrinterPorts | Where-Object PortName -eq $Printer.PortName)
    if ($ports.Count -ne 1 -or -not (Test-SfsuTcpPort $ports[0] $Printer)) { throw 'Destination port could not be verified; no queue was attached.' }
    if (@(Get-Printer -ErrorAction Stop | Where-Object Name -eq $Printer.Name).Count) { throw 'A destination queue appeared during setup; it was preserved.' }
    Invoke-SfsuPrinterCommand 'Add-Printer' @{Name=$Printer.Name;DriverName=$Printer.DriverName;PortName=$Printer.PortName} $Control
}

function Restore-SfsuPrinters($Plans,$Run,$Control) {
    $script:SfsuPrinterResults=@();$warning=$false;$savedPlans=@();$configurations=@{};$conflicts=@{};$seen=@{}
    try {
        # Validate the complete selected batch before creating any printer.
        foreach ($plan in $Plans) {
            if (-not $plan.PSObject.Properties['PrinterSelection'] -or $null -eq $plan.PrinterSelection -or @($plan.PrinterSelection).Count -eq 0) { continue }
            try { $saved=@(Get-SfsuSavedPrinters $plan) }
            catch { $warning=$true;Write-SfsuPrinterResult $Run 'Printer inventory' Failed $_.Exception.Message;continue }
            $savedPlans+=@([pscustomobject]@{Plan=$plan;Printers=$saved})
            foreach ($printer in @($saved | Where-Object { $_.Name -in $plan.PrinterSelection })) {
                $key=Get-SfsuPrinterKey $printer
                if ($configurations.ContainsKey($printer.Name) -and $configurations[$printer.Name] -cne $key) { $conflicts[$printer.Name]=$true }
                $configurations[$printer.Name]=$key
            }
        }
        foreach ($entry in $savedPlans) {
            foreach ($printer in @($entry.Printers | Where-Object { $_.Name -notin $entry.Plan.PrinterSelection })) { Write-SfsuPrinterResult $Run $printer.Name Excluded 'Not selected for this restore.' }
            foreach ($name in @($entry.Plan.PrinterSelection)) {
                Test-SfsuMigrationCancellation $Control
                if ($seen.ContainsKey($name)) { continue };$seen[$name]=$true
                if ($conflicts.ContainsKey($name)) { $warning=$true;Write-SfsuPrinterResult $Run $name Conflict 'Selected backups contain different connection details or defaults; no version was applied.';continue }
                $matches=@($entry.Printers | Where-Object Name -eq $name)
                if ($matches.Count -ne 1) { $warning=$true;Write-SfsuPrinterResult $Run $name Failed 'Printer is not in the saved selection.';continue }
                $printer=$matches[0]
                try {
                    Set-SfsuMigrationProgress $Control ('Configuring '+$name)
                    $existing=@(Get-SfsuPrinterInventory | Where-Object Name -eq $name)
                    if ($existing.Count) {
                        if ($existing.Count -eq 1 -and (Test-SfsuPrinterEquivalent $existing[0] $printer)) { Write-SfsuPrinterResult $Run $name Reused 'Existing connection and available basic defaults match.';continue }
                        $warning=$true;Write-SfsuPrinterResult $Run $name Conflict 'An existing destination queue has different or unverifiable settings; it was preserved.';continue
                    }
                    if (-not $printer.Address -or $printer.ConnectionType -notin @('TCPIP','IPP','WSD')) {
                        throw ('No supported network endpoint was captured. Manual setup is needed. Saved Address="'+$printer.Address+'"; ConnectionType='+$printer.ConnectionType+'; Protocol='+$printer.Protocol+'; Port='+$printer.PortName+'. '+$printer.EndpointError)
                    }
                    $ippError=''
                    if (Test-SfsuPrinterIppSupport) {
                        $target=$printer.Address;if ($printer.IppURL) { $target=$printer.IppURL }
                        try {
                            # Directed discovery lets Windows negotiate IPP support. Never
                            # attach the IPP Class Driver to an arbitrary RAW/WSD port.
                            Invoke-SfsuPrinterCommand 'Add-Printer' @{Name=$name;IppURL=$target} $Control
                        } catch { if ($_.Exception -is [OperationCanceledException]) { throw };$ippError=$_.Exception.Message }
                        $created=@(Get-SfsuPrinterInventory | Where-Object Name -eq $name)
                        if ($created.Count) {
                            if ($created.Count -ne 1 -or $created[0].DriverName -ine 'Microsoft IPP Class Driver' -or $created[0].ConnectionType -ne 'IPP' -or $created[0].Address -ine $printer.Address) { throw 'IPP discovery left a queue that could not be verified. It was preserved for manual setup.' }
                            if ($ippError) { throw ('IPP setup did not finish cleanly; the resulting queue was preserved. '+$ippError) }
                        } elseif (-not $ippError) { $ippError='Windows did not return a discoverable IPP queue.' }
                    } else { $ippError='This Windows PrintManagement module has no IppURL support.' }
                    if ($ippError) {
                        Write-SfsuLogEvent $Run -StepId printers -Message ($name+': using destination TCP/IP driver fallback.') -Details $ippError
                        Add-SfsuTcpPrinter $printer $Control
                    }
                    Set-SfsuPrinterDefaults $printer $Control
                    $after=@(Get-SfsuPrinterInventory | Where-Object Name -eq $name)
                    if ($after.Count -ne 1 -or -not (Test-SfsuPrinterEquivalent $after[0] $printer)) { throw 'The resulting endpoint, destination driver or basic defaults could not be verified. The queue was preserved for manual setup.' }
                    Write-SfsuPrinterResult $Run $name Configured ('Connection and available basic defaults verified; destination driver: '+$after[0].DriverName+'.')
                } catch {
                    if ($_.Exception -is [OperationCanceledException]) { throw }
                    $warning=$true;Write-SfsuPrinterResult $Run $name ManualSetup $_.Exception.Message
                }
            }
        }
    } catch { if ($_.Exception -is [OperationCanceledException]) { throw };$warning=$true;Write-SfsuPrinterResult $Run 'Printer restore' Failed $_.Exception.Message }
    $warning
}
