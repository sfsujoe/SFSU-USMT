# Spooler entry points are substituted. No real device or network operation runs.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repository=Split-Path $PSScriptRoot -Parent
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) };$script:Assertions++ }
function Assert-Throws([scriptblock]$Action,[string]$Message) { $failed=$false;try { &$Action | Out-Null } catch { $failed=$true };Assert-True $failed $Message }
$source=[IO.File]::ReadAllText((Join-Path $repository 'App/Scripts/Sfsu.Engine.Native.cs'))
$begin=$source.IndexOf(' public static class PrinterDiscovery {')
$end=$source.IndexOf(' // Local prevalidation only.',$begin)
if ($begin -lt 0 -or $end -le $begin) { throw 'Native WSD helper boundaries not found.' }
$source=$source.Substring($begin,$end-$begin).Replace('class PrinterDiscovery','class WsdQueryFixture')
$source=$source.Replace('[DllImport("winspool.drv",EntryPoint="OpenPrinterW",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool OpenPort(string name,out IntPtr handle,ref Defaults defaults);',@'
  public static string Mode="success",LastName="",LastCommand="";
  public static int Opens,Queries,Closes;
  public static void Reset(string mode) { Mode=mode;LastName="";LastCommand="";Opens=0;Queries=0;Closes=0; }
  static bool OpenPort(string name,out IntPtr handle,ref Defaults defaults) {
   Opens++;LastName=name;
   if(defaults.Access!=1 || defaults.DataType!=null || defaults.DevMode!=IntPtr.Zero) throw new Exception("Unexpected port open defaults.");
   handle=new IntPtr(42);return true;
  }
'@)
$source=$source.Replace('[DllImport("winspool.drv",EntryPoint="XcvDataW",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool QueryPort(IntPtr handle,string command,IntPtr input,uint inputSize,[Out] byte[] output,uint outputSize,out uint needed,out uint status);',@'
  static bool QueryPort(IntPtr handle,string command,IntPtr input,uint inputSize,byte[] output,uint outputSize,out uint needed,out uint status) {
   Queries++;LastCommand=command;
   if(handle!=new IntPtr(42) || command!="DeviceID" || input!=IntPtr.Zero || inputSize!=0) throw new Exception("Unexpected query target or command.");
   needed=0;status=0;
   if(Mode=="denied") { status=5;return true; }
   if(Mode=="oversize") { needed=65538;status=122;return true; }
   if(Mode=="oddsize") { needed=1025;status=122;return true; }
   if(Mode=="nogrowth") { needed=outputSize;status=122;return true; }
   if(Mode=="growing") { needed=outputSize+1024;status=122;return true; }
   if(Mode=="resize" && Queries==1) { needed=2048;status=122;return true; }
   var bytes=Encoding.Unicode.GetBytes("urn:uuid:12345678-1234-1234-1234-123456789abc\0");
   needed=(uint)bytes.Length;Array.Copy(bytes,output,bytes.Length);
   if(Mode=="unterminated") output[needed-2]=65;
   if(Mode=="empty") needed=0;
   return true;
  }
'@)
$source=$source.Replace('[DllImport("winspool.drv",SetLastError=true)] static extern bool ClosePrinter(IntPtr handle);','static bool ClosePrinter(IntPtr handle) { if(handle!=new IntPtr(42)) throw new Exception("Wrong handle closed.");Closes++;return true; }')
if ($source -match 'DllImport|extern ') { throw 'Native entry point not substituted; fixture stopped.' }
$source="using System;using System.ComponentModel;using System.IO;using System.Runtime.InteropServices;using System.Text;using System.Text.RegularExpressions;namespace Sfsu.Tests {"+$source+"}"
Add-Type -TypeDefinition $source
[Sfsu.Tests.WsdQueryFixture]::Reset('success')
$id=[Sfsu.Tests.WsdQueryFixture]::ReadDeviceId('WSD-synthetic-port')
Assert-True ($id -eq 'urn:uuid:12345678-1234-1234-1234-123456789abc') 'A terminated UTF-16 device identity is decoded.'
Assert-True ([Sfsu.Tests.WsdQueryFixture]::LastName -ceq ',XcvPort WSD-synthetic-port' -and [Sfsu.Tests.WsdQueryFixture]::LastCommand -ceq 'DeviceID') 'Only the named local WSD port and read-only DeviceID are queried.'
Assert-True ([Sfsu.Tests.WsdQueryFixture]::Closes -eq 1) 'The query handle closes after success.'
[Sfsu.Tests.WsdQueryFixture]::Reset('resize')
$id=[Sfsu.Tests.WsdQueryFixture]::ReadDeviceId('WSD-synthetic-port')
Assert-True ($id -match '^urn:uuid:' -and [Sfsu.Tests.WsdQueryFixture]::Queries -eq 2 -and [Sfsu.Tests.WsdQueryFixture]::Closes -eq 1) 'Insufficient-buffer status retries with bounded growth.'
foreach ($mode in @('denied','oversize','oddsize','nogrowth','growing','unterminated','empty')) {
    [Sfsu.Tests.WsdQueryFixture]::Reset($mode)
    Assert-Throws { [Sfsu.Tests.WsdQueryFixture]::ReadDeviceId('WSD-synthetic-port') } ('Invalid/service response fails: '+$mode)
    Assert-True ([Sfsu.Tests.WsdQueryFixture]::Closes -eq 1 -and [Sfsu.Tests.WsdQueryFixture]::Queries -le 3) 'Errors close the handle and retries are bounded.'
}
foreach ($port in @('\\server\WSD-remote','WSD-fixture, XcvMonitor Other','IP_192.0.2.1','WSD-../escape','')) {
    [Sfsu.Tests.WsdQueryFixture]::Reset('success')
    Assert-Throws { [Sfsu.Tests.WsdQueryFixture]::ReadDeviceId($port) } 'Nonlocal or malformed port strings are refused.'
    Assert-True ([Sfsu.Tests.WsdQueryFixture]::Opens -eq 0) 'Invalid input is rejected before spooler access.'
}
Write-Output ('PASS: '+$script:Assertions+' WSD-native discovery assertions; spooler calls substituted.')

