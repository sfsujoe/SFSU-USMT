# Native-engine integration fixtures. Never executes vendor binaries, inspects
# real profiles, binds AD, or creates/modifies a Windows account.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
trap { [Console]::Error.WriteLine($_.ScriptStackTrace); break }
$repository=Split-Path $PSScriptRoot -Parent
$root=Join-Path $PSScriptRoot ('.work/engine-'+[guid]::NewGuid().ToString('N').Substring(0,8))
foreach ($directory in @('App/Reporting','App/Assets','Toolset','Profiles','Destination')) { [void][IO.Directory]::CreateDirectory((Join-Path $root $directory)) }
Copy-Item -LiteralPath (Join-Path $repository 'App/Reporting/report.template.html') -Destination (Join-Path $root 'App/Reporting/report.template.html')
foreach ($name in @('MigApp.xml','MigDocs.xml')) { [IO.File]::WriteAllText((Join-Path $root ('Toolset/'+$name)),'<migration urlid="https://example.invalid/test"><component type="Documents" context="User"><displayName>Fixture</displayName><role role="Data"><rules /></role></component></migration>') }
$module=Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Engine.psm1') -Force -PassThru
Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Inventory.psm1') -Force
Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Logging.psm1')
Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Policy.psm1')
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) }; $script:Assertions++ }
function Assert-Throws([scriptblock]$Action,[string]$Pattern,[string]$Message) { $failure=''; try { & $Action | Out-Null } catch { $failure=$_.Exception.Message }; Assert-True ($failure -match $Pattern) ($Message+'; actual: '+$failure) }
function New-Profile([string]$Name,[int]$Rid,[string]$Type='Local') {
    $path=Join-Path $root ('Profiles/'+$Name); [void][IO.Directory]::CreateDirectory($path)
    $profile=[pscustomobject]@{ProfileSid=('S-1-5-21-11-22-33-'+$Rid);ProfilePath=$path;Loaded=$false;AccountType=$Type;AccountName=$Name;SfsuId='';DisplayName=('Synthetic '+$Name);SfsuIdSource='NotApplicable';SfsuIdAttribute='';DirectorySid='';SamAccountName='';UserPrincipalName='';IdentitySource='Manual';IdentityStatus='Manually entered';VerifiedAtUtc='';ManualConfirmed=$true}
    if ($Type -eq 'Domain') { $profile.AccountName=''; $profile.SfsuId='Alpha-'+$Name; $profile.SfsuIdSource='Manual' }
    $profile
}
function New-OutsideReview { [pscustomobject]@{Version=1;SourceComputer='Synthetic';SystemDrive='C';Drives=@();Reviewed=$true} }
function New-Review($Profile) { [pscustomobject]@{Profile=$Profile;CloudRoots=@([pscustomobject]@{Path=(Join-Path $Profile.ProfilePath 'OneDrive');Source='fixture'});BrowserRoots=@();RedirectedFolders=@();Issues=@();Reviewed=$true;AdditionalCloudRoots=@();AdditionalBrowserRoots=@();OutsideProfiles=(New-OutsideReview)} }
$local=New-Profile LocalOne 1001; $domain=New-Profile DomainOne 2001 Domain
$reviews=@((New-Review $local),(New-Review $domain))
& $module {
    param($root,$profiles)
    $script:FixtureRoot=$root; $script:Sources=$profiles; $script:Calls=New-Object Collections.Generic.List[object]
    $script:Destinations=@(); $script:Accounts=@{}; $script:Mutations=New-Object Collections.Generic.List[string]; $script:FreshLoadedSid=''
    $script:FailName=''; $script:CancelOnCapture=$false; $script:WarnCapture=$false; $script:WarnRestore=$false; $script:WarningExitCode=0; $script:CollideName=''; $script:AccountFailure=$false; $script:EmptyFileList=$false
    $script:ToolsetRequests=New-Object Collections.Generic.List[object]
    function script:Assert-SfsuMigrationHost([string]$Operation) {
        $build=26100; if ($Operation -eq 'Backup') { $build=19045 }
        [pscustomobject]@{Build=$build;ProductType=1;Version=('10.0.'+$build);Architecture='amd64';Computer='Synthetic'}
    }
    function script:Get-SfsuToolset([string]$PackageRoot,[string]$Architecture,[string]$Operation,[int]$Build) {
        $script:ToolsetRequests.Add([pscustomobject]@{Operation=$Operation;Build=$Build;Architecture=$Architecture})
        $version='10.0.26100.9457'; if ($Operation -eq 'Backup') { $version='10.0.19041.5856' }
        [pscustomobject]@{Directory=(Join-Path $script:FixtureRoot 'Toolset');Architecture=$Architecture;Version=$version;Files=@()}
    }
    function script:Get-CimInstance { param($ClassName); $script:Sources | ForEach-Object { [pscustomobject]@{SID=$_.ProfileSid;LocalPath=$_.ProfilePath;Loaded=($_.Loaded -or $_.ProfileSid -eq $script:FreshLoadedSid);Special=$false} } }
    function script:Get-SfsuDestinationProfiles { $script:Destinations }
    function script:Get-SfsuDestinationProfileRoot { Join-Path $script:FixtureRoot 'Destination' }
    function script:Test-SfsuLocalAccountExists([string]$Name) { $Name -eq $script:CollideName -or $script:Accounts.ContainsKey($Name) }
    function script:New-SfsuRestoreAccount([string]$Name,[Security.SecureString]$Password) {
        if ($script:AccountFailure) { throw 'Synthetic account creation failed.' }
        if ($script:Accounts.ContainsKey($Name)) { throw 'Synthetic account collision.' }
        $script:Accounts[$Name]=[pscustomobject]@{Enabled=$false;Administrator=$false;Sid=('S-1-5-21-44-55-66-'+(1001+$script:Accounts.Count))}
        $script:Mutations.Add('Created:'+ $Name); $script:Accounts[$Name].Sid
    }
    function script:Disable-SfsuRestoreAccount([string]$Name) { $script:Accounts[$Name].Enabled=$false; $script:Mutations.Add('Disabled:'+ $Name) }
    function script:Set-SfsuRestoreAccountState($Plan,[string]$Sid) {
        $script:Accounts[$Plan.AccountName].Enabled=$true; $script:Accounts[$Plan.AccountName].Administrator=$Plan.LocalOptions.Administrator
        $script:Mutations.Add('Final:'+ $Plan.AccountName)
    }
    # The fixture must not depend on this computer's free disk space.
    function script:Get-SfsuFastSpaceCheck([string]$Destination,[string]$ProfilePath) { [pscustomobject]@{Passed=$false;UsedBytes=[decimal]100;FreeBytes=[decimal]100;RequiredBytes=[decimal]200;Compressed=''} }
    # Never touches the real Administrators group of the test computer.
    $script:DomainAdmins=New-Object Collections.Generic.List[string]; $script:DomainAdminFailure=$false
    function script:Set-SfsuRestoreDomainAdministrator([string]$Sid,[bool]$Administrator) {
        if ($script:DomainAdminFailure) { throw 'Synthetic membership failure.' }
        if ($script:DomainAdmins.Contains($Sid) -eq $Administrator) { return 'Unchanged' }
        if ($Administrator) { $script:DomainAdmins.Add($Sid); 'Added' } else { [void]$script:DomainAdmins.Remove($Sid); 'Removed' }
    }
    function script:Invoke-SfsuNativeTool {
        param($Tools,$Name,[string[]]$Arguments,$Run,$StepId,$Label,$Log='',$Progress='',$Control)
        $script:Calls.Add([pscustomobject]@{Name=$Name;Arguments=$Arguments;Label=$Label;Mutations=$script:Mutations.Count})
        Test-SfsuMigrationCancellation $Control
        if ($Name -eq $script:FailName) { throw 'Synthetic native process failure.' }
        if ($Log) { [IO.File]::WriteAllText($Log,'Synthetic native evidence.'); Add-SfsuRawLog $Run ([IO.Path]::GetFileName($Log)) $StepId }
        $config=@($Arguments | Where-Object { $_.StartsWith('/genconfig:') })
        if ($config.Count) {
            [IO.File]::WriteAllText($config[0].Substring(11),'<Configuration><Applications><component displayname="Microsoft Office 16" ID="office16" migrate="yes" /></Applications><WindowsComponents><component ID="capi2-certs" migrate="yes"/><component ID="crypto-keys" migrate="yes"/><component ID="dpapi-keys" migrate="yes"/><component ID="Windows-Defender-AM-Engine" migrate="yes"/></WindowsComponents></Configuration>')
        } elseif ($Name -eq 'scanstate.exe') {
            $estimate=@($Arguments | Where-Object { $_.StartsWith('/p:') })
            if ($estimate.Count) { [IO.File]::WriteAllText($estimate[0].Substring(3),'<PreMigration><storeSize><size clusterSize="4096">12345</size></storeSize></PreMigration>') }
            else {
                if ($script:CancelOnCapture) { $Control.CancelRequested=$true; Test-SfsuMigrationCancellation $Control }
                $directory=Join-Path $Arguments[0] 'USMT'; [void][IO.Directory]::CreateDirectory($directory); [IO.File]::WriteAllText((Join-Path $directory 'USMT.MIG'),'SYNTHETIC STORE - NOT USMT DATA')
                $sid=($Arguments | Where-Object { $_ -match '^/ui:S-1-5-21-\d+-\d+-\d+-\d+$' } | Select-Object -First 1).Substring(4)
                $profile=$script:Sources | Where-Object ProfileSid -eq $sid
                $list=@($Arguments | Where-Object { $_.StartsWith('/listfiles:') })[0].Substring(11)
                $entry=Join-Path $profile.ProfilePath 'Documents\fixture.txt'
                if ($script:EmptyFileList) { $entry='C:\Unselected\fixture.txt' }
                [IO.File]::WriteAllText($list,$entry)
            }
        } elseif ($Name -eq 'loadstate.exe') {
            $map=@($Arguments | Where-Object { $_.StartsWith('/mu:') })
            if ($map.Count) { $accountName=(($map[0].Substring(4) -split ':',2)[1] -split '\\')[-1]; $sid=$script:Accounts[$accountName].Sid }
            else { $sid=($Arguments | Where-Object { $_ -match '^/ui:S-1-5-21-\d+-\d+-\d+-\d+$' } | Select-Object -First 1).Substring(4) }
            $script:Destinations+=([pscustomobject]@{SID=$sid;LocalPath=(Join-Path $script:FixtureRoot ('Destination/'+$sid));Loaded=$false})
        }
        $warn=($script:WarnCapture -and $Name -eq 'scanstate.exe' -and -not $config.Count) -or ($script:WarnRestore -and $Name -eq 'loadstate.exe')
        $code=0; if ($warn) { $code=$script:WarningExitCode; Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -DiagnosticOnly:($code -eq 0) -Message 'Synthetic native warning.' }
        [pscustomobject]@{ExitCode=$code;HasWarnings=$warn;HasOutcomeWarnings=($code -eq 3);ErrorLines=0;WarningLines=0;NonFatalRecords=0}
    }
    # Robocopy, raw security and the once-per-computer marker are replaced; the
    # fake writes a UTF-16 log like Robocopy's /UNILOG with a totals table.
    $script:RobocopyCalls=New-Object Collections.Generic.List[object]; $script:RobocopyFailFile=$false
    $script:Security=@{}; $script:RestoredIds=@{}
    function script:Invoke-SfsuRobocopy {
        param([string[]]$Arguments,[string]$Log,$Run,[string]$StepId,[string]$Label,$Control)
        $script:RobocopyCalls.Add([pscustomobject]@{Arguments=$Arguments;Label=$Label;Step=$StepId})
        [void][IO.Directory]::CreateDirectory($Arguments[1])
        $failed=[int]$script:RobocopyFailFile
        $text="-------`r`n   Started : Synthetic`r`n"
        if ($failed) { $text+="`t2026/12/20 11:18:05 ERROR 32 (0x00000020) Copying File C:\Fixture\in use.txt`r`nThe process cannot access the file because it is being used by another process.`r`n" }
        $text+="               Total    Copied   Skipped  Mismatch    FAILED    Extras`r`n    Dirs :         1         1         0         0         0         0`r`n   Files :         "+(1+$failed)+"         1         0         0         "+$failed+"         0`r`n   Bytes :        10        10         0         0         0         0`r`n"
        [IO.File]::WriteAllText($Log,$text,[Text.Encoding]::Unicode)
        Add-SfsuRawLog -Run $Run -Name ([IO.Path]::GetFileName($Log)) -StepId $StepId
        if ($failed) { 9 } else { 1 }
    }
    function script:Read-SfsuItemSecurity([string]$Path) { 'O:S-1-5-21-11-22-33-1001D:AI(A;ID;FA;;;SY)(A;;0x1301bf;;;S-1-5-21-11-22-33-1003)' }
    function script:Write-SfsuItemSecurity([string]$Path,[string]$Sddl) { $script:Security[$Path]=$Sddl }
    function script:Get-SfsuOutsideRestoredDate([string]$Id) { if ($script:RestoredIds.ContainsKey($Id)) { $script:RestoredIds[$Id] } else { '' } }
    function script:Set-SfsuOutsideRestoredDate([string]$Id,[string]$Value) { $script:RestoredIds[$Id]=$Value }
} $root @($local,$domain)

