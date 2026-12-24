# Windows PowerShell 5.1. Standalone lab test for the planned second-drive store.
# It answers two questions before the application is changed:
#   1. Can ScanState save second-drive folders in a store with no user profile?
#   2. Can that store be restored as "Folder (from E drive)" on a computer
#      that has no E: drive?
# It uses only a sample folder that it creates. It migrates no employee data,
# accounts or Windows settings, and removes its own files when it ends.
[CmdletBinding()]
param(
    [ValidateSet('Backup','Restore')][string]$Mode='Backup',
    [ValidatePattern('^[A-Za-z]$')][string]$Drive,
    [switch]$KeepFiles,
    [switch]$Pause,
    [switch]$FunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$packageRoot=Split-Path $PSScriptRoot -Parent
$componentName='SFSU second-drive test'
$script:ReportLines=New-Object 'Collections.Generic.List[string]'
$script:ReportPath=''

function Write-TestLine([string]$Text,[string]$Color='Gray') {
    Write-Host $Text -ForegroundColor $Color
    $script:ReportLines.Add($Text)
    if ($script:ReportPath) { [IO.File]::WriteAllLines($script:ReportPath,$script:ReportLines) }
}

function Read-TestLog([string]$Path) {
    # Native logs can mix encodings. Only ASCII paths and messages matter here.
    if (-not [IO.File]::Exists($Path)) { return '' }
    $stream=New-Object IO.FileStream($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
    try { $memory=New-Object IO.MemoryStream; $stream.CopyTo($memory); $bytes=$memory.ToArray() } finally { $stream.Dispose() }
    [Text.Encoding]::GetEncoding(28591).GetString($bytes).Replace([string][char]0,'')
}

function Invoke-TestNative([string]$Label,[string]$Path,[string[]]$Arguments) {
    $text=(@($Arguments | ForEach-Object { '"'+($_ -replace '(\\+)$','$1$1')+'"' }) -join ' ')
    Write-TestLine ($Label+'...')
    $script:ReportLines.Add('  Command: '+$Path+' '+$text)
    $info=New-Object Diagnostics.ProcessStartInfo
    $info.FileName=$Path; $info.Arguments=$text; $info.UseShellExecute=$false; $info.CreateNoWindow=$true
    $info.WorkingDirectory=[Environment]::GetFolderPath('System')
    $process=[Diagnostics.Process]::Start($info)
    try {
        while (-not $process.WaitForExit(2000)) { Write-Host '.' -NoNewline }
        Write-Host ''
        Write-TestLine ('  Exit code: '+$process.ExitCode)
        $process.ExitCode
    } finally { $process.Dispose() }
}

function Get-TestAccess([string]$Path) {
    $acl=Get-Acl -LiteralPath $Path
    $sid=[Security.Principal.SecurityIdentifier]
    $rules=@($acl.GetAccessRules($true,$true,$sid) | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.IdentityReference.Value,[int]$_.FileSystemRights,$_.AccessControlType,[int]$_.InheritanceFlags,[int]$_.PropagationFlags } | Sort-Object)
    'Protected='+$acl.AreAccessRulesProtected+';'+($rules -join ';')
}

function New-TestSample([string]$Root) {
    [void][IO.Directory]::CreateDirectory((Join-Path $Root "Sub folder\Joe's files"))
    [void][IO.Directory]::CreateDirectory((Join-Path $Root 'Restricted'))
    $names=@('same-name.txt','script.ps1','data.json','Sub folder\notes.txt',"Sub folder\Joe's files\deep file.txt",'Restricted\read-only for users.txt')
    foreach ($name in $names) { [IO.File]::WriteAllText((Join-Path $Root $name),('Second-drive sample '+$name+' '+[guid]::NewGuid().ToString('N'))) }
    # One restricted folder shows whether permissions survive: administrators and
    # SYSTEM have full control; other signed-in users can only read.
    $acl=New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true,$false)
    foreach ($entry in @(@('S-1-5-18','FullControl'),@('S-1-5-32-544','FullControl'),@('S-1-5-11','ReadAndExecute'))) {
        $account=New-Object Security.Principal.SecurityIdentifier($entry[0])
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($account,$entry[1],'ContainerInherit,ObjectInherit','None','Allow')))
    }
    Set-Acl -LiteralPath (Join-Path $Root 'Restricted') -AclObject $acl
}

