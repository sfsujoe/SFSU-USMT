# Native USMT orchestration. Public entry points perform all-target preflight;
# tests replace module-private OS/process adapters, never enable a runtime bypass.
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Logging.psm1')
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Inventory.psm1')
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Launch.psm1')
if (-not ('Sfsu.Engine.NativeRun' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'Sfsu.Engine.Native.cs') }
if (-not ('Sfsu.Engine.PrinterDiscovery' -as [type])) { throw 'Close and restart the application to load the updated printer discovery helper.' }
if (-not ('Sfsu.Engine.ItemSecurity' -as [type])) { throw 'Close and restart the application to load the updated permissions helper.' }
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Policy.psm1')
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Progress.psm1')
. (Join-Path $PSScriptRoot 'Sfsu.Printers.ps1')
. (Join-Path $PSScriptRoot 'Sfsu.OutsideProfiles.ps1')

function Test-SfsuMigrationCancellation($Control) {
    if ($Control -and $Control.CancelRequested) { throw [OperationCanceledException]::new('The technician cancelled the operation. Partial stores/accounts/data are preserved; no rollback is implied.') }
}

function Set-SfsuMigrationProgress($Control,[string]$Message,[int]$Percent=-1) {
    if ($Control) { $Control.Message=$Message; $Control.Percent=$Percent; Update-SfsuWorkflowNativeProgress $Control $Message $Percent }
}

