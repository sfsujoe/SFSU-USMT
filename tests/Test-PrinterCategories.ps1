param([string]$Scripts)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$fail=0;$pass=0
function Check($cond,[string]$msg){ if($cond){$script:pass++}else{$script:fail++;Write-Host "FAIL: $msg"} }
Add-Type -TypeDefinition @"
namespace Sfsu { public static class SafeFiles {
 public static void ReserveDirectory(string p){ if(System.IO.Directory.Exists(p)) throw new System.IO.IOException("exists"); System.IO.Directory.CreateDirectory(p);} 
 public static System.IO.FileStream Open(string p,bool w,bool c){ return w? new System.IO.FileStream(p,c?System.IO.FileMode.CreateNew:System.IO.FileMode.Open,System.IO.FileAccess.ReadWrite): new System.IO.FileStream(p,System.IO.FileMode.Open,System.IO.FileAccess.Read);} } }
"@
function Write-SfsuLogEvent { param($Run,$StepId,$Severity='INFO',$Message,$Details) $script:Log+=@("$Severity $Message $Details") }
function Test-SfsuMigrationCancellation($c){}
function Set-SfsuMigrationProgress($c,$m){}
function Get-SfsuMigrationHost { [pscustomobject]@{Architecture='amd64'} }
function Enter-SfsuPathGuard($p){ [pscustomobject]@{} | Add-Member ScriptMethod Dispose {} -PassThru }
function Write-SfsuAtomicText($p,$t){ [IO.File]::WriteAllText($p,$t,[Text.UTF8Encoding]::new($false)) }
function Save-SfsuEngineManifest($p,$d){ $script:Manifest=$d }
. (Join-Path $Scripts 'Sfsu.Printers.ps1')
$script:Log=@()

# --- Source inventory (mocked Windows cmdlets) ---
$script:Printers=@(
 [pscustomobject]@{Name='RICOH MP C307';DriverName='RICOH MP C307 PCL 6';PortName='IP_10.0.0.5';Type='Local'},
 [pscustomobject]@{Name='Xerox VersaLink';DriverName='Microsoft IPP Class Driver';PortName='WSD-abc';Type='Local'},
 [pscustomobject]@{Name='HP USB';DriverName='HP LaserJet';PortName='USB001';Type='Local'},
 [pscustomobject]@{Name='Old Kyocera';DriverName='Kyocera Classic';PortName='WSD-def';Type='Local'},
 [pscustomobject]@{Name='Microsoft Print to PDF';DriverName='Microsoft Print To PDF';PortName='PORTPROMPT:';Type='Local'},
 [pscustomobject]@{Name='\\srv\q1';DriverName='Xerox GPD';PortName='\\srv\q1';Type='Connection'})
$script:Ports=@(
 [pscustomobject]@{Name='IP_10.0.0.5';PortMonitor='TCPMON.DLL';Description='Standard TCP/IP Port';PrinterHostAddress='10.0.0.5';PortNumber=9100;Protocol='RAW'},
 [pscustomobject]@{Name='WSD-abc';PortMonitor='WSD Port Monitor';Description='IPP Port'},
 [pscustomobject]@{Name='USB001';PortMonitor='USB Monitor';Description='Virtual printer port for USB'},
 [pscustomobject]@{Name='WSD-def';PortMonitor='WSD Port Monitor';Description='WSD Port';DeviceUUID='urn:uuid:11111111-2222-3333-4444-555555555555'},
 [pscustomobject]@{Name='PORTPROMPT:';PortMonitor='Local Port';Description='Local Port'})
