# Windows PowerShell 5.1. Standalone lab test for copying data outside user
# profiles with Robocopy instead of USMT. Run it from the real network share:
# permissions are saved in files at backup, changed on the share, then checked after restore.
# It copies only sample files that it creates. It also lists the names of the
# top-level folders that the planned skip rules would choose; it does not copy them.
[CmdletBinding()]
param(
    [ValidateSet('Backup','Restore')][string]$Mode='Backup',
    [ValidatePattern('^[A-Za-z]$')][string]$Drive,
    [switch]$Pause,
    [switch]$FunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$packageRoot=Split-Path $PSScriptRoot -Parent
$script:ReportLines=New-Object 'Collections.Generic.List[string]'
$script:ReportPath=''
$script:SkipExtensions=@('*.exe','*.msi','*.ost','*.tmp')
# Skipped only at the top level of a drive. A folder named Windows inside
# someone's data is still copied.
$script:SkipFolders=@('Windows','Windows.old','Program Files','Program Files (x86)','Program Files (Arm)','ProgramData','Documents and Settings',
    '$Recycle.Bin','RECYCLER','Recycled','System Volume Information','Recovery','PerfLogs','Boot','EFI','Config.Msi','MSOCache','OneDriveTemp',
    '$WinREAgent','$Windows.~BT','$Windows.~WS','$SysReset','$GetCurrent','$UPGRADE.~OS','Windows10Upgrade','ESD','inetpub',
    # Store apps and update caches that Windows keeps on other drives.
    'WindowsApps','WpSystem','WUDownloadCache','DeliveryOptimization',
    # Computer setup, and driver files from the computer's maker.
    '_SMSTaskSequence','SMSTSLog','MININT','Intel','AMD','NVIDIA','Dell','HP','SWSetup')
$script:SkipRootFiles=@('pagefile.sys','hiberfil.sys','swapfile.sys','bootmgr','BOOTNXT','BOOTSECT.BAK','DumpStack.log','DumpStack.log.tmp','sccm-finished.txt')
# A made-up account that stands for a user of the old computer.
$script:OldUser='S-1-5-21-1000000001-1000000002-1000000003-1001'

function Write-TestLine([string]$Text,[string]$Color='Gray') {
    Write-Host $Text -ForegroundColor $Color
    $script:ReportLines.Add($Text)
    if ($script:ReportPath) { [IO.File]::WriteAllLines($script:ReportPath,$script:ReportLines) }
}

function Write-TestResult([string]$Text,[bool]$Passed,[string]$Detail='') {
    Write-TestLine ('  '+$(if ($Passed) { 'PASS' } else { 'FAIL' })+'  '+$Text) $(if ($Passed) { 'Green' } else { 'Red' })
    if ($Detail) { Write-TestLine ('        '+$Detail) }
    $script:Checks.Add([pscustomobject]@{Check=$Text;Passed=$Passed;Detail=$Detail})
}
$script:Checks=New-Object 'Collections.Generic.List[object]'

if (-not ('SfsuTestSecurity' -as [type])) { Add-Type -TypeDefinition @'
using System; using System.ComponentModel; using System.Runtime.InteropServices; using System.Security.AccessControl; using Microsoft.Win32.SafeHandles;
public static class SfsuTestSecurity {
  [StructLayout(LayoutKind.Sequential,Pack=1)] struct Entry { public uint Count; public long Id; public uint Attributes; }
  [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern SafeFileHandle CreateFile(string path,uint access,uint share,IntPtr security,uint mode,uint flags,IntPtr template);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
  [DllImport("advapi32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern bool LookupPrivilegeValue(string system,string name,out long id);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr token,bool disableAll,ref Entry state,int size,IntPtr previous,IntPtr length);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool GetKernelObjectSecurity(SafeFileHandle handle,uint parts,byte[] buffer,int size,out int needed);
  [DllImport("advapi32.dll",SetLastError=true)] static extern bool SetKernelObjectSecurity(SafeFileHandle handle,uint parts,byte[] buffer);
  public static void Enable(string name) {
    IntPtr token; if (!OpenProcessToken(GetCurrentProcess(),0x28,out token)) throw new Win32Exception();
    try {
      Entry entry=new Entry(); entry.Count=1; entry.Attributes=2;
      if (!LookupPrivilegeValue(null,name,out entry.Id)) throw new Win32Exception();
      if (!AdjustTokenPrivileges(token,false,ref entry,0,IntPtr.Zero,IntPtr.Zero)) throw new Win32Exception();
      int error=Marshal.GetLastWin32Error(); if (error!=0) throw new Win32Exception(error);
    } finally { CloseHandle(token); }
  }
  // Backup semantics make Windows honor the backup and restore rights. Links are opened, not followed.
  static SafeFileHandle Open(string path,uint access) {
    SafeFileHandle handle=CreateFile(path.StartsWith(@"\\")?path:@"\\?\"+path,access,7,IntPtr.Zero,3,0x02200000,IntPtr.Zero);
    if (handle.IsInvalid) throw new Win32Exception();
    return handle;
  }
  public static string Read(string path) {
    using (SafeFileHandle handle=Open(path,0x20000)) {
      int size; GetKernelObjectSecurity(handle,5,null,0,out size); if (size==0) throw new Win32Exception();
      byte[] data=new byte[size]; if (!GetKernelObjectSecurity(handle,5,data,size,out size)) throw new Win32Exception();
      return new RawSecurityDescriptor(data,0).GetSddlForm(AccessControlSections.Owner|AccessControlSections.Access);
    }
  }
  public static void Write(string path,string sddl) {
    RawSecurityDescriptor saved=new RawSecurityDescriptor(sddl);
    if (saved.Owner==null || saved.DiscretionaryAcl==null) throw new InvalidOperationException("The saved owner or permissions are missing.");
    saved.SetFlags(saved.ControlFlags|ControlFlags.DiscretionaryAclAutoInheritRequired);
    byte[] data=new byte[saved.BinaryLength]; saved.GetBinaryForm(data,0);
    using (SafeFileHandle handle=Open(path,0xC0000)) { if (!SetKernelObjectSecurity(handle,5,data)) throw new Win32Exception(); }
  }
}
'@ }

function Enable-TestPrivileges {
    # Administrators hold these rights, but Windows leaves them off. They allow
    # reading and writing the permissions of a folder that only its user can open.
    foreach ($name in 'SeBackupPrivilege','SeRestorePrivilege','SeTakeOwnershipPrivilege') { [SfsuTestSecurity]::Enable($name) }
}

function Get-RobocopyOptions {
    # Backup mode reads files whatever their permissions. Permissions are not
    # copied: they are saved in a file instead. No retries, no waiting.
    @('/B','/COPY:DAT','/R:0','/W:0','/XJ','/MT:8','/NP','/BYTES')
}

function Join-TestArguments([string[]]$Values) { @($Values | ForEach-Object { '"'+($_ -replace '(\\+)$','$1$1')+'"' }) -join ' ' }

function Invoke-TestTool([string]$Tool,[string[]]$Values) {
    $text=Join-TestArguments $Values; $script:ReportLines.Add('  Command: '+$Tool+' '+$text)
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=Join-Path $env:SystemRoot ('System32\'+$Tool); $info.Arguments=$text; $info.UseShellExecute=$false; $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$true; $info.RedirectStandardError=$true; $info.RedirectStandardInput=$true
    $process=[Diagnostics.Process]::Start($info)
    try {
        $process.StandardInput.Close(); $output=$process.StandardOutput.ReadToEndAsync(); $errors=$process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) { $process.Kill(); throw ($Tool+' did not finish this small sample within two minutes.') }
        $said=@(($output.Result+"`n"+$errors.Result) -split "`r?`n" | Where-Object { $_.Trim() })
        foreach ($line in $said | Select-Object -First 40) { $script:ReportLines.Add('    '+$line.Trim()) }
        $script:ReportLines.Add('    Exit code: '+$process.ExitCode)
        $process.ExitCode
    } finally { $process.Dispose() }
}

function Invoke-TestRobocopy([string]$Label,[string]$Source,[string]$Target,[string[]]$Options,[string]$Log) {
    $arguments=@($Source,$Target)+$Options+@('/UNILOG:'+$Log)
    $text=Join-TestArguments $arguments
    Write-TestLine ($Label+'...'); $script:ReportLines.Add('  Command: robocopy '+$text)
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=Join-Path $env:SystemRoot 'System32\robocopy.exe'; $info.Arguments=$text; $info.UseShellExecute=$false; $info.CreateNoWindow=$true
    $watch=[Diagnostics.Stopwatch]::StartNew(); $process=[Diagnostics.Process]::Start($info)
    try {
        if (-not $process.WaitForExit(120000)) { $process.Kill(); throw 'Robocopy did not finish this small sample within two minutes.' }
        Write-TestLine ('  Exit code: '+$process.ExitCode+' ('+[Math]::Round($watch.Elapsed.TotalSeconds,1)+' s). Below 8 means no copy failures.')
        $process.ExitCode
    } finally { $process.Dispose() }
}

function Get-ItemSecurity([string]$Path) { New-Object Security.AccessControl.RawSecurityDescriptor([SfsuTestSecurity]::Read($Path)) }

function Get-ItemOwner([string]$Path) { (Get-ItemSecurity $Path).Owner.Value }

function Set-ItemOwner([string]$Path,[string]$Sid) {
    $account=New-Object Security.Principal.SecurityIdentifier($Sid)
    if ([IO.Directory]::Exists($Path)) { $acl=New-Object Security.AccessControl.DirectorySecurity; $acl.SetOwner($account); [IO.Directory]::SetAccessControl($Path,$acl) }
    else { $acl=New-Object Security.AccessControl.FileSecurity; $acl.SetOwner($account); [IO.File]::SetAccessControl($Path,$acl) }
}

function Get-TestAccess([string]$Path) {
    # Who can do what, whether each entry is inherited or not.
    try {
        $rules=@((Get-ItemSecurity $Path).DiscretionaryAcl | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.SecurityIdentifier.Value,$_.AccessMask,$_.AceType,([int]$_.AceFlags -band 15) } | Sort-Object -Unique)
        $rules -join ';'
    } catch { 'Unreadable: '+$_.Exception.Message }
}

function Get-TestState([string]$Root,[string[]]$Names) {
    foreach ($name in $Names) {
        $path=if ($name) { Join-Path $Root $name } else { $Root }
        $owner=try { Get-ItemOwner $path } catch { 'Unreadable' }
        [pscustomobject]@{Name=$name;Rules=(Get-TestAccess $path);Owner=$owner}
    }
}

function Set-SampleAccess([string]$Path,[object[]]$Entries,[bool]$Protect) {
    $folder=[IO.Directory]::Exists($Path); $inherit='None'; $acl=New-Object Security.AccessControl.FileSecurity
    if ($folder) { $inherit='ContainerInherit,ObjectInherit'; $acl=New-Object Security.AccessControl.DirectorySecurity }
    $acl.SetAccessRuleProtection($Protect,$false)
    foreach ($entry in $Entries) {
        $account=New-Object Security.Principal.SecurityIdentifier($entry[0])
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($account,$entry[1],$inherit,'None','Allow')))
    }
    if ($folder) { [IO.Directory]::SetAccessControl($Path,$acl) } else { [IO.File]::SetAccessControl($Path,$acl) }
}

function New-TestSample([string]$Root) {
    $keep=@('same-name.txt','script.ps1',"Sub folder\Joe's files\deep file.txt",'Windows\keep.txt','Program Files\keep.txt','Read only\report.txt','Private\private.txt','Extra entry\old account.txt')
    $skip=@('setup.exe','INSTALL.MSI','mail.ost','scratch.tmp','Sub folder\nested.exe')
    foreach ($name in $keep+$skip) {
        $path=Join-Path $Root $name; [void][IO.Directory]::CreateDirectory((Split-Path $path -Parent))
        [IO.File]::WriteAllText($path,('Robocopy sample '+$name+' '+[guid]::NewGuid().ToString('N')))
    }
    $files=@($keep | ForEach-Object { [pscustomobject]@{Name=$_;Sha256=(Get-FileHash -LiteralPath (Join-Path $Root $_) -Algorithm SHA256).Hash} })
    # The old user owns the main folder and everything in Private.
    foreach ($name in '','Private','Private\private.txt') { Set-ItemOwner $(if ($name) { Join-Path $Root $name } else { $Root }) $script:OldUser }
    # Main folder, Extra entry and one single file: inherited entries plus one of their own.
    # Read only: other users can read. Private: only the old user, not even administrators.
    Set-SampleAccess $Root @(,@('S-1-5-21-1000000001-1000000002-1000000003-1003','Modify')) $false
    Set-SampleAccess (Join-Path $Root 'Extra entry') @(,@('S-1-5-21-1000000001-1000000002-1000000003-1004','ReadAndExecute')) $false
    Set-SampleAccess (Join-Path $Root "Sub folder\Joe's files\deep file.txt") @(,@('S-1-5-21-1000000001-1000000002-1000000003-1004','Modify')) $false
    Set-SampleAccess (Join-Path $Root 'Read only') @(@('S-1-5-18','FullControl'),@('S-1-5-32-544','FullControl'),@('S-1-5-11','ReadAndExecute')) $true
    Set-SampleAccess (Join-Path $Root 'Private') @(,@($script:OldUser,'FullControl')) $true
    $names=New-Object 'Collections.Generic.List[string]'; $names.Add('')
    foreach ($name in $keep) { $part=''; foreach ($piece in $name.Split('\')) { $part=if ($part) { $part+'\'+$piece } else { $piece }; if (-not $names.Contains($part)) { $names.Add($part) } } }
    [pscustomobject]@{Files=$files;Skipped=$skip;Access=@(Get-TestState $Root $names.ToArray())}
}

function Test-CopiedFiles([string]$Label,[string]$Root,$Expected,[string[]]$KeptNames=@()) {
    $missing=@(); $changed=@()
    foreach ($file in @($Expected.Files)) {
        if ($file.Name -in $KeptNames) { continue }
        $path=Join-Path $Root $file.Name
        try { if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -cne $file.Sha256) { $changed+=$file.Name } } catch { $missing+=$file.Name }
    }
    $count=@($Expected.Files).Count-$KeptNames.Count
    Write-TestResult ($Label+': file contents') (-not $missing.Count -and -not $changed.Count) (($count-$missing.Count-$changed.Count).ToString()+' of '+$count+' match.'+$(if ($missing.Count) { ' Missing or unreadable: '+($missing -join ', ')+'.' })+$(if ($changed.Count) { ' Different: '+($changed -join ', ')+'.' }))
    $unwanted=@($Expected.Skipped | Where-Object { [IO.File]::Exists((Join-Path $Root $_)) })
    Write-TestResult ($Label+': .exe, .msi, .ost and .tmp left out') ([IO.Directory]::Exists($Root) -and -not $unwanted.Count) ($unwanted -join ', ')
}

function Compare-TestState([string]$Label,[string]$Root,[object[]]$Expected,[switch]$Quiet) {
    $rules=@(); $owners=@()
    foreach ($entry in $Expected) {
        $actual=Get-TestState $Root @($entry.Name); $shown=if ($entry.Name) { $entry.Name } else { '(main folder)' }
        if ($actual.Rules -cne $entry.Rules) { $rules+=$shown; if (-not $Quiet) { $script:ReportLines.Add('    '+$Label+' / '+$shown+': expected '+$entry.Rules+' / found '+$actual.Rules) } }
        if ($actual.Owner -cne $entry.Owner) { $owners+=$shown; if (-not $Quiet) { $script:ReportLines.Add('    '+$Label+' / '+$shown+': expected owner '+$entry.Owner+' / found '+$actual.Owner) } }
    }
    [pscustomobject]@{Rules=$rules;Owners=$owners;Total=$Expected.Count}
}

function Test-RestoredPermissions([string]$Label,[string]$Root,[object[]]$Expected) {
    $unreadable=@($Expected | Where-Object { $_.Rules.StartsWith('Unreadable') -or $_.Owner -eq 'Unreadable' }).Count
    $result=Compare-TestState $Label $Root $Expected
    Write-TestResult ($Label+': permissions match the backup') (-not $unreadable -and -not $result.Rules.Count) (($result.Total-$result.Rules.Count).ToString()+' of '+$result.Total+' files and folders match.'+$(if ($result.Rules.Count) { ' Different: '+($result.Rules -join ', ')+'.' }))
    Write-TestResult ($Label+': owners match the backup') (-not $unreadable -and -not $result.Owners.Count) (($result.Total-$result.Owners.Count).ToString()+' of '+$result.Total+' match.'+$(if ($result.Owners.Count) { ' Different: '+($result.Owners -join ', ')+'.' }))
}

function Read-PermissionFile([string]$File) {
    # One line per item: its path, a tab, then its owner and permissions (SDDL).
    foreach ($line in [IO.File]::ReadAllLines($File,[Text.Encoding]::Unicode)) { $part=$line.Split("`t"); if ($part.Count -ne 2) { throw 'The saved permissions file is damaged.' }; [pscustomobject]@{Path=$part[0];Sddl=$part[1]} }
}

function Save-TestPermissions([string]$Label,[string]$Item,[string]$File,[object[]]$Expected) {
    # icacls /save cannot read a folder that shuts administrators out, and
    # reports success anyway. Read each item directly and count every failure.
    Write-TestLine ($Label+': saving permissions...')
    $lines=New-Object 'Collections.Generic.List[string]'; $failed=0; $cut=(Split-Path $Item -Parent).TrimEnd('\').Length+1
    $queue=New-Object 'Collections.Generic.Queue[string]'; $queue.Enqueue($Item)
    while ($queue.Count) {
        $path=$queue.Dequeue()
        try {
            $lines.Add($path.Substring($cut)+"`t"+[SfsuTestSecurity]::Read($path))
            if ([IO.Directory]::Exists($path)) {
                foreach ($child in (New-Object IO.DirectoryInfo($path)).GetFileSystemInfos()) {
                    $name=$child.Name; $folder=[bool]($child.Attributes -band [IO.FileAttributes]::Directory)
                    if ($folder -and ($child.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
                    if (-not $folder -and @($script:SkipExtensions | Where-Object { $name -like $_ }).Count) { continue }
                    $queue.Enqueue($child.FullName)
                }
            }
        } catch { $failed++; $script:ReportLines.Add('    Not saved: '+$path+': '+$_.Exception.Message) }
    }
    [IO.File]::WriteAllLines($File,$lines,[Text.Encoding]::Unicode)
    $leaf=Split-Path $Item -Leaf; $have=@(Read-PermissionFile $File | ForEach-Object Path)
    $missing=@($Expected | Where-Object { $_.Rules.StartsWith('Unreadable') -or $(if ($_.Name) { $leaf+'\'+$_.Name } else { $leaf }) -notin $have })
    Write-TestResult ($Label+': permissions and owners saved') (-not $failed -and -not $missing.Count) ($have.Count.ToString()+' of '+$Expected.Count+' items saved. Failures: '+$failed+'.'+$(if ($missing.Count) { ' Missing or unreadable: '+(@($missing | ForEach-Object { if ($_.Name) { $_.Name } else { '(main folder)' } }) -join ', ')+'.' }))
}

function ConvertTo-OwnSddl([string]$Sddl) {
    # Keep exactly the saved entries: make inherited ones the item's own and
    # stop inheriting from the new parent folder.
    if ($Sddl -notmatch '^(O:[^()]*?)D:[A-Z]*(\(.*)$') { return $Sddl }
    $owner=$Matches[1]; $entries=$Matches[2]
    $owner+'D:P'+[regex]::Replace($entries,'\(([A-Z]+);([A-Z]*);',{ param($match) '('+$match.Groups[1].Value+';'+(@($match.Groups[2].Value -split '(..)' | Where-Object { $_ -and $_ -ne 'ID' }) -join '')+';' })
}

function Get-PermissionPlan([string]$File,[string]$OldName,[string]$NewName,[string]$Parent) {
    # Call before copying. Anything already on this computer is left alone.
    foreach ($entry in @(Read-PermissionFile $File)) {
        if ($entry.Path -cne $OldName -and -not $entry.Path.StartsWith($OldName+'\',[StringComparison]::Ordinal)) { throw 'The saved permissions name an unexpected item.' }
        $path=$NewName+$entry.Path.Substring($OldName.Length); $full=Join-Path $Parent $path
        if (Test-Path -LiteralPath $full) { continue }
        $own=($path -ceq $NewName) -or (Test-Path -LiteralPath (Split-Path $full -Parent))
        [pscustomobject]@{Path=$path;Sddl=$(if ($own) { ConvertTo-OwnSddl $entry.Sddl } else { $entry.Sddl })}
    }
}

function Restore-TestPermissions([string]$Label,[object[]]$Plan,[string]$Parent) {
    # Work from the deepest items up, so a closed folder never hides its contents.
    $done=0; $failed=0
    for ($i=$Plan.Count-1; $i -ge 0; $i--) {
        try { [SfsuTestSecurity]::Write((Join-Path $Parent $Plan[$i].Path),$Plan[$i].Sddl); $done++ }
        catch { $failed++; $script:ReportLines.Add('    Not reapplied: '+$Plan[$i].Path+': '+$_.Exception.Message) }
    }
    Write-TestResult ($Label+': saved permissions reapplied without errors') ($done -and -not $failed) ($done.ToString()+' items. Failures: '+$failed+'.')
}

function Edit-BackupCopy([string]$Copy) {
    # Do what a technician does to browse the backup: take ownership and add access.
    $names=@('','Read only','Private','Private\private.txt'); $before=@(Get-TestState $Copy $names)
    $take=Invoke-TestTool 'takeown.exe' @('/F',$Copy,'/R','/A','/D','Y')
    $grant=Invoke-TestTool 'icacls.exe' @($Copy,'/grant','*S-1-5-32-544:(OI)(CI)F','*S-1-5-32-545:(OI)(CI)M','/T','/C','/Q')
    $result=Compare-TestState 'Backup copy' $Copy $before -Quiet
    foreach ($entry in $before) { $script:ReportLines.Add('    Before: '+$entry.Name+' / '+$entry.Owner+' / '+$entry.Rules) }
    foreach ($entry in @(Get-TestState $Copy $names)) { $script:ReportLines.Add('    After: '+$entry.Name+' / '+$entry.Owner+' / '+$entry.Rules) }
    if ($result.Rules.Count) { Write-TestLine ('  Changed permissions on '+$result.Rules.Count+' of '+$result.Total+' sampled items, and owners on '+$result.Owners.Count+'.') }
    else { Write-TestLine ('  NOTE: the share did not accept the permission changes (takeown exit code '+$take+', icacls exit code '+$grant+'). The restore still checks permissions.') 'Yellow' }
    $result.Rules.Count
}

function Get-TestSelection([string]$Letter) {
    $root=$Letter+':\'; $choose=New-Object 'Collections.Generic.List[string]'; $skip=New-Object 'Collections.Generic.List[string]'
    $profiles=@(Get-ChildItem -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' | ForEach-Object { [Environment]::ExpandEnvironmentVariables([string]$_.GetValue('ProfileImagePath')) } | Where-Object { $_ })
    foreach ($item in @(Get-ChildItem -LiteralPath $root -Force | Sort-Object @{Expression={ -not $_.PSIsContainer }},Name)) {
        $reason=''
        if ($item.PSIsContainer) {
            $inside=@($profiles | Where-Object { $_.TrimEnd('\') -ieq $item.FullName -or $_.StartsWith($item.FullName.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) })
            if ($item.Name -in $script:SkipFolders) { $reason='Windows, program or setup folder' }
            elseif (($item.Name -eq 'Users' -and $Letter -eq $env:SystemDrive.Substring(0,1)) -or $inside.Count) { $reason='holds user profiles' }
            elseif ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { $reason='link to another folder' }
            elseif ($packageRoot.StartsWith($item.FullName.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase) -or $packageRoot -ieq $item.FullName) { $reason='holds this toolkit' }
        } else {
            if ($item.Name -in $script:SkipRootFiles) { $reason='Windows or setup file' }
            elseif (@($script:SkipExtensions | Where-Object { $item.Name -like $_ }).Count) { $reason='excluded file type' }
        }
        # Windows marks its own protected items both hidden and system.
        $protected=[IO.FileAttributes]'Hidden,System'
        if (-not $reason -and ($item.Attributes -band $protected) -eq $protected) { $reason='protected Windows item' }
        $text=$item.FullName+$(if ($item.PSIsContainer) { '\' })
        if ($reason) { $skip.Add($text+' ('+$reason+')') } else {
            $owner=try { Get-ItemOwner $item.FullName } catch { 'unknown' }
            try { $owner=(New-Object Security.Principal.SecurityIdentifier($owner)).Translate([Security.Principal.NTAccount]).Value } catch { }
            $choose.Add($text+' (owner: '+$owner+')')
        }
    }
    [pscustomobject]@{Choose=$choose.ToArray();Skip=$skip.ToArray()}
}

function Remove-TestItem([string]$Path) {
    # Delete only items whose name carries this test's unique identifier.
    if ([IO.Path]::GetFileName($Path) -notmatch '^SFSU-RoboTest-[0-9a-f]{8}( \(from [A-Z] drive\)|-in-use|\.txt)?$') { throw ('Refusing to delete an unexpected item: '+$Path) }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    # The Private sample shuts administrators out, so take it back first.
    # Never use icacls /T on a file: it searches the whole drive for that name.
    $take=@('/F',$Path,'/A'); $reset=@($Path,'/reset','/C','/Q')
    if ([IO.Directory]::Exists($Path)) { $take+=@('/R','/D','Y'); $reset+='/T' }
    [void](Invoke-TestTool 'takeown.exe' $take); [void](Invoke-TestTool 'icacls.exe' $reset)
    Remove-Item -LiteralPath $Path -Recurse -Force
}

function Invoke-TestBackup([string]$Results) {
    $system=$env:SystemDrive.Substring(0,1).ToUpperInvariant()
    $candidates=@([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name.Substring(0,1) -ne $system } | ForEach-Object { $_.Name.Substring(0,1).ToUpperInvariant() })
    if ($Drive) { $candidates=@($candidates | Where-Object { $_ -eq $Drive }) }
    if (-not $candidates.Count) { throw 'No second fixed drive was found. Run the backup on the source computer that has one.' }
    $letter=$candidates[0]; $id=[guid]::NewGuid().ToString('N').Substring(0,8); $name='SFSU-RoboTest-'+$id
    $second=$letter+':\'+$name; $first=$env:SystemDrive+'\'+$name; $loose=$first+'.txt'; $busy=$second+'-in-use'

    Write-TestLine ''; Write-TestLine 'What the skip rules would choose on this computer (names only, nothing is copied)' 'Cyan'
    foreach ($item in @($system)+$candidates) {
        $selection=Get-TestSelection $item
        Write-TestLine ('  '+$item+': would copy '+$selection.Choose.Count+' top-level items and skip '+$selection.Skip.Count+'.')
        foreach ($line in $selection.Choose) { Write-TestLine ('    copy  '+$line) }
        foreach ($line in $selection.Skip) { $script:ReportLines.Add('    skip  '+$line) }
    }

    $lock=$null
    try {
        Write-TestLine ''; Write-TestLine 'Copying sample data' 'Cyan'
        foreach ($path in @($second,$first,$busy)) { [void][IO.Directory]::CreateDirectory($path) }
        $record=[ordered]@{Version=3;Id=$id;SourceComputer=$env:COMPUTERNAME;SourceDrive=$letter;SystemDrive=$system;Name=$name;Second=(New-TestSample $second);First=(New-TestSample $first);LooseSha256='';Loose=$null;CopiesChanged=0;FromShare=$script:FromShare}
        [IO.File]::WriteAllText($loose,'Loose file at the root of the drive '+$id); $record.LooseSha256=(Get-FileHash -LiteralPath $loose -Algorithm SHA256).Hash
        Set-ItemOwner $loose $script:OldUser; Set-SampleAccess $loose @(,@('S-1-5-21-1000000001-1000000002-1000000003-1004','Modify')) $false; $record.Loose=@(Get-TestState $loose @(''))
        $types=@('/XF')+$script:SkipExtensions; $saved=Join-Path $Results 'Permissions'; [void][IO.Directory]::CreateDirectory($saved)
        $copies=@()
        foreach ($part in @(@('Second drive',$second,$letter,$record.Second,'backup-1.log'),@('C: drive',$first,$system,$record.First,'backup-2.log'))) {
            $copy=Join-Path $Results ('Data\'+$part[2]+'\'+$name); $copies+=$copy
            $code=Invoke-TestRobocopy ($part[0]+' backup') $part[1] $copy (@('/E','/DCOPY:DAT')+(Get-RobocopyOptions)+$types) (Join-Path $Results $part[4])
            Write-TestResult ($part[0]+' backup: no copy failures') ($code -lt 8) ('Exit code '+$code)
            Test-CopiedFiles ($part[0]+' backup') $copy $part[3]
            Save-TestPermissions ($part[0]+' backup') $part[1] (Join-Path $saved ($part[2]+'.txt')) $part[3].Access
        }
        # Never copy folder settings for a drive root: they belong to the drive.
        $code=Invoke-TestRobocopy 'Loose file at the root of C:' ($env:SystemDrive+'\') (Join-Path $Results 'RootFiles') (@(($name+'.txt'),'/LEV:1','/NODCOPY')+(Get-RobocopyOptions)) (Join-Path $Results 'backup-3.log')
        Write-TestResult 'Loose root file backup' ($code -lt 8 -and [IO.File]::Exists((Join-Path $Results ('RootFiles\'+$name+'.txt')))) ('Exit code '+$code)
        Save-TestPermissions 'Loose root file' $loose (Join-Path $saved 'RootFiles.txt') $record.Loose

        foreach ($file in @('free.txt','in use.txt')) { [IO.File]::WriteAllText((Join-Path $busy $file),'In-use sample') }
        $lock=New-Object IO.FileStream((Join-Path $busy 'in use.txt'),[IO.FileMode]::Open,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
        $watch=[Diagnostics.Stopwatch]::StartNew(); $target=Join-Path $Results 'InUse'
        $code=Invoke-TestRobocopy 'Folder with a file that is in use (one failure is expected)' $busy $target (@('/E')+(Get-RobocopyOptions)) (Join-Path $Results 'backup-4.log')
        Write-TestResult 'In-use file is reported once and the copy moves on' (($code -band 8) -and $watch.Elapsed.TotalSeconds -lt 30 -and [IO.File]::Exists((Join-Path $target 'free.txt'))) ('Exit code '+$code)

        Write-TestLine ''; Write-TestLine 'Changing permissions on the backup copy, as a technician taking ownership would' 'Cyan'
        foreach ($copy in $copies) { $record.CopiesChanged+=[int](Edit-BackupCopy $copy) }
        [IO.File]::WriteAllText((Join-Path $Results 'backup.json'),(ConvertTo-Json $record -Depth 6))
        Write-TestLine ''; Write-TestLine 'Next: run this launcher on the destination computer and choose 2, even if some checks failed.' 'Cyan'
    } finally {
        if ($lock) { $lock.Dispose() }
        foreach ($path in @($second,$first,$busy,$loose)) { try { Remove-TestItem $path } catch { Write-TestLine ('Could not remove '+$path+': '+$_.Exception.Message) 'Yellow' } }
    }
}

function Invoke-TestRestore([string]$Results,[string]$ResultsRoot) {
    $backup=''; $record=$null
    foreach ($folder in @(Get-ChildItem -LiteralPath $ResultsRoot -Directory | Sort-Object Name -Descending)) {
        $file=Join-Path $folder.FullName 'backup.json'
        if ([IO.File]::Exists($file)) { $backup=$folder.FullName; $record=ConvertFrom-Json ([IO.File]::ReadAllText($file)); break }
    }
    if (-not $backup) { throw 'No sample backup was found. Run option 1 on the source computer first, from this same package folder.' }
    if (-not $record.PSObject.Properties['Version'] -or $record.Version -ne 3) { throw 'The newest sample backup is from an earlier version of this test. Run option 1 again.' }
    if ($record.Id -notmatch '^[0-9a-f]{8}$' -or $record.Name -cne ('SFSU-RoboTest-'+$record.Id) -or $record.SourceDrive -notmatch '^[A-Z]$' -or $record.SystemDrive -notmatch '^[A-Z]$') { throw 'The sample backup record is damaged. Run option 1 again.' }
    Write-TestLine ('Sample backup: '+$backup+' (from '+$record.SourceComputer+')')
    $letter=$record.SourceDrive; $root=$env:SystemDrive+'\'; $first=$root+$record.Name; $loose=$first+'.txt'
    $renamed=$record.Name+' (from '+$letter+' drive)'; $one=$root+$renamed
    foreach ($path in @($first,$one,$loose)) { if (Test-Path -LiteralPath $path) { throw ('An item from an earlier test is still here: '+$path+'. Remove it, then run the test again.') } }
    $rootItem=Get-Item -LiteralPath $root -Force; $rootBefore=(Get-Acl -LiteralPath $root).Sddl+'|'+[int]$rootItem.Attributes
    $saved=Join-Path $backup 'Permissions'; $tree=@('/E','/DCOPY:DAT'); $keep=@('/XC','/XN','/XO')
    if (-not $record.CopiesChanged) { Write-TestLine 'NOTE: the share did not accept permission changes after the backup, so this run cannot show that such changes are ignored.' 'Yellow' }
    try {
        Write-TestLine ''; Write-TestLine 'Restoring sample data' 'Cyan'
        $label='Second drive restore'; $file=Join-Path $saved ($letter+'.txt')
        $plan=@(Get-PermissionPlan $file $record.Name $renamed $root)
        $code=Invoke-TestRobocopy ('Second drive to '+$one) (Join-Path $backup ('Data\'+$letter+'\'+$record.Name)) $one ($tree+(Get-RobocopyOptions)) (Join-Path $Results 'restore-1.log')
        Write-TestResult ($label+': no copy failures') ($code -lt 8) ('Exit code '+$code)
        Test-CopiedFiles $label $one $record.Second
        $early=Compare-TestState $label $one @($record.Second.Access) -Quiet
        Write-TestLine ('  Before reapplying, '+$early.Rules.Count+' of '+$early.Total+' items have different permissions.')
        Restore-TestPermissions $label $plan $root
        Test-RestoredPermissions $label $one @($record.Second.Access)

        # The same C: folder already exists here, with one clashing file.
        $label='C: folder restore'
        [void][IO.Directory]::CreateDirectory($first); $existing=Join-Path $first 'same-name.txt'; [IO.File]::WriteAllText($existing,'Existing destination file')
        # Give it an entry the backup does not have, so an overwrite is visible.
        Set-SampleAccess $first @(,@('S-1-5-21-1000000001-1000000002-1000000003-1002','ReadAndExecute')) $false
        $before=@(Get-TestState $first @('','same-name.txt'))
        $plan=@(Get-PermissionPlan (Join-Path $saved ($record.SystemDrive+'.txt')) $record.Name $record.Name $root)
        $code=Invoke-TestRobocopy ('C: folder to its original place, '+$first) (Join-Path $backup ('Data\'+$record.SystemDrive+'\'+$record.Name)) $first ($tree+$keep+(Get-RobocopyOptions)) (Join-Path $Results 'restore-2.log')
        Write-TestResult ($label+': no copy failures') ($code -lt 8) ('Exit code '+$code)
        Test-CopiedFiles $label $first $record.First -KeptNames @('same-name.txt')
        Restore-TestPermissions $label $plan $root
        Test-RestoredPermissions $label $first @($record.First.Access | Where-Object { $_.Name -notin @('','same-name.txt') })
        Write-TestResult 'Existing file on this computer is kept' ([IO.File]::ReadAllText($existing) -ceq 'Existing destination file')
        $result=Compare-TestState 'Existing items' $first $before
        Write-TestResult 'Existing folder and file keep their own permissions and owner' (-not $result.Rules.Count -and -not $result.Owners.Count)

        $label='Loose root file restore'; $leaf=$record.Name+'.txt'
        $plan=@(Get-PermissionPlan (Join-Path $saved 'RootFiles.txt') $leaf $leaf $root)
        $code=Invoke-TestRobocopy 'Loose file to the root of C:' (Join-Path $backup 'RootFiles') $root (@($leaf,'/LEV:1','/NODCOPY')+$keep+(Get-RobocopyOptions)) (Join-Path $Results 'restore-3.log')
        Write-TestResult ($label+': contents') ($code -lt 8 -and [IO.File]::Exists($loose) -and (Get-FileHash -LiteralPath $loose -Algorithm SHA256).Hash -ceq $record.LooseSha256) ('Exit code '+$code)
        Restore-TestPermissions $label $plan $root
        Test-RestoredPermissions $label $loose @($record.Loose)
        $rootItem=Get-Item -LiteralPath $root -Force
        Write-TestResult 'The C: drive root keeps its own permissions and attributes' (((Get-Acl -LiteralPath $root).Sddl+'|'+[int]$rootItem.Attributes) -ceq $rootBefore)
    } finally {
        foreach ($path in @($one,$first,$loose)) { try { Remove-TestItem $path } catch { Write-TestLine ('Could not remove '+$path+': '+$_.Exception.Message) 'Yellow' } }
    }
}

function New-ElevatedArguments([string]$EntryPath,[string]$Values) {
    # The administrator window is a separate Windows sign-in. It has none of
    # this window's mapped drives or share connections, so it must be able to
    # ask for a sign-in before it can read this script. Windows (net.exe) reads
    # the password; this script never sees it.
    $code=@"
`$entry='$($EntryPath.Replace("'","''"))'; `$connected=`$false; `$ready=`$false; `$share=[regex]::Match(`$entry,'^\\\\[^\\]+\\[^\\]+').Value
for (`$try=0; `$try -lt 4; `$try++) {
    try { [IO.File]::OpenRead(`$entry).Dispose(); `$ready=`$true; break } catch { `$problem=`$_.Exception.GetBaseException().Message }
    if (-not `$share -or `$try -eq 3) { break }
    Write-Host ('This administrator window is not connected to '+`$share) -ForegroundColor Yellow
    Write-Host 'Enter the account you use for the share. Windows will then ask for its password.'
    `$user=Read-Host 'User name, for example SFSU\name (leave empty to stop)'
    if (-not `$user) { break }
    & "`$env:SystemRoot\System32\net.exe" use `$share /user:`$user * /persistent:no
    if (`$LASTEXITCODE -eq 0) { `$connected=`$true }
}
if (-not `$ready) { Write-Host ('STOPPED: the test could not be opened from the share. '+`$problem) -ForegroundColor Red; [void](Read-Host 'Press Enter to close'); exit 1 }
& `$entry $Values
`$result=`$LASTEXITCODE
if (`$connected) { & "`$env:SystemRoot\System32\net.exe" use `$share /delete /y | Out-Null }
exit `$result
"@
    '-NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand '+[Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
}

if ($FunctionsOnly) { return }

$exitCode=0
try {
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') { throw 'This computer restricts PowerShell scripts (application control). Use an IT-approved environment.' }
    if (-not [IO.File]::Exists((Join-Path $packageRoot 'App\Scripts\Sfsu.Launch.psm1'))) { throw 'Keep this test in the tools folder of the complete SFSU USMT package, beside the App folder.' }
    Import-Module (Join-Path $packageRoot 'App\Scripts\Sfsu.Launch.psm1')
    if (-not (Test-SfsuAdministrator)) {
        Write-Host 'Requesting administrator access...'
        $values='-Mode '+$Mode
        if ($Drive) { $values+=' -Drive '+$Drive }
        if ($Pause) { $values+=' -Pause' }
        $arguments=New-ElevatedArguments (Resolve-SfsuLaunchPath $PSCommandPath) $values
        $child=Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        if ($child.ExitCode -ne 0) { Write-Host 'The administrator window stopped early or some checks failed. Its messages and the results folder say why.' -ForegroundColor Yellow } else { $Pause=$false }
        exit $child.ExitCode
    }
    $resultsRoot=Join-Path $packageRoot 'Logs\RobocopyTest'
    $results=Join-Path $resultsRoot ((Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$env:COMPUTERNAME+'-'+$Mode)
    [void][IO.Directory]::CreateDirectory($results)
    $script:ReportPath=Join-Path $results 'summary.txt'
    $script:FromShare=(Resolve-SfsuLaunchPath $PSCommandPath).StartsWith('\\')
    Write-TestLine ('SFSU Robocopy test: '+$Mode+' on '+$env:COMPUTERNAME+', '+(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')+', account '+[Security.Principal.WindowsIdentity]::GetCurrent().Name)
    if (-not $script:FromShare) { Write-TestLine 'NOTE: this package is on a local disk. The results will not show how the share behaves. Run it from the share instead.' 'Yellow' }
    Enable-TestPrivileges
    if ($Mode -eq 'Backup') { Invoke-TestBackup $results } else { Invoke-TestRestore $results $resultsRoot }
    $failed=@($script:Checks | Where-Object { -not $_.Passed }).Count
    Write-TestLine ''; Write-TestLine ($(if ($failed) { $failed.ToString()+' of '+$script:Checks.Count+' checks failed.' } else { 'All '+$script:Checks.Count+' checks passed.' })) $(if ($failed) { 'Yellow' } else { 'Green' })
    if ($failed) { $exitCode=2 }
} catch {
    $exitCode=1
    Write-TestLine ''; Write-TestLine ('STOPPED: '+$_.Exception.Message) 'Red'
} finally {
    if ($script:ReportPath) { Write-TestLine ''; Write-TestLine ('Results saved in: '+(Split-Path $script:ReportPath -Parent)) }
    if ($Pause) { [void](Read-Host 'Press Enter to close') }
}
exit $exitCode