function Get-SfsuMigrationHost {
    $os=Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $architecture=[Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITEW6432')
    if (-not $architecture) { $architecture=[Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE') }
    $folder=switch ($architecture.ToUpperInvariant()) { 'AMD64' { 'amd64' }; 'ARM64' { 'arm64' }; default { throw 'This engine supports x64 and ARM64 Windows only.' } }
    [pscustomobject]@{Build=[int]$os.BuildNumber;ProductType=[int]$os.ProductType;Version=[string]$os.Version;Architecture=$folder;Computer=$env:COMPUTERNAME}
}

function Assert-SfsuMigrationHost([string]$Operation) {
    if (-not (Test-SfsuAdministrator)) { throw 'Run the app as administrator before capture or restore.' }
    $hostInfo=Get-SfsuMigrationHost
    $minimum=10240; if ($Operation -eq 'Restore') { $minimum=22000 }
    if ($hostInfo.ProductType -ne 1 -or $hostInfo.Build -lt $minimum) { throw 'Capture requires Windows 10 or later; restore requires Windows 11. Windows Server is unsupported.' }
    [Sfsu.Engine.Accounts]::EnablePrivileges()
    $hostInfo
}

function Get-SfsuExecutableVersion([string]$Path) {
    $info=[Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    '{0}.{1}.{2}.{3}' -f $info.FileMajorPart,$info.FileMinorPart,$info.FileBuildPart,$info.FilePrivatePart
}

function Get-SfsuToolsetDirectory([string]$PackageRoot,[string]$Architecture,[string]$Operation,[int]$Build) {
    if ($Architecture -notin @('amd64','arm64')) { throw 'Unsupported native architecture.' }
    if ($Operation -notin @('Backup','Restore')) { throw 'A Backup or Restore operation is required to select USMT.' }
    if ($Build -lt 10240 -or ($Operation -eq 'Restore' -and $Build -lt 22000)) { throw 'Capture requires Windows 10 or later; restore requires Windows 11.' }
    # Both Windows 10 and 11 report major/minor version 10.0. Choose the
    # complete host-appropriate package by build, never by the saved store version.
    $family='Windows11'; if ($Build -lt 22000) { $family='Windows10' }
    $directory=Join-Path $PackageRoot ('App/User State Migration Tool/'+$family+'/'+$Architecture)
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        throw ('The required '+$family+' USMT toolset is missing. Supply the complete Microsoft ADK '+$Architecture+' folder at: '+$directory)
    }
    $directory
}

function Get-SfsuToolset([string]$PackageRoot,[string]$Architecture,[string]$Operation,[int]$Build) {
    $directory=Get-SfsuToolsetDirectory $PackageRoot $Architecture $Operation $Build
    [void](Assert-SfsuSafePath $directory)
    $files=New-Object Collections.Generic.List[object]
    $version=''; $machine=0x8664; if ($Architecture -eq 'arm64') { $machine=0xaa64 }
    foreach ($name in @('scanstate.exe','loadstate.exe','usmtutils.exe','mighost.exe','migcore.dll','migstore.dll','migsys.dll','MigApp.xml','MigDocs.xml','MigXML.xsd')) {
        $path=Join-Path $directory $name; [void](Assert-SfsuSafePath $path)
        if ($name.EndsWith('.exe')) {
            $stream=[Sfsu.SafeFiles]::Open($path,$false,$false); $reader=New-Object IO.BinaryReader($stream)
            try { $stream.Position=0x3c; $offset=$reader.ReadInt32(); $stream.Position=$offset; if ($reader.ReadUInt32() -ne 0x4550 -or $reader.ReadUInt16() -ne $machine) { throw 'The supplied USMT executable architecture is incorrect.' } } finally { $reader.Dispose() }
            $signature=Get-AuthenticodeSignature -LiteralPath $path
            if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw ('A valid Microsoft signature is required: '+$name) }
            $current=Get-SfsuExecutableVersion $path
            if (-not $version) { $version=$current }
            if ($version -ne $current) { throw 'USMT executables must come from the same ADK build.' }
        }
        $versionText=''; if ($name.EndsWith('.exe')) { $versionText=[Diagnostics.FileVersionInfo]::GetVersionInfo($path).FileVersion }
        $files.Add([pscustomobject]@{Name=$name;Sha256=(Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash;FileVersionText=$versionText})
    }
    foreach ($name in @('DLManifests','ReplacementManifests')) { [void](Assert-SfsuSafePath (Join-Path $directory $name)) }
    [pscustomobject]@{Directory=$directory;Architecture=$Architecture;Version=$version;Files=$files.ToArray()}
}

function ConvertTo-SfsuNativeArgument([string]$Value) {
    if ($Value -match '[\x00\r\n]') { throw 'Invalid native command-line argument.' }
    '"'+[regex]::Replace([regex]::Replace($Value,'(\\*)"','$1$1\"'),'(\\+)$','$1$1')+'"'
}

function Read-SfsuNativeTail([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $guard=Enter-SfsuPathGuard $Path; $stream=$null
    try {
        $stream=[Sfsu.SafeFiles]::OpenSharedRead($Path)
        # USMT text logs can be UTF-16; preserve the BOM's encoding when tailing.
        $prefix=New-Object byte[] 3; $read=$stream.Read($prefix,0,3); $encoding=[Text.Encoding]::UTF8
        if ($read -ge 2 -and $prefix[0] -eq 255 -and $prefix[1] -eq 254) { $encoding=[Text.Encoding]::Unicode }
        $start=[Math]::Max(0,$stream.Length-65536); if ($encoding -eq [Text.Encoding]::Unicode -and $start%2) { $start++ }
        $stream.Position=$start; $reader=New-Object IO.StreamReader($stream,$encoding,$true)
        try { $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { if ($stream) { $stream.Dispose() }; $guard.Dispose() }
}

function ConvertFrom-SfsuProgressLine([string]$Line) {
    $fields=@{}
    $keys=@('program','PHASE','totalPercentageCompleted','detectedUser','includedInMigration','collectingUser','forUser','error','action','errorCode','numberOfIgnoredErrors','nonFatalError')
    $tokens=New-Object Collections.Generic.List[string]
    $consumed=0
    # Tokenize the whole CSV record first: commas/key-like words inside a quoted
    # object name must never be mistaken for operational error fields.
    foreach ($match in [regex]::Matches($Line,'\G\s*(?:"(?<quoted>(?:""|[^"])*)"|(?<value>[^,"]*))\s*(?:,|$)')) {
        if (-not $match.Length) { break }
        $value=$match.Groups['value'].Value.Trim()
        if ($match.Groups['quoted'].Success) { $value=$match.Groups['quoted'].Value.Replace('""','"') }
        $tokens.Add($value); $consumed+=$match.Length
    }
    if ($consumed -ne $Line.Length) { throw 'Malformed progress CSV record.' }
    if ($Line.EndsWith(',')) { $tokens.Add('') }
    if (-not $tokens.Count) { return $fields }
    $start=0
    if ($tokens[0] -notin $keys) {
        if ($tokens[0] -notmatch '^\d{1,2}\s+\S+\s+\d{4}$') { return $fields }
        $start=3
    }
    if (($tokens.Count-$start)%2) { throw 'Incomplete progress key/value record.' }
    for ($index=$start; $index+1 -lt $tokens.Count; $index+=2) {
        if ($tokens[$index] -in $keys) { $fields[$tokens[$index]]=$tokens[$index+1] }
    }
    $fields
}

function Get-SfsuNativeDiagnostics([string]$Log,[string]$Progress,[int]$ExitCode) {
    $errors=0; $warnings=0; $nonfatal=0; $ignored=0L; $informational=0
    $unavailable=New-Object Collections.Generic.List[string]
    foreach ($path in @($Log,$Progress)) {
        if (-not $path) { continue }
        $guard=$null; $stream=$null; $reader=$null; $lines=0; $recognized=0
        try {
            $guard=Enter-SfsuPathGuard $path
            $stream=[Sfsu.SafeFiles]::OpenSharedRead($path)
            $reader=New-Object IO.StreamReader($stream)
            while (-not $reader.EndOfStream) {
                $line=$reader.ReadLine(); if (-not $line.Trim()) { continue }; $lines++
                if ($path -eq $Progress) {
                    $fields=ConvertFrom-SfsuProgressLine $line
                    if ($fields.Count) { $recognized++ }
                    if ($fields.ContainsKey('numberOfIgnoredErrors')) {
                        $count=0L
                        if (-not [long]::TryParse($fields.numberOfIgnoredErrors,[ref]$count) -or $count -lt 0) { throw 'Invalid ignored-error count.' }
                        $ignored=[Math]::Max($ignored,$count)
                    }
                    if (($fields.ContainsKey('error') -and $fields.error -notin @('','0','None')) -or
                        ($fields.ContainsKey('action') -and $fields.action -eq 'Ignore') -or
                        ($fields.ContainsKey('nonFatalError') -and $fields.nonFatalError -notin @('','0'))) { $nonfatal++ }
                } elseif ($line -match '^\s*\d{4}-\d{2}-\d{2}\s+[^,]+,\s*(Error|Warning)\s+(?:\[[^\]]*\]\s*)?(.*)$') {
                    $severity=$Matches[1]; $message=$Matches[2]
                    if ($severity -eq 'Error') { $errors++ }
                    elseif ($message -match '(?i)fail|unable|cannot|could not|denied|corrupt|skip|missing|not (copied|migrated|applied|found)|lost|loss') { $warnings++ }
                    else { $informational++ }
                }
            }
            if (-not $lines -or ($path -eq $Progress -and -not $recognized)) { throw 'Required diagnostics are empty or unrecognized.' }
        } catch {
            if ($_.Exception -is [OperationCanceledException] -or $_.Exception -is [Management.Automation.PipelineStoppedException]) { throw }
            $unavailable.Add($path+': '+$_.Exception.Message)
        } finally { if ($reader) { $reader.Dispose() } elseif ($stream) { $stream.Dispose() }; if ($guard) { $guard.Dispose() } }
    }
    [pscustomobject]@{
        ExitCode=$ExitCode; ErrorLines=$errors; WarningLines=$warnings; NonFatalRecords=$nonfatal
        IgnoredErrors=$ignored; InformationalWarnings=$informational; UnavailableDiagnostics=$unavailable.ToArray()
        HasWarnings=($ExitCode -eq 3 -or $errors -gt 0 -or $warnings -gt 0 -or $nonfatal -gt 0 -or $ignored -gt 0 -or $unavailable.Count -gt 0)
        HasOutcomeWarnings=($ExitCode -eq 3 -or $ignored -gt 0 -or $unavailable.Count -gt 0)
    }
}

function Get-SfsuCaptureInclusion([string]$ListPath,$Profile) {
    $root=[IO.Path]::GetFullPath($Profile.ProfilePath).TrimEnd('\')+'\'
    $guard=Enter-SfsuPathGuard $ListPath; $stream=$null; $reader=$null; $count=0L
    try {
        $stream=[Sfsu.SafeFiles]::Open($ListPath,$false,$false)
        $reader=New-Object IO.StreamReader($stream)
        while (-not $reader.EndOfStream) {
            $line=$reader.ReadLine().Trim().Trim('"')
            if ($line.StartsWith('\\?\UNC\',[StringComparison]::OrdinalIgnoreCase)) { $line='\\'+$line.Substring(8) }
            elseif ($line.StartsWith('\\?\')) { $line=$line.Substring(4) }
            if (-not [IO.Path]::IsPathRooted($line)) { continue }
            try { $line=[IO.Path]::GetFullPath($line) } catch { continue }
            # USMT lists gathered paths. Require a child of the exact selected
            # profile, not a substring or a similarly named neighboring profile.
            if ($line.StartsWith($root,[StringComparison]::OrdinalIgnoreCase) -and $line.Length -gt $root.Length) { $count++ }
        }
        if (-not $count) { throw 'No gathered file under the selected employee profile was found in the native file list. Capture inclusion cannot be confirmed.' }
        [pscustomobject]@{SourceSid=$Profile.ProfileSid;ProfilePath=$Profile.ProfilePath;ProfileFileCount=$count;EvidenceFile=[IO.Path]::GetFileName($ListPath);Confirmed=$true;Scope='Positive profile-file inclusion; not an exhaustive content comparison.'}
    } finally { if ($reader) { $reader.Dispose() } elseif ($stream) { $stream.Dispose() }; $guard.Dispose() }
}

function Start-SfsuNativeProcess([string]$Path,[string]$Arguments,[string]$Directory) {
    [Sfsu.Engine.NativeRun]::new($Path,$Arguments,$Directory)
}

function Invoke-SfsuNativeTool {
    param($Tools,[string]$Name,[string[]]$Arguments,$Run,[string]$StepId,[string]$Label,[string]$Log='',[string]$Progress='',$Control)
    Test-SfsuMigrationCancellation $Control
    if ($Name -notin @('scanstate.exe','loadstate.exe','usmtutils.exe')) { throw 'Unsupported migration executable.' }
    $path=Join-Path $Tools.Directory $Name
    $argumentText=(@($Arguments | ForEach-Object { ConvertTo-SfsuNativeArgument $_ }) -join ' ')
    Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ($Label+' started.') -Details ($Name+' '+$argumentText)
    $lease=Enter-SfsuPathGuard $Tools.Directory
    $executable=$null; $process=$null
    $observationFailure=''; $observationWarningRecorded=$false
    try {
        $executable=[Sfsu.SafeFiles]::Open($path,$false,$false)
        $process=Start-SfsuNativeProcess $path $argumentText $Tools.Directory
        $last=-1; $lastPoll=[DateTime]::MinValue
        while (-not $process.Poll(200)) {
            Test-SfsuMigrationCancellation $Control
            if ($Progress -and ([DateTime]::UtcNow-$lastPoll).TotalSeconds -ge 1) {
                $lastPoll=[DateTime]::UtcNow
                try {
                    $tail=Read-SfsuNativeTail $Progress
                    $matches=[regex]::Matches($tail,'(?i)totalPercentageCompleted\s*,\s*(\d{1,3})')
                    if ($matches.Count -gt 0) {
                        $percent=[Math]::Min(100,[int]$matches[$matches.Count-1].Groups[1].Value)
                        Set-SfsuMigrationProgress $Control $Label $percent
                        if ($percent -ge $last+5) { $last=$percent; Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ($Label+': native progress '+$percent+'%.') }
                    } else { Set-SfsuMigrationProgress $Control $Label }
                } catch {
                    if ($_.Exception -is [OperationCanceledException] -or $_.Exception -is [Management.Automation.PipelineStoppedException]) { throw }
                    Test-SfsuMigrationCancellation $Control
                    Set-SfsuMigrationProgress $Control ($Label+' (progress/report refresh temporarily unavailable; native process continues)')
                    if (-not $observationFailure) {
                        $cause=$_.Exception.Message
                        if ($cause.Length -gt 1500) { $cause=$cause.Substring(0,1500) }
                        $observationFailure='Progress/report observation failed while the native process continued. Progress file: '+$Progress+'. '+$cause
                        # A journal append can succeed while its HTML refresh is
                        # denied. Retry this warning after exit if recording fails.
                        try { Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -Message $observationFailure -NextAction 'Review the original native logs. No process was cancelled because of this observation failure.'; $observationWarningRecorded=$true }
                        catch { }
                    }
                }
            }
        }
        Test-SfsuMigrationCancellation $Control
        $code=$process.ExitCode
    } finally { if ($process) { $process.Dispose() }; if ($executable) { $executable.Dispose() }; $lease.Dispose() }
    # Native work has ended. Required result/journal failures may stop subsequent
    # stages, but an optional live refresh must never kill the running native job.
    # Persist the actual exit before optional raw-link/diagnostic work. A denied
    # HTML refresh can throw after this journal append; the exit is still evidence.
    Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ($Label+' exited with code '+$code+'.')
    if ($observationFailure -and -not $observationWarningRecorded) { Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -Message $observationFailure -NextAction 'Review the original native logs and reporting access.' }
    foreach ($file in @($Log,$Progress)) {
        if ($file -and (Test-Path -LiteralPath $file)) { Add-SfsuRawLog -Run $Run -Name ([IO.Path]::GetFileName($file)) -StepId $StepId }
    }
    $diagnostics=Get-SfsuNativeDiagnostics $Log $Progress $code
    if ($observationFailure) { $diagnostics.HasWarnings=$true; $diagnostics.HasOutcomeWarnings=$true }
    Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ($Label+' native diagnostic summary.') -Details (ConvertTo-Json $diagnostics -Compress)
    if ($code -notin @(0,3) -or ($Name -eq 'usmtutils.exe' -and $code -ne 0)) { throw ($Label+' failed with USMT exit code '+$code+'. Review the original logs; dependent operations were stopped.') }
    if ($diagnostics.HasWarnings) {
        if ($diagnostics.HasOutcomeWarnings) {
            Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -Message ($Label+' reported a native warning result, ignored errors or unavailable required diagnostics.') -NextAction 'Review the native logs and required evidence.'
        } else {
            Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -DiagnosticOnly -Message ($Label+' succeeded with native diagnostic warnings retained for review.') -NextAction 'Review the native logs. These diagnostic messages do not change a successful result.'
        }
    }
    $diagnostics
}

function Get-SfsuRuleArguments([string]$Directory) {
    @(('/i:'+(Join-Path $Directory 'MigApp.xml')),('/i:'+(Join-Path $Directory 'MigDocs.xml')),('/i:'+(Join-Path $Directory 'SfsuPolicy.xml')),('/config:'+(Join-Path $Directory 'Config.xml')))
}

function Get-SfsuUserArguments([string]$Sid) {
    if ($Sid -notmatch '^S-1-5-21-\d+-\d+-\d+-\d+$') { throw 'An exact source profile SID is required.' }
    # Exact SID plus its Classes context; no prefix wildcard that could include
    # another account whose RID starts with the same digits.
    @('/ue:*',('/ui:'+$Sid),('/ui:'+$Sid+'_Classes'))
}

function Save-SfsuEngineManifest([string]$Path,$Data) { Write-SfsuAtomicText (Join-Path $Path 'backup.json') (ConvertTo-Json $Data -Depth 20) }

function Stop-SfsuLoadedCaptureProfile($Profile) {
    $message='Backup cannot continue because this profile is signed in or still in use:' + "`r`n`r`n" + $Profile.DisplayName + ' (' + $Profile.ProfilePath + ')' + "`r`n`r`nSign out this user, choose Refresh profiles, and try again. Locking or disconnecting the session does not sign the user out."
    throw [Management.Automation.ErrorRecord]::new([InvalidOperationException]::new($message),'SfsuProfileInUse',[Management.Automation.ErrorCategory]::ResourceBusy,$Profile.ProfilePath)
}

function Assert-SfsuCaptureProfile($Profile) {
    Assert-SfsuIdentityEvidence $Profile $Profile.ProfileSid
    if ($Profile.Loaded) { Stop-SfsuLoadedCaptureProfile $Profile }
    $registered=@(Get-CimInstance -ClassName Win32_UserProfile | Where-Object SID -eq $Profile.ProfileSid)
    if ($registered.Count -eq 1 -and $registered[0].Loaded) { Stop-SfsuLoadedCaptureProfile $Profile }
    if ($registered.Count -ne 1 -or [IO.Path]::GetFullPath($registered[0].LocalPath).TrimEnd('\') -ine [IO.Path]::GetFullPath($Profile.ProfilePath).TrimEnd('\')) { throw 'The source profile registration/path changed. Refresh profiles before capture.' }
}

function Invoke-SfsuCaptureReview {
    param([string]$PackageRoot,[object[]]$Profiles)
    if (@($Profiles).Count -eq 0) { throw 'Select at least one profile.' }
    $run=New-SfsuLogRun -PackageRoot $PackageRoot -Operation BackupPreparation -Steps @(@{Id='locations';Title='Review selected source profiles and included/excluded folders'}) -Label 'Capture planning only; no employee files copied.'
    try {
        Start-SfsuLogStep $run locations
        $hostInfo=Assert-SfsuMigrationHost Backup
        $registeredProfiles=@(Get-CimInstance -ClassName Win32_UserProfile)
        $printerReview=Get-SfsuPrinterReview
        # One drive review for the whole run: data outside user profiles is
        # copied once, whichever profiles are selected (D114, D117).
        $outsideReview=Get-SfsuOutsideReview -PackageRoot $PackageRoot -ProfilePaths @($registeredProfiles | ForEach-Object LocalPath)
        $reviews=foreach ($profile in $Profiles) {
            Assert-SfsuCaptureProfile $profile
            $review=Get-SfsuLocationReview $profile
            $review.PackageRoot=$PackageRoot
            $review | Add-Member NoteProperty PrinterReview $printerReview -Force
            $review | Add-Member NoteProperty OutsideProfiles $outsideReview -Force
            $review | Add-Member NoteProperty UserPrinters (Get-SfsuUserPrinterSettings $profile) -Force
            $review.OtherProfiles=@($registeredProfiles | Where-Object { $_.SID -ne $profile.ProfileSid -and -not $_.Special } | ForEach-Object LocalPath)
            if (@($review.Issues).Count) { Write-SfsuLogEvent -Run $run -StepId locations -Message 'Folder discovery notes are available for this source.' -Details (@($review.Issues) -join "`r`n") }
            $review
        }
        Complete-SfsuLogStep $run locations Passed 'Source locations discovered. Technician review is required before capture.'
        Complete-SfsuLogRun $run Completed 'Review the discovered roots and add any missing custom locations.' | Out-Null
        [pscustomobject]@{Reviews=@($reviews);ReportPath=$run.ReportPath;RunDirectory=$run.RunDirectory}
    } catch {
        Write-SfsuLogEvent -Run $run -Severity ERROR -Message $_.Exception.Message
        Complete-SfsuLogRun $run Failed 'Capture planning stopped; no capture ran.' | Out-Null
        if ($_.FullyQualifiedErrorId -like 'SfsuProfileInUse*') {
            return [pscustomobject]@{BlockedProfileMessage=$_.Exception.Message;ReportPath=$run.ReportPath;RunDirectory=$run.RunDirectory}
        }
        throw
    }
}

function Set-SfsuCaptureLocations {
    param($Review,[string[]]$IncludedFolders=@(),[string[]]$ExcludedFolders=@())
    # Validate the entire selection before changing the review. Clicking the
    # dialog's primary action accepts it; there is no separate checkbox gate.
    $included=@($IncludedFolders | ForEach-Object { Resolve-SfsuAdditionalFolder $_ $Review.Profile -Include -MustExist } | Sort-Object -Unique)
    $excluded=@($ExcludedFolders | ForEach-Object { Resolve-SfsuAdditionalFolder $_ $Review.Profile -MustExist } | Sort-Object -Unique)
    # The picker checks this too; checked again here for the whole selection.
    $profiles=@($Review.Profile.ProfilePath)
    if ($Review.PSObject.Properties['OtherProfiles']) { $profiles+=@($Review.OtherProfiles) }
    foreach ($folder in $included) { Assert-SfsuFolderHoldsNoProfiles $folder $profiles }
    $Review | Add-Member NoteProperty AdditionalInclusions $included -Force
    $Review | Add-Member NoteProperty AdditionalExclusions $excluded -Force
    $Review.Reviewed=$true
    $Review
}

function Test-SfsuMigrationRules([string]$PolicyDirectory) {
    foreach ($name in @('MigApp.xml','MigDocs.xml','SfsuPolicy.xml','Config.xml')) {
        $path=Join-Path $PolicyDirectory $name; [void](Assert-SfsuSafePath $path)
        $settings=New-Object Xml.XmlReaderSettings; $settings.DtdProcessing='Prohibit'; $settings.XmlResolver=$null
        $reader=[Xml.XmlReader]::Create($path,$settings)
        try { while ($reader.Read()) { } } finally { $reader.Dispose() }
    }
}

function Get-SfsuMigrationFreeSpace([string]$Path) { [Sfsu.Engine.Locations]::FreeBytes($Path) }
function Get-SfsuFixedVolumeUsedBytes {
    # Upper bound on anything ScanState can capture: it reads only local fixed
    # volumes, so their combined used space bounds the store (including the
    # outside-profile document search). Instant; no file scan.
    $total=[decimal]0
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if ($drive.DriveType -eq [IO.DriveType]::Fixed -and $drive.IsReady) { $total+=[decimal]$drive.TotalSize-[decimal]$drive.TotalFreeSpace }
    }
    $total
}

function Find-SfsuCompressedUserFolder([string]$ProfilePath) {
    # NTFS-compressed folders hold more logical data than their on-disk size, so
    # the used-space bound could undercount them. Look at fixed drive roots and
    # their top-level folders, and the profile to three levels; skip Windows and
    # links. Returns the first compressed folder, '?' when the walk was cut short,
    # or '' when none was found.
    $windows=[IO.Path]::GetFullPath($env:SystemRoot).TrimEnd('\')+'\'
    $queue=New-Object Collections.Generic.Queue[object];$visited=0
    foreach ($drive in [IO.DriveInfo]::GetDrives()) { if ($drive.DriveType -eq [IO.DriveType]::Fixed -and $drive.IsReady) { $queue.Enqueue(@($drive.RootDirectory,1)) } }
    if ($ProfilePath -and [IO.Directory]::Exists($ProfilePath)) { $queue.Enqueue(@((New-Object IO.DirectoryInfo $ProfilePath),3)) }
    while ($queue.Count) {
        $item=$queue.Dequeue();$directory=$item[0];$depth=[int]$item[1]
        $visited++;if ($visited -gt 20000) { return '?' }
        try {
            $attributes=$directory.Attributes
            if ($attributes -band [IO.FileAttributes]::Compressed) { return $directory.FullName }
            if ($depth -le 0) { continue }
            foreach ($child in $directory.EnumerateDirectories()) {
                if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if (($child.FullName.TrimEnd('\')+'\').StartsWith($windows,[StringComparison]::OrdinalIgnoreCase)) { continue }
                $queue.Enqueue(@($child,($depth-1)))
            }
        } catch { continue }
    }
    ''
}

function Get-SfsuFastSpaceCheck([string]$Destination,[string]$ProfilePath) {
    # Passes only when free space clearly exceeds a deliberate overestimate:
    # free >= 1.5 x used space on all fixed volumes + 5 GB, and no compressed
    # user folders. Anything else runs the native ScanState estimate.
    $used=Get-SfsuFixedVolumeUsedBytes
    $free=[decimal](Get-SfsuMigrationFreeSpace $Destination)
    $required=$used*[decimal]1.5+[decimal]5GB
    $compressed=Find-SfsuCompressedUserFolder $ProfilePath
    [pscustomobject]@{Passed=($used -gt 0 -and $free -ge $required -and -not $compressed);UsedBytes=$used;FreeBytes=$free;RequiredBytes=$required;Compressed=$compressed}
}

function Write-SfsuSpaceCheckEvent($Run,$Space) {
    $details='Used on local fixed drives: '+$Space.UsedBytes+' bytes; required for fast check (1.5x + 5 GB): '+$Space.RequiredBytes+' bytes; destination available: '+$Space.FreeBytes+' bytes.'
    if ($Space.Compressed -eq '?') { $details+=' Compressed-folder check did not finish.' } elseif ($Space.Compressed) { $details+=' Compressed folder found: '+$Space.Compressed+'.' }
    if ($Space.Passed) { Write-SfsuLogEvent -Run $Run -StepId capture -Message 'Destination space is ample; the native size estimate was skipped.' -Details $details }
    else { Write-SfsuLogEvent -Run $Run -StepId capture -Message 'Destination space is not clearly ample; running the native size estimate.' -Details $details }
}

function Invoke-SfsuStoreEstimate($Tools,$Current,[string]$Store,[string[]]$Common,$Run,[string]$Prefix,$Control,[string]$DisplayName) {
    $estimate=Get-SfsuRawLogPath $Run ($Prefix+'-estimate.xml'); $estlog=Get-SfsuRawLogPath $Run ($Prefix+'-estimate.log')
    Set-SfsuMigrationProgress $Control ('Estimating '+$DisplayName)
    $result=Invoke-SfsuNativeTool -Tools $Tools -Name scanstate.exe -Arguments (@($Store)+$Common+@(('/p:'+$estimate),('/l:'+$estlog))) -Run $Run -StepId capture -Label 'Estimate capture size' -Log $estlog -Control $Control
    $formatWarning=$false
    $Current.Manifest.Engine['EstimatedStoreBytes']=0L
    if (Test-Path -LiteralPath $estimate) {
        Add-SfsuRawLog $Run ([IO.Path]::GetFileName($estimate)) capture
        $estimated=Read-SfsuStoreEstimate $estimate
        $free=Get-SfsuMigrationFreeSpace $Current.Path
        $Current.Manifest.Engine['EstimatedStoreBytes']=$estimated; $Current.Manifest.Engine['DestinationFreeBytes']=$free
        Write-SfsuLogEvent -Run $Run -StepId capture -Message ('Native store estimate: '+$estimated+' bytes (maximum reported cluster-size estimate); destination available: '+$free+' bytes.')
        if ($estimated -gt 0 -and $free -lt [decimal]$estimated*1.1) { throw 'The destination lacks the native estimated store size plus a 10 percent working margin. Capture was not started.' }
        if ($estimated -eq 0) { $formatWarning=$true; Write-SfsuLogEvent -Run $Run -StepId capture -Severity WARNING -Message 'USMT wrote an estimate but its size format was not recognized. The original estimate is retained; native disk-full handling still applies.' }
    }
    [pscustomobject]@{HasOutcomeWarnings=$result.HasOutcomeWarnings;HasWarnings=$result.HasWarnings;FormatWarning=$formatWarning}
}

function Read-SfsuStoreEstimate([string]$Path) {
    $settings=New-Object Xml.XmlReaderSettings; $settings.DtdProcessing='Prohibit'; $settings.XmlResolver=$null
    $reader=[Xml.XmlReader]::Create($Path,$settings); $xml=New-Object Xml.XmlDocument; $xml.XmlResolver=$null
    try { $xml.Load($reader) } finally { $reader.Dispose() }
    $sizes=@(foreach ($node in $xml.SelectNodes('//storeSize/size')) { $value=0L; if ([long]::TryParse($node.InnerText,[ref]$value) -and $value -gt 0) { $value } })
    if ($sizes.Count -eq 0) { return 0L }
    [long]($sizes | Measure-Object -Maximum).Maximum
}

# Report label for a profile: "<SFSU ID> (<Display Name>)", or whichever
# part is known.
function Get-SfsuProfileReportLabel($Profile) {
    $id='';$name=''
    if ($Profile.PSObject.Properties['SfsuId']) { $id=([string]$Profile.SfsuId).Trim() }
    if ($Profile.PSObject.Properties['DisplayName']) { $name=([string]$Profile.DisplayName).Trim() }
    if ($id -and $name) { return $id+' ('+$name+')' }
    if ($id) { return $id }
    if ($name) { return $name }
    'the selected employee profile'
}

# Brief port text for the backup report, such as "IPP, ipp://10.0.0.5/ipp/print".
function Get-SfsuPrinterPortSummary($Printer) {
    $type=Get-SfsuPrinterProperty $Printer ConnectionType
    $address=Get-SfsuPrinterProperty $Printer Address
    $port=Get-SfsuPrinterProperty $Printer PortName
    $text=switch ($type) {
        'TCPIP' {
            $protocol=Get-SfsuPrinterProperty $Printer Protocol
            if ($protocol -eq '2') { $queue=Get-SfsuPrinterProperty $Printer LprQueue; $value='TCP/IP LPR, '+$address; if ($queue) { $value+=' queue '+$queue }; $value }
            else { $number=Get-SfsuPrinterProperty $Printer PortNumber; $value='TCP/IP RAW, '+$address; if ($number) { $value+=':'+$number }; $value }
        }
        'IPP' { $url=Get-SfsuPrinterProperty $Printer IppURL; if ($url) { 'IPP, '+$url } elseif ($address) { 'IPP, '+$address } else { 'IPP' } }
        'WSD' { if ($address) { 'WSD, '+$address } else { 'WSD' } }
        default { if ($address) { $type+', '+$address } else { $type } }
    }
    if ((Get-SfsuPrinterProperty $Printer AddressSource) -eq 'Technician') { $text+=' (address typed by technician)' }
    if (-not $address -and $port) { $text+=' (port '+$port+')' }
    $text
}

# One line per printer captured in this run, for the printers step summary.
function Get-SfsuCapturedPrinterLines($Reviews) {
    $results=@($script:SfsuPrinterResults)
    $failed=@($results | Where-Object Status -eq 'Failed' | ForEach-Object Name)
    $captured=@($results | Where-Object { $_.Status -eq 'Captured' -and $failed -notcontains $_.Name } | ForEach-Object Name | Select-Object -Unique)
    $lines=@();$listed=@{}
    $review=$null;if (@($Reviews).Count -and $Reviews[0].PSObject.Properties['PrinterReview']) { $review=$Reviews[0].PrinterReview }
    if ($review -and $review.PSObject.Properties['Printers']) {
        foreach ($printer in @($review.Printers | Where-Object Selected)) {
            $name=[string]$printer.Name
            if ($captured -notcontains $name -or $listed.ContainsKey($name)) { continue }
            $listed[$name]=$true
            $model=Get-SfsuPrinterProperty $printer DriverName;if (-not $model) { $model='unknown' }
            $lines+=@($name+' - Model: '+$model+'; Port: '+(Get-SfsuPrinterPortSummary $printer))
        }
    }
    # Employee print-server connections travel with the user settings.
    foreach ($name in $captured) { if (-not $listed.ContainsKey($name) -and $name -like '\\*') { $listed[$name]=$true;$lines+=@($name+' - Print-server connection; restored with the employee settings') } }
    $lines
}

# Restore report: one line per selected printer with its port and the result.
# Set-up printers show the new queue's port; others show the saved one.
function Get-SfsuRestoredPrinterSummary($Plans) {
    $results=@($script:SfsuPrinterResults | Where-Object { $_.Status -notin @('Reminder','Excluded') })
    $names=@(@($Plans | ForEach-Object { if ($_.PSObject.Properties['PrinterSelection']) { $_.PrinterSelection } }) | Where-Object { $_ } | Select-Object -Unique)
    $inventory=@();if (@($results | Where-Object Status -in @('Configured','Reused')).Count) { try { $inventory=@(Get-SfsuPrinterInventory) } catch { $inventory=@() } }
    $lines=@();$done=0
    foreach ($name in $names) {
        $saved=$null
        foreach ($plan in @($Plans)) {
            if (-not $plan.PSObject.Properties['PrinterReview'] -or -not $plan.PrinterReview) { continue }
            $match=@($plan.PrinterReview.Printers | Where-Object Name -eq $name | Select-Object -First 1)
            if ($match.Count) { $saved=$match[0];break }
        }
        $last=@($results | Where-Object Name -eq $name | Select-Object -Last 1)
        $status='';if ($last.Count) { $status=[string]$last[0].Status }
        $current=@($inventory | Where-Object Name -eq $name | Select-Object -First 1)
        if ($status -in @('Configured','Reused') -and $current.Count) {
            $done++
            $result='Set up';if ($status -eq 'Reused') { $result='Already set up (existing queue kept)' }
            $lines+=@($name+' - '+$result+'; Port: '+(Get-SfsuPrinterPortSummary $current[0])+'; Driver: '+(Get-SfsuPrinterProperty $current[0] DriverName))
            continue
        }
        $result=switch ($status) {
            'Configured' { $done++;'Set up' }
            'Reused' { $done++;'Already set up (existing queue kept)' }
            'Deferred' { 'Not set up: the printer did not answer from this computer' }
            'ManualSetup' { 'Not set up: manual setup needed' }
            'Conflict' { 'Not set up: conflicting queue or saved details' }
            'Unavailable' { 'Not set up: saved printer details unavailable' }
            'Failed' { 'Not set up: failed' }
            default { 'Not set up: no result recorded' }
        }
        $port='unknown';if ($saved) { $port=Get-SfsuPrinterPortSummary $saved }
        $lines+=@($name+' - '+$result+'; Saved port: '+$port)
    }
    [pscustomobject]@{Lines=$lines;Selected=$names.Count;SetUp=$done}
}

function Invoke-SfsuCapture {
    param([string]$PackageRoot,[object[]]$Reviews,$Control=$null)
    if (@($Reviews).Count -eq 0) { throw 'Select at least one reviewed profile.' }
    $run=New-SfsuLogRun -PackageRoot $PackageRoot -Operation Backup -Steps @(@{Id='preflight';Title='Check all selected sources and native dependencies'},@{Id='capture';Title='Estimate and capture selected profiles'},@{Id='verify';Title='Verify all compressed stores'},@{Id='outside';Title='Copy data from outside user profiles'},@{Id='printers';Title='Capture selected printers'}) -Label 'Native USMT capture; unencrypted compressed stores; cloud uploads assumed complete.'
    $paths=New-Object Collections.Generic.List[string]; $errors=New-Object Collections.Generic.List[string]
    $backups=New-Object Collections.Generic.List[object]; $active='preflight'; $outcome='Failed'; $current=$null; $blockedProfileMessage=''
    try {
        Initialize-SfsuWorkflowProgress $Control Backup @($Reviews | ForEach-Object { [string]$_.Profile.DisplayName })
        Start-SfsuLogStep $run preflight
        $hostInfo=Assert-SfsuMigrationHost Backup; $tools=Get-SfsuToolset $PackageRoot $hostInfo.Architecture Backup $hostInfo.Build
        Write-SfsuLogEvent -Run $run -StepId preflight -Message 'Selected native USMT toolset.' -Details (ConvertTo-Json @{Operation='Backup';HostBuild=$hostInfo.Build;Architecture=$tools.Architecture;ToolDirectory=$tools.Directory;ToolVersion=$tools.Version} -Compress)
        $selected=@{}
        foreach ($review in $Reviews) {
            Test-SfsuMigrationCancellation $Control; Assert-SfsuCaptureProfile $review.Profile
            if (-not $review.Reviewed -or $selected.ContainsKey($review.Profile.ProfileSid)) { throw 'Every source needs location review and must appear only once.' }
            $selected[$review.Profile.ProfileSid]=$true
        }
        $outsideReview=$null
        if ($Reviews[0].PSObject.Properties['OutsideProfiles']) { $outsideReview=$Reviews[0].OutsideProfiles }
        if ($null -eq $outsideReview -or -not $outsideReview.Reviewed) { throw 'Review the drives for data outside user profiles before capture.' }
        $outsideExclusions=Get-SfsuOutsideUsmtExclusions $outsideReview
        $backupFormat=Get-SfsuVolumeFileSystem $PackageRoot
        if ($backupFormat -match '^FAT') { Write-SfsuLogEvent -Run $run -StepId preflight -Severity WARNING -Message ('The backup location uses '+$backupFormat+', which cannot store files of 4 GB or more. A profile backup larger than 4 GB will fail. Use an exFAT or NTFS drive.') }
        Complete-SfsuLogStep $run preflight Passed ('All sources passed. Native tool version '+$tools.Version+'; '+$tools.Architecture+'.')
        $active='capture'; Start-SfsuLogStep $run capture; $index=0
        $allProfiles=@(Get-CimInstance -ClassName Win32_UserProfile)
        foreach ($review in $Reviews) {
            Test-SfsuMigrationCancellation $Control; Assert-SfsuCaptureProfile $review.Profile; $index++
            Set-SfsuWorkflowStage $Control Preparing $index 'Estimating profile size and preparing capture rules'
            $current=New-SfsuPreparedBackup -PackageRoot $PackageRoot -Profile $review.Profile -RunId $run.RunId
            $paths.Add($current.Path); $backups.Add($current)
            $current.Manifest.SchemaVersion=4; $current.Manifest.Status='Capturing'
            $current.Manifest['Engine']=[ordered]@{Store='Store';SourceSid=$review.Profile.ProfileSid;Architecture=$tools.Architecture;ToolVersion=$tools.Version;ToolFiles=$tools.Files;SourceOS=$hostInfo.Version;PolicyFiles=@();Policy=$null;CaptureExitCode=$null;VerifyExitCode=$null;EfsDecryptionVerified=$false;CaptureRunId=$run.RunId}
            if ($review.PSObject.Properties['PrinterReview']) { $current.Manifest['Printers']=@{Version=3;Status='Pending';Sha256=''} }
            Save-SfsuEngineManifest $current.Path $current.Manifest
            $lease=Enter-SfsuPathGuard $current.Path
            try {
                $policy=Join-Path $current.Path 'Policy'; [Sfsu.SafeFiles]::ReserveDirectory($policy)
                foreach ($name in @('MigApp.xml','MigDocs.xml')) {
                    $source=[Sfsu.SafeFiles]::Open((Join-Path $tools.Directory $name),$false,$false); $dest=$null
                    try { $dest=[Sfsu.SafeFiles]::Open((Join-Path $policy $name),$true,$true); $source.CopyTo($dest); $dest.Flush($true) } finally { if ($dest) { $dest.Dispose() }; $source.Dispose() }
                }
                $other=@($allProfiles | Where-Object { $_.SID -ne $review.Profile.ProfileSid -and -not $_.Special } | ForEach-Object LocalPath)
                $current.Manifest.Engine.Policy=New-SfsuMigrationPolicy -Path (Join-Path $policy 'SfsuPolicy.xml') -Review $review -PackageRoot $PackageRoot -OtherProfiles $other -OutsideExclusions $outsideExclusions
                Write-SfsuLogEvent -Run $run -StepId capture -Message 'Included and excluded folders were reviewed.' -Details (ConvertTo-Json $current.Manifest.Engine.Policy -Depth 8)
                $prefix='p'+$index
                $config=Join-Path $policy 'Config.xml'
                $genlog=Get-SfsuRawLogPath $run ($prefix+'-config.log')
                $genargs=@(('/genconfig:'+$config),('/i:'+(Join-Path $policy 'MigApp.xml')),('/i:'+(Join-Path $policy 'MigDocs.xml')),('/i:'+(Join-Path $policy 'SfsuPolicy.xml')),('/l:'+$genlog),'/v:5')
                $generated=Invoke-SfsuNativeTool -Tools $tools -Name scanstate.exe -Arguments $genargs -Run $run -StepId capture -Label 'Generate native component configuration' -Log $genlog -Control $Control
                $planningWarnings=$generated.HasOutcomeWarnings
                $diagnosticWarnings=$generated.HasWarnings
                $disabled=Set-SfsuGeneratedConfig $config
                Test-SfsuMigrationRules $policy
                $current.Manifest.Engine.PolicyFiles=@(foreach ($name in @('MigApp.xml','MigDocs.xml','SfsuPolicy.xml','Config.xml')) { [pscustomobject]@{Name=$name;Sha256=(Get-FileHash -LiteralPath (Join-Path $policy $name) -Algorithm SHA256).Hash} })
                Save-SfsuEngineManifest $current.Path $current.Manifest
                $store=Join-Path $current.Path 'Store'
                $common=@(Get-SfsuRuleArguments $policy)+@(Get-SfsuUserArguments $review.Profile.ProfileSid)+@('/efs:copyraw','/c','/r:2','/w:3','/v:5')
                $current.Manifest.Engine['EstimatedStoreBytes']=0L
                Set-SfsuMigrationProgress $Control ('Checking destination space for '+$review.Profile.DisplayName)
                $space=Get-SfsuFastSpaceCheck $current.Path $review.Profile.ProfilePath
                Write-SfsuSpaceCheckEvent $run $space
                if ($space.Passed) {
                    $current.Manifest.Engine['SpaceCheck']='FastUpperBound';$current.Manifest.Engine['DestinationFreeBytes']=[long]$space.FreeBytes;$current.Manifest.Engine['SpaceUpperBoundBytes']=[long]$space.UsedBytes
                } else {
                    $current.Manifest.Engine['SpaceCheck']='NativeEstimate'
                    $estimatedResult=Invoke-SfsuStoreEstimate $tools $current $store $common $run $prefix $Control $review.Profile.DisplayName
                    $planningWarnings=$planningWarnings -or $estimatedResult.HasOutcomeWarnings -or $estimatedResult.FormatWarning
                    $diagnosticWarnings=$diagnosticWarnings -or $estimatedResult.HasWarnings
                }
                $current.Manifest.Engine['CaptureWarnings']=$planningWarnings
                $current.Manifest.Engine['DiagnosticWarnings']=$diagnosticWarnings
                Save-SfsuEngineManifest $current.Path $current.Manifest
            } finally { $lease.Dispose() }
        }
        # Estimate every selected profile first so the batch denominator is
        # stable before any capture percentage is shown. When the native
        # estimate was skipped, the profile's own data is measured instead, so
        # profiles and data outside them can be weighed in the same bytes.
        Set-SfsuMigrationProgress $Control 'Measuring data to plan the progress display'
        $sizes=@(for ($i=0;$i -lt $backups.Count;$i++) {
            $size=[double]$backups[$i].Manifest.Engine.EstimatedStoreBytes
            if ($size -le 0) {
                try {
                    $profilePath=[string]$Reviews[$i].Profile.ProfilePath; $policy=$backups[$i].Manifest.Engine.Policy
                    $skip=@((Join-Path $profilePath 'AppData'))+@($policy.CloudRoots)+@($policy.AdditionalExclusions)
                    $size=[double](Measure-SfsuDataBytes $profilePath $skip -Control $Control)
                } catch { if ($_.Exception -is [OperationCanceledException]) { throw }; $size=0 }
            }
            $size
        })
        Set-SfsuWorkflowWeights $Control $sizes
        $outsideBytes=0.0
        try {
            $outsidePlan=Get-SfsuOutsideCapturePlan $outsideReview $backups.ToArray() $PackageRoot @($allProfiles | ForEach-Object LocalPath)
            foreach ($item in @($outsidePlan.Items)) {
                if ($item.Kind -eq 'RootFiles') { $outsideBytes+=[double](Measure-SfsuDataBytes $item.Source -Names @($item.Names)) }
                else { $outsideBytes+=[double](Measure-SfsuDataBytes $item.Source @($item.Excluded) -Control $Control) }
            }
        } catch { if ($_.Exception -is [OperationCanceledException]) { throw }; $outsideBytes=0.0 }
        $printerCount=0
        if ($Reviews[0].PSObject.Properties['PrinterReview'] -and $Reviews[0].PrinterReview -and $Reviews[0].PrinterReview.PSObject.Properties['Printers']) { $printerCount=@($Reviews[0].PrinterReview.Printers | Where-Object Selected).Count }
        Set-SfsuWorkflowExtras $Control $outsideBytes $printerCount
        $index=0
        foreach ($review in $Reviews) {
            Test-SfsuMigrationCancellation $Control; Assert-SfsuCaptureProfile $review.Profile
            $current=$backups[$index]; $index++; $prefix='p'+$index
            Set-SfsuWorkflowStage $Control Transfer $index 'Capturing profile files and settings'
            $lease=Enter-SfsuPathGuard $current.Path
            try {
                $policy=Join-Path $current.Path 'Policy'; $store=Join-Path $current.Path 'Store'
                $common=@(Get-SfsuRuleArguments $policy)+@(Get-SfsuUserArguments $review.Profile.ProfileSid)+@('/efs:copyraw','/c','/r:2','/w:3','/v:5')
                # Space may have changed since this profile's earlier check (for
                # example, earlier stores in this batch). A fast-bound pass is
                # re-checked; if it no longer clearly fits, the native estimate runs now.
                if ($current.Manifest.Engine.Contains('SpaceCheck') -and $current.Manifest.Engine['SpaceCheck'] -eq 'FastUpperBound') {
                    $space=Get-SfsuFastSpaceCheck $current.Path $review.Profile.ProfilePath
                    if (-not $space.Passed) {
                        Write-SfsuSpaceCheckEvent $run $space
                        $current.Manifest.Engine['SpaceCheck']='NativeEstimate'
                        $estimatedResult=Invoke-SfsuStoreEstimate $tools $current $store $common $run $prefix $Control $review.Profile.DisplayName
                        if ($estimatedResult.HasOutcomeWarnings -or $estimatedResult.FormatWarning) { $current.Manifest.Engine['CaptureWarnings']=$true }
                        if ($estimatedResult.HasWarnings) { $current.Manifest.Engine['DiagnosticWarnings']=$true }
                        Save-SfsuEngineManifest $current.Path $current.Manifest
                    }
                }
                $free=Get-SfsuMigrationFreeSpace $current.Path; $estimated=$current.Manifest.Engine.EstimatedStoreBytes
                if ($estimated -gt 0 -and $free -lt [decimal]$estimated*1.1) { throw 'The destination lacks the native estimated store size plus a 10 percent working margin. Capture was not started.' }
                $log=Get-SfsuRawLogPath $run ($prefix+'-scanstate.log'); $progress=Get-SfsuRawLogPath $run ($prefix+'-scan-progress.log'); $list=Get-SfsuRawLogPath $run ($prefix+'-files.txt')
                $captured=Invoke-SfsuNativeTool -Tools $tools -Name scanstate.exe -Arguments (@($store)+$common+@(('/l:'+$log),('/progress:'+$progress),('/listfiles:'+$list))) -Run $run -StepId capture -Label ('Capturing '+$review.Profile.DisplayName+' ('+$index+'/'+$Reviews.Count+')') -Log $log -Progress $progress -Control $Control
                $current.Manifest.Engine.CaptureExitCode=$captured.ExitCode
                $current.Manifest.Engine['CaptureWarnings']=($captured.HasOutcomeWarnings -or $current.Manifest.Engine.CaptureWarnings)
                $current.Manifest.Engine['DiagnosticWarnings']=($captured.HasWarnings -or $current.Manifest.Engine.DiagnosticWarnings)
                $inclusion=Get-SfsuCaptureInclusion $list $review.Profile
                $current.Manifest.Engine['Inclusion']=$inclusion
                Add-SfsuRawLog $run ([IO.Path]::GetFileName($list)) capture
                Write-SfsuCheckpoint -Run $run -StepId capture -Status Passed -Message ('Confirmed '+$inclusion.ProfileFileCount+' listed file(s) under '+(Get-SfsuProfileReportLabel $review.Profile)+'.') -Details (ConvertTo-Json $inclusion -Compress)
                Save-SfsuEngineManifest $current.Path $current.Manifest
                Complete-SfsuWorkflowStage $Control
            } finally { $lease.Dispose() }
        }
        Complete-SfsuLogStep $run capture Passed 'Native capture commands ended. Compressed-store verification follows.'
        $active='verify'; Start-SfsuLogStep $run verify; $index=0
        foreach ($current in $backups) {
            Test-SfsuMigrationCancellation $Control; $index++
            Set-SfsuWorkflowStage $Control Verify $index 'Verifying captured backup'
            $store=Join-Path $current.Path 'Store/USMT/USMT.MIG'; [void](Assert-SfsuSafePath $store)
            $lease=Enter-SfsuPathGuard (Join-Path $current.Path 'Store'); $hold=$null
            try {
                $hold=[Sfsu.SafeFiles]::Open($store,$false,$false)
                $log=Get-SfsuRawLogPath $run ('p'+$index+'-verify.log')
                $verified=Invoke-SfsuNativeTool -Tools $tools -Name usmtutils.exe -Arguments @('/verify:all',$store,('/l:'+$log)) -Run $run -StepId verify -Label ('Verify captured store '+$index) -Log $log -Control $Control
                $current.Manifest.Engine.VerifyExitCode=$verified.ExitCode
                $current.Manifest.Engine['StoreLength']=$hold.Length
                $current.Manifest.Engine['DiagnosticWarnings']=($verified.HasWarnings -or $current.Manifest.Engine.DiagnosticWarnings)
                $current.Manifest.Engine['OutcomeWarnings']=($current.Manifest.Engine.CaptureWarnings -or $verified.HasOutcomeWarnings)
                $current.Manifest.Status='CapturedVerified'; if ($current.Manifest.Engine.OutcomeWarnings) { $current.Manifest.Status='CapturedWithWarnings' }
                $current.Manifest.HasMigrationData=$true
                Save-SfsuEngineManifest $current.Path $current.Manifest
                Write-SfsuCheckpoint -Run $run -StepId verify -Status Passed -Message ($current.Path+': compressed catalog and files passed UsmtUtils /verify:all.')
                Complete-SfsuWorkflowStage $Control
            } finally { if ($hold) { $hold.Dispose() }; $lease.Dispose() }
        }
        Complete-SfsuLogStep $run verify Passed 'Store verification ended; detailed evidence and limitations are retained.'
        # Read once for the whole run; every profile backup refers to this copy.
        $active='outside'; Start-SfsuLogStep $run outside
        Set-SfsuWorkflowStage $Control Transfer 0 'Copying data from outside user profiles'
        $outsideWarnings=$false
        try { $outsideWarnings=Invoke-SfsuOutsideCapture -OutsideReview $outsideReview -Backups $backups.ToArray() -PackageRoot $PackageRoot -ProfilePaths @($allProfiles | ForEach-Object LocalPath) -Run $run -StepId outside -Control $Control; Set-SfsuWorkflowPart $Control Outside 1 }
        catch {
            if ($_.Exception -is [OperationCanceledException]) { throw }
            $outsideWarnings=$true
            Write-SfsuCheckpoint -Run $run -StepId outside -Status Warning -Message ('Data outside user profiles was not copied: '+$_.Exception.Message) -NextAction 'The profile backups are complete and usable. Copy that data by hand or run the backup again after fixing the cause.'
        }
        $outsideStatus='Passed'; $outsideText='Data outside user profiles was copied once for this run.'
        if ($outsideWarnings) { $outsideStatus='Warning'; $outsideText='Data outside user profiles was copied with problems. See the items listed in this step.' }
        Complete-SfsuLogStep $run outside $outsideStatus $outsideText
        $active='printers';Start-SfsuLogStep $run printers
        Set-SfsuWorkflowStage $Control Printers 0 'Capturing selected printers'
        $printerWarnings=Save-SfsuPrinterCapture $Reviews $backups $run $Control
        Set-SfsuWorkflowPart $Control Printers 1
        $printerLines=@(Get-SfsuCapturedPrinterLines $Reviews)
        $printerText='No printers were captured.'
        if ($printerLines.Count) {
            $printerText='Captured '+$printerLines.Count+' printer(s).'
            Write-SfsuCheckpoint -Run $run -StepId printers -Status Passed -Message 'Printers saved for the new computer:' -List $printerLines
        }
        Complete-SfsuLogStep $run printers Passed $printerText
        Set-SfsuWorkflowStage $Control Finalizing 0 'Finalizing reports'
        $outcome='Completed'
        if ($printerWarnings -or $outsideWarnings -or @($backups | Where-Object { $_.Manifest.Status -eq 'CapturedWithWarnings' }).Count) { $outcome='CompletedWithWarnings' }
        Complete-SfsuLogRun $run Completed 'Capture finished; native results, profile-file inclusion and store-integrity checks are recorded.' | Out-Null
    } catch {
        $cancelled=$_.Exception -is [OperationCanceledException]; $outcome='Failed'; if ($cancelled) { $outcome='Cancelled' }
        if ($_.FullyQualifiedErrorId -like 'SfsuProfileInUse*') { $blockedProfileMessage=$_.Exception.Message }
        $errors.Add($_.Exception.Message)
        foreach ($backup in $backups) {
            if (-not $backup.Manifest.HasMigrationData) { $backup.Manifest.Status=if ($cancelled) { 'CaptureCancelled' } else { 'CaptureFailed' }; try { Save-SfsuEngineManifest $backup.Path $backup.Manifest } catch { } }
        }
        Write-SfsuLogEvent -Run $run -StepId $active -Severity ERROR -Message $errors[$errors.Count-1] -NextAction 'Partial stores are preserved and cannot be selected for restore. Start a new capture after resolving the cause.'
        Complete-SfsuLogRun $run $outcome 'Capture stopped. Completed stores and partial evidence were preserved; nothing was overwritten.' | Out-Null
    } finally {
        foreach ($path in $paths) { try { Export-SfsuLogSnapshot $run $path | Out-Null } catch { $errors.Add('Report snapshot could not be copied; retain the root Logs report.') } }
        Set-SfsuMigrationProgress $Control ('Capture '+$outcome)
        Complete-SfsuWorkflowProgress $Control $outcome
    }
    [pscustomobject]@{Paths=$paths.ToArray();Errors=$errors.ToArray();Outcome=$outcome;ReportPath=$run.ReportPath;RunDirectory=$run.RunDirectory;BlockedProfileMessage=$blockedProfileMessage}
}

function Get-SfsuDestinationProfiles { @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop) }
function Test-SfsuLocalAccountExists([string]$Name) { [Sfsu.Engine.Accounts]::Exists($Name) }
function Get-SfsuDestinationProfileRoot { [Environment]::ExpandEnvironmentVariables([string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -Name ProfilesDirectory -ErrorAction Stop).ProfilesDirectory) }
function New-SfsuRestoreAccount([string]$Name,[Security.SecureString]$Password) { [Sfsu.Engine.Accounts]::CreateDisabled($Name,$Password) }
function Disable-SfsuRestoreAccount([string]$Name) { [Sfsu.Engine.Accounts]::SetEnabled($Name,$false) }
function Set-SfsuRestoreAccountState($Plan,[string]$Sid) {
    [Sfsu.Engine.Accounts]::SetGroup($Sid,'S-1-5-32-545',$true)
    [Sfsu.Engine.Accounts]::SetGroup($Sid,'S-1-5-32-544',$Plan.LocalOptions.Administrator)
    if ([Sfsu.Engine.Accounts]::IsAdministrator($Plan.AccountName) -ne $Plan.LocalOptions.Administrator) { throw 'The restored account Administrators membership did not match the technician choice; the account stays disabled.' }
    # A successfully restored local account is always enabled (D120).
    [Sfsu.Engine.Accounts]::SetEnabled($Plan.AccountName,$true)
    if (-not [Sfsu.Engine.Accounts]::Enabled($Plan.AccountName)) { throw 'The restored account could not be verified as enabled.' }
}

# Domain accounts (D120): only direct membership of this computer's
# Administrators group. USMT can carry that membership over from the old
# computer, so an unchecked account is also removed when it is a direct member.
function Set-SfsuRestoreDomainAdministrator([string]$Sid,[bool]$Administrator) {
    $group='S-1-5-32-544'
    if ([Sfsu.Engine.Accounts]::IsDirectMember($Sid,$group) -eq $Administrator) { return 'Unchanged' }
    [Sfsu.Engine.Accounts]::SetGroup($Sid,$group,$Administrator)
    if ([Sfsu.Engine.Accounts]::IsDirectMember($Sid,$group) -ne $Administrator) { throw 'The Administrators group did not match the technician choice after the change.' }
    if ($Administrator) { 'Added' } else { 'Removed' }
}

function Get-SfsuPlanReportLabel($Plan) {
    $id=''; if ($Plan.Manifest.Identity.PSObject.Properties['SfsuId']) { $id=$Plan.Manifest.Identity.SfsuId }
    Get-SfsuProfileReportLabel ([pscustomobject]@{SfsuId=$id;DisplayName=$Plan.DisplayName})
}

function Write-SfsuRestoreEvidence($Run,$Plan,[string]$Stage,[string]$DestinationSid='') {
    $evidence=[ordered]@{
        Stage=$Stage; BackupPath=$Plan.Path; SourceSid=$Plan.ProfileSid
        AccountType=$Plan.AccountType; AccountName=$Plan.AccountName
        DestinationComputer=$env:COMPUTERNAME; DestinationSid=$DestinationSid
    }
    Write-SfsuLogEvent -Run $Run -StepId apply -Message ('Restore target: '+$Stage+'.') -Details (ConvertTo-Json $evidence -Compress)
}

function Get-SfsuRestorePlans {
    param([string]$PackageRoot,[object[]]$Backups,[switch]$RequireOptions)
    if (@($Backups).Count -eq 0) { throw 'Select at least one backup.' }
    $root=[IO.Path]::GetFullPath((Join-Path $PackageRoot 'Backups')).TrimEnd('\')
    $destinationProfiles=@(Get-SfsuDestinationProfiles); $profileRoot=Get-SfsuDestinationProfileRoot
    $plans=New-Object Collections.Generic.List[object]; $seen=@{}
    foreach ($backup in $Backups) {
        $path=[IO.Path]::GetFullPath($backup.Path).TrimEnd('\')
        if ([IO.Path]::GetDirectoryName($path) -ine $root) { throw 'A selected backup is outside this package Backups directory.' }
        $manifest=(Read-SfsuBackupManifest $path).Data
        if ($manifest.SchemaVersion -ne 4 -or -not $manifest.HasMigrationData -or $manifest.Status -notin @('CapturedVerified','CapturedWithWarnings')) { throw 'Every selected backup must contain a verified native capture; prepared, failed and cancelled folders cannot restore.' }
        $sid=[string]$manifest.SourceProfile.Sid; $name=[string]$manifest.Identity.AccountName
        if ($seen.ContainsKey($sid)) { throw 'Select only one backup for each destination identity.' }; $seen[$sid]=$true
        if (@($destinationProfiles | Where-Object SID -eq $sid).Count -gt 0 -or (Test-Path -LiteralPath ('Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\'+$sid))) { throw 'A selected destination employee profile already exists. The entire restore is stopped.' }
        $leaf=[IO.Path]::GetFileName([string]$manifest.SourceProfile.Path)
        $candidates=@($leaf,$name,[string]$manifest.Identity.SamAccountName) | Where-Object { $_ } | Select-Object -Unique
        foreach ($candidate in $candidates) {
            if ($candidate -match '[\\/:*?"<>|]' -or $candidate -in @('.','..')) { throw 'Unsafe destination profile-folder candidate.' }
            foreach ($folder in @(Get-ChildItem -LiteralPath $profileRoot -Directory -Force -ErrorAction Stop)) {
                if ($folder.Name -ieq $candidate -or $folder.Name.StartsWith($candidate+'.',[StringComparison]::OrdinalIgnoreCase)) { throw 'A selected destination employee profile folder already exists. The entire restore is stopped.' }
            }
        }
        $options=$null; $domainOptions=$null
        if ($manifest.Identity.AccountType -eq 'Domain') {
            if ($backup.PSObject.Properties['DomainOptions']) { $domainOptions=$backup.DomainOptions }
            if ($RequireOptions -and ($null -eq $domainOptions -or $domainOptions.Administrator -isnot [bool])) { throw 'Each domain account needs an Administrators-membership choice.' }
        }
        if ($manifest.Identity.AccountType -eq 'Local') {
            if ($name.Length -gt 20 -or $name -match '["/\\\[\]:;|=,+*?<>\x00-\x1f]' -or $name.TrimEnd(' ','.') -ne $name -or -not $name.Trim('.').Trim()) { throw 'The saved local account name is not valid for Windows account creation.' }
            if (Test-SfsuLocalAccountExists $name) { throw 'A selected target local account already exists. The entire restore is stopped before account or data changes.' }
            $key='Local:'+ $name
            if ($seen.ContainsKey($key)) { throw 'Two selected backups target the same local account name.' }; $seen[$key]=$true
            if ($backup.PSObject.Properties['LocalOptions']) { $options=$backup.LocalOptions }
            if ($RequireOptions -and ($null -eq $options -or $options.Password -isnot [Security.SecureString] -or $options.Password.Length -eq 0 -or $options.Password.Length -gt 256 -or $options.Administrator -isnot [bool])) { throw 'Each local account needs a password and an Administrators-membership choice.' }
            if ($RequireOptions) {
                $passwordProblem=[Sfsu.Engine.LocalPasswords]::Validate($options.Password,$name,[string]$manifest.Identity.DisplayName)
                if ($passwordProblem) { throw ('Local-account password check failed: '+$passwordProblem) }
            }
        }
        $policy=Join-Path $path 'Policy'
        foreach ($file in $manifest.Engine.PolicyFiles) {
            if ($file.Name -notin @('MigApp.xml','MigDocs.xml','SfsuPolicy.xml','Config.xml')) { throw 'Unknown captured policy filename.' }
            $filePath=Join-Path $policy $file.Name; [void](Assert-SfsuSafePath $filePath)
            if ((Get-FileHash -LiteralPath $filePath -Algorithm SHA256).Hash -cne $file.Sha256) { throw 'Captured migration rules changed or are damaged. The restore is stopped.' }
        }
        Test-SfsuMigrationRules $policy
        [void](Assert-SfsuSafePath (Join-Path $path 'Store/USMT/USMT.MIG'))
        $plan=[pscustomobject]@{Path=$path;Manifest=$manifest;ProfileSid=$sid;AccountType=$manifest.Identity.AccountType;AccountName=$name;DisplayName=$manifest.Identity.DisplayName;LocalOptions=$options;DomainOptions=$domainOptions;PolicyDirectory=$policy;PrinterSelection=$null;PrinterReview=$null}
        $printerError='';$savedPrinters=@()
        try { $savedPrinters=@(Get-SfsuSavedPrinters $plan) } catch { $printerError=$_.Exception.Message }
        if ($manifest.PSObject.Properties['Printers'] -and $manifest.Printers.Status -eq 'Failed') { $printerError='Printers were not successfully captured in this backup.' }
        if ($manifest.PSObject.Properties['Printers'] -and $manifest.Printers.Status -eq 'CapturedWithWarnings') { $printerError='Printer capture recorded issues. Available records are listed; review the original backup report for missing endpoints/defaults or failed selections.' }
        if ($manifest.PSObject.Properties['Printers'] -and $manifest.Printers.Status -eq 'Pending') { $printerError='Printer capture did not finish for this backup.' }
        $plan.PrinterReview=[pscustomobject]@{Printers=$savedPrinters;Error=$printerError;Reviewed=$false}
        if ($backup.PSObject.Properties['PrinterSelection']) { $plan.PrinterSelection=$backup.PrinterSelection }
        $plans.Add($plan)
    }
    $plans.ToArray()
}

function Invoke-SfsuRestorePlanning {
    param([string]$PackageRoot,[object[]]$Backups)
    $run=New-SfsuLogRun -PackageRoot $PackageRoot -Operation RestoreReview -Steps @(@{Id='preflight';Title='Check all selected destination identities'}) -Label 'Restore planning only. No account/data changes.'
    try {
        Start-SfsuLogStep $run preflight; $hostInfo=Assert-SfsuMigrationHost Restore
        $plans=@(Get-SfsuRestorePlans $PackageRoot $Backups)
        Complete-SfsuLogStep $run preflight Passed 'All selected targets passed collision checks. Collect account settings before starting restore.'
        Complete-SfsuLogRun $run Completed 'Target review completed; no restore ran.' | Out-Null
        [pscustomobject]@{Plans=$plans;ReportPath=$run.ReportPath;RunDirectory=$run.RunDirectory}
    } catch { Write-SfsuLogEvent -Run $run -Severity ERROR -Message $_.Exception.Message; Complete-SfsuLogRun $run Failed 'Target review stopped before any account/data changes.' | Out-Null; throw }
}

function Invoke-SfsuRestore {
    param([string]$PackageRoot,[object[]]$Backups,$Control=$null)
    $script:SfsuPrinterResults=@()
    $run=New-SfsuLogRun -PackageRoot $PackageRoot -Operation Restore -Steps @(@{Id='preflight';Title='Preflight every selected target'},@{Id='verify';Title='Verify every selected store before account/data changes'},@{Id='apply';Title='Restore selected identities'},@{Id='outside';Title='Restore data from outside user profiles'},@{Id='accounts';Title='Apply and verify account settings'},@{Id='printers';Title='Restore selected printers'}) -Label 'Native USMT restore. Existing accounts/profiles are never reused.'
    $created=New-Object Collections.Generic.List[object]; $errors=New-Object Collections.Generic.List[string]; $active='preflight'; $outcome='Failed'; $plans=@()
    $domainPending=New-Object Collections.Generic.List[object]
    $storeGuards=New-Object Collections.Generic.List[object]; $storeStreams=New-Object Collections.Generic.List[object]
    $hasWarnings=$false
    try {
        Start-SfsuLogStep $run preflight; Test-SfsuMigrationCancellation $Control
        $hostInfo=Assert-SfsuMigrationHost Restore; $tools=Get-SfsuToolset $PackageRoot $hostInfo.Architecture Restore $hostInfo.Build
        Write-SfsuLogEvent -Run $run -StepId preflight -Message 'Selected native USMT toolset.' -Details (ConvertTo-Json @{Operation='Restore';HostBuild=$hostInfo.Build;Architecture=$tools.Architecture;ToolDirectory=$tools.Directory;ToolVersion=$tools.Version} -Compress)
        $plans=@(Get-SfsuRestorePlans -PackageRoot $PackageRoot -Backups $Backups -RequireOptions)
        $printerCapabilityError=''
        if (@($plans | Where-Object { $null -ne $_.PrinterSelection -and @($_.PrinterSelection).Count -gt 0 }).Count) {
            try { Assert-SfsuPrinterCapabilities;$null=@(Get-SfsuPrinterInventory) } catch { $printerCapabilityError=$_.Exception.Message }
        }
        $sizes=@(foreach ($plan in $plans) {
            $size=0.0
            foreach ($field in @('EstimatedStoreBytes','StoreLength')) { if ($plan.Manifest.Engine.PSObject.Properties[$field] -and [double]$plan.Manifest.Engine.$field -gt 0) { $size=[double]$plan.Manifest.Engine.$field; break } }
            $size
        })
        Initialize-SfsuWorkflowProgress $Control Restore @($plans | ForEach-Object { [string]$_.DisplayName }) $sizes
        $outsideBytes=0.0; try { $outsideBytes=Get-SfsuOutsideRestoreBytes @(Get-SfsuOutsideRestoreSets $plans $PackageRoot) } catch { $outsideBytes=0.0 }
        Set-SfsuWorkflowExtras $Control $outsideBytes @($plans | ForEach-Object { if ($null -ne $_.PrinterSelection) { @($_.PrinterSelection) } } | Where-Object { $_ } | Select-Object -Unique).Count
        foreach ($plan in $plans) {
            Write-SfsuLogEvent -Run $run -StepId preflight -Message 'Capture and restore USMT versions recorded.' -Details (ConvertTo-Json @{BackupPath=$plan.Path;CaptureToolVersion=$plan.Manifest.Engine.ToolVersion;RestoreToolVersion=$tools.Version;RestoreArchitecture=$tools.Architecture} -Compress)
        }
        Complete-SfsuLogStep $run preflight Passed 'All selected targets and supplied account options passed. No account/data changes have occurred.'
        $active='verify'; Start-SfsuLogStep $run verify; $index=0
        # Hold every store and captured rule read-only from verification through
        # apply, closing the verify-then-change race without copying large stores.
        foreach ($plan in $plans) {
            $storeGuards.Add((Enter-SfsuPathGuard $plan.Path))
            $storeStreams.Add([Sfsu.SafeFiles]::Open((Join-Path $plan.Path 'Store/USMT/USMT.MIG'),$false,$false))
            foreach ($name in @('MigApp.xml','MigDocs.xml','SfsuPolicy.xml','Config.xml')) { $storeStreams.Add([Sfsu.SafeFiles]::Open((Join-Path $plan.PolicyDirectory $name),$false,$false)) }
        }
        foreach ($plan in $plans) {
            Test-SfsuMigrationCancellation $Control; $index++; $store=Join-Path $plan.Path 'Store/USMT/USMT.MIG'
            Set-SfsuWorkflowStage $Control Verify $index 'Verifying source backup before restore'
            $log=Get-SfsuRawLogPath $run ('p'+$index+'-pre-restore-verify.log')
            $verified=Invoke-SfsuNativeTool -Tools $tools -Name usmtutils.exe -Arguments @('/verify:all',$store,('/l:'+$log)) -Run $run -StepId verify -Label ('Verify source store '+$index) -Log $log -Control $Control
            if ($verified.HasOutcomeWarnings) { $hasWarnings=$true }
            if ($plan.Manifest.Status -eq 'CapturedWithWarnings') {
                $diagnosticOnly=($plan.Manifest.Engine.CaptureExitCode -eq 0 -and $plan.Manifest.Engine.VerifyExitCode -eq 0)
                if ($plan.Manifest.Engine.PSObject.Properties['OutcomeWarnings'] -and $plan.Manifest.Engine.OutcomeWarnings) { $diagnosticOnly=$false }
                if (-not $diagnosticOnly) { $hasWarnings=$true }
                Write-SfsuLogEvent -Run $run -StepId verify -Severity WARNING -DiagnosticOnly:$diagnosticOnly -Message 'This store was previously captured with warnings. The original diagnostics remain available.'
            }
            if (-not $plan.Manifest.Engine.PSObject.Properties['Inclusion']) {
                $hasWarnings=$true
                Write-SfsuLogEvent -Run $run -StepId verify -Severity WARNING -Message 'This older capture has no saved positive profile-file inclusion evidence. Store integrity alone cannot establish intended-user inclusion.'
            }
            Complete-SfsuWorkflowStage $Control
        }
        Complete-SfsuLogStep $run verify Passed 'Every selected compressed store passed native verification before provisioning.'
        # Repeat all-target collision checks immediately before the first mutation.
        $plans=@(Get-SfsuRestorePlans -PackageRoot $PackageRoot -Backups $Backups -RequireOptions)
        $active='apply'; Start-SfsuLogStep $run apply
        $index=0
        foreach ($plan in $plans) {
            Test-SfsuMigrationCancellation $Control; $index++
            Set-SfsuWorkflowStage $Control Transfer $index 'Restoring profile files and settings'
            $expected=$plan.ProfileSid
            if ($plan.AccountType -eq 'Local') {
                Write-SfsuRestoreEvidence $run $plan AccountCreationRequested
                $record=[pscustomobject]@{Plan=$plan;Sid='';Created=$false}
                $created.Add($record)
                $record.Sid=New-SfsuRestoreAccount $plan.AccountName $plan.LocalOptions.Password
                $record.Created=$true
                $expected=$record.Sid
                Write-SfsuRestoreEvidence $run $plan DisabledAccountCreated $expected
            }
            if ($plan.AccountType -eq 'Domain') { $domainPending.Add($plan) }
            Write-SfsuRestoreEvidence $run $plan ApplyStarted $expected
            $lease=Enter-SfsuPathGuard $plan.Path; $hold=$null
            try {
                $store=Join-Path $plan.Path 'Store'; $hold=[Sfsu.SafeFiles]::Open((Join-Path $store 'USMT/USMT.MIG'),$false,$false)
                $log=Get-SfsuRawLogPath $run ('p'+$index+'-loadstate.log'); $progress=Get-SfsuRawLogPath $run ('p'+$index+'-load-progress.log')
                $arguments=@($store)+@(Get-SfsuRuleArguments $plan.PolicyDirectory)+@(Get-SfsuUserArguments $plan.ProfileSid)+@('/c','/r:2','/w:3','/v:5',('/l:'+$log),('/progress:'+$progress))
                if ($plan.AccountType -eq 'Local') { $arguments+=('/mu:'+$plan.Manifest.SourceComputer+'\'+$plan.AccountName+':'+$env:COMPUTERNAME+'\'+$plan.AccountName) }
                $applied=Invoke-SfsuNativeTool -Tools $tools -Name loadstate.exe -Arguments $arguments -Run $run -StepId apply -Label ('Restoring '+$plan.DisplayName+' ('+$index+'/'+$plans.Count+')') -Log $log -Progress $progress -Control $Control
                if ($applied.HasOutcomeWarnings) { $hasWarnings=$true }
                if (@(Get-SfsuDestinationProfiles | Where-Object SID -eq $expected).Count -ne 1) { throw 'LoadState exited but the intended destination profile registration was not found. Restore verification failed.' }
                Write-SfsuRestoreEvidence $run $plan ProfileRegistrationConfirmed $expected
                Write-SfsuCheckpoint -Run $run -StepId apply -Status Passed -Message ('Native apply ended and the intended destination SID/profile registration was found for '+$plan.DisplayName+'.')
                Complete-SfsuWorkflowStage $Control
            } finally { if ($hold) { $hold.Dispose() }; $lease.Dispose() }
        }
        Complete-SfsuLogStep $run apply Passed 'Native restores ended and destination profile registrations were verified.'
        # Restored once per computer, however many of the run's backups are chosen.
        $active='outside'; Start-SfsuLogStep $run outside
        Set-SfsuWorkflowStage $Control Transfer 0 'Restoring data from outside user profiles'
        $outsideWarnings=Invoke-SfsuOutsideRestore -Plans $plans -PackageRoot $PackageRoot -Run $run -StepId outside -Control $Control
        Set-SfsuWorkflowPart $Control Outside 1
        if ($outsideWarnings) { $hasWarnings=$true; Complete-SfsuLogStep $run outside Warning 'Data outside user profiles was restored with problems. See the items listed in this step.' }
        else { Complete-SfsuLogStep $run outside Passed 'Data outside user profiles was handled as listed in this step.' }
        $active='accounts'; Start-SfsuLogStep $run accounts
        Set-SfsuWorkflowStage $Control Finalizing 0 'Applying final account settings and preparing reports'
        # Domain accounts are existing accounts, so a membership problem is a
        # warning for the technician instead of a stopped restore.
        $accountWarnings=$false
        foreach ($plan in @($domainPending.ToArray())) {
            Test-SfsuMigrationCancellation $Control
            $label=Get-SfsuPlanReportLabel $plan; $wanted='No'; if ($plan.DomainOptions.Administrator) { $wanted='Yes' }
            try {
                $change=Set-SfsuRestoreDomainAdministrator $plan.ProfileSid $plan.DomainOptions.Administrator
                $text='Verified '+$label+': Administrator of this computer: '+$wanted+'.'
                if ($change -eq 'Removed') { $text+=' The account was in the Administrators group after the data restore and was removed.' }
                Write-SfsuCheckpoint -Run $run -StepId accounts -Status Passed -Message $text
            } catch {
                $accountWarnings=$true; $hasWarnings=$true
                Write-SfsuCheckpoint -Run $run -StepId accounts -Status Warning -Message ('Could not apply the administrator choice for '+$label+' (requested: '+$wanted+').') -NextAction 'Check this account in the local Administrators group on this computer and correct it by hand.' -Details $_.Exception.Message
            }
            [void]$domainPending.Remove($plan)
        }
        foreach ($record in $created) {
            Test-SfsuMigrationCancellation $Control
            Set-SfsuRestoreAccountState $record.Plan $record.Sid
            Write-SfsuCheckpoint -Run $run -StepId accounts -Status Passed -Message ('Verified '+$record.Plan.AccountName+': Enabled=True; Administrators member='+$record.Plan.LocalOptions.Administrator+'.')
        }
        if ($accountWarnings) { Complete-SfsuLogStep $run accounts Warning 'Account settings were applied with problems. See the items listed in this step.' }
        else { Complete-SfsuLogStep $run accounts Passed 'Account settings were applied and verified as listed in this step.' }
        $active='printers';Start-SfsuLogStep $run printers
        $script:SfsuPrinterResults=@()
        Set-SfsuWorkflowStage $Control Printers 0 'Configuring selected printers'
        foreach ($plan in $plans) { if ($plan.PrinterReview.Error) { $hasWarnings=$true;Write-SfsuPrinterResult $run 'Saved printer package' Unavailable $plan.PrinterReview.Error } }
        if ($printerCapabilityError) {
            $hasWarnings=$true
            foreach ($name in @($plans | ForEach-Object { $_.PrinterSelection } | Sort-Object -Unique)) { Write-SfsuPrinterResult $run $name Unavailable $printerCapabilityError }
        }
        elseif (Restore-SfsuPrinters $plans $run $Control) { $hasWarnings=$true }
        Set-SfsuWorkflowPart $Control Printers 1
        $printerSummary=Get-SfsuRestoredPrinterSummary $plans
        $printerText='No printers were selected for this restore.'
        if ($printerSummary.Selected) {
            $printerText='Set up '+$printerSummary.SetUp+' of '+$printerSummary.Selected+' selected printer(s).'
            $printerStatus='Passed';if ($printerSummary.SetUp -lt $printerSummary.Selected) { $printerStatus='Warning' }
            Write-SfsuCheckpoint -Run $run -StepId printers -Status $printerStatus -Message 'Printer results:' -List $printerSummary.Lines
        }
        Complete-SfsuLogStep $run printers Passed $printerText
        $outcome='Completed'; if ($hasWarnings) { $outcome='CompletedWithWarnings' }
        Complete-SfsuLogRun $run Completed 'Restore finished; native results, profile registrations and requested account states are recorded.' | Out-Null
    } catch {
        $outcome='Failed'; if ($_.Exception -is [OperationCanceledException]) { $outcome='Cancelled' }
        $errors.Add($_.Exception.Message)
        foreach ($record in $created) {
            # Never disable an account that another operator created after our
            # preflight. The native adapter handles its own post-create failure.
            try {
                if ($record.Created) {
                    Disable-SfsuRestoreAccount $record.Plan.AccountName
                    Write-SfsuLogEvent -Run $run -StepId $active -Message 'Run-created local account disabled after interruption.' -Details (ConvertTo-Json @{AccountName=$record.Plan.AccountName;DestinationSid=$record.Sid;Stage='DisabledAfterInterruption'} -Compress)
                }
            } catch { $errors.Add('Could not finish disablement/evidence recording for a run-created local account. Check its destination SID in this journal.') }
        }
        # Do not leave an unrequested administrator behind: USMT may have carried
        # the membership over before the restore stopped. Nothing is granted here.
        foreach ($plan in $domainPending) {
            if ($plan.DomainOptions.Administrator) { continue }
            try {
                if ((Set-SfsuRestoreDomainAdministrator $plan.ProfileSid $false) -eq 'Removed') { Write-SfsuLogEvent -Run $run -StepId $active -Message ((Get-SfsuPlanReportLabel $plan)+' was removed from the Administrators group after the restore stopped.') }
            } catch { $errors.Add('Could not confirm that '+(Get-SfsuPlanReportLabel $plan)+' is not in the Administrators group on this computer. Check it by hand.') }
        }
        Write-SfsuLogEvent -Run $run -StepId $active -Severity ERROR -Message ($errors -join ' ') -NextAction 'Partial accounts/data are preserved. Use this run journal to identify destination SIDs and completed stages; resolve collisions before retrying. No automatic deletion or rollback is performed.'
        Complete-SfsuLogRun $run $outcome 'Restore stopped. Existing source stores, partial destination data and account evidence were preserved; no rollback/deletion was attempted.' | Out-Null
    } finally {
        foreach ($stream in $storeStreams) { $stream.Dispose() }
        foreach ($guard in $storeGuards) { $guard.Dispose() }
        foreach ($plan in $plans) { try { Export-SfsuLogSnapshot $run $plan.Path | Out-Null } catch { $errors.Add('Report snapshot could not be copied; retain the root Logs report.') } }
        Set-SfsuMigrationProgress $Control ('Restore '+$outcome)
        Complete-SfsuWorkflowProgress $Control $outcome
    }
    [pscustomobject]@{Outcome=$outcome;Errors=$errors.ToArray();ReportPath=$run.ReportPath;RunDirectory=$run.RunDirectory;PrinterResults=@($script:SfsuPrinterResults)}
}

Export-ModuleMember -Function Get-SfsuOutsideDriveSummary,Invoke-SfsuCaptureReview,Invoke-SfsuCapture,Invoke-SfsuRestorePlanning,Invoke-SfsuRestore,Set-SfsuCaptureLocations,Get-SfsuPrinterReview,Test-SfsuPrinterAddress,Test-SfsuPrinterNeedsAddress
