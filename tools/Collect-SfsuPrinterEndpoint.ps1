# Standalone Windows PowerShell 5.1 printer endpoint collector.
# Reads only local printer/PnP/registry metadata; creates one new diagnostic JSON.
[CmdletBinding()]
param(
    [string]$PrinterName='*VersaLink C405*',
    [string]$OutputDirectory=''
)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$issues=New-Object 'Collections.Generic.List[string]'
function Read-EndpointField($Object,[string]$Name) {
    if ($Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    $null
}
function Select-EndpointFields($Object,[string[]]$Names) {
    $result=[ordered]@{}
    foreach ($name in $Names) {
        $value=Read-EndpointField $Object $name
        if ($null -ne $value) {
            $values=@($value | Select-Object -First 32 | ForEach-Object {
                $text=[string]$_;$uri=$null
                if ([Uri]::TryCreate($text,[UriKind]::Absolute,[ref]$uri) -and $uri.Scheme -in @('http','https','ipp','ipps')) {
                    $clean=[UriBuilder]::new($uri);$clean.UserName='';$clean.Password='';$clean.Query='';$clean.Fragment='';$text=$clean.Uri.AbsoluteUri
                }
                if ($text.Length -gt 4096) { $text.Substring(0,4096) } else { $text }
            })
            if ($value -is [array]) { $result[$name]=$values } elseif ($values.Count) { $result[$name]=$values[0] }
        }
    }
    [pscustomobject]$result
}
function Read-EndpointRegistry([string]$Key) {
    try {
        if (-not (Test-Path -LiteralPath $Key -ErrorAction Stop)) { return }
        $data=Get-ItemProperty -LiteralPath $Key -ErrorAction Stop
        [pscustomobject]@{Key=$Key;Values=(Select-EndpointFields $data @('Port','Name','FriendlyName','LocationInformation','ContainerID','DeviceInstanceId','PNPDeviceID','DeviceUUID','DeviceURL','DeviceUri','PrinterUri','URI','URL','IppURL','PrinterHostAddress','HostName','IPAddress','RemoteAddress'))}
    } catch { $issues.Add('Registry '+$Key+': '+$_.Exception.Message) }
}
function Read-EndpointPnp([string]$InstanceId) {
    if (-not $InstanceId -or $InstanceId.Length -gt 1024 -or $InstanceId -notmatch '^(?i)(SWD\\(PRINTENUM|IPP|DAF[^\\]*)\\|WSDPRINT\\)' -or $InstanceId -match '[\x00-\x1f]') { return }
    try {
        $properties=@(Get-PnpDeviceProperty -InstanceId $InstanceId -ErrorAction Stop)
        $keep=@(foreach ($property in $properties) {
            $include=[string]$property.KeyName -match '(?i)^(DEVPKEY_)?Device_(ContainerId|BaseContainerId|Parent|LocationInfo|LocationPaths|InstanceId|HardwareIds|FriendlyName)$|^(DEVPKEY_|PKEY_)?PNPX_(GlobalIdentity|XAddrs|IpAddress|AssociatedInstanceId|ServiceAddress)$'
            if (-not $include -and [string]$property.Type -in @('String','StringList')) {
                foreach ($value in @($property.Data)) {
                    $uri=$null;$ip=$null;$candidate=[string]$value
                    if (([Uri]::TryCreate($candidate,[UriKind]::Absolute,[ref]$uri) -and $uri.Scheme -in @('http','https','ipp','ipps')) -or
                        ($candidate -match '[.:]' -and [Net.IPAddress]::TryParse($candidate,[ref]$ip))) { $include=$true }
                }
            }
            if ($include) { $property }
        })
        [pscustomobject]@{InstanceId=$InstanceId;Properties=@($keep | ForEach-Object { Select-EndpointFields $_ @('KeyName','Type','Data') })}
    } catch { $issues.Add('PnP '+$InstanceId+': '+$_.Exception.Message) }
}
function Read-EndpointIppUri([string]$Name) {
    $type=[Windows.Devices.Printers.IppPrintDevice,Windows.Devices.Printers,ContentType=WindowsRuntime]
    if (-not $type.GetMethod('FromPrinterName',[type[]]@([string]))) { throw 'The IPP queue URI API is unavailable on this Windows version.' }
    $device=$type::FromPrinterName($Name)
    if ($null -eq $device -or $null -eq $device.PrinterUri) { throw 'Windows did not expose an IPP URI for this queue.' }
    [string]$device.PrinterUri.AbsoluteUri
}
$queues=@(Get-Printer -ErrorAction Stop | Where-Object Name -like $PrinterName)
if ($queues.Count -ne 1) { throw ('Expected one queue matching "'+$PrinterName+'"; found '+$queues.Count+'. Specify its exact -PrinterName.') }
$queue=$queues[0]
$report=[ordered]@{
    Kind='SfsuPrinterEndpointDiagnostic';Version=2;TimeUtc=[DateTime]::UtcNow.ToString('o')
    Queue=(Select-EndpointFields $queue @('Name','DriverName','PortName','Type','DeviceURL','DeviceUUID','IppURL'))
    Port=@();Win32=@();QueueRegistry=@();QueuePnp=@();ParentPnp=@();IppApi=[pscustomobject]@{Uri='';Error=''};WsdDevices=@();Errors=@()
}
try { $clean=Select-EndpointFields ([pscustomobject]@{Uri=(Read-EndpointIppUri $queue.Name)}) @('Uri');$report.IppApi.Uri=[string]$clean.Uri }
catch { $report.IppApi.Error=$_.Exception.Message }
try { $report.Port=@(Get-PrinterPort -ErrorAction Stop | Where-Object Name -eq $queue.PortName | ForEach-Object { Select-EndpointFields $_ @('Name','PortMonitor','Description','DeviceURL','DeviceUUID','DiscoveryMethod','IppURL','PrinterHostAddress') }) }
catch { $issues.Add('Printer port: '+$_.Exception.Message) }
try { $report.Win32=@(Get-CimInstance -ClassName Win32_Printer -ErrorAction Stop | Where-Object Name -eq $queue.Name | ForEach-Object { Select-EndpointFields $_ @('Name','PNPDeviceID','PortName','DriverName') }) }
catch { $issues.Add('Win32 printer: '+$_.Exception.Message) }
$queueKey='HKLM:\SYSTEM\CurrentControlSet\Control\Print\Printers\'+$queue.Name
$report.QueueRegistry=@(foreach ($key in @($queueKey,($queueKey+'\PnPData'),($queueKey+'\PrinterDriverData'))) { Read-EndpointRegistry $key })
$pnpIds=New-Object 'Collections.Generic.List[string]'
foreach ($item in @($report.Win32)) { foreach ($id in @(Read-EndpointField $item PNPDeviceID)) { if ($id) { $pnpIds.Add([string]$id) } } }
foreach ($item in @($report.QueueRegistry)) {
    foreach ($name in @('DeviceInstanceId','PNPDeviceID')) { foreach ($id in @(Read-EndpointField $item.Values $name)) { if ($id) { $pnpIds.Add([string]$id) } } }
}
try {
    foreach ($node in @(Get-PnpDevice -Class PrintQueue,Printer -ErrorAction Stop | Where-Object FriendlyName -eq $queue.Name)) { $pnpIds.Add([string]$node.InstanceId) }
} catch { $issues.Add('Queue PnP association: '+$_.Exception.Message) }
$report.QueuePnp=@(foreach ($id in @($pnpIds | Select-Object -Unique -First 8)) { Read-EndpointPnp $id })
$seen=@{};foreach ($node in @($report.QueuePnp)) { $seen[$node.InstanceId]=$true }
$pending=@($report.QueuePnp);$parents=New-Object 'Collections.Generic.List[object]'
for ($depth=1;$depth -le 4 -and $pending.Count;$depth++) {
    $next=New-Object 'Collections.Generic.List[object]'
    foreach ($node in $pending) {
        foreach ($property in @($node.Properties | Where-Object KeyName -eq 'DEVPKEY_Device_Parent')) {
            foreach ($id in @($property.Data)) {
                $id=[string]$id
                if ($seen.ContainsKey($id)) { continue };$seen[$id]=$true
                $parent=Read-EndpointPnp $id
                if ($null -ne $parent) {
                    $parents.Add([pscustomobject]@{FromInstanceId=$node.InstanceId;Depth=$depth;Node=$parent;Registry=(Read-EndpointRegistry ('HKLM:\SYSTEM\CurrentControlSet\Enum\'+$id))})
                    $next.Add($parent)
                }
            }
        }
    }
    $pending=@($next.ToArray())
}
$report.ParentPnp=$parents.ToArray()
# Provider entries are candidates only. No friendly-name/IP match is treated as
# an established association; ContainerId/instance/parent evidence is retained.
$providerRoot='HKLM:\SYSTEM\CurrentControlSet\Enum\SWD\DAFWSDProvider'
try {
    if (Test-Path -LiteralPath $providerRoot -ErrorAction Stop) {
        $nodes=@(Get-ChildItem -LiteralPath $providerRoot -ErrorAction Stop | Select-Object -First 33)
        if ($nodes.Count -gt 32) { $issues.Add('WSD provider inventory was limited to the first 32 entries.') }
        $report.WsdDevices=@(foreach ($node in @($nodes | Select-Object -First 32)) {
            [pscustomobject]@{Registry=(Read-EndpointRegistry ($providerRoot+'\'+$node.PSChildName));Pnp=(Read-EndpointPnp ('SWD\DAFWSDProvider\'+$node.PSChildName))}
        })
    }
} catch { $issues.Add('WSD provider inventory: '+$_.Exception.Message) }
$report.Errors=$issues.ToArray()
if (-not $OutputDirectory) { $OutputDirectory=[Environment]::GetFolderPath('DesktopDirectory') }
$OutputDirectory=[IO.Path]::GetFullPath($OutputDirectory)
if (-not [IO.Directory]::Exists($OutputDirectory)) { throw 'The diagnostic output directory does not exist.' }
$file=Join-Path $OutputDirectory ('PrinterEndpoint-'+[DateTime]::Now.ToString('yyyyMMdd-HHmmss')+'-'+[guid]::NewGuid().ToString('N').Substring(0,8)+'.json')
$json=ConvertTo-Json $report -Depth 10
if ($json.Length -gt 1MB) { throw 'Diagnostic output exceeds its size limit.' }
$bytes=([Text.UTF8Encoding]::new($false)).GetBytes($json)
$stream=[IO.File]::Open($file,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
try { $stream.Write($bytes,0,$bytes.Length);$stream.Flush($true) } finally { $stream.Dispose() }
Write-Output ('Printer endpoint diagnostic saved: '+$file)