$originalPrinterReview=& $module { ${function:Get-SfsuPrinterReview} }
& $module { function script:Get-SfsuPrinterReview { [pscustomobject]@{Printers=@();Error='';Reviewed=$false} } }
try {
    $local.Loaded=$true
    $blockedReview=Invoke-SfsuCaptureReview -PackageRoot $root -Profiles @($local)
    Assert-True ($blockedReview.BlockedProfileMessage.Contains($local.DisplayName) -and $blockedReview.BlockedProfileMessage.Contains($local.ProfilePath)) 'Loaded-profile planning returns the affected identity for an acknowledgement dialog.'
    Assert-True ($blockedReview.BlockedProfileMessage -match 'Sign out.*Refresh profiles' -and (Test-Path -LiteralPath $blockedReview.ReportPath)) 'The blocked review retains a report and actionable sign-out guidance.'
    $blockedCapture=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $local))
    Assert-True ($blockedCapture.Outcome -eq 'Failed' -and $blockedCapture.BlockedProfileMessage -and $blockedCapture.Paths.Count -eq 0 -and (& $module { $script:Calls.Count }) -eq 0) 'Loaded-profile capture returns the same structured block before reserving stores or invoking USMT.'
    $local.Loaded=$false
    & $module { param($sid) $script:FreshLoadedSid=$sid } $local.ProfileSid
    $blockedReview=Invoke-SfsuCaptureReview -PackageRoot $root -Profiles @($local)
    Assert-True ($blockedReview.BlockedProfileMessage -match 'signed in or still in use') 'Fresh profile registration detects a loaded profile even when the selected row says signed out.'
    $blockedCapture=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $local))
    Assert-True ($blockedCapture.Outcome -eq 'Failed' -and $blockedCapture.BlockedProfileMessage -and $blockedCapture.Paths.Count -eq 0) 'The live loaded-profile recheck carries the acknowledgement request through capture finalization.'
    $blockedEvents=[IO.File]::ReadAllText((Join-Path $blockedCapture.RunDirectory 'events.jsonl'))
    Assert-True ($blockedEvents -match 'SfsuProfileInUse|signed in or still in use' -and $blockedEvents -match 'RunFinished') 'The sign-out blocker is retained in the finalized journal.'
} finally {
    $local.Loaded=$false
    & $module { param($original) $script:FreshLoadedSid=''; ${function:Get-SfsuPrinterReview}=$original } $originalPrinterReview
}