function Get-Printer { $script:Printers }
function Get-PrinterPort { $script:Ports }
function Get-CimInstance { @() }
function Get-PrintConfiguration { param($PrinterName) [pscustomobject]@{Color=$true;DuplexingMode='TwoSidedLongEdge';PaperSize='Letter';Collate=$true} }
function Get-SfsuIppQueueUri($n){ throw 'The IPP queue URI API is unavailable on this Windows version.' }
function Get-SfsuWsdLocation($u){ '' }
$driverRoot=Join-Path ([IO.Path]::GetTempPath()) ('drv'+[guid]::NewGuid().ToString('N'));New-Item -ItemType Directory $driverRoot | Out-Null
'[Version]' | Set-Content (Join-Path $driverRoot 'kyo.inf');New-Item -ItemType Directory (Join-Path $driverRoot 'amd64') | Out-Null;'bin' | Set-Content (Join-Path $driverRoot 'amd64/kyo.dll')
function Get-SfsuPrinterDriverSource($n,$e){
  if($n -eq 'Kyocera Classic'){ $f=@(Get-ChildItem -LiteralPath $driverRoot -Recurse -File); return [pscustomobject]@{Folder=$driverRoot;Inf='kyo.inf';Files=$f;Size=10} }
  throw 'Inbox Windows driver; the destination provides its own.' }

$review=Get-SfsuPrinterReview
Check (-not $review.Error) ("review error: "+$review.Error)
$by=@{};foreach($p in $review.Printers){$by[$p.Name]=$p}
Check ($by['RICOH MP C307'].ConnectionType -eq 'TCPIP' -and $by['RICOH MP C307'].Kind -eq 'Hardware') 'RICOH TCPIP'
Check ($by['Xerox VersaLink'].ConnectionType -eq 'IPP' -and -not $by['Xerox VersaLink'].Address) 'Xerox IPP no address'
Check (Test-SfsuPrinterNeedsAddress $by['Xerox VersaLink']) 'Xerox needs address'
Check ($by['HP USB'].Kind -eq 'PlugAndPlay' -and -not $by['HP USB'].Selected) 'USB plug and play'
Check ($by['Microsoft Print to PDF'].Kind -eq 'Software') 'software'
Check ($by['\\srv\q1'].Kind -eq 'Connection') 'connection'
Check ($by['Old Kyocera'].ConnectionType -eq 'WSD') 'kyocera WSD'

# Technician types addresses
$by['Xerox VersaLink'].ManualAddress='10.0.0.7'
$by['Old Kyocera'].ManualAddress='kyocera.example.edu'
$review.Reviewed=$true
$backupPath=Join-Path ([IO.Path]::GetTempPath()) ('bk'+[guid]::NewGuid().ToString('N'));New-Item -ItemType Directory $backupPath | Out-Null
$backup=[pscustomobject]@{Path=$backupPath;Manifest=@{Engine=@{SourceSid='S-1-5-21-1'}}}
$reviews=@([pscustomobject]@{PrinterReview=$review;Profile=[pscustomobject]@{ProfileSid='S-1-5-21-1'};UserPrinters=[pscustomobject]@{Connections=@('\\srv\q2');DefaultPrinter='RICOH MP C307';Error=''}})
$warn=Save-SfsuPrinterCapture $reviews @($backup) $null $null
Check (-not $warn) ('capture warned: '+($script:Log -join ' | '))
$meta=$script:Manifest.Printers
Check ($meta.Version -eq 3 -and $meta.Status -eq 'Captured') ('meta '+($meta|ConvertTo-Json -Depth 4))
$plan=[pscustomobject]@{Path=$backupPath;Manifest=[pscustomobject]@{Printers=($meta|ConvertTo-Json -Depth 6|ConvertFrom-Json)};DisplayName='Employee A';PrinterSelection=@('RICOH MP C307','Xerox VersaLink','Old Kyocera')}
$pkg=Get-SfsuSavedPrinterPackage $plan
Check ($pkg.Printers.Count -eq 3) 'three saved printers'
Check ($pkg.Reminders.Count -eq 1 -and $pkg.Reminders[0].Name -eq 'HP USB') 'usb reminder'
Check ($pkg.Drivers.Count -eq 1 -and $pkg.Drivers[0].Name -eq "Kyocera Classic") ("kyocera driver package saved: "+($script:Log -join " || "))
$x=$pkg.Printers | Where-Object Name -eq 'Xerox VersaLink'
Check ($x.Address -eq '10.0.0.7' -and $x.AddressSource -eq 'Technician') 'technician address saved'
Check ((Get-SfsuIppCandidates $x)[0] -eq 'http://10.0.0.7:631/ipp/print') 'ipp candidate url'
$k=$pkg.Printers | Where-Object Name -eq 'Old Kyocera'
$fb=Get-SfsuFallbackConnection $k
Check ($fb.PortName -eq 'IP_kyocera.example.edu' -and $fb.PortNumber -eq '9100' -and $fb.ConnectionType -eq 'TCPIP') 'fallback raw 9100'

