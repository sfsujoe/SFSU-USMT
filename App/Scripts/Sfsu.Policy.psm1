Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Logging.psm1')
$script:PolicyVersion='2026.12.20.1'

function Read-SfsuSmallText([string]$Path) {
    $info=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($info.Length -gt 1MB -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unsafe or oversized provider configuration.' }
    $file=[Sfsu.SafeFiles]::Open($Path,$false,$false)
    $reader=New-Object IO.StreamReader($file)
    try { $reader.ReadToEnd() } finally { $reader.Dispose() }
}

function Expand-SfsuProfileLocation([string]$Value,$Profile,[switch]$CloudRoot,[switch]$AllowProfileRoot) {
    $path=$Profile.ProfilePath
    $windows=[Environment]::GetFolderPath('Windows')
    $values=@{
        USERPROFILE=$path; LOCALAPPDATA=(Join-Path $path 'AppData/Local'); APPDATA=(Join-Path $path 'AppData/Roaming')
        SystemRoot=$windows; WINDIR=$windows; SystemDrive=[IO.Path]::GetPathRoot($windows).TrimEnd('\')
        ProgramData=[Environment]::GetFolderPath('CommonApplicationData'); ProgramFiles=[Environment]::GetFolderPath('ProgramFiles')
        PUBLIC=[IO.Path]::GetDirectoryName([Environment]::GetFolderPath('CommonDocuments'))
    }
    foreach ($property in @('SamAccountName','AccountName')) {
        if ($Profile.PSObject.Properties[$property] -and $Profile.$property) {
            $values.USERNAME=([string]$Profile.$property -split '\\')[-1]; break
        }
    }
    # Only selected employee hive values may supply user-specific variables.
    # Never fall back to the elevated technician's environment or folder spelling.
    if ($Profile.PSObject.Properties['PathVariables']) {
        foreach ($name in @('OneDrive','OneDriveCommercial','OneDriveConsumer','TEMP','TMP','HOMESHARE','HOMEDRIVE','HOMEPATH','LOCALAPPDATA','APPDATA')) {
            if ($Profile.PathVariables.ContainsKey($name) -and $Profile.PathVariables[$name]) { $values[$name]=[string]$Profile.PathVariables[$name] }
        }
    }
    for ($pass=0; $pass -lt 10 -and $Value -match '%[^%]+%'; $pass++) {
        $before=$Value
        $Value=[regex]::Replace($Value,'%([^%]+)%',([Text.RegularExpressions.MatchEvaluator]{
            param($match)
            $name=$match.Groups[1].Value
            if (-not $values.ContainsKey($name) -or -not $values[$name]) { throw ('Employee path variable is unresolved: %'+$name+'%.') }
            [string]$values[$name]
        }.GetNewClosure()))
        if ($Value -ceq $before) { break }
    }
    if ($Value -match '[%*?\x00-\x1f]' -or -not [IO.Path]::IsPathRooted($Value) -or $Value -match '^\\[^\\]') { throw 'Provider path is unresolved, relative or contains unsupported pattern characters.' }
    $full=[IO.Path]::GetFullPath($Value).TrimEnd('\')
    if (-not $AllowProfileRoot -and $full -ieq $path.TrimEnd('\')) { throw 'A folder exclusion cannot be the entire employee profile.' }
    if ($full -eq [IO.Path]::GetPathRoot($full).TrimEnd('\')) {
        if (-not $CloudRoot -or $full -ieq $env:SystemDrive -or $full -ieq [IO.Path]::GetPathRoot($path).TrimEnd('\')) { throw 'A folder selection cannot be a whole volume containing Windows or the employee profile.' }
        $full+='\' # A dedicated cloud mount can occupy a separate volume.
    }
    $full
}

function Invoke-SfsuPolicyRegExe([string[]]$Arguments) {
    $reg=Join-Path $env:SystemRoot 'System32\reg.exe'
    $quoted=@($Arguments | ForEach-Object { if ($_ -match '\s') { '"'+$_+'"' } else { $_ } })
    $process=Start-Process -FilePath $reg -ArgumentList $quoted -WindowStyle Hidden -PassThru
    if (-not $process.WaitForExit(60000)) { try { $process.Kill() } catch {};throw 'reg.exe did not finish within one minute.' }
    $process.ExitCode
}

function Dismount-SfsuPolicyHive([string]$Mount) {
    # Every handle into the hive must be closed before it can unload.
    [GC]::Collect();[GC]::WaitForPendingFinalizers()
    for ($attempt=0;$attempt -lt 5;$attempt++) {
        try { if ((Invoke-SfsuPolicyRegExe @('unload',('HKU\'+$Mount))) -eq 0) { return $true } } catch {}
        Start-Sleep -Milliseconds 500
    }
    $false
}

function Get-SfsuLocationReview($Profile) {
    $roots=New-Object Collections.Generic.List[object]
    $browsers=New-Object Collections.Generic.List[object]
    $issues=New-Object Collections.Generic.List[string]
    $redirected=New-Object Collections.Generic.List[string]
    $seen=@{}
    $addRoot={param([string]$value,[string]$source)
        if ([string]::IsNullOrWhiteSpace($value)) { return }
        try {
            $path=Expand-SfsuProfileLocation $value $Profile -CloudRoot
            if (-not $seen.ContainsKey($path)) { $seen[$path]=$true; $roots.Add([pscustomobject]@{Path=$path;Source=$source}) }
            if ([IO.Directory]::Exists($path)) {
                try {
                    $final=Expand-SfsuProfileLocation ([Sfsu.Engine.Locations]::FinalDirectory($path)) $Profile -CloudRoot
                    if (-not $seen.ContainsKey($final)) { $seen[$final]=$true; $roots.Add([pscustomobject]@{Path=$final;Source=($source+' resolved target')}) }
                } catch { $issues.Add($source+': confirm any redirected/junction target manually.') }
            }
        } catch { $issues.Add($source+': location could not be represented safely; review the provider configuration.') }
    }
    $pathVariables=@{}
    $Profile | Add-Member NoteProperty PathVariables $pathVariables -Force
    $hive=$null;$mount=''
    try {
        $hive=[Microsoft.Win32.Registry]::Users.OpenSubKey($Profile.ProfileSid)
        if ($null -eq $hive) {
            $hivePath=Join-Path $Profile.ProfilePath 'NTUSER.DAT'
            # Reject a linked hive/ancestor without requiring source file-list access.
            $inspection=Get-Item -LiteralPath $hivePath -Force -ErrorAction Stop
            if ($inspection.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked user hive.' }
            # Temporary HKU mount (reg.exe load, as USMT does). RegLoadAppKey is
            # not usable here: it requires one security descriptor for every key,
            # which real NTUSER.DAT files do not have (Windows error 1009).
            $mount='SFSU_POL_'+[guid]::NewGuid().ToString('N')
            $code=Invoke-SfsuPolicyRegExe @('load',('HKU\'+$mount),$inspection.FullName)
            if ($code -ne 0) { $mount='';throw ('reg.exe could not mount the signed-out profile hive (exit code '+$code+').') }
            $hive=[Microsoft.Win32.Registry]::Users.OpenSubKey($mount)
            if ($null -eq $hive) { throw 'The mounted profile hive could not be opened.' }
        }
        foreach ($environmentKey in @('Environment','Volatile Environment')) {
            $key=$hive.OpenSubKey($environmentKey)
            if ($key) { try {
                foreach ($name in @('OneDrive','OneDriveCommercial','OneDriveConsumer','TEMP','TMP','HOMESHARE','HOMEDRIVE','HOMEPATH')) {
                    $value=[string]$key.GetValue($name,'',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if ($value) { $pathVariables[$name]=$value }
                }
            } finally { $key.Dispose() } }
        }
        $shell=$hive.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders')
        if ($shell) { try { foreach ($name in $shell.GetValueNames()) {
            $value=[string]$shell.GetValue($name,'',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($value) {
                if ($name -eq 'Local AppData') { $pathVariables.LOCALAPPDATA=$value }
                if ($name -eq 'AppData') { $pathVariables.APPDATA=$value }
                $redirected.Add($name+': '+$value)
            }
        } } finally { $shell.Dispose() } }
        $accounts=$hive.OpenSubKey('Software\Microsoft\OneDrive\Accounts')
        if ($accounts) { try { foreach ($name in $accounts.GetSubKeyNames()) { $key=$accounts.OpenSubKey($name); try { & $addRoot ([string]$key.GetValue('UserFolder','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)) 'OneDrive account UserFolder' } finally { $key.Dispose() } } } finally { $accounts.Dispose() } }
        foreach ($browser in @(@('Chrome','Software\Policies\Google\Chrome'),@('Edge','Software\Policies\Microsoft\Edge'))) {
            foreach ($registry in @($hive,[Microsoft.Win32.Registry]::LocalMachine)) {
                $key=$registry.OpenSubKey($browser[1])
                if ($key) { try {
                    $value=[string]$key.GetValue('UserDataDir','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if ($value) { try { $browsers.Add([pscustomobject]@{Browser=$browser[0];Path=(Expand-SfsuProfileLocation $value $Profile)}) } catch { $issues.Add($browser[0]+' custom UserDataDir needs manual review.') } }
                } finally { $key.Dispose() } }
            }
        }
    } catch { $issues.Add('The user registry could not be fully inspected ('+$_.Exception.Message+'). Review cloud roots, redirected folders and custom browser data locations manually.') }
    finally {
        if ($hive) { $hive.Dispose() }
        if ($mount -and -not (Dismount-SfsuPolicyHive $mount)) { $issues.Add('The temporary registry mount HKU\'+$mount+' could not be removed. Restart Windows before capturing this profile.') }
    }
    # Defaults remain exclusions even when a provider is uninstalled. Provider
    # configs are inspected after the selected employee's variables are known.
    foreach ($relative in @('OneDrive','Box','Box Sync','Dropbox','iCloudDrive','iCloud Drive','Google Drive','AppData/Local/Box','AppData/Roaming/Box','AppData/Local/Dropbox','AppData/Roaming/Dropbox','AppData/Local/Google/DriveFS','AppData/Local/Microsoft/OneDrive')) {
        & $addRoot (Join-Path $Profile.ProfilePath $relative) 'Known provider root/cache'
    }
    foreach ($parent in @(Get-ChildItem -LiteralPath $Profile.ProfilePath -Directory -Force -ErrorAction SilentlyContinue | Where-Object Name -Like 'OneDrive*')) { & $addRoot $parent.FullName 'OneDrive default family' }
    foreach ($base in @('AppData/Local/Dropbox/info.json','AppData/Roaming/Dropbox/info.json')) {
        $jsonPath=Join-Path $Profile.ProfilePath $base
        if (Test-Path -LiteralPath $jsonPath) {
            try {
                $json=ConvertFrom-Json (Read-SfsuSmallText $jsonPath)
                foreach ($entry in $json.PSObject.Properties) {
                    if ($entry.Value.PSObject.Properties['path']) { & $addRoot ([string]$entry.Value.path) 'Dropbox info.json' }
                }
            } catch { $issues.Add('Dropbox configuration could not be read; confirm its actual root manually.') }
        }
    }
    # SyncRootManager includes provider/user SID registrations, including roots
    # outside the selected profile that broad system-document discovery could see.
    foreach ($base in @('SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager','SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\SyncRootManager')) {
        $manager=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($base)
        if ($manager) { try {
            foreach ($provider in $manager.GetSubKeyNames()) {
                $key=$manager.OpenSubKey($provider+'\UserSyncRoots')
                if ($key) { try { foreach ($value in $key.GetValueNames()) {
                    $location=[string]$key.GetValue($value,'',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if ($value -ne $Profile.ProfileSid -and $location -match '%') { $issues.Add('Another registered user has a variable-based sync root; confirm its absolute location in the existing review.'); continue }
                    & $addRoot $location ('Windows SyncRootManager: '+$provider)
                } } finally { $key.Dispose() } }
            }
        } finally { $manager.Dispose() } }
    }
    foreach ($boxKey in @('SOFTWARE\Box\Box','SOFTWARE\WOW6432Node\Box\Box')) {
        $key=[Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($boxKey)
        if ($key) { try { $parent=[string]$key.GetValue('CustomBoxLocation','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames); if ($parent) { & $addRoot ($parent.TrimEnd('\')+'\Box') 'Box Drive CustomBoxLocation' } } finally { $key.Dispose() } }
    }
    $firefox=Join-Path $Profile.ProfilePath 'AppData/Roaming/Mozilla/Firefox/profiles.ini'
    if (Test-Path -LiteralPath $firefox) {
        try {
            $section=@{}
            foreach ($line in @((Read-SfsuSmallText $firefox) -split '\r?\n')+@('[end]')) {
                if ($line -match '^\s*\[') {
                    if ($section.ContainsKey('Path')) {
                        $location=[string]$section.Path
                        if ($section['IsRelative'] -ne '0') { $location=Join-Path ([IO.Path]::GetDirectoryName($firefox)) $location }
                        $browsers.Add([pscustomobject]@{Browser='Firefox';Path=(Expand-SfsuProfileLocation $location $Profile)})
                    }
                    $section=@{}
                } elseif ($line -match '^\s*(Path|IsRelative)\s*=\s*(.*?)\s*$') { $section[$Matches[1]]=$Matches[2] }
            }
        } catch { $issues.Add('Firefox custom profiles need manual review.') }
    }
    $issues.Add('Review custom Box Sync, Google Drive mirror/stream, relocated caches, portable browsers and other provider locations not represented by registrations. No cloud sync-status audit is performed.')
    [pscustomobject]@{Profile=$Profile;CloudRoots=$roots.ToArray();BrowserRoots=$browsers.ToArray();RedirectedFolders=$redirected.ToArray();Issues=$issues.ToArray();Reviewed=$false;AdditionalCloudRoots=@();AdditionalBrowserRoots=@();AdditionalInclusions=@();AdditionalExclusions=@();OtherProfiles=@();PackageRoot=''}
}

function Resolve-SfsuAdditionalFolder([string]$Path,$Profile,[switch]$Include,[switch]$MustExist) {
    if ($Path -match '[%*?\x00-\x1f]') { throw 'Choose a literal folder path without variables or wildcard characters.' }
    $full=Expand-SfsuProfileLocation $Path $Profile -AllowProfileRoot:$Include
    if ($full -notmatch '^[A-Za-z]:\\' -or ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($full))).DriveType -ne [IO.DriveType]::Fixed) { throw 'Choose a folder on a local fixed drive.' }
    if ($MustExist -and -not [IO.Directory]::Exists($full)) { throw ('The selected folder is unavailable: '+$full) }
    if ($Include) { Assert-SfsuIncludableFolder $full }
    $full
}

# A folder outside the profile is copied by Robocopy for everyone, so an added
# inclusion must not hold anyone's profile (for example C:\Users). The folder
# itself may be the selected profile: that becomes a USMT include rule.
function Assert-SfsuFolderHoldsNoProfiles([string]$Folder,[string[]]$Profiles=@()) {
    $outer=$Folder.TrimEnd('\')
    foreach ($profile in @($Profiles | Where-Object { $_ })) {
        $inner=([string]$profile).TrimEnd('\')
        if ($inner -ine $outer -and $inner.StartsWith($outer+'\',[StringComparison]::OrdinalIgnoreCase)) { throw ('Choose a folder that holds no user profiles. '+$Folder+' contains '+$inner+'.') }
    }
}

# An added inclusion must not be Windows or a whole program/shared-data folder.
# Anything under Windows holds no user data. Program Files, Program Files (x86)
# and ProgramData are refused only as a whole: an app's own subfolder there
# can hold data worth keeping. Checked on every fixed drive, because the old
# Windows may not be on C: or may sit beside a second copy.
function Assert-SfsuIncludableFolder([string]$Full) {
    $full=$Full.TrimEnd('\')
    $root=[IO.Path]::GetPathRoot($full).TrimEnd('\')
    $windows=@(($root+'\Windows'),[Environment]::GetFolderPath('Windows')) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    foreach ($folder in $windows) {
        if ($full -ieq $folder -or $full.StartsWith($folder+'\',[StringComparison]::OrdinalIgnoreCase)) {
            throw ('Windows system folders cannot be added: '+$full+'. Nothing under '+$folder+' is employee data.')
        }
    }
    $whole=@('Program Files','Program Files (x86)','Program Files (Arm)','ProgramData' | ForEach-Object { $root+'\'+$_ })
    $whole+=@([Environment]::GetFolderPath('ProgramFiles'),[Environment]::GetFolderPath('ProgramFilesX86'),[Environment]::GetFolderPath('CommonApplicationData') | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') })
    if (@($whole | Where-Object { $_ -ieq $full }).Count) {
        throw ('The whole '+[IO.Path]::GetFileName($full)+' folder cannot be added. Choose the subfolder of the program whose data is needed, such as '+$full+'\<program name>.')
    }
}

function Get-SfsuCaptureFolderPolicy {
    param($Review,[string]$PackageRoot='',[string[]]$OtherProfiles=@())
    $profile=$Review.Profile
    $cloud=@(foreach ($location in @($Review.CloudRoots | ForEach-Object Path)+@($Review.AdditionalCloudRoots)) {
        $resolved=Expand-SfsuProfileLocation $location $profile -CloudRoot
        $resolved
        if ([IO.Directory]::Exists($resolved)) {
            $target=Expand-SfsuProfileLocation ([Sfsu.Engine.Locations]::FinalDirectory($resolved)) $profile -CloudRoot
            if ($target -ine $resolved) { $target }
        }
    })
    $inclusions=@(); $exclusions=@()
    if ($Review.PSObject.Properties['AdditionalInclusions']) {
        $inclusions=@($Review.AdditionalInclusions | ForEach-Object { Resolve-SfsuAdditionalFolder $_ $profile -Include -MustExist } | Sort-Object -Unique)
    }
    if ($Review.PSObject.Properties['AdditionalExclusions']) {
        $exclusions=@(foreach ($location in $Review.AdditionalExclusions) {
            $resolved=Resolve-SfsuAdditionalFolder $location $profile
            $resolved
            if ([IO.Directory]::Exists($resolved)) {
                $target=Expand-SfsuProfileLocation ([Sfsu.Engine.Locations]::FinalDirectory($resolved)) $profile
                if ($target -ine $resolved) { $target }
            }
        })
    }
    $browserRoots=@(
        [pscustomobject]@{Browser='Edge';Path=(Join-Path $profile.ProfilePath 'AppData/Local/Microsoft/Edge/User Data')},
        [pscustomobject]@{Browser='Chrome';Path=(Join-Path $profile.ProfilePath 'AppData/Local/Google/Chrome/User Data')},
        [pscustomobject]@{Browser='Firefox';Path=(Join-Path $profile.ProfilePath 'AppData/Roaming/Mozilla/Firefox/Profiles')}
    )+@($Review.BrowserRoots)+@($Review.AdditionalBrowserRoots)
    $excluded=@($cloud)+@($exclusions)+@($OtherProfiles)+@($PackageRoot)+@(
        '%WINDIR%\Temp','%WINDIR%\SoftwareDistribution\Download',
        '%CSIDL_COMMON_APPDATA%\Microsoft\Windows Defender','%CSIDL_COMMON_APPDATA%\Microsoft\Windows Defender Advanced Threat Protection',
        '%PROGRAMFILES%\Windows Defender','%PROGRAMFILES%\Windows Defender Advanced Threat Protection','%CSIDL_LOCAL_APPDATA%\Temp'
    )
    foreach ($browser in $browserRoots) {
        $root=Expand-SfsuProfileLocation $browser.Path $profile
        foreach ($cache in @('Cache','Code Cache','GPUCache','cache2','startupCache','shader-cache','Service Worker\CacheStorage')) {
            $excluded+=@(($root+'\'+$cache),($root+'\*\'+$cache))
        }
    }
    $excluded=@($excluded | Where-Object { $_ } | Sort-Object -Unique)
    $localAppData=Expand-SfsuProfileLocation '%LOCALAPPDATA%' $profile
    $display=@($excluded | ForEach-Object {
        $_.Replace('%WINDIR%',[Environment]::GetFolderPath('Windows')).Replace('%CSIDL_COMMON_APPDATA%',[Environment]::GetFolderPath('CommonApplicationData')).Replace('%PROGRAMFILES%',[Environment]::GetFolderPath('ProgramFiles')).Replace('%CSIDL_LOCAL_APPDATA%',$localAppData)
    } | Sort-Object -Unique)
    [pscustomobject]@{CloudRoots=@($cloud | Sort-Object -Unique);BrowserRoots=$browserRoots;ExcludedFolders=$excluded;DisplayExcludedFolders=$display;AdditionalInclusions=$inclusions;AdditionalExclusions=@($exclusions | Sort-Object -Unique)}
}

function Add-SfsuXmlPattern($Document,$ObjectSet,[string]$Type,[string]$Value) {
    $node=$Document.CreateElement('pattern'); $node.SetAttribute('type',$Type); $node.InnerText=$Value; [void]$ObjectSet.AppendChild($node)
}

function New-SfsuMigrationPolicy {
    param([string]$Path,$Review,[string]$PackageRoot,[string[]]$OtherProfiles=@(),$OutsideExclusions=$null)
    if (-not $Review.Reviewed) { throw 'Review included and excluded folders before capture.' }
    $document=New-Object Xml.XmlDocument
    $migration=$document.CreateElement('migration'); $migration.SetAttribute('urlid','https://sfsu.edu/usmt/policy/'+$script:PolicyVersion); [void]$document.AppendChild($migration)
    $profile=$Review.Profile
    $folders=Get-SfsuCaptureFolderPolicy $Review $PackageRoot $OtherProfiles
    $browserRoots=$folders.BrowserRoots
    $profileRoot=$profile.ProfilePath.TrimEnd('\')
    $outsideFolders=@($folders.AdditionalInclusions | Where-Object { -not ($_ -ieq $profileRoot -or $_.StartsWith($profileRoot+'\',[StringComparison]::OrdinalIgnoreCase)) })
    $outsideRoots=@()
    if ($null -ne $OutsideExclusions) { $outsideFolders+=@($OutsideExclusions.Folders); $outsideRoots=@($OutsideExclusions.Roots) }
    # USMT patterns reserve square brackets; a wildcard stands in for them here.
    $outsideFolders=@($outsideFolders | Where-Object { $_ } | ForEach-Object { (([string]$_).TrimEnd('\')) -replace '[\[\]]','*' } | Sort-Object -Unique)
    foreach ($context in @('User','System')) {
        $component=$document.CreateElement('component'); $component.SetAttribute('type','Documents'); $component.SetAttribute('context',$context); [void]$migration.AppendChild($component)
        $display=$document.CreateElement('displayName'); $display.InnerText='SFSU policy '+$context; [void]$component.AppendChild($display)
        $role=$document.CreateElement('role'); $role.SetAttribute('role','Data'); [void]$component.AppendChild($role)
        $rules=$document.CreateElement('rules'); [void]$role.AppendChild($rules)
        $exclude=$document.CreateElement('unconditionalExclude'); [void]$rules.AppendChild($exclude)
        $objects=$document.CreateElement('objectSet'); [void]$exclude.AppendChild($objects)
        # Same file types as Robocopy's list in Sfsu.OutsideProfiles.ps1.
        foreach ($extension in @('exe','msi','msp','msu','msix','msixbundle','appx','appxbundle','ost','tmp')) {
            $scriptNode=$document.CreateElement('script')
            $scriptNode.InnerText='MigXmlHelper.GenerateDrivePatterns("* [*.'+$extension+']", "Fixed")'
            [void]$objects.AppendChild($scriptNode)
        }
        foreach ($root in $folders.ExcludedFolders) {
            if ($context -eq 'User' -and $root.StartsWith($profile.ProfilePath.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)) { $root='%CSIDL_PROFILE%'+$root.Substring($profile.ProfilePath.TrimEnd('\').Length) }
            $base=$root.TrimEnd('\'); if ($base -match '^[A-Za-z]:$') { $base+='\' }
            Add-SfsuXmlPattern $document $objects File ($base+' [*]')
            Add-SfsuXmlPattern $document $objects File ($root.TrimEnd('\')+'\* [*]')
        }
        # Robocopy copies data outside user profiles once per run (D114).
        foreach ($root in $outsideFolders) { Add-SfsuXmlPattern $document $objects File ($root+' [*]'); Add-SfsuXmlPattern $document $objects File ($root+'\* [*]') }
        foreach ($root in $outsideRoots) { Add-SfsuXmlPattern $document $objects File ($root.TrimEnd('\')+'\ [*]') }
        foreach ($key in @('HKLM\SOFTWARE\Microsoft\Windows Defender','HKLM\SOFTWARE\Microsoft\Windows Advanced Threat Protection','HKCU\SOFTWARE\Microsoft\Windows Defender','HKLM\SYSTEM\CurrentControlSet\Services\WinDefend','HKLM\SYSTEM\CurrentControlSet\Services\WdNisSvc','HKLM\SOFTWARE\Policies\Microsoft\Windows Defender')) {
            Add-SfsuXmlPattern $document $objects Registry ($key+' [*]'); Add-SfsuXmlPattern $document $objects Registry ($key+'\* [*]')
        }
        foreach ($browser in $browserRoots) {
            $root=Expand-SfsuProfileLocation $browser.Path $profile
            if ($context -eq 'User' -and $root.StartsWith($profile.ProfilePath.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)) { $root='%CSIDL_PROFILE%'+$root.Substring($profile.ProfilePath.TrimEnd('\').Length) }
            if ($context -eq 'User') {
                if ($browser.Browser -notin @('Edge','Chrome','Firefox')) { throw 'Custom browser roots must identify Edge, Chrome or Firefox.' }
                $include=$document.CreateElement('include'); [void]$rules.AppendChild($include)
                $files=$document.CreateElement('objectSet'); [void]$include.AppendChild($files)
                $names=@('Bookmarks','Bookmarks.bak','History','History-wal','History-shm')
                if ($browser.Browser -eq 'Firefox') { $names=@('places.sqlite','places.sqlite-wal','places.sqlite-shm','favicons.sqlite','favicons.sqlite-wal','favicons.sqlite-shm') }
                foreach ($name in $names) { Add-SfsuXmlPattern $document $files File ($root+' ['+$name+']'); Add-SfsuXmlPattern $document $files File ($root+'\* ['+$name+']') }
                if ($browser.Browser -eq 'Firefox') { Add-SfsuXmlPattern $document $files File ($root+'\*\bookmarkbackups [*]'); Add-SfsuXmlPattern $document $files File ($root+'\*\bookmarkbackups\* [*]') }
            }
        }
        foreach ($folder in $folders.AdditionalInclusions) {
            $insideProfile=$folder -ieq $profile.ProfilePath.TrimEnd('\') -or $folder.StartsWith($profile.ProfilePath.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)
            if ($insideProfile -and $context -eq 'User') {
                $root=$folder
                if ($insideProfile) { $root='%CSIDL_PROFILE%'+$folder.Substring($profile.ProfilePath.TrimEnd('\').Length) }
                $include=$document.CreateElement('include'); [void]$rules.AppendChild($include)
                $files=$document.CreateElement('objectSet'); [void]$include.AppendChild($files)
                Add-SfsuXmlPattern $document $files File ($root+' [*]')
                Add-SfsuXmlPattern $document $files File ($root+'\* [*]')
            }
        }
        if ($context -eq 'User') {
            $include=$document.CreateElement('include'); [void]$rules.AppendChild($include); $files=$document.CreateElement('objectSet'); [void]$include.AppendChild($files)
            foreach ($name in @('profiles.ini','installs.ini')) { Add-SfsuXmlPattern $document $files File ('%CSIDL_APPDATA%\Mozilla\Firefox ['+$name+']') }
        }
    }
    Write-SfsuAtomicText $Path $document.OuterXml
    [pscustomobject]@{Version=$script:PolicyVersion;CloudRoots=$folders.CloudRoots;BrowserRoots=$browserRoots;AdditionalInclusions=$folders.AdditionalInclusions;AdditionalExclusions=$folders.AdditionalExclusions;ExcludedFolders=$folders.ExcludedFolders;AssumesCloudUploadsComplete=$true;OutsideProfileFolders=$outsideFolders;OutsideProfileRoots=$outsideRoots;Efs='copyraw';EncryptedStore=$false}
}

function Set-SfsuGeneratedConfig([string]$Path) {
    $settings=New-Object Xml.XmlReaderSettings; $settings.DtdProcessing='Prohibit'; $settings.XmlResolver=$null
    $reader=[Xml.XmlReader]::Create($Path,$settings)
    $document=New-Object Xml.XmlDocument; $document.XmlResolver=$null
    try { $document.Load($reader) } finally { $reader.Dispose() }
    if ($document.DocumentElement.Name -ne 'Configuration') { throw 'USMT did not generate a Configuration document.' }
    $defender=0; $crypto=@{}
    foreach ($component in $document.SelectNodes('//component')) {
        $text=$component.GetAttribute('ID')+' '+$component.GetAttribute('displayname')
        if ($text -match '(?i)defender|antimalware') { $component.SetAttribute('migrate','no'); $defender++ }
        foreach ($name in @('capi2-certs','crypto-keys','dpapi-keys')) {
            if ($text -match [regex]::Escape($name)) {
                $crypto[$name]=$true; $node=$component
                while ($node -is [Xml.XmlElement] -and $node.Name -eq 'component') { $node.SetAttribute('migrate','yes'); $node=$node.ParentNode }
            }
        }
    }
    if ($crypto.Count -ne 3) { throw 'Generated USMT configuration lacks required user certificate/private-key/DPAPI components. Capture is stopped to protect EFS recoverability.' }
    # /c continues native nonfatal errors; disk-full errors remain fatal. Every
    # bypassed error is retained and prevents a clean-success/reimage claim.
    $policies=$document.SelectSingleNode('/Configuration/Policies')
    if (-not $policies) { $policies=$document.CreateElement('Policies'); [void]$document.DocumentElement.AppendChild($policies) }
    $old=$policies.SelectSingleNode('ErrorControl'); if ($old) { [void]$old.ParentNode.RemoveChild($old) }
    $errors=$document.CreateElement('ErrorControl'); [void]$policies.AppendChild($errors)
    $fileError=$document.CreateElement('fileError'); [void]$errors.AppendChild($fileError)
    foreach ($code in @('112','39')) { $fatal=$document.CreateElement('fatal'); $fatal.SetAttribute('errorCode',$code); $fatal.InnerText='* [*]'; [void]$fileError.AppendChild($fatal) }
    Write-SfsuAtomicText $Path $document.OuterXml
    $defender
}

Export-ModuleMember -Function Get-SfsuLocationReview,New-SfsuMigrationPolicy,Set-SfsuGeneratedConfig,Expand-SfsuProfileLocation,Resolve-SfsuAdditionalFolder,Assert-SfsuFolderHoldsNoProfiles,Get-SfsuCaptureFolderPolicy