$ruleArgs=@(& $module { Get-SfsuRuleArguments C:\rules })
Assert-True ($ruleArgs.Count -eq 4 -and @($ruleArgs | Where-Object { $_ -like '*/i:*MigUser*' }).Count -eq 0) 'Exactly MigApp, MigDocs, campus policy and Config are separate native arguments.'
$userArgs=@(& $module { Get-SfsuUserArguments 'S-1-5-21-11-22-33-1001' })
Assert-True ($userArgs.Count -eq 3 -and $userArgs[0] -ceq '/ue:*' -and $userArgs[1] -ceq '/ui:S-1-5-21-11-22-33-1001' -and $userArgs[2] -ceq '/ui:S-1-5-21-11-22-33-1001_Classes') 'Exact SID and Classes filters avoid another RID with a matching prefix.'
Assert-Throws { & $module { Get-SfsuUserArguments '*' } } 'exact source' 'Wildcard user selection is refused.'
$badReview=New-Review $local; $badReview.Reviewed=$false
Assert-Throws { New-SfsuMigrationPolicy (Join-Path $root 'bad.xml') $badReview $root } 'Review included' 'Unaccepted folder review still blocks policy generation.'
Assert-Throws { Set-SfsuCaptureLocations $badReview -ExcludedFolders @('C:\') } 'whole volume' 'Whole-volume exclusions are refused.'
Assert-Throws { Set-SfsuCaptureLocations $badReview -IncludedFolders @('relative\folder') } 'relative' 'Relative folder selections are refused.'
Assert-Throws { Set-SfsuCaptureLocations $badReview -IncludedFolders @('C:\%USERNAME%') } 'literal folder' 'Picker paths cannot be reinterpreted using employee environment variables.'
Assert-Throws { Set-SfsuCaptureLocations $badReview -ExcludedFolders @($local.ProfilePath) } 'entire employee profile' 'Excluding the entire selected employee is refused.'
$shared=Join-Path $root 'Shared & Files'; $extra=Join-Path $local.ProfilePath 'Extra'; $omitted=Join-Path $shared 'Omitted'
foreach ($path in @($shared,$extra,$omitted)) { [void][IO.Directory]::CreateDirectory($path) }
Assert-Throws { Set-SfsuCaptureLocations $badReview -IncludedFolders @($shared,(Join-Path $root 'missing')) } 'unavailable' 'A missing additional folder blocks the whole selection.'
Assert-True (-not $badReview.Reviewed -and -not $badReview.PSObject.Properties['AdditionalInclusions']) 'Invalid selections leave the original review untouched.'
Set-SfsuCaptureLocations $badReview -IncludedFolders @($shared,$shared.ToUpperInvariant(),$extra) -ExcludedFolders @($omitted) | Out-Null
Assert-True ($badReview.Reviewed -and $badReview.AdditionalInclusions.Count -eq 2 -and $badReview.AdditionalExclusions.Count -eq 1) 'General directory selections are deduplicated and accepted without an extra confirmation flag.'
$customPolicy=New-SfsuMigrationPolicy (Join-Path $root 'custom.xml') $badReview (Join-Path $root 'Toolkit') @($domain.ProfilePath)
[xml]$customXml=[IO.File]::ReadAllText((Join-Path $root 'custom.xml'))
$userIncludes=@($customXml.SelectNodes('//component[@context="User"]//include/objectSet/pattern') | ForEach-Object InnerText)
$systemIncludes=@($customXml.SelectNodes('//component[@context="System"]//include/objectSet/pattern') | ForEach-Object InnerText)
Assert-True ($userIncludes -contains '%CSIDL_PROFILE%\Extra [*]' -and $userIncludes -contains '%CSIDL_PROFILE%\Extra\* [*]') 'In-profile inclusions cover direct files/subfolders using destination-profile relocation.'
$excludedPatterns=@($customXml.SelectNodes('//unconditionalExclude/objectSet/pattern') | ForEach-Object InnerText)
Assert-True ($systemIncludes -notcontains ($shared+' [*]') -and $userIncludes -notcontains ($shared+' [*]') -and @($excludedPatterns | Where-Object { $_ -eq ($shared+'\* [*]') }).Count -eq 2) 'Outside-profile inclusions are left to Robocopy: USMT excludes them in both contexts instead of including them.'
$outsidePolicy=New-SfsuMigrationPolicy (Join-Path $root 'outside.xml') $badReview (Join-Path $root 'Toolkit') @($domain.ProfilePath) -OutsideExclusions ([pscustomobject]@{Folders=@('D:\Projects','C:\Data [old]');Roots=@('C:\','D:\')})
$outsidePatterns=@(([xml][IO.File]::ReadAllText((Join-Path $root 'outside.xml'))).SelectNodes('//unconditionalExclude/objectSet/pattern') | ForEach-Object InnerText)
Assert-True (@($outsidePatterns | Where-Object { $_ -in @('D:\Projects\* [*]','C:\ [*]','D:\ [*]','C:\Data *old*\* [*]') }).Count -eq 8 -and $outsidePolicy.OutsideProfileRoots.Count -eq 2) 'Drive-level folders and root files Robocopy handles are excluded from USMT in both contexts; brackets become wildcards.'
Assert-True (@($customXml.SelectNodes('//unconditionalExclude/objectSet/pattern') | Where-Object InnerText -eq ($omitted+'\* [*]')).Count -eq 2) 'Added exclusions remain unconditional in both contexts even inside an included folder.'
Assert-True ($customPolicy.AdditionalInclusions.Count -eq 2 -and $customPolicy.AdditionalExclusions -contains $omitted -and $customPolicy.Version -eq '2026.12.20.1') 'Versioned policy evidence retains the exact added inclusion/exclusion folders.'
$folderList=Get-SfsuCaptureFolderPolicy $badReview (Join-Path $root 'Toolkit') @($domain.ProfilePath)
Assert-True ($folderList.DisplayExcludedFolders -contains $omitted -and $folderList.DisplayExcludedFolders -contains $domain.ProfilePath -and $folderList.DisplayExcludedFolders -contains (Join-Path $root 'Toolkit') -and $folderList.DisplayExcludedFolders -contains (Join-Path $local.ProfilePath 'AppData\Local\Temp')) 'The displayed exclusion model includes added folders, other profiles, toolkit and resolved temporary directories.'
Set-SfsuCaptureLocations $reviews[0] -IncludedFolders @($shared,$extra) -ExcludedFolders @($omitted) | Out-Null

$captureControl=[hashtable]::Synchronized(@{CancelRequested=$false;Message='';Percent=-1})
$capture=Invoke-SfsuCapture -PackageRoot $root -Reviews $reviews -Control $captureControl
Assert-True ($capture.Outcome -eq 'Completed' -and $capture.Errors.Count -eq 0 -and $capture.Paths.Count -eq 2) 'A clean synthetic multi-profile capture completes without routine acceptance warnings.'
Assert-True ($captureControl.ProgressSnapshot.Outcome -eq 'Completed' -and $captureControl.ProgressSnapshot.OverallPercent -eq 100 -and $captureControl.Workflow.Weights.Count -eq 2) 'Capture publishes size-weighted terminal progress only after verification and reporting.'
$catalog=@(Get-SfsuBackupCatalog $root)
Assert-True ($catalog.Count -eq 2 -and @($catalog | Where-Object Status -eq 'Captured - store verified').Count -eq 2) 'Verified native captures have a readable store-verification status in the catalog.'
$manifest=(Read-SfsuBackupManifest $capture.Paths[0]).Data
Assert-True ($manifest.Engine.ToolVersion -eq '10.0.19041.5856' -and $manifest.Engine.SourceOS -eq '10.0.19045') 'Windows 10 capture retains its own native build and source OS evidence.'
$request=& $module { $script:ToolsetRequests[0] }
Assert-True ($request.Operation -eq 'Backup' -and $request.Build -eq 19045 -and $request.Architecture -eq 'amd64') 'Capture requests tools using the actual host build, operation and native architecture.'
Assert-True ($manifest.SchemaVersion -eq 4 -and $manifest.HasMigrationData -and $manifest.Engine.VerifyExitCode -eq 0 -and -not $manifest.Engine.EfsDecryptionVerified) 'Metadata records structural verification without inventing EFS decryption evidence.'
Assert-True ($manifest.Engine.Inclusion.Confirmed -and $manifest.Engine.Inclusion.ProfileFileCount -eq 1 -and $manifest.Engine.Inclusion.SourceSid -eq $local.ProfileSid) 'Positive selected-profile file evidence is saved separately from store integrity.'
$calls=@(& $module { $script:Calls.ToArray() })
$firstCapture=0; while ($firstCapture -lt $calls.Count -and -not @($calls[$firstCapture].Arguments | Where-Object { $_ -like '/listfiles:*' }).Count) { $firstCapture++ }
Assert-True (@($calls[0..($firstCapture-1)] | Where-Object { @($_.Arguments | Where-Object { $_ -like '/p:*' }).Count }).Count -eq 2) 'Every selected profile is estimated before the first capture so size weights stay stable.'
$scan=@($calls | Where-Object { $_.Name -eq 'scanstate.exe' -and $_.Label -like 'Capturing*' })
Assert-True ($scan.Count -eq 2 -and @($scan[0].Arguments | Where-Object { $_ -eq '/efs:copyraw' }).Count -eq 1 -and $scan[0].Arguments -contains '/r:2' -and $scan[0].Arguments -contains '/w:3') 'Capture uses native EFS raw preservation and bounded native retries.'
Assert-True (@($calls.Arguments | Where-Object { $_ -match '^/(o|encrypt|key|lac|lae)(:|$)' }).Count -eq 0) 'Capture never overwrites stores, encrypts them or passes account/key secrets.'
$policyPath=Join-Path $capture.Paths[0] 'Policy/SfsuPolicy.xml'; $xml=[xml][IO.File]::ReadAllText($policyPath)
foreach ($extension in @('exe','msi','ost','tmp')) { Assert-True (@($xml.SelectNodes('//unconditionalExclude/objectSet/script') | Where-Object InnerText -eq ('MigXmlHelper.GenerateDrivePatterns("* [*.'+$extension+']", "Fixed")')).Count -eq 2) ('Fixed-drive '+$extension+' exclusion applies in both contexts.') }
foreach ($browserFile in @('Bookmarks','History','places.sqlite')) { Assert-True ($xml.OuterXml.Contains('['+$browserFile+']')) ('Browser capture includes '+$browserFile+'.') }
Assert-True ($xml.OuterXml.Contains('CacheStorage') -and $xml.OuterXml.Contains('cache2') -and $xml.OuterXml.Contains('Windows Defender') -and $xml.OuterXml.Contains('OneDrive')) 'Browser caches, Defender and cloud roots have unconditional exclusions.'
$config=[xml][IO.File]::ReadAllText((Join-Path $capture.Paths[0] 'Policy/Config.xml'))
Assert-True ($config.SelectSingleNode('//component[@ID="Windows-Defender-AM-Engine"]').migrate -eq 'no' -and $config.SelectSingleNode('//component[@ID="office16"]').migrate -eq 'yes') 'Generated config disables Defender without changing default Office migration.'
Assert-True ($config.SelectNodes('/Configuration/Policies/ErrorControl/fileError/fatal').Count -eq 2 -and $config.SelectSingleNode('/Configuration/Policies/ErrorControl/fileError/fatal').InnerText -eq '* [*]') 'Disk-full fatal rules use the documented Policies hierarchy and text patterns.'

$plans=@(& $module { param($root,$backups) Get-SfsuRestorePlans $root $backups } $root $catalog)
$localPlan=@($plans | Where-Object AccountType -eq 'Local')[0]
$domainPlan=@($plans | Where-Object AccountType -eq 'Domain')[0]
$secure=[Net.NetworkCredential]::new('','Harbor-only-Password!29').SecurePassword
foreach ($plan in $plans) { if ($plan.AccountType -eq 'Local') { $plan.LocalOptions=[pscustomobject]@{Password=$secure;Administrator=$false} } }
$blocked=Invoke-SfsuRestore -PackageRoot $root -Backups $plans
Assert-True ($blocked.Outcome -eq 'Failed' -and ($blocked.Errors -join ' ') -match 'domain account needs' -and (& $module { $script:Mutations.Count }) -eq 0) 'A domain account without an administrator choice stops the restore before any change.'
$domainPlan.DomainOptions=[pscustomobject]@{Administrator=$false}
$weak=[Net.NetworkCredential]::new('','Short!9').SecurePassword
try {
    $localPlan.LocalOptions.Password=$weak
    $before=(& $module { $script:Calls.Count })
    $blocked=Invoke-SfsuRestore -PackageRoot $root -Backups $plans
    Assert-True ($blocked.Outcome -eq 'Failed' -and ($blocked.Errors -join ' ') -match '12 characters' -and (& $module { $script:Mutations.Count }) -eq 0 -and (& $module { $script:Calls.Count }) -eq $before) 'A weak local password fails whole-batch preflight before native work or any account/data mutation.'
} finally { $localPlan.LocalOptions.Password=$secure; $weak.Dispose() }
& $module { $script:CollideName='LocalOne' }
$before=(& $module { $script:Calls.Count })
$blocked=Invoke-SfsuRestore -PackageRoot $root -Backups $plans
Assert-True ($blocked.Outcome -eq 'Failed' -and (& $module { $script:Mutations.Count }) -eq 0 -and (& $module { $script:Calls.Count }) -eq $before) 'Any existing local account stops the entire batch before verification, provisioning or LoadState.'
& $module { $script:CollideName='' }
$collisionFolder=Join-Path $root 'Destination/DomainOne'; [void][IO.Directory]::CreateDirectory($collisionFolder)
$blocked=Invoke-SfsuRestore -PackageRoot $root -Backups $plans
Assert-True ($blocked.Outcome -eq 'Failed' -and (& $module { $script:Mutations.Count }) -eq 0) 'A domain-profile folder collision also stops all local/domain targets before changes.'
# Remove only the exact empty synthetic collision folder that this test created.
[IO.Directory]::Delete($collisionFolder,$false)
& $module { $script:FailName='usmtutils.exe' }
$blocked=Invoke-SfsuRestore -PackageRoot $root -Backups $plans
Assert-True ($blocked.Outcome -eq 'Failed' -and (& $module { $script:Mutations.Count }) -eq 0) 'Failed pre-restore store verification prevents every account/data mutation.'
& $module { $script:FailName='' }
$restoreControl=[hashtable]::Synchronized(@{CancelRequested=$false;Message='';Percent=-1})
# USMT may have carried the old computer's membership over.
& $module { param($sid) $script:DomainAdmins.Add($sid) } $domainPlan.ProfileSid
$restore=Invoke-SfsuRestore -PackageRoot $root -Backups $plans -Control $restoreControl
Assert-True ($restore.Outcome -eq 'Completed' -and $restore.Errors.Count -eq 0) 'Clean synthetic mixed local/domain restore completes without routine acceptance warnings.'
$request=& $module { $script:ToolsetRequests[$script:ToolsetRequests.Count-1] }
Assert-True ($request.Operation -eq 'Restore' -and $request.Build -eq 26100) 'Restore selects tools for the Windows 11 host rather than the saved Windows 10 capture version.'
Assert-True ((Read-SfsuBackupManifest $capture.Paths[0]).Data.Engine.ToolVersion -eq '10.0.19041.5856') 'A different restore build does not rewrite the saved capture version.'
Assert-True ($restoreControl.ProgressSnapshot.Outcome -eq 'Completed' -and $restoreControl.ProgressSnapshot.OverallPercent -eq 100) 'Restore reaches 100 only after account finalization and report handling.'
$calls=@(& $module { $script:Calls.ToArray() })
$loads=@($calls | Where-Object Name -eq 'loadstate.exe')
Assert-True ($loads.Count -eq 2 -and @($loads | Where-Object { $_.Arguments -match '^/mu:' }).Count -eq 1) 'Only local recreation uses a same-name local mapping; domain identity has no remapping.'
Assert-True (@($loads.Arguments | Where-Object { $_ -match '^/(lac|lae|md)(:|$)' -or $_.Contains('Harbor-only-Password') }).Count -eq 0) 'No password, /lac, /lae or different-domain mapping enters LoadState arguments.'
Assert-True ((& $module { $script:Accounts['LocalOne'].Enabled }) -and -not (& $module { $script:Accounts['LocalOne'].Administrator })) 'Local accounts are always enabled and standard-user choices are applied after restoration.'
Assert-True ((& $module { $script:DomainAdmins.Count }) -eq 0) 'An unchecked domain account loses an administrator membership carried over by USMT.'
$events=[IO.File]::ReadAllText((Join-Path $restore.RunDirectory 'events.jsonl'))
Assert-True ($events.Contains('CaptureToolVersion') -and $events.Contains('10.0.19041.5856') -and $events.Contains('RestoreToolVersion') -and $events.Contains('10.0.26100.9457')) 'Cross-build restore is allowed and journals capture/restore versions separately.'
$localLoad=@($loads | Where-Object { $_.Arguments -match '^/mu:' })[0]
$restoreRules=@($localLoad.Arguments | Where-Object { $_ -match '^/(i|config):' })
Assert-True ($restoreRules.Count -eq 4 -and @($restoreRules | Where-Object { -not $_.Contains($localPlan.PolicyDirectory) }).Count -eq 0) 'Cross-build restore keeps the exact saved policy directory instead of using replacement toolset XML.'
Assert-True (-not $events.Contains('Harbor-only-Password!29') -and $events.Contains('Enabled=True; Administrators member=False')) 'Reports record final account choices while excluding the password.'
Assert-True ($events.Contains('Administrator of this computer: No.') -and $events.Contains('was in the Administrators group after the data restore and was removed')) 'The report records the domain administrator choice and the removal.'
Assert-True (-not $events.Contains('EFS-file decryption') -and -not $events.Contains('"Severity":"WARNING"')) 'Clean results have no unconditional EFS/sign-in acceptance warnings.'
Assert-True ($events.Contains('DisabledAccountCreated') -and $events.Contains('S-1-5-21-44-55-66-1001') -and $events.Contains('ProfileRegistrationConfirmed')) 'Destination SIDs and per-profile stages are durable in the run journal.'

# Data outside user profiles (D114-D118): copied once per backup run by Robocopy,
# shared by every profile backup of the run and restored once per computer.
$manifests=@($capture.Paths | ForEach-Object { (Read-SfsuBackupManifest $_).Data })
$outsideId=[string]$manifests[0].OutsideProfiles.Id
Assert-True ($outsideId -match '^[0-9a-f]{32}$' -and @($manifests | Where-Object { $_.OutsideProfiles.Id -ceq $outsideId -and $_.OutsideProfiles.Status -eq 'Copied' }).Count -eq 2) 'Both profile backups of one run refer to the same single copy of outside-profile data.'
$outsideFolder=Join-Path (Join-Path $root 'Outside Profiles') $manifests[0].OutsideProfiles.Folder
$outsideRecord=ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $outsideFolder 'outside.json')))
$backupCopies=@(& $module { $script:RobocopyCalls | Where-Object { $_.Label -like 'Copying*' } })
Assert-True ($backupCopies.Count -eq 1 -and @($outsideRecord.Items).Count -eq 1 -and $outsideRecord.Items[0].Source -eq $shared -and $outsideRecord.Items[0].Origin -eq 'Added') 'A folder added outside the profile is copied once by Robocopy, not by USMT for each profile.'
$copyArgs=@($backupCopies[0].Arguments)
Assert-True ($copyArgs[0] -eq $shared -and @(@('/B','/COPY:DAT','/DCOPY:DAT','/R:0','/W:0','/XJ','/FFT','/NFL','/NDL','/E') | Where-Object { $copyArgs -notcontains $_ }).Count -eq 0) 'Backup copies use backup mode, data and timestamps only, no retries, no links, FAT-safe times and no per-file lines.'
Assert-True (($copyArgs -join '|').Contains('/XF|*.exe|*.msi|*.msp|*.msu|*.msix|*.msixbundle|*.appx|*.appxbundle|*.ost|*.tmp') -and ($copyArgs -join '|').Contains('/XD|'+$omitted)) 'Robocopy respects the file-type exclusions and the reviewed folder exclusion.'
$permissionFile=Join-Path $outsideFolder 'Permissions\1.txt'
$permissionLines=[IO.File]::ReadAllLines($permissionFile,[Text.Encoding]::Unicode)
Assert-True ((Get-FileHash -LiteralPath $permissionFile -Algorithm SHA256).Hash -ceq $outsideRecord.Items[0].PermissionSha256 -and $permissionLines[-1].StartsWith("`tO:S-1-5-21-11-22-33-1001") -and @($permissionLines | Where-Object { $_ -like 'Omitted*' }).Count -eq 0) 'Owners and permissions are saved in our own file by SID, the copied folder last, without excluded folders.'
$outsideRestore=@(& $module { $script:RobocopyCalls | Where-Object Step -eq 'outside' })
Assert-True ($outsideRestore.Count -eq 2 -and @($outsideRestore[1].Arguments) -contains '/XC' -and @($outsideRestore[1].Arguments) -contains '/XO' -and @($outsideRestore[1].Arguments) -contains '/XN' -and (& $module { $script:RestoredIds.Count }) -eq 1) 'The mixed restore copied the shared data once, kept existing files and recorded it for this computer.'
Assert-True (@(Get-Content -LiteralPath (Join-Path $restore.RunDirectory 'events.jsonl') | ForEach-Object { ConvertFrom-Json $_ } | Where-Object { $_.StepId -eq 'outside' -and $_.Message.StartsWith('Restored '+$shared+' to '+$shared+': 1 file copied') }).Count -eq 1) 'The restore report says where the outside-profile data went.'
& $module { $script:RobocopyCalls.Clear(); $script:Destinations=@(); $script:Accounts=@{} }
$againRestore=Invoke-SfsuRestore -PackageRoot $root -Backups @($domainPlan)
Assert-True ($againRestore.Outcome -eq 'Completed' -and (& $module { $script:RobocopyCalls.Count }) -eq 0 -and [IO.File]::ReadAllText((Join-Path $againRestore.RunDirectory 'events.jsonl')).Contains('was already restored on this computer')) 'A later restore of another backup from the same run does not copy the shared data again.'
$targets=& $module {
    function script:Test-SfsuOutsidePathExists([string]$Path) { $Path -in @('C:\Projects (from D drive)','C:\Projects (from D drive 2)') }
    $reserved=@{}
    @((Get-SfsuOutsideTarget ([pscustomobject]@{Kind='Folder';Drive='E';Source='E:\Data'}) 'E' 'C' $reserved),
      (Get-SfsuOutsideTarget ([pscustomobject]@{Kind='RootFiles';Drive='E';Source='E:\'}) 'E' 'C' $reserved),
      (Get-SfsuOutsideTarget ([pscustomobject]@{Kind='Folder';Drive='D';Source='D:\Projects'}) 'E' 'C' $reserved),
      (Get-SfsuOutsideTarget ([pscustomobject]@{Kind='Folder';Drive='D';Source='D:\Work\Projects'}) 'E' 'C' $reserved),
      (Get-SfsuOutsideTarget ([pscustomobject]@{Kind='RootFiles';Drive='D';Source='D:\'}) 'E' 'C' $reserved))
    function script:Test-SfsuOutsidePathExists([string]$Path) { [IO.Directory]::Exists($Path) -or [IO.File]::Exists($Path) }
}
Assert-True ($targets[0] -eq 'C:\Data' -and $targets[1] -eq 'C:\') 'Items from the old Windows drive return to the same place on this Windows drive, even when the old one was not C:.'
Assert-True ($targets[2] -eq 'C:\Projects (from D drive 3)' -and $targets[3] -eq 'C:\Projects (from D drive 4)' -and $targets[4] -eq 'C:\Root files (from D drive)') 'Second-drive items get a "(from D drive)" name, numbered past existing and already planned names.'
$own=& $module { ConvertTo-SfsuOwnSddl 'O:S-1-5-21-1-2-3-1001D:AI(A;OICIID;FA;;;SY)(A;OICI;0x1301bf;;;S-1-5-21-1-2-3-1003)' }
Assert-True ($own -ceq 'O:S-1-5-21-1-2-3-1001D:P(A;OICI;FA;;;SY)(A;OICI;0x1301bf;;;S-1-5-21-1-2-3-1003)') 'The top restored item keeps exactly its saved entries and stops inheriting from its new parent.'
$skipReview=& $module {
    param($package)
    function script:Get-SfsuOutsideDrives { @([pscustomobject]@{Letter='C';Root='C:\';FileSystem='NTFS'},[pscustomobject]@{Letter='D';Root='D:\';FileSystem='NTFS'}) }
    function script:Get-SfsuOutsideSystemDrive { 'C' }
    function script:Get-SfsuOutsideRootItems([string]$Root) {
        $normal=[IO.FileAttributes]::Directory; $hiddenSystem=[IO.FileAttributes]'Directory,Hidden,System'
        if ($Root -eq 'C:\') { @(
            [pscustomobject]@{Name='Windows';Path='C:\Windows';IsFolder=$true;Attributes=$normal;Length=0L},
            [pscustomobject]@{Name='Users';Path='C:\Users';IsFolder=$true;Attributes=$normal;Length=0L},
            [pscustomobject]@{Name='Data';Path='C:\Data';IsFolder=$true;Attributes=$normal;Length=0L},
            [pscustomobject]@{Name='Intel';Path='C:\Intel';IsFolder=$true;Attributes=$normal;Length=0L},
            [pscustomobject]@{Name='$Recycle.Bin';Path='C:\$Recycle.Bin';IsFolder=$true;Attributes=$hiddenSystem;Length=0L},
            [pscustomobject]@{Name='Hidden Vendor';Path='C:\Hidden Vendor';IsFolder=$true;Attributes=$hiddenSystem;Length=0L},
            [pscustomobject]@{Name='pagefile.sys';Path='C:\pagefile.sys';IsFolder=$false;Attributes=[IO.FileAttributes]'Hidden,System,Archive';Length=1L},
            [pscustomobject]@{Name='notes.txt';Path='C:\notes.txt';IsFolder=$false;Attributes=[IO.FileAttributes]::Archive;Length=5L},
            [pscustomobject]@{Name='setup.exe';Path='C:\setup.exe';IsFolder=$false;Attributes=[IO.FileAttributes]::Archive;Length=5L}) }
        else { @(
            [pscustomobject]@{Name='Profiles';Path='D:\Profiles';IsFolder=$true;Attributes=$normal;Length=0L},
            [pscustomobject]@{Name='Toolkit';Path='D:\Toolkit';IsFolder=$true;Attributes=$normal;Length=0L},
            [pscustomobject]@{Name='Projects';Path='D:\Projects';IsFolder=$true;Attributes=$normal;Length=0L}) }
    }
    $review=Get-SfsuOutsideReview -PackageRoot $package -ProfilePaths @('D:\Profiles\alpha')
    $exclusions=Get-SfsuOutsideUsmtExclusions $review
    [pscustomobject]@{Review=$review;Exclusions=$exclusions;Summary=(Get-SfsuOutsideDriveSummary $review.Drives[0])}
} 'D:\Toolkit\Package'
$cDrive=$skipReview.Review.Drives[0]; $dDrive=$skipReview.Review.Drives[1]
Assert-True ((@($cDrive.Copy | ForEach-Object Name) -join '|') -eq 'Data|notes.txt' -and (@($dDrive.Copy | ForEach-Object Name) -join '|') -eq 'Projects') 'Only items an end user created are chosen: Windows, setup, profile, toolkit, hidden-system and excluded-type items are skipped.'
Assert-True (@($cDrive.Skip | Where-Object { $_.Name -eq 'Hidden Vendor' -and $_.Reason -eq 'protected Windows item' }).Count -eq 1 -and @($dDrive.Skip | Where-Object { $_.Name -eq 'Profiles' -and $_.Reason -eq 'holds user profiles' }).Count -eq 1) 'Skipped items carry a plain reason, and a profile folder on another drive is protected.'
Assert-True ($skipReview.Exclusions.Folders -contains 'C:\Data' -and $skipReview.Exclusions.Folders -contains 'C:\Intel' -and $skipReview.Exclusions.Folders -notcontains 'C:\Windows' -and $skipReview.Exclusions.Folders -notcontains 'C:\Users' -and $skipReview.Exclusions.Folders -notcontains 'D:\Profiles' -and $skipReview.Exclusions.Roots.Count -eq 2) 'USMT stops carrying drive-level data but keeps Windows, program settings and profile folders.'
Assert-True ($skipReview.Summary -like 'C: (Windows drive) 1 folder: Data; 1 file at the top of the drive: notes.txt') 'The drive checklist describes what each drive would copy.'
$log=Join-Path $root 'robocopy-sample.log'
[IO.File]::WriteAllText($log,("`t2026/12/20 11:18:05 ERROR 32 (0x00000020) Copying File C:\Data\in use.txt`r`nThe process cannot access the file because it is being used by another process.`r`n`t2026/12/20 11:18:06 ERROR 5 (0x00000005) Copying File C:\Data\private.txt`r`nAccess is denied.`r`n               Total    Copied   Skipped  Mismatch    FAILED    Extras`r`n    Dirs :         3         3         0         0         0         0`r`n   Files :        12        10         0         0         2         0`r`n   Bytes :      2048      1024         0         0      1024         0`r`n"),[Text.Encoding]::Unicode)
$parsed=& $module { param($path) $result=Read-SfsuRobocopyLog $path; [pscustomobject]@{Result=$result;List=@(Get-SfsuRobocopyFailureList $result)} } $log
Assert-True ($parsed.Result.Parsed -and $parsed.Result.Files.Failed -eq 2 -and $parsed.Result.Bytes.Copied -eq 1024 -and $parsed.List[0] -eq 'C:\Data\in use.txt - another program had it open' -and $parsed.List[1] -eq 'C:\Data\private.txt - access was denied') 'Native Robocopy logs give the totals and each failed file with a plain reason.'
$unreadable=& $module { param($path) Read-SfsuRobocopyLog $path } (Join-Path $root 'missing.log')
Assert-True (-not $unreadable.Parsed -and $unreadable.Problem) 'A missing or unreadable log is reported as such rather than guessed.'

$metadataPath=Join-Path $localPlan.Path 'backup.json'; $originalMetadata=[IO.File]::ReadAllText($metadataPath)
try {
    $historical=ConvertFrom-Json $originalMetadata; $historical.Status='CapturedWithWarnings'; $historical.Engine.CaptureWarnings=$true
    $historical.Engine.PSObject.Properties.Remove('OutcomeWarnings'); $historical.Engine.PSObject.Properties.Remove('DiagnosticWarnings')
    [IO.File]::WriteAllText($metadataPath,(ConvertTo-Json $historical -Depth 20))
    & $module { $script:Destinations=@(); $script:Accounts=@{} }
    $historicalRestore=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan)
    Assert-True ($historicalRestore.Outcome -eq 'Completed' -and [IO.File]::ReadAllText((Join-Path $historicalRestore.RunDirectory 'events.jsonl')).Contains('"DiagnosticOnly":true')) 'Historical warning status with successful capture/verification is retained as diagnostic history during a successful new restore.'
    $historical.Engine.CaptureExitCode=3
    [IO.File]::WriteAllText($metadataPath,(ConvertTo-Json $historical -Depth 20))
    & $module { $script:Destinations=@(); $script:Accounts=@{} }
    $historicalWarningRestore=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan)
    Assert-True ($historicalWarningRestore.Outcome -eq 'CompletedWithWarnings') 'A historical native warning exit remains visible as an outcome warning.'
    $historical.Engine.CaptureExitCode=0; $historical.Engine | Add-Member NoteProperty OutcomeWarnings $true
    [IO.File]::WriteAllText($metadataPath,(ConvertTo-Json $historical -Depth 20))
    & $module { $script:Destinations=@(); $script:Accounts=@{} }
    $requiredEvidenceRestore=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan)
    Assert-True ($requiredEvidenceRestore.Outcome -eq 'CompletedWithWarnings') 'A saved required-evidence warning is not reclassified as diagnostic-only merely because native exits were zero.'
    $older=ConvertFrom-Json $originalMetadata; $older.Engine.PSObject.Properties.Remove('Inclusion')
    [IO.File]::WriteAllText($metadataPath,(ConvertTo-Json $older -Depth 20))
    & $module { $script:Destinations=@(); $script:Accounts=@{} }
    $olderRestore=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan)
    Assert-True ($olderRestore.Outcome -eq 'CompletedWithWarnings' -and $olderRestore.Errors.Count -eq 0 -and [IO.File]::ReadAllText((Join-Path $olderRestore.RunDirectory 'events.jsonl')).Contains('no saved positive profile-file inclusion evidence')) 'Older schema-four stores remain usable with an honest missing-inclusion-evidence warning.'
    $invalid=ConvertFrom-Json $originalMetadata; $invalid.Engine.Inclusion.SourceSid='S-1-5-21-1-2-3-9999'
    [IO.File]::WriteAllText($metadataPath,(ConvertTo-Json $invalid -Depth 20))
    Assert-Throws { Read-SfsuBackupManifest $localPlan.Path } 'capture-inclusion' 'Saved inclusion evidence cannot claim a different source SID.'
} finally { [IO.File]::WriteAllText($metadataPath,$originalMetadata) }

# Domain administrator choices: granted when checked, a warning when Windows
# refuses, and never left behind unrequested when the restore stops.
$domainPlan.DomainOptions=[pscustomobject]@{Administrator=$true}
& $module { $script:Destinations=@(); $script:Accounts=@{}; $script:FailName=''; $script:DomainAdmins.Clear() }
$granted=Invoke-SfsuRestore -PackageRoot $root -Backups @($domainPlan)
Assert-True ($granted.Outcome -eq 'Completed' -and (& $module { param($sid) $script:DomainAdmins.Contains($sid) } $domainPlan.ProfileSid)) 'A checked domain account becomes an administrator of the computer.'
& $module { $script:Destinations=@(); $script:DomainAdmins.Clear(); $script:DomainAdminFailure=$true }
$refused=Invoke-SfsuRestore -PackageRoot $root -Backups @($domainPlan)
Assert-True ($refused.Outcome -eq 'CompletedWithWarnings' -and $refused.Errors.Count -eq 0 -and [IO.File]::ReadAllText((Join-Path $refused.RunDirectory 'events.jsonl')).Contains('Could not apply the administrator choice')) 'A refused administrator change is a report warning, not a stopped restore.'
$domainPlan.DomainOptions=[pscustomobject]@{Administrator=$false}
& $module { param($sid) $script:Destinations=@(); $script:DomainAdminFailure=$false; $script:DomainAdmins.Add($sid); $script:FailName='loadstate.exe' } $domainPlan.ProfileSid
$stopped=Invoke-SfsuRestore -PackageRoot $root -Backups @($domainPlan)
Assert-True ($stopped.Outcome -eq 'Failed' -and (& $module { $script:DomainAdmins.Count }) -eq 0) 'A stopped restore does not leave an unrequested domain administrator behind.'

# Fresh synthetic destination: fail LoadState after account creation and verify
# disablement, retained source store, no final account-settings application.
& $module { $script:Destinations=@(); $script:Accounts=@{}; $script:Mutations.Clear(); $script:FailName='loadstate.exe' }
$failed=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan,$domainPlan)
Assert-True ($failed.Outcome -eq 'Failed' -and -not (& $module { $script:Accounts['LocalOne'].Enabled }) -and (& $module { $script:Mutations.ToArray() }) -contains 'Disabled:LocalOne') 'Restore failure disables accounts created by this run and preserves partial data.'
Assert-True (Test-Path -LiteralPath (Join-Path $capture.Paths[0] 'Store/USMT/USMT.MIG')) 'Failure never deletes the source store.'
& $module { $script:Destinations=@(); $script:Accounts=@{}; $script:Mutations.Clear(); $script:FailName=''; $script:AccountFailure=$true }
$failed=Invoke-SfsuRestore -PackageRoot $root -Backups $plans
Assert-True ($failed.Outcome -eq 'Failed' -and (& $module { $script:Mutations.Count }) -eq 0) 'A failed account creation never disables an account that this run did not create.'

# A first-profile failure must not create the second local account. All source
# stores still verify before the first account mutation.
$secondLocal=New-Profile LocalTwo 4001
& $module { param($profile) $script:Sources+=@($profile); $script:AccountFailure=$false; $script:FailName='' } $secondLocal
$secondCapture=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $secondLocal))
$secondPlan=@(& $module { param($root,$backups) Get-SfsuRestorePlans $root $backups } $root @([pscustomobject]@{Path=$secondCapture.Paths[0]}))[0]
$secondPlan.LocalOptions=[pscustomobject]@{Password=$secure;Administrator=$false}
& $module { $script:Destinations=@(); $script:Accounts=@{}; $script:Mutations.Clear(); $script:Calls.Clear(); $script:FailName='loadstate.exe' }
$failed=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan,$secondPlan)
Assert-True ($failed.Outcome -eq 'Failed' -and -not (& $module { $script:Accounts.ContainsKey('LocalTwo') })) 'Failure of the first restore leaves later local accounts uncreated.'
$verifiedCalls=@(& $module { $script:Calls | Where-Object Name -eq 'usmtutils.exe' })
Assert-True ($verifiedCalls.Count -eq 2 -and @($verifiedCalls | Where-Object Mutations -ne 0).Count -eq 0) 'Both stores verify before any local account is created.'
& $module { $script:Destinations=@(); $script:Accounts=@{}; $script:Mutations.Clear(); $script:Calls.Clear(); $script:FailName='' }
$twoLocalRestore=Invoke-SfsuRestore -PackageRoot $root -Backups @($localPlan,$secondPlan)
$loads=@(& $module { $script:Calls | Where-Object Name -eq 'loadstate.exe' })
Assert-True ($twoLocalRestore.Outcome -eq 'Completed' -and $loads[0].Mutations -eq 1 -and $loads[1].Mutations -eq 2) 'Each account is created just before its own LoadState, with finalization after apply.'

$emptyProfile=New-Profile EmptyCapture 5001
& $module { param($profile) $script:Sources+=@($profile); $script:EmptyFileList=$true; $script:Calls.Clear() } $emptyProfile
$emptyCapture=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $emptyProfile))
$emptyManifest=(Read-SfsuBackupManifest $emptyCapture.Paths[0]).Data
Assert-True ($emptyCapture.Outcome -eq 'Failed' -and -not $emptyManifest.HasMigrationData -and @(& $module { $script:Calls | Where-Object Name -eq 'usmtutils.exe' }).Count -eq 0) 'An intact-looking synthetic store with no selected-profile files cannot become accepted migration data.'
& $module { $script:EmptyFileList=$false }

# Policy corruption blocks restore before any mutation, even when the metadata
# still claims that capture and verification succeeded.
& $module { $script:Destinations=@(); $script:Accounts=@{}; $script:FailName='' }
$original=[IO.File]::ReadAllText($policyPath); [IO.File]::WriteAllText($policyPath,$original+'<!-- altered -->')
Assert-Throws { & $module { param($root,$backups) Get-SfsuRestorePlans $root $backups } $root $catalog } 'rules changed' 'A changed policy snapshot is rejected before restore.'
[IO.File]::WriteAllText($policyPath,$original)

$warningProfile=New-Profile WarningCapture 6001
& $module { param($profile) $script:Sources=@($profile); $script:WarnCapture=$true } $warningProfile
$warningCapture=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $warningProfile))
$warningManifest=(Read-SfsuBackupManifest $warningCapture.Paths[0]).Data
Assert-True ($warningCapture.Outcome -eq 'Completed' -and $warningCapture.Errors.Count -eq 0 -and $warningManifest.Status -eq 'CapturedVerified' -and $warningManifest.Engine.DiagnosticWarnings) 'Exit-zero diagnostic warnings retain evidence while successful capture and verification report Completed.'
$warningEvents=Get-Content -LiteralPath (Join-Path $warningCapture.RunDirectory 'events.jsonl') | ForEach-Object { ConvertFrom-Json $_ }
Assert-True ($warningEvents[-1].Data.Outcome -eq 'Completed' -and @($warningEvents | Where-Object { $_.Severity -eq 'WARNING' -and $_.Data.DiagnosticOnly }).Count -gt 0) 'Diagnostic warnings stay in the completed capture report and journal.'
& $module { $script:WarnCapture=$false; $script:WarnRestore=$true; $script:Destinations=@(); $script:Accounts=@{}; $script:Mutations.Clear() }
$warningPlan=@(Invoke-SfsuRestorePlanning -PackageRoot $root -Backups @([pscustomobject]@{Path=$warningCapture.Paths[0]})).Plans
$warningPlan[0].LocalOptions=[pscustomobject]@{Password=$secure;Administrator=$false}
$diagnosticRestore=Invoke-SfsuRestore -PackageRoot $root -Backups $warningPlan
$diagnosticEvents=Get-Content -LiteralPath (Join-Path $diagnosticRestore.RunDirectory 'events.jsonl') | ForEach-Object { ConvertFrom-Json $_ }
Assert-True ($diagnosticRestore.Outcome -eq 'Completed' -and $diagnosticEvents[-1].Data.Outcome -eq 'Completed' -and @($diagnosticEvents | Where-Object { $_.Severity -eq 'WARNING' -and $_.Data.DiagnosticOnly }).Count -gt 0) 'Exit-zero restore diagnostics also remain available without changing Completed.'
& $module { $script:WarnRestore=$false; $script:WarnCapture=$true; $script:WarningExitCode=3 }
$nativeWarningProfile=New-Profile NativeWarning 6002
& $module { param($profile) $script:Sources=@($profile) } $nativeWarningProfile
$nativeWarning=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $nativeWarningProfile))
Assert-True ($nativeWarning.Outcome -eq 'CompletedWithWarnings' -and (Read-SfsuBackupManifest $nativeWarning.Paths[0]).Data.Status -eq 'CapturedWithWarnings') 'Native warning exit code 3 remains CompletedWithWarnings.'
& $module { $script:WarningExitCode=0 }
& $module { $script:WarnCapture=$false }