# --- Destination restore (mocked) ---
$script:Printers=@();$script:Ports=@();$script:Drivers=@();$script:Staged=@()
function Get-PrinterDriver { $script:Drivers }
function Test-SfsuPrinterIppSupport { $true }
function Test-SfsuIppEndpoint($u,$ms=0){ $true }
function Test-SfsuPrinterReachable($a,$p,$ms=0){ ($a -eq '10.0.0.7' -and $p -eq 631) -or ($a -eq '10.0.0.5' -and $p -eq 9100) }
function Install-SfsuSavedDriverPackage($Package,$Driver,$Control){ $script:Staged+=$Driver.Name;$script:StoreHas=$Driver.Name }
function Invoke-SfsuPrinterCommand([string]$Command,[hashtable]$Parameters,$Control){
  switch($Command){
   'Add-Printer' { if($Parameters.ContainsKey('IppURL')){ $u=[Uri]$Parameters.IppURL; if($u.Host -eq '10.0.0.7'){ $script:Ports+=[pscustomobject]@{Name='IPP_x';PortMonitor='IPP';Description='IPP Port';IppURL=$Parameters.IppURL};$script:Printers+=[pscustomobject]@{Name=$Parameters.Name;DriverName='Microsoft IPP Class Driver';PortName='IPP_x';Type='Local'} } else { throw 'not ipp' } }
                   else { $script:Printers+=[pscustomobject]@{Name=$Parameters.Name;DriverName=$Parameters.DriverName;PortName=$Parameters.PortName;Type='Local'} } }
   'Add-PrinterPort' { $script:Ports+=[pscustomobject]@{Name=$Parameters.Name;PortMonitor='TCPMON.DLL';Description='Standard TCP/IP Port';PrinterHostAddress=$Parameters.PrinterHostAddress;PortNumber=$Parameters.PortNumber;Protocol='RAW'} }
   'Add-PrinterDriver' { if($Parameters.Name -eq 'RICOH MP C307 PCL 6' -or $script:StoreHas -eq $Parameters.Name){ $script:Drivers+=[pscustomobject]@{Name=$Parameters.Name;PrinterEnvironment='Windows x64'} } else { throw 'not in store' } }
   'Set-PrintConfiguration' { }
  } }
$script:Log=@()
$warn=Restore-SfsuPrinters @($plan) $null $null
$r=@{};foreach($i in $script:SfsuPrinterResults){ $r[$i.Name]=$i }
Check ($r['Xerox VersaLink'].Status -eq 'Configured' -and $r['Xerox VersaLink'].Details -match 'driverless IPP') ('xerox: '+$r['Xerox VersaLink'].Status+' '+$r['Xerox VersaLink'].Details)
Check ($r['RICOH MP C307'].Status -eq 'Configured' -and $r['RICOH MP C307'].Details -match 'RAW/LPR') ('ricoh: '+$r['RICOH MP C307'].Status+' '+$r['RICOH MP C307'].Details)
Check ($r['Old Kyocera'].Status -eq 'Configured' -and $r['Old Kyocera'].Details -match 'saved source package' -and $script:Staged -contains 'Kyocera Classic') ('kyocera: '+$r['Old Kyocera'].Status+' '+$r['Old Kyocera'].Details)
Check ($r['HP USB'].Status -eq 'Reminder') 'usb reminder at restore'
Check ($r['\\srv\q2'].Status -eq 'Reminder') 'connection reminder'
Check ($r.ContainsKey('RICOH MP C307') -and @($script:SfsuPrinterResults | Where-Object { $_.Status -eq 'Reminder' -and $_.Details -match 'Default printer' }).Count -eq 1) 'default printer reminder'