function Get-TestInventory([string]$Root) {
    @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | Sort-Object FullName | ForEach-Object {
        [pscustomobject]@{Name=$_.FullName.Substring($Root.TrimEnd('\').Length+1);Sha256=(Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash}
    })
}

function Write-TestRules([string]$Path,[string]$Source,[string]$Target='') {
    $document=New-Object Xml.XmlDocument
    $migration=$document.CreateElement('migration'); $migration.SetAttribute('urlid','https://sfsu.edu/usmt/second-drive-test'); [void]$document.AppendChild($migration)
    $component=$document.CreateElement('component'); $component.SetAttribute('type','Documents'); $component.SetAttribute('context','System'); [void]$migration.AppendChild($component)
    $display=$document.CreateElement('displayName'); $display.InnerText=$componentName; [void]$component.AppendChild($display)
    $role=$document.CreateElement('role'); $role.SetAttribute('role','Data'); [void]$component.AppendChild($role)
    $rules=$document.CreateElement('rules'); [void]$role.AppendChild($rules)
    $kinds=@('include'); if ($Target) { $kinds+='locationModify' }
    foreach ($kind in $kinds) {
        $node=$document.CreateElement($kind); [void]$rules.AppendChild($node)
        if ($kind -eq 'locationModify') { $node.SetAttribute('script','MigXmlHelper.RelativeMove("'+$Source+'","'+$Target+'")') }
        $objects=$document.CreateElement('objectSet'); [void]$node.AppendChild($objects)
        foreach ($value in @(($Source+' [*]'),($Source+'\* [*]'))) {
            $pattern=$document.CreateElement('pattern'); $pattern.SetAttribute('type','File'); $pattern.InnerText=$value; [void]$objects.AppendChild($pattern)
        }
    }
    $document.Save($Path)
}

function Set-TestConfig([string]$Path) {
    # Leave only the sample-folder component enabled, so neither ScanState nor
    # LoadState handles any Windows or application settings in this test.
    $document=New-Object Xml.XmlDocument; $document.XmlResolver=$null; $document.Load($Path)
    $kept=0; $disabled=0
    foreach ($component in @($document.SelectNodes('//component'))) {
        if ($component.GetAttribute('displayname') -eq $componentName) {
            $kept++; $node=$component
            while ($node -is [Xml.XmlElement] -and $node.Name -eq 'component') { $node.SetAttribute('migrate','yes'); $node=$node.ParentNode }
        } elseif (-not @($component.SelectNodes('.//component') | Where-Object { $_.GetAttribute('displayname') -eq $componentName }).Count) { $component.SetAttribute('migrate','no'); $disabled++ }
    }
    if ($kept -ne 1) { throw ('The generated configuration lists the sample-folder rule '+$kept+' times; exactly one was expected.') }
    $document.Save($Path)
    $disabled
}

function Test-RestoredSample([string]$Root,$Expected) {
    if (-not [IO.Directory]::Exists($Root)) { return [pscustomobject]@{Found=$false;FilesMatch=$false;AccessMatch=$false;Detail='Folder not found.'} }
    $actual=@(Get-TestInventory $Root)
    $want=@($Expected.Files | ForEach-Object { $_.Name+'|'+$_.Sha256 } | Sort-Object)
    $have=@($actual | ForEach-Object { $_.Name+'|'+$_.Sha256 } | Sort-Object)
    $restricted=Join-Path $Root 'Restricted'; $access=''
    if ([IO.Directory]::Exists($restricted)) { $access=Get-TestAccess $restricted }
    [pscustomobject]@{Found=$true;FilesMatch=(($want -join "`n") -ceq ($have -join "`n"));AccessMatch=($access -ceq $Expected.RestrictedAccess);Detail=($actual.Count.ToString()+' of '+$want.Count+' files; restricted-folder access: '+$access)}
}

function Remove-TestFolder([string]$Path) {
    # Delete only folders whose name carries this test's unique identifier.
    if ([IO.Path]::GetFileName($Path) -notmatch '^SFSU-DriveTest-[0-9a-f]{8}( \(from [A-Z] drive( \d)?\)|-work)?$') { throw ('Refusing to delete an unexpected folder: '+$Path) }
    if ([IO.Directory]::Exists($Path)) { Remove-Item -LiteralPath $Path -Recurse -Force }
}

function Invoke-TestBackup($Tools,[string]$Results) {
    $system=$env:SystemDrive.Substring(0,1)
    $candidates=@([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' -and $_.IsReady -and $_.Name.Substring(0,1) -ne $system } | ForEach-Object { $_.Name.Substring(0,1).ToUpperInvariant() })
    if ($Drive) { $candidates=@($candidates | Where-Object { $_ -eq $Drive }) }
    if (-not $candidates.Count) { throw 'No second fixed drive was found. Run the backup on the source computer that has one.' }
    $letter=$candidates[0]
    $id=[guid]::NewGuid().ToString('N').Substring(0,8)
    $name='SFSU-DriveTest-'+$id; $source=$letter+':\'+$name
    Write-TestLine ('Sample folder: '+$source)
    try {
        [void][IO.Directory]::CreateDirectory($source); New-TestSample $source
        $expected=[ordered]@{Id=$id;Status='Failed';SourceComputer=$env:COMPUTERNAME;SourceDrive=$letter;FolderName=$name;Files=@(Get-TestInventory $source);RestrictedAccess=(Get-TestAccess (Join-Path $source 'Restricted'))}
        $rules=Join-Path $Results 'SecondDrive.xml'; $config=Join-Path $Results 'Config.xml'
        Write-TestRules $rules $source
        $scan=Join-Path $Tools.Directory 'scanstate.exe'
        $code=Invoke-TestNative 'Listing Windows components so they can be turned off' $scan @(('/genconfig:'+$config),('/i:'+$rules),('/l:'+(Join-Path $Results 'genconfig.log')),'/v:5')
        if ($code -ne 0) { throw 'ScanState could not create the configuration file.' }
        Write-TestLine ('  Turned off '+(Set-TestConfig $config)+' Windows and application components.')
        $store=Join-Path $Results 'Store'; $list=Join-Path $Results 'files.txt'
        $code=Invoke-TestNative 'Saving the sample folder with no user profiles' $scan @($store,('/i:'+$rules),('/config:'+$config),'/ue:*\*','/c','/r:2','/w:3','/v:5',('/l:'+(Join-Path $Results 'scanstate.log')),('/listfiles:'+$list))
        $mig=Join-Path $store 'USMT\USMT.MIG'
        if ($code -notin @(0,3) -or -not [IO.File]::Exists($mig)) { throw ('ScanState did not save the sample folder. Exit code '+$code+'.') }
        $verify=Invoke-TestNative 'Checking the store' (Join-Path $Tools.Directory 'usmtutils.exe') @('/verify:all',$mig,('/l:'+(Join-Path $Results 'verify.log')))
        $lines=@((Read-TestLog $list) -split "[\r\n]+" | Where-Object { $_.Trim() })
        $inside=@($lines | Where-Object { $_.IndexOf($source,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
        $missing=@($expected.Files | Where-Object { $file=$source+'\'+$_.Name; -not @($inside | Where-Object { $_.EndsWith($file,[StringComparison]::OrdinalIgnoreCase) }).Count })
        $other=$lines.Count-$inside.Count
        $passed=($code -eq 0 -and $verify -eq 0 -and -not $missing.Count)
        Write-TestLine ''
        Write-TestLine ('RESULT 1, store with no user profile: '+$(if ($passed) { 'PASS' } else { 'FAIL' })) $(if ($passed) { 'Green' } else { 'Red' })
        Write-TestLine ('  Sample files in the store: '+($expected.Files.Count-$missing.Count)+' of '+$expected.Files.Count+'. Other items in the store: '+$other+'.')
        if ($other) { Write-TestLine '  Other items are listed in files.txt. The real store should contain only second-drive data.' 'Yellow' }
        if (-not $passed) { throw 'The backup test did not pass, so there is nothing to restore.' }
        $expected.Status='Captured'
        [IO.File]::WriteAllText((Join-Path $Results 'backup.json'),(ConvertTo-Json $expected -Depth 5))
        Write-TestLine ''
        Write-TestLine 'Next: run this launcher on the destination computer and choose 2.' 'Cyan'
    } finally { if (-not $KeepFiles) { Remove-TestFolder $source } }
}

function Invoke-TestLoad($Tools,$Expected,[string]$BackupPath,[string]$Results,[string]$Target,[string]$Mapped) {
    # LoadState restores to the original path on the temporary drive. Moving the
    # real folder behind that drive afterward gives it its final name on C:.
    $source=$Expected.SourceDrive+':\'+$Expected.FolderName
    $rules=Join-Path $Results 'SecondDrive.xml'; $log=Join-Path $Results 'loadstate.log'
    Write-TestRules $rules $source
    $code=Invoke-TestNative 'Restoring to the temporary drive' (Join-Path $Tools.Directory 'loadstate.exe') @((Join-Path $BackupPath 'Store'),('/i:'+$rules),('/config:'+(Join-Path $BackupPath 'Config.xml')),'/ue:*\*','/c','/r:2','/w:3','/v:5',('/l:'+$log))
    $redirected=(Read-TestLog $log).IndexOf("Relocating item(s) from '"+$source,[StringComparison]::OrdinalIgnoreCase) -ge 0
    if ($redirected) { Write-TestLine '  LoadState sent the files to C: instead of the temporary drive.' 'Yellow' }
    $restored=Join-Path $Mapped $Expected.FolderName
    $before=Test-RestoredSample $restored $Expected
    if ($before.Found) { Write-TestLine ('  Moving it to '+$Target); [IO.Directory]::Move($restored,$Target) }
    $check=Test-RestoredSample $Target $Expected
    [pscustomobject]@{Method='Restore and move';ExitCode=$code;Target=$Target;Redirected=$redirected;Found=$check.Found;FilesMatch=$check.FilesMatch;AccessBeforeMove=$before.AccessMatch;AccessMatch=$check.AccessMatch;Detail=$check.Detail;Passed=($code -eq 0 -and $check.Found -and $check.FilesMatch -and $check.AccessMatch)}
}

function Invoke-TestRestore($Tools,[string]$Results,[string]$ResultsRoot) {
    $backup=$null
    foreach ($folder in @(Get-ChildItem -LiteralPath $ResultsRoot -Directory | Sort-Object Name -Descending)) {
        $file=Join-Path $folder.FullName 'backup.json'
        if ([IO.File]::Exists($file)) { $backup=$folder.FullName; $expected=ConvertFrom-Json ([IO.File]::ReadAllText($file)); break }
    }
    if (-not $backup) { throw 'No sample backup was found. Run option 1 on the source computer first, from this same package folder.' }
    $expected.Files=@($expected.Files)
    if ($expected.Id -notmatch '^[0-9a-f]{8}$' -or $expected.FolderName -cne ('SFSU-DriveTest-'+$expected.Id) -or $expected.SourceDrive -notmatch '^[A-Z]$') { throw 'The sample backup record is damaged. Run option 1 again.' }
    $letter=$expected.SourceDrive
    Write-TestLine ('Sample backup: '+$backup+' (from '+$expected.SourceComputer+', drive '+$letter+':)')
    if (@([IO.DriveInfo]::GetDrives() | Where-Object { $_.Name.Substring(0,1) -eq $letter }).Count) { throw ('This computer already has a drive '+$letter+':, so it cannot show what happens when that drive is missing. Use a destination without one.') }

    $plain=$env:SystemDrive+'\'+$expected.FolderName; $work=$plain+'-work'
    $targets=@($plain+' (from '+$letter+' drive)')
    foreach ($path in @($plain,$work)+$targets) { if (Test-Path -LiteralPath $path) { throw ('A folder from an earlier test is still here: '+$path+'. Remove it, then run the test again.') } }
    $attempts=New-Object 'Collections.Generic.List[object]'; $mapped=$false
    try {
        # An existing C: folder with a clashing file name shows whether anything
        # is merged into it.
        [void][IO.Directory]::CreateDirectory($plain); [void][IO.Directory]::CreateDirectory($work)
        $existing=Join-Path $plain 'same-name.txt'; [IO.File]::WriteAllText($existing,'Existing destination file')

        Write-TestLine ''; Write-TestLine ('Temporary '+$letter+': drive mapped to an empty folder on '+$env:SystemDrive) 'Cyan'
        try {
            $empty=Join-Path $work 'mapped'; [void][IO.Directory]::CreateDirectory($empty)
            & (Join-Path $env:SystemRoot 'System32\subst.exe') ($letter+':') $empty | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Windows could not map the temporary drive.' }
            $mapped=$true
            $attempts.Add((Invoke-TestLoad $Tools $expected $backup $Results $targets[0] $empty))
        } catch { Write-TestLine ('  Stopped: '+$_.Exception.Message) 'Red' }
        finally { if ($mapped) { & (Join-Path $env:SystemRoot 'System32\subst.exe') ($letter+':') /d | Out-Null; $mapped=($LASTEXITCODE -ne 0) } }

        $plainFiles=@(Get-ChildItem -LiteralPath $plain -Recurse -File -Force)
        $untouched=($plainFiles.Count -eq 1 -and [IO.File]::ReadAllText($existing) -ceq 'Existing destination file')
        Write-TestLine ''; Write-TestLine 'RESULT 2, restore under the new name'
        foreach ($attempt in $attempts) {
            Write-TestLine ('  '+$attempt.Method+': '+$(if ($attempt.Passed) { 'PASS' } else { 'FAIL' })+'. Files match: '+$attempt.FilesMatch+'. Permissions match: '+$attempt.AccessMatch+'.') $(if ($attempt.Passed) { 'Green' } else { 'Red' })
            $script:ReportLines.Add('    '+$attempt.Detail)
        }
        Write-TestLine ('  Existing '+$plain+' left alone: '+$(if ($untouched) { 'Yes' } else { 'No, files were merged into it' })) $(if ($untouched) { 'Green' } else { 'Yellow' })
        [IO.File]::WriteAllText((Join-Path $Results 'restore.json'),(ConvertTo-Json ([ordered]@{Computer=$env:COMPUTERNAME;Backup=$backup;ExistingFolderUntouched=$untouched;Attempts=$attempts.ToArray()}) -Depth 5))
        if (-not @($attempts | Where-Object Passed).Count) { throw 'The folder was not restored correctly under the new name.' }
    } finally {
        if ($mapped) { Write-TestLine ('The temporary '+$letter+': drive could not be removed, so the test folders were kept. Restart this computer, then delete '+$work+'.') 'Red' }
        elseif (-not $KeepFiles) {
            foreach ($path in @($plain,$work)+$targets) { try { Remove-TestFolder $path } catch { Write-TestLine ('Could not remove '+$path+': '+$_.Exception.Message) 'Yellow' } }
        }
    }
}

if ($FunctionsOnly) { return }

$exitCode=0
try {
    if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') { throw 'This computer restricts PowerShell scripts (application control). Use an IT-approved environment.' }
    foreach ($name in @('Sfsu.Launch.psm1','Sfsu.Engine.psm1')) {
        if (-not [IO.File]::Exists((Join-Path $packageRoot ('App\Scripts\'+$name)))) { throw 'Keep this test in the tools folder of the complete SFSU USMT package, beside the App folder.' }
    }
    $launch=Import-Module (Join-Path $packageRoot 'App\Scripts\Sfsu.Launch.psm1') -PassThru
    if (-not (& $launch { Test-SfsuAdministrator })) {
        Write-Host 'Requesting administrator access...'
        # An elevated window does not see mapped drives, so pass the network path.
        $entry=Resolve-SfsuLaunchPath $PSCommandPath
        $arguments='-NoLogo -NoProfile -ExecutionPolicy Bypass -File "'+$entry+'" -Mode '+$Mode
        if ($Drive) { $arguments+=' -Drive '+$Drive }
        if ($KeepFiles) { $arguments+=' -KeepFiles' }
        if ($Pause) { $arguments+=' -Pause' }
        $child=Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        if ($child.ExitCode -ne 0) { Write-Host "The administrator window ended with an error. If it closed right away, that account may not be able to open the network folder. Open the folder as that administrator, or copy the package to this computer, then try again." -ForegroundColor Yellow } else { $Pause=$false }
        exit $child.ExitCode
    }
    Write-Host 'Checking the USMT files...'
    $engine=Import-Module (Join-Path $packageRoot 'App\Scripts\Sfsu.Engine.psm1') -PassThru
    $tools=& $engine { param($Root,$Operation) $hostInfo=Assert-SfsuMigrationHost $Operation; Get-SfsuToolset $Root $hostInfo.Architecture $Operation $hostInfo.Build } $packageRoot $Mode
    $resultsRoot=Join-Path $packageRoot 'Logs\SecondDriveTest'
    $results=Join-Path $resultsRoot ((Get-Date -Format 'yyyyMMdd-HHmmss')+'-'+$env:COMPUTERNAME+'-'+$Mode)
    [void][IO.Directory]::CreateDirectory($results)
    $script:ReportPath=Join-Path $results 'summary.txt'
    Write-TestLine ('SFSU second-drive test: '+$Mode+' on '+$env:COMPUTERNAME+', '+(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')+', USMT '+$tools.Version)
    if ($Mode -eq 'Backup') { Invoke-TestBackup $tools $results } else { Invoke-TestRestore $tools $results $resultsRoot }
} catch {
    $exitCode=1
    Write-TestLine ''; Write-TestLine ('STOPPED: '+$_.Exception.Message) 'Red'
} finally {
    if ($script:ReportPath) { Write-TestLine ''; Write-TestLine ('Results saved in: '+(Split-Path $script:ReportPath -Parent)) }
    if ($Pause) { [void](Read-Host 'Press Enter to close') }
}
exit $exitCode