# A file Robocopy could not copy gives a final warning, with the file and a plain
# reason listed in the report; the profile backup itself stays verified.
$failedCopyProfile=New-Profile FailedCopy 6003
$failedCopyFolder=Join-Path $root 'Outside data'; [void][IO.Directory]::CreateDirectory($failedCopyFolder)
& $module { param($profile) $script:Sources=@($profile); $script:RobocopyFailFile=$true } $failedCopyProfile
$failedCopyReview=New-Review $failedCopyProfile; Set-SfsuCaptureLocations $failedCopyReview -IncludedFolders @($failedCopyFolder) | Out-Null
$failedCopy=Invoke-SfsuCapture -PackageRoot $root -Reviews @($failedCopyReview)
$failedReport=[IO.File]::ReadAllText($failedCopy.ReportPath)
Assert-True ($failedCopy.Outcome -eq 'CompletedWithWarnings' -and (Read-SfsuBackupManifest $failedCopy.Paths[0]).Data.Status -eq 'CapturedVerified' -and (Read-SfsuBackupManifest $failedCopy.Paths[0]).Data.OutsideProfiles.Status -eq 'CopiedWithWarnings') 'A file that could not be copied ends the backup with warnings and leaves the profile backup verified.'
Assert-True ($failedReport.Contains('<li>C:\Fixture\in use.txt - another program had it open</li>') -and $failedReport.Contains('1 file could not be copied (listed below)')) 'The report lists the file that was not copied with a plain reason.'
& $module { $script:RobocopyFailFile=$false }
Assert-Throws { Set-SfsuCaptureLocations $failedCopyReview -IncludedFolders @((Join-Path $root 'Profiles')) } 'holds no user profiles' 'A folder outside the profile that contains a user profile cannot be added.'