# Rerun: everything already exists -> Reused
$warn2=Restore-SfsuPrinters @($plan) $null $null
Check (@($script:SfsuPrinterResults | Where-Object Status -eq 'Reused').Count -eq 3) ('reused: '+(($script:SfsuPrinterResults|ForEach-Object{$_.Name+'='+$_.Status}) -join ', '))

# Unreachable, no driver -> Deferred
$script:Printers=@();$script:Ports=@();$script:Drivers=@();$script:StoreHas=''
function Test-SfsuPrinterReachable($a,$p,$ms=0){ $false }
function Install-SfsuSavedDriverPackage($Package,$Driver,$Control){ throw 'blocked by policy' }
$plan.PrinterSelection=@('Xerox VersaLink','Old Kyocera')
$warn3=Restore-SfsuPrinters @($plan) $null $null
$r=@{};foreach($i in $script:SfsuPrinterResults){ $r[$i.Name]=$i }
Check ($r['Xerox VersaLink'].Status -eq 'Deferred') ('xerox deferred: '+$r['Xerox VersaLink'].Status+' '+$r['Xerox VersaLink'].Details)
Check ($r['Old Kyocera'].Status -eq 'Deferred') ('kyocera deferred: '+$r['Old Kyocera'].Status+' '+$r['Old Kyocera'].Details)
Check ($warn3) 'deferred warns'

# IPP stalls (timeout) -> one attempt only, then RAW fallback with driver
$script:Printers=@();$script:Ports=@();$script:Drivers=@([pscustomobject]@{Name='RICOH MP C307 PCL 6';PrinterEnvironment='Windows x64'});$script:IppCalls=0
function Test-SfsuPrinterReachable($a,$p,$ms=0){ $true }
function Get-Printer { param([string]$ErrorAction) $script:Printers }
$origInvoke=${function:Invoke-SfsuPrinterCommand}
function Invoke-SfsuPrinterCommand([string]$Command,[hashtable]$Parameters,$Control,[int]$TimeoutSeconds=120){
  if($Command -eq 'Add-Printer' -and $Parameters.ContainsKey('IppURL')){ $script:IppCalls++; throw [TimeoutException]'Add-Printer exceeded its 90-second limit.' }
  if($Command -eq 'Add-PrinterPort' -and $Parameters.ContainsKey('SNMP')){ throw 'One or more specified parameters for this operation has an invalid value.' }
  & $origInvoke $Command $Parameters $Control }
function Start-Sleep { param($Seconds,$Milliseconds) }
$plan.PrinterSelection=@('RICOH MP C307')
$warn4=Restore-SfsuPrinters @($plan) $null $null
$r=@{};foreach($i in $script:SfsuPrinterResults){ $r[$i.Name]=$i }
Check ($script:IppCalls -eq 1) ("one IPP attempt after timeout: "+$script:IppCalls)
Check ($r['RICOH MP C307'].Status -eq 'Configured' -and $r['RICOH MP C307'].Details -match 'RAW/LPR') ('timeout fallback: '+$r['RICOH MP C307'].Status+' '+$r['RICOH MP C307'].Details)