# Cancel during capture: metadata must stay non-restorable and the source sentinel
# must remain intact. A fresh account/profile avoids folder timestamp collisions.
$cancelProfile=New-Profile CancelOne 3001; $sentinel=Join-Path $cancelProfile.ProfilePath 'sentinel.txt'; [IO.File]::WriteAllText($sentinel,'preserve source')
& $module { param($profile) $script:Sources=@($profile); $script:AccountFailure=$false; $script:CancelOnCapture=$true } $cancelProfile
$control=[hashtable]::Synchronized(@{CancelRequested=$false;Message='';Percent=-1})
$cancelled=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $cancelProfile)) -Control $control
Assert-True ($cancelled.Outcome -eq 'Cancelled' -and $cancelled.Paths.Count -eq 1) 'Cooperative cancellation is recorded as Cancelled.'
Assert-True ($control.ProgressSnapshot.Outcome -eq 'Cancelled' -and $control.ProgressSnapshot.OverallPercent -lt 100) 'Cancelled engine work publishes a stopped outcome rather than a successful pie.'
$cancelManifest=(Read-SfsuBackupManifest $cancelled.Paths[0]).Data
Assert-True ($cancelManifest.Status -eq 'CaptureCancelled' -and -not $cancelManifest.HasMigrationData -and [IO.File]::ReadAllText($sentinel) -eq 'preserve source') 'Cancelled capture keeps its evidence and leaves source content untouched.'
# Printer stages follow verified employee data and account finalization. Native
# printing is replaced here; detailed package behavior lives in Test-Printers.
$printerProfile=New-Profile PrinterStage 7001
& $module {
    param($profile)
    $script:Sources=@($profile);$script:CancelOnCapture=$false;$script:Calls.Clear();$script:PrinterCaptureAfterVerify=$false;$script:PrinterRestoreAfterAccounts=$false
    function script:Save-SfsuPrinterCapture($Reviews,$Backups,$Run,$Control) {
        $script:PrinterCaptureAfterVerify=(@($script:Calls | Where-Object Name -eq 'usmtutils.exe').Count -gt 0 -and $Backups[0].Manifest.HasMigrationData)
        foreach ($backup in $Backups) { $backup.Manifest['Printers']=@{Version=2;Status='Failed';Sha256=''};Save-SfsuEngineManifest $backup.Path $backup.Manifest }
        Write-SfsuPrinterResult $Run 'Synthetic printer' Failed 'Synthetic printer inventory failure.';$true
    }
    function script:Restore-SfsuPrinters($Plans,$Run,$Control) {
        $script:PrinterRestoreAfterAccounts=(@($script:Calls | Where-Object Name -eq 'loadstate.exe').Count -gt 0 -and $script:Accounts['PrinterStage'].Enabled)
        Write-SfsuPrinterResult $Run 'Synthetic printer' Failed 'Synthetic printer setup failure.';$true
    }
} $printerProfile
$printerCapture=Invoke-SfsuCapture -PackageRoot $root -Reviews @((New-Review $printerProfile))
Assert-True ($printerCapture.Outcome -eq 'CompletedWithWarnings' -and (Read-SfsuBackupManifest $printerCapture.Paths[0]).Data.HasMigrationData -and (& $module { $script:PrinterCaptureAfterVerify })) 'Printer capture follows verification; its failure preserves a usable USMT backup with a warning.'
& $module { $script:Destinations=@();$script:Accounts=@{};$script:Calls.Clear() }
$printerPlan=@(Invoke-SfsuRestorePlanning -PackageRoot $root -Backups @([pscustomobject]@{Path=$printerCapture.Paths[0]})).Plans
$printerPlan[0].LocalOptions=[pscustomobject]@{Password=$secure;Administrator=$false}
$printerRestore=Invoke-SfsuRestore -PackageRoot $root -Backups $printerPlan
Assert-True ($printerRestore.Outcome -eq 'CompletedWithWarnings' -and (& $module { $script:PrinterRestoreAfterAccounts -and $script:Accounts['PrinterStage'].Enabled })) 'Printer restore follows apply/account finalization; printer failure does not disable a successfully restored employee.'
& $module {
    param($path)
    $saved=(Read-SfsuBackupManifest $path).Data
    $saved.Printers=[pscustomobject]@{Version=2;Status='NotSelected';Sha256=''}
    Save-SfsuEngineManifest $path $saved
    $script:Destinations=@();$script:Accounts=@{};$script:Calls.Clear()
    function script:Restore-SfsuPrinters($Plans,$Run,$Control) {
        Write-SfsuPrinterResult $Run 'Synthetic printer' Configured 'Connection and available basic defaults verified.';$false
    }
} $printerCapture.Paths[0]
$cleanPrinterRestore=Invoke-SfsuRestore -PackageRoot $root -Backups $printerPlan
Assert-True ($cleanPrinterRestore.Outcome -eq 'Completed' -and @($cleanPrinterRestore.PrinterResults | Where-Object Status -eq Configured).Count -eq 1) 'Configured printers return structured handoff results without forcing an otherwise successful restore to warnings.'
$secure.Dispose()
Write-Output ("PASS: $script:Assertions engine assertions on PowerShell "+$PSVersionTable.PSVersion)
Write-Output ('Validation artifacts: '+$root)