# IPP port 631 and RAW 9100 filtered, IPPS on 443 reachable -> driverless IPP on https://host/ipp/print
Check ((Get-SfsuIppCandidates $x) -contains 'https://10.0.0.7/ipp/print') 'ipps 443 candidate url'
Check ((Get-SfsuIppCandidatePort 'https://10.0.0.7/ipp/print') -eq 443 -and (Get-SfsuIppCandidatePort 'ipps://10.0.0.7/ipp/print') -eq 631 -and (Get-SfsuIppCandidatePort 'ipps://10.0.0.7:631/ipp/print') -eq 631) 'candidate ports'
${function:Invoke-SfsuPrinterCommand}=$origInvoke
$script:Printers=@();$script:Ports=@();$script:Drivers=@();$script:IppTried=@()
function Test-SfsuPrinterReachable($a,$p,$ms=0){ $a -eq '10.0.0.7' -and $p -eq 443 }
function Invoke-SfsuPrinterCommand([string]$Command,[hashtable]$Parameters,$Control,[int]$TimeoutSeconds=120){
  if($Command -eq 'Add-Printer' -and $Parameters.ContainsKey('IppURL')){ $script:IppTried+=$Parameters.IppURL }
  & $origInvoke $Command $Parameters $Control }
$plan.PrinterSelection=@('Xerox VersaLink')
$warn5=Restore-SfsuPrinters @($plan) $null $null
$r=@{};foreach($i in $script:SfsuPrinterResults){ $r[$i.Name]=$i }
Check ($r['Xerox VersaLink'].Status -eq 'Configured' -and $r['Xerox VersaLink'].Details -match 'https://10\.0\.0\.7/ipp/print') ('ipps 443: '+$r['Xerox VersaLink'].Status+' '+$r['Xerox VersaLink'].Details)
Check ($script:IppTried.Count -eq 1 -and $script:IppTried[0] -eq 'https://10.0.0.7/ipp/print') ('only the reachable candidate was tried: '+($script:IppTried -join ', '))

# Nothing reachable -> Deferred message names the address and ports tried
$script:Printers=@();$script:Ports=@()
function Test-SfsuPrinterReachable($a,$p,$ms=0){ $false }
$warn6=Restore-SfsuPrinters @($plan) $null $null
$r=@{};foreach($i in $script:SfsuPrinterResults){ $r[$i.Name]=$i }
Check ($r['Xerox VersaLink'].Status -eq 'Deferred' -and $r['Xerox VersaLink'].Details -match 'Address 10\.0\.0\.7; ports tried: 443, 631 \(IPP\), 9100') ('deferred details: '+$r['Xerox VersaLink'].Details)

# Version-two compatibility: a v2 record without new fields still loads
$v2=[ordered]@{Version=2;Printers=@([ordered]@{Name='Old';DriverName='D';PortName='IP_1.2.3.4';Monitor='TCPMON.DLL';Address='1.2.3.4';PortNumber='9100';Protocol='RAW';LprQueue='';LprByteCounting='';DeviceURL='';IppURL='';DeviceUUID='';EndpointError='';ConnectionType='Unknown';Color='';DuplexingMode='';PaperSize='';Collate='';DefaultsError='';Type='Local';Kind='Review';Reason=''})}
$p2=Join-Path ([IO.Path]::GetTempPath()) ('v2'+[guid]::NewGuid().ToString('N'));New-Item -ItemType Directory (Join-Path $p2 'Printers') -Force | Out-Null
$j=ConvertTo-Json $v2 -Depth 5;[IO.File]::WriteAllText((Join-Path $p2 'Printers/connections.json'),$j,[Text.UTF8Encoding]::new($false))
$h=(Get-FileHash (Join-Path $p2 'Printers/connections.json') -Algorithm SHA256).Hash
$old=Get-SfsuSavedPrinters ([pscustomobject]@{Path=$p2;Manifest=[pscustomobject]@{Printers=[pscustomobject]@{Version=2;Status='Captured';Sha256=$h}}})
Check (@($old).Count -eq 1 -and $old[0].ConnectionType -eq 'TCPIP' -and $old[0].AddressSource -eq 'Detected') 'v2 compatibility'

"passed=$pass failed=$fail"
if($fail){ exit 1 }
