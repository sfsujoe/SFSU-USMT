# Data outside user profiles (D114-D118). Dot-sourced into the engine scope so
# tests can replace the drive, process, security and restored-marker adapters below.
#
# Robocopy copies these items once per backup run into one shared folder that
# every profile backup of that run references; USMT no longer captures them.
# Owners and permissions are saved in our own files at backup and reapplied at
# restore, so permission changes made on the share never reach the destination,
# and a backup drive without NTFS permissions still keeps them. Accounts are
# stored by SID. Nothing here assumes Windows was on C: or needs a service that
# runs only in a normal Windows session.

# Programs and installer or update packages are reinstalled, not copied; Outlook
# caches and temporary files are rebuilt. Same list as the USMT rules in Sfsu.Policy.psm1.
$script:OutsideSkipExtensions=@('*.exe','*.msi','*.msp','*.msu','*.msix','*.msixbundle','*.appx','*.appxbundle','*.ost','*.tmp')
# Skipped only at the top level of a drive. A folder named Windows inside
# someone's data is still copied.
$script:OutsideSkipFolders=@('Windows','Windows.old','Program Files','Program Files (x86)','Program Files (Arm)','ProgramData','Documents and Settings',
    '$Recycle.Bin','RECYCLER','Recycled','System Volume Information','Recovery','PerfLogs','Boot','EFI','Config.Msi','MSOCache','OneDriveTemp',
    '$WinREAgent','$Windows.~BT','$Windows.~WS','$SysReset','$GetCurrent','$UPGRADE.~OS','Windows10Upgrade','ESD','inetpub',
    # Store apps and update caches that Windows keeps on other drives.
    'WindowsApps','WpSystem','WUDownloadCache','DeliveryOptimization',
    # Computer setup, and driver files from the computer's maker.
    '_SMSTaskSequence','SMSTSLog','MININT','Intel','AMD','NVIDIA','Dell','HP','SWSetup')
$script:OutsideSkipRootFiles=@('pagefile.sys','hiberfil.sys','swapfile.sys','bootmgr','BOOTNXT','BOOTSECT.BAK','DumpStack.log','DumpStack.log.tmp','sccm-finished.txt')
# Top-level folders USMT still reads for program settings and shared documents.
$script:OutsideUsmtFolders=@('Windows','Program Files','Program Files (x86)','Program Files (Arm)','ProgramData')
$script:OutsideRootName='Outside Profiles'
# One small marker file per restored copy, on this computer's Windows drive.
$script:OutsideRestoredFolder='ProgramData\SFSU\USMT\Outside Profiles Restored'

# ---- Adapters (tests replace these) ------------------------------------------

function Get-SfsuOutsideDrives {
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if ($drive.DriveType -ne [IO.DriveType]::Fixed -or -not $drive.IsReady) { continue }
        $format=''; try { $format=[string]$drive.DriveFormat } catch { }
        [pscustomobject]@{Letter=$drive.Name.Substring(0,1).ToUpperInvariant();Root=$drive.Name;FileSystem=$format}
    }
}

function Get-SfsuOutsideRootItems([string]$Root) {
    foreach ($item in @(Get-ChildItem -LiteralPath $Root -Force -ErrorAction Stop)) {
        $length=0L; if (-not $item.PSIsContainer) { $length=[long]$item.Length }
        [pscustomobject]@{Name=$item.Name;Path=$item.FullName;IsFolder=[bool]$item.PSIsContainer;Attributes=$item.Attributes;Length=$length}
    }
}

function Get-SfsuOutsideSystemDrive { [IO.Path]::GetPathRoot([Environment]::GetFolderPath('Windows')).Substring(0,1).ToUpperInvariant() }
function Read-SfsuItemSecurity([string]$Path) { [Sfsu.Engine.ItemSecurity]::Read($Path) }
function Write-SfsuItemSecurity([string]$Path,[string]$Sddl) { [Sfsu.Engine.ItemSecurity]::Write($Path,$Sddl) }
function Get-SfsuVolumeFileSystem([string]$Path) {
    try { [Sfsu.Engine.ItemSecurity]::FileSystem([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Path))) } catch { '' }
}
function Test-SfsuOutsidePathExists([string]$Path) { [IO.Directory]::Exists($Path) -or [IO.File]::Exists($Path) }
function Get-SfsuOutsideFreeSpace([string]$Path) { [decimal](Get-SfsuMigrationFreeSpace $Path) }

function Get-SfsuOutsideRestoredMarker([string]$Id) {
    if ($Id -notmatch '^[0-9a-f]{32}$') { throw 'The outside-profile copy ID is not valid.' }
    Join-Path ((Get-SfsuOutsideSystemDrive)+':\'+$script:OutsideRestoredFolder) ($Id+'.txt')
}

function Get-SfsuOutsideRestoredDate([string]$Id) {
    $marker=Get-SfsuOutsideRestoredMarker $Id
    if (-not [IO.File]::Exists($marker)) { return '' }
    $text=([IO.File]::ReadAllText($marker)).Trim()
    if ($text) { $text } else { 'an earlier restore' }
}

function Set-SfsuOutsideRestoredDate([string]$Id,[string]$Value) {
    $marker=Get-SfsuOutsideRestoredMarker $Id
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($marker))
    [IO.File]::WriteAllText($marker,$Value+"`r`n",(New-Object Text.UTF8Encoding($false)))
}

function Invoke-SfsuRobocopy {
    param([string[]]$Arguments,[string]$Log,$Run,[string]$StepId,[string]$Label,$Control)
    Test-SfsuMigrationCancellation $Control
    $path=Join-Path $env:SystemRoot 'System32\robocopy.exe'
    $text=(@(@($Arguments)+@('/UNILOG:'+$Log) | ForEach-Object { ConvertTo-SfsuNativeArgument $_ }) -join ' ')
    Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ($Label+' started.') -Details ('robocopy.exe '+$text)
    $process=Start-SfsuNativeProcess $path $text $env:SystemRoot
    try {
        while (-not $process.Poll(200)) { Test-SfsuMigrationCancellation $Control }
        $code=$process.ExitCode
    } finally { $process.Dispose() }
    Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ($Label+' exited with code '+$code+'.')
    if (Test-Path -LiteralPath $Log -PathType Leaf) { Add-SfsuRawLog -Run $Run -Name ([IO.Path]::GetFileName($Log)) -StepId $StepId }
    $code
}

# ---- Shared helpers ----------------------------------------------------------

function Test-SfsuOutsidePathWithin([string]$Path,[string]$Parent) {
    $child=$Path.TrimEnd('\'); $folder=$Parent.TrimEnd('\')
    $child -ieq $folder -or $child.StartsWith($folder+'\',[StringComparison]::OrdinalIgnoreCase)
}

function Format-SfsuBytes([decimal]$Bytes) {
    foreach ($unit in @(@('TB',1TB),@('GB',1GB),@('MB',1MB),@('KB',1KB))) {
        if ($Bytes -ge $unit[1]) { return ('{0:0.#} {1}' -f ($Bytes/$unit[1]),$unit[0]) }
    }
    ([string][long]$Bytes)+' bytes'
}

function Format-SfsuCount([long]$Count,[string]$Singular,[string]$Plural='') {
    if (-not $Plural) { $Plural=$Singular+'s' }
    if ($Count -eq 1) { '1 '+$Singular } else { ('{0:N0} ' -f $Count)+$Plural }
}

function Get-SfsuRobocopyOptions {
    # Backup mode reads files whatever their permissions. File permissions are
    # not copied: they are saved in our own file instead. No retries or waits.
    # /FFT allows FAT/exFAT backup drives' two-second timestamps.
    @('/COPY:DAT','/B','/R:0','/W:0','/XJ','/MT:8','/NP','/NFL','/NDL','/BYTES','/FFT')
}

function Get-SfsuRobocopyReason([int]$Code,[string]$Message='') {
    switch ($Code) {
        2 { 'it was deleted or moved while the copy ran' }
        3 { 'its folder was deleted or moved while the copy ran' }
        5 { 'access was denied' }
        32 { 'another program had it open' }
        33 { 'another program had part of it locked' }
        39 { 'the destination drive is full' }
        112 { 'the destination drive is full' }
        123 { 'its name is not allowed on the destination' }
        206 { 'its path is too long' }
        223 { 'it is 4 GB or larger and the drive format (FAT32) cannot store it' }
        1392 { 'the file or folder is damaged' }
        default { if ($Message) { $Message+' (Windows error '+$Code+')' } else { 'Windows error '+$Code } }
    }
}

function Read-SfsuRobocopyLog([string]$Path) {
    # Uses only the error lines and the end-of-run totals table. The exit code
    # stays the reliable signal; this text adds names and plain reasons.
    $result=[ordered]@{Parsed=$false;Dirs=$null;Files=$null;Bytes=$null;Failures=(New-Object Collections.Generic.List[object]);ErrorLines=0;Problem=''}
    if (-not $Path -or -not [IO.File]::Exists($Path)) { $result.Problem='The Robocopy log was not written.'; return [pscustomobject]$result }
    $stream=$null; $reader=$null; $pending=$null
    try {
        $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::ReadWrite)
        $reader=New-Object IO.StreamReader($stream,[Text.Encoding]::Unicode,$true)
        while ($null -ne ($line=$reader.ReadLine())) {
            if ($pending) {
                if ($line.Trim()) { $pending.Message=$line.Trim(); $pending=$null; continue }
            }
            if ($line -match 'ERROR\s+(\d+)\s+\(0x[0-9A-Fa-f]{8}\)\s+(.*)$') {
                $result.ErrorLines++
                $code=[int]$Matches[1]; $text=$Matches[2].Trim()
                $at=[regex]::Match($text,'(?:[A-Za-z]:\\|\\\\)')
                $action=$text; $item=''
                if ($at.Success) { $action=$text.Substring(0,$at.Index).Trim(); $item=$text.Substring($at.Index).Trim() }
                $entry=[pscustomobject]@{Code=$code;Action=$action;Path=$item;Message=''}
                if ($result.Failures.Count -lt 50) { $result.Failures.Add($entry) }
                $pending=$entry
            } elseif ($line -match '^\s*(Dirs|Files|Bytes)\s*:\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$') {
                $result[$Matches[1]]=[pscustomobject]@{Total=[long]$Matches[2];Copied=[long]$Matches[3];Skipped=[long]$Matches[4];Mismatch=[long]$Matches[5];Failed=[long]$Matches[6];Extras=[long]$Matches[7]}
            }
        }
        $result.Parsed=($null -ne $result.Files)
        if (-not $result.Parsed) { $result.Problem='The end-of-run totals were not found in the Robocopy log.' }
    } catch { $result.Problem='The Robocopy log could not be read: '+$_.Exception.Message }
    finally { if ($reader) { $reader.Dispose() } elseif ($stream) { $stream.Dispose() } }
    [pscustomobject]$result
}

function Get-SfsuRobocopyFailureList($Log,[string]$Root='') {
    @($Log.Failures | ForEach-Object {
        $name=$_.Path; if (-not $name) { $name='(unnamed item)' }
        $name+' - '+(Get-SfsuRobocopyReason $_.Code $_.Message)
    })
}

function ConvertTo-SfsuOwnSddl([string]$Sddl) {
    # Keep exactly the saved entries: make inherited entries the item's own and
    # stop inheriting from its new parent folder.
    if ($Sddl -notmatch '^(O:[^()]*?)D:[A-Z]*(\(.*)$') { return $Sddl }
    $owner=$Matches[1]; $entries=$Matches[2]
    $owner+'D:P'+[regex]::Replace($entries,'\(([A-Z]+);([A-Z]*);',{ param($match) '('+$match.Groups[1].Value+';'+(@($match.Groups[2].Value -split '(..)' | Where-Object { $_ -and $_ -ne 'ID' }) -join '')+';' })
}

# ---- Review (backup) -----------------------------------------------------------

function Get-SfsuOutsideReview {
    # Lists every ready fixed drive with what would be copied and what is skipped.
    # Anything not clearly created by Windows, a program or setup is copied.
    param([string]$PackageRoot,[string[]]$ProfilePaths=@())
    $system=Get-SfsuOutsideSystemDrive
    $package=''; try { $package=[IO.Path]::GetFullPath($PackageRoot).TrimEnd('\') } catch { }
    $protected=[IO.FileAttributes]'Hidden,System'
    $drives=foreach ($drive in @(Get-SfsuOutsideDrives | Sort-Object Letter)) {
        $copy=New-Object Collections.Generic.List[object]; $skip=New-Object Collections.Generic.List[object]; $usmt=New-Object Collections.Generic.List[string]
        $note=''; $items=@()
        try { $items=@(Get-SfsuOutsideRootItems $drive.Root | Sort-Object @{Expression={ -not $_.IsFolder }},Name) }
        catch { $note='The drive could not be listed: '+$_.Exception.Message }
        foreach ($item in $items) {
            $reason=''
            $holdsProfile=(@($ProfilePaths | Where-Object { $_ -and (Test-SfsuOutsidePathWithin $_ $item.Path) }).Count -gt 0) -or ($item.IsFolder -and $item.Name -eq 'Users' -and $drive.Letter -eq $system)
            $link=[bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
            if ($item.IsFolder) {
                if ($item.Name -in $script:OutsideSkipFolders) { $reason='Windows, program or setup folder' }
                elseif ($holdsProfile) { $reason='holds user profiles' }
                elseif ($link) { $reason='link to another folder' }
                elseif ($package -and (Test-SfsuOutsidePathWithin $package $item.Path)) { $reason='holds this toolkit or its backups' }
            } else {
                if ($item.Name -in $script:OutsideSkipRootFiles) { $reason='Windows or setup file' }
                elseif (@($script:OutsideSkipExtensions | Where-Object { $item.Name -like $_ }).Count) { $reason='excluded file type' }
            }
            # Windows marks its own protected items both hidden and system.
            if (-not $reason -and ($item.Attributes -band $protected) -eq $protected) { $reason='protected Windows item' }
            # USMT keeps reading program settings, shared documents and profiles.
            # Every other top-level folder is Robocopy's or is skipped entirely.
            if ($item.IsFolder -and -not $link -and -not $holdsProfile -and $item.Name -notin $script:OutsideUsmtFolders) { $usmt.Add($item.Path) }
            if ($reason) { $skip.Add([pscustomobject]@{Name=$item.Name;Path=$item.Path;IsFolder=$item.IsFolder;Reason=$reason}) }
            else { $copy.Add([pscustomobject]@{Name=$item.Name;Path=$item.Path;IsFolder=$item.IsFolder;Length=$item.Length}) }
        }
        [pscustomobject]@{Letter=$drive.Letter;Root=$drive.Root;IsSystem=($drive.Letter -eq $system);FileSystem=$drive.FileSystem;Selected=($copy.Count -gt 0);Copy=$copy.ToArray();Skip=$skip.ToArray();UsmtExcludedFolders=$usmt.ToArray();Note=$note}
    }
    [pscustomobject]@{Version=1;SourceComputer=$env:COMPUTERNAME;SystemDrive=$system;Drives=@($drives);Reviewed=$false}
}

function Get-SfsuOutsideUsmtExclusions($OutsideReview) {
    # USMT must not capture what Robocopy copies or deliberately skips, so every
    # profile backup stops carrying its own copy of drive-level data.
    [pscustomobject]@{
        Folders=@($OutsideReview.Drives | ForEach-Object { @($_.UsmtExcludedFolders) } | Where-Object { $_ } | Sort-Object -Unique)
        Roots=@($OutsideReview.Drives | ForEach-Object { $_.Root } | Sort-Object -Unique)
    }
}

function Get-SfsuOutsideDriveSummary($Drive) {
    $label=$Drive.Letter+':'
    if ($Drive.IsSystem) { $label+=' (Windows drive)' }
    $folders=@($Drive.Copy | Where-Object IsFolder | ForEach-Object Name)
    $files=@($Drive.Copy | Where-Object { -not $_.IsFolder } | ForEach-Object Name)
    $parts=@()
    if ($folders.Count) { $parts+=(Format-SfsuCount $folders.Count 'folder')+': '+($folders -join ', ') }
    if ($files.Count) { $parts+=(Format-SfsuCount $files.Count 'file')+' at the top of the drive: '+($files -join ', ') }
    if (-not $parts.Count) { return $label+' nothing to copy' }
    $label+' '+($parts -join '; ')
}

# ---- Backup ------------------------------------------------------------------

function Get-SfsuOutsideCopyPlan {
    # One list for the whole run. Checked drives give their top-level items;
    # folders a technician added outside the profile are always copied.
    param($OutsideReview,[object[]]$Policies,[string]$PackageRoot,[string[]]$ProfilePaths=@())
    $items=New-Object Collections.Generic.List[object]
    foreach ($drive in @($OutsideReview.Drives | Where-Object Selected)) {
        foreach ($entry in @($drive.Copy | Where-Object IsFolder)) { $items.Add([pscustomobject]@{Kind='Folder';Drive=$drive.Letter;Source=$entry.Path.TrimEnd('\');Names=@();Origin='Drive'}) }
        $files=@($drive.Copy | Where-Object { -not $_.IsFolder } | ForEach-Object Name)
        if ($files.Count) { $items.Add([pscustomobject]@{Kind='RootFiles';Drive=$drive.Letter;Source=$drive.Root;Names=$files;Origin='Drive'}) }
    }
    $inclusions=@(foreach ($policy in @($Policies)) {
        $profile=([string]$policy.ProfilePath).TrimEnd('\')
        foreach ($path in @($policy.AdditionalInclusions)) { if ($path -and -not ($profile -and (Test-SfsuOutsidePathWithin $path $profile))) { ([string]$path).TrimEnd('\') } }
    })
    foreach ($path in @($inclusions | Sort-Object -Unique | Sort-Object Length)) {
        if (@($items | Where-Object { $_.Kind -eq 'Folder' -and (Test-SfsuOutsidePathWithin $path $_.Source) }).Count) { continue }
        $items.Add([pscustomobject]@{Kind='Folder';Drive=$path.Substring(0,1).ToUpperInvariant();Source=$path;Names=@();Origin='Added'})
    }
    $excluded=@(@(foreach ($policy in @($Policies)) {
        $profile=([string]$policy.ProfilePath).TrimEnd('\')
        foreach ($path in @($policy.AdditionalExclusions)+@($policy.CloudRoots)) { if ($path -and -not ($profile -and (Test-SfsuOutsidePathWithin $path $profile))) { ([string]$path).TrimEnd('\') } }
    })+@($ProfilePaths)+@($PackageRoot) | Where-Object { $_ -and $_ -match '^[A-Za-z]:\\.' } | ForEach-Object { $_.TrimEnd('\') } | Sort-Object -Unique)
    $number=0
    foreach ($item in $items) {
        $number++
        $inside=@(); if ($item.Kind -eq 'Folder') { $inside=@($excluded | Where-Object { $_ -ine $item.Source -and (Test-SfsuOutsidePathWithin $_ $item.Source) }) }
        $item | Add-Member NoteProperty Number $number
        $item | Add-Member NoteProperty Excluded $inside
    }
    [pscustomobject]@{Items=$items.ToArray();Excluded=$excluded}
}

function Save-SfsuOutsidePermissions($Item,[string]$File) {
    # Reads every item directly with backup rights and counts every failure.
    # Children are written before their folder, so restore can apply the file in
    # order without a folder closing off its own contents. Paths are relative to
    # the copied item (empty for the item itself).
    $stats=[ordered]@{Files=0L;Folders=0L;Bytes=0L;LeftOutByType=0L;LeftOutFolders=0L;NotSaved=0L;Problems=(New-Object Collections.Generic.List[string])}
    $excluded=New-Object 'Collections.Generic.HashSet[string]'([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($Item.Excluded)) { [void]$excluded.Add($path) }
    $writer=New-Object IO.StreamWriter($File,$false,[Text.Encoding]::Unicode)
    $note={ param($path,$message) $stats.NotSaved++; if ($stats.Problems.Count -lt 50) { $stats.Problems.Add($path+' - '+$message) } }
    try {
        $save={ param($path,$relative)
            try { $writer.WriteLine($relative+"`t"+(Read-SfsuItemSecurity $path)) } catch { & $note $path $_.Exception.Message }
        }
        if ($Item.Kind -eq 'RootFiles') {
            foreach ($name in @($Item.Names)) {
                $path=Join-Path $Item.Source $name
                try { $info=New-Object IO.FileInfo($path); $stats.Bytes+=$info.Length; $stats.Files++ } catch { }
                & $save $path $name
            }
        } else {
            $stack=New-Object Collections.Generic.Stack[object]
            $stack.Push([pscustomobject]@{Path=$Item.Source;Relative='';Folder=$true;Opened=$false})
            while ($stack.Count) {
                $entry=$stack.Pop()
                if ($entry.Folder -and -not $entry.Opened) {
                    $entry.Opened=$true; $stack.Push($entry)
                    try {
                        foreach ($child in (New-Object IO.DirectoryInfo($entry.Path)).EnumerateFileSystemInfos()) {
                            $relative=if ($entry.Relative) { $entry.Relative+'\'+$child.Name } else { $child.Name }
                            if ($child.Attributes -band [IO.FileAttributes]::Directory) {
                                if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                                if ($excluded.Contains($child.FullName.TrimEnd('\'))) { $stats.LeftOutFolders++; continue }
                                $stack.Push([pscustomobject]@{Path=$child.FullName;Relative=$relative;Folder=$true;Opened=$false})
                            } else {
                                if (@($script:OutsideSkipExtensions | Where-Object { $child.Name -like $_ }).Count) { $stats.LeftOutByType++; continue }
                                $stats.Files++; $stats.Bytes+=([IO.FileInfo]$child).Length
                                $stack.Push([pscustomobject]@{Path=$child.FullName;Relative=$relative;Folder=$false;Opened=$true})
                            }
                        }
                    } catch { & $note $entry.Path ('its contents could not be listed: '+$_.Exception.Message) }
                    continue
                }
                if ($entry.Folder) { $stats.Folders++ }
                & $save $entry.Path $entry.Relative
            }
        }
    } finally { $writer.Dispose() }
    [pscustomobject]$stats
}

function Get-SfsuOutsideFileHash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

function New-SfsuOutsideFolder([string]$PackageRoot) {
    $parent=Join-Path $PackageRoot $script:OutsideRootName
    [void](Assert-SfsuSafePath $parent -AllowMissing); [void][IO.Directory]::CreateDirectory($parent)
    $computer=[regex]::Replace($env:COMPUTERNAME,'[^A-Za-z0-9-]','-')
    if ($computer.Length -gt 20) { $computer=$computer.Substring(0,20) }
    $zone=[TimeZoneInfo]::FindSystemTimeZoneById('Pacific Standard Time')
    $stamp=[TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow,$zone).ToString('yyyyMMdd-HHmmss')
    for ($attempt=1; $attempt -le 20; $attempt++) {
        $name=$computer+'_'+$stamp; if ($attempt -gt 1) { $name+='-'+$attempt }
        $path=Join-Path $parent $name
        try { [Sfsu.SafeFiles]::ReserveDirectory($path); return [pscustomobject]@{Name=$name;Path=$path} } catch {
            $cause=$_.Exception
            while ($cause -and $cause -isnot [ComponentModel.Win32Exception]) { $cause=$cause.InnerException }
            if (-not $cause -or $cause.NativeErrorCode -ne 183) { throw }
        }
    }
    throw 'No free folder name was found for data outside user profiles.'
}

function Save-SfsuOutsideRecord([string]$Folder,$Record) { Write-SfsuAtomicText (Join-Path $Folder 'outside.json') (ConvertTo-Json $Record -Depth 8) }

function Set-SfsuOutsideReference([object[]]$Backups,$Reference) {
    foreach ($backup in @($Backups)) {
        $backup.Manifest['OutsideProfiles']=$Reference
        Save-SfsuEngineManifest $backup.Path $backup.Manifest
    }
}

function Write-SfsuOutsideSkipSummary($OutsideReview,$Run,[string]$StepId) {
    foreach ($drive in @($OutsideReview.Drives)) {
        $skipped=@($drive.Skip | ForEach-Object { $_.Name+' ('+$_.Reason+')' })
        if (-not $drive.Selected -and @($drive.Copy).Count) {
            Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ('Drive '+$drive.Letter+': was not copied because it was unchecked in the drive review.') -Details (Get-SfsuOutsideDriveSummary $drive)
        }
        if ($skipped.Count) { Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ('Drive '+$drive.Letter+': skipped '+(Format-SfsuCount $skipped.Count 'item')+' created by Windows, programs or setup.') -Details ($skipped -join "`r`n") }
        if ($drive.Note) { Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -Message ('Drive '+$drive.Letter+': '+$drive.Note) }
    }
}

function Get-SfsuOutsideCapturePlan($OutsideReview,[object[]]$Backups,[string]$PackageRoot,[string[]]$ProfilePaths) {
    $policies=@(foreach ($backup in $Backups) {
        $policy=$backup.Manifest.Engine.Policy
        [pscustomobject]@{ProfilePath=[string]$backup.Manifest.SourceProfile.Path;AdditionalInclusions=@($policy.AdditionalInclusions);AdditionalExclusions=@($policy.AdditionalExclusions);CloudRoots=@($policy.CloudRoots)}
    })
    Get-SfsuOutsideCopyPlan $OutsideReview $policies $PackageRoot $ProfilePaths
}

# Bytes a copy would read, for planning the progress display only. Skips the
# excluded file types, links to other folders, and cloud files that are not
# on this computer. Unreadable folders count as empty.
function Measure-SfsuDataBytes([string]$Root,[string[]]$Exclude=@(),[string[]]$Names=@(),$Control=$null) {
    $total=[long]0
    $types=@($script:OutsideSkipExtensions | ForEach-Object { $_.TrimStart('*') })
    # Offline, RecallOnOpen and RecallOnDataAccess (the last two have no enum name).
    $notLocal=[int][IO.FileAttributes]::Offline -bor 0x40000 -bor 0x400000
    if (@($Names).Count) {
        foreach ($name in $Names) { try { $info=New-Object IO.FileInfo (Join-Path $Root $name); if ($info.Exists -and -not ([int]$info.Attributes -band $notLocal)) { $total+=$info.Length } } catch { } }
        return $total
    }
    $skip=New-Object 'Collections.Generic.HashSet[string]'([StringComparer]::OrdinalIgnoreCase)
    foreach ($path in @($Exclude | Where-Object { $_ })) { [void]$skip.Add(([string]$path).TrimEnd('\')) }
    $stack=New-Object Collections.Generic.Stack[string]; $stack.Push($Root.TrimEnd('\')+'\'); $seen=0
    while ($stack.Count) {
        $folder=$stack.Pop()
        if ($skip.Contains($folder.TrimEnd('\'))) { continue }
        try {
            foreach ($info in ([IO.DirectoryInfo]::new($folder)).EnumerateFileSystemInfos()) {
                $seen++; if ($seen % 2000 -eq 0) { Test-SfsuMigrationCancellation $Control }
                $attributes=$info.Attributes
                if ($attributes -band [IO.FileAttributes]::Directory) { if (-not ($attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($info.FullName) }; continue }
                if ([int]$attributes -band $notLocal) { continue }
                if ($info.Extension -in $types) { continue }
                $total+=$info.Length
            }
        } catch { if ($_.Exception -is [OperationCanceledException]) { throw } }
    }
    $total
}

function Invoke-SfsuOutsideCapture {
    # Returns $true when the backup should end with warnings. Errors here never
    # undo the verified profile backups; they are reported as warnings.
    param($OutsideReview,[object[]]$Backups,[string]$PackageRoot,[string[]]$ProfilePaths,$Run,[string]$StepId,$Control)
    $plan=Get-SfsuOutsideCapturePlan $OutsideReview $Backups $PackageRoot $ProfilePaths
    Write-SfsuOutsideSkipSummary $OutsideReview $Run $StepId
    if (-not $plan.Items.Count) {
        Set-SfsuOutsideReference $Backups ([ordered]@{Version=1;Status='NothingSelected';Folder='';Id=''})
        Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Passed -Message 'Nothing outside user profiles was selected for copying.'
        return $false
    }
    $id=[guid]::NewGuid().ToString('N'); $warnings=$false
    $target=New-SfsuOutsideFolder $PackageRoot
    $guard=Enter-SfsuPathGuard $target.Path
    $record=[ordered]@{Kind='SfsuOutsideProfiles';Version=1;Id=$id;Status='Copying';SourceComputer=$env:COMPUTERNAME;SystemDrive=$OutsideReview.SystemDrive
        CreatedUtc=[DateTimeOffset]::UtcNow.ToString('o');CaptureRunId=$Run.RunId;BackupFormat=(Get-SfsuVolumeFileSystem $target.Path)
        Drives=@($OutsideReview.Drives | ForEach-Object { [ordered]@{Letter=$_.Letter;IsSystem=$_.IsSystem;FileSystem=$_.FileSystem;Selected=[bool]$_.Selected;Skipped=@($_.Skip | ForEach-Object { [ordered]@{Name=$_.Name;Reason=$_.Reason} })} })
        Items=@()}
    $reference=[ordered]@{Version=1;Status='Copying';Folder=$target.Name;Id=$id}
    try {
        Save-SfsuOutsideRecord $target.Path $record
        Set-SfsuOutsideReference $Backups $reference
        Write-SfsuLogEvent -Run $Run -StepId $StepId -Message ('Data outside user profiles is copied once for this backup run, to '+$target.Path+'. Every profile backup of this run refers to it.')
        $permissions=Join-Path $target.Path 'Permissions'; [Sfsu.SafeFiles]::ReserveDirectory($permissions)
        $data=Join-Path $target.Path 'Data'; [Sfsu.SafeFiles]::ReserveDirectory($data)
        # Save owners and permissions first: this is the state the restore brings
        # back. It also measures the data for the space check.
        # Progress: reading permissions is the first fifth, copying the rest.
        $entries=New-Object Collections.Generic.List[object]; $read=0
        foreach ($item in $plan.Items) {
            Test-SfsuMigrationCancellation $Control
            Set-SfsuMigrationProgress $Control ('Reading permissions of '+$item.Source)
            $file=Join-Path $permissions ([string]$item.Number+'.txt')
            $stats=Save-SfsuOutsidePermissions $item $file
            $entries.Add([ordered]@{Number=$item.Number;Kind=$item.Kind;Drive=$item.Drive;Source=$item.Source;Names=@($item.Names);Origin=$item.Origin;Excluded=@($item.Excluded)
                DataFolder=('Data\'+$item.Number);PermissionFile=('Permissions\'+$item.Number+'.txt');PermissionSha256=(Get-SfsuOutsideFileHash $file)
                Files=$stats.Files;Folders=$stats.Folders;Bytes=$stats.Bytes;LeftOutByType=$stats.LeftOutByType;LeftOutFolders=$stats.LeftOutFolders;PermissionsNotSaved=$stats.NotSaved
                PermissionProblems=@($stats.Problems);ExitCode=$null;FilesCopied=$null;FilesFailed=$null;Status='NotCopied'})
            $read++; Set-SfsuWorkflowPart $Control Outside (0.2*$read/$plan.Items.Count)
        }
        $record.Items=$entries.ToArray(); Save-SfsuOutsideRecord $target.Path $record
        $total=[decimal]0; foreach ($entry in $entries) { $total+=[decimal]$entry.Bytes }
        $free=Get-SfsuOutsideFreeSpace $target.Path
        if ($free -lt $total*[decimal]1.05+[decimal]1GB) {
            throw ('The backup location has '+(Format-SfsuBytes $free)+' free, but data outside user profiles needs about '+(Format-SfsuBytes $total)+' plus working room. It was not copied.')
        }
        if ($record.BackupFormat -match '^FAT') {
            Write-SfsuLogEvent -Run $Run -StepId $StepId -Severity WARNING -Message 'The backup drive uses FAT32, which cannot store files of 4 GB or more. Such files are listed as not copied. Use an exFAT or NTFS drive for backups.'
            $warnings=$true
        }
        $number=0; $copiedBytes=[decimal]0
        foreach ($entry in $entries) {
            Test-SfsuMigrationCancellation $Control; $number++
            $label='Copying '+$entry.Source+' ('+$number+'/'+$entries.Count+')'
            Set-SfsuMigrationProgress $Control $label
            $destination=Join-Path $target.Path $entry.DataFolder
            $log=Get-SfsuRawLogPath $Run ('outside-'+$entry.Number+'-backup.log')
            $arguments=@($entry.Source,$destination)
            if ($entry.Kind -eq 'RootFiles') {
                # Never copy a drive root's own settings: they belong to the drive.
                $arguments+=@($entry.Names)+@('/LEV:1','/NODCOPY')
            } else {
                $arguments+=@('/E','/DCOPY:DAT')
            }
            $arguments+=@(Get-SfsuRobocopyOptions)+@('/XF')+$script:OutsideSkipExtensions
            if (@($entry.Excluded).Count) { $arguments+=@('/XD')+@($entry.Excluded) }
            $code=Invoke-SfsuRobocopy -Arguments $arguments -Log $log -Run $Run -StepId $StepId -Label $label -Control $Control
            $result=Read-SfsuRobocopyLog $log
            $entry.ExitCode=$code
            if ($result.Parsed) { $entry.FilesCopied=$result.Files.Copied; $entry.FilesFailed=$result.Files.Failed }
            $itemWarning=($code -ge 4) -or ($entry.PermissionsNotSaved -gt 0)
            $entry.Status=if ($code -ge 16) { 'Failed' } elseif ($itemWarning) { 'CopiedWithWarnings' } else { 'Copied' }
            if ($itemWarning) { $warnings=$true }
            Write-SfsuOutsideBackupCheckpoint $entry $result ([IO.Path]::GetFileName($log)) $Run $StepId
            $record.Items=$entries.ToArray(); Save-SfsuOutsideRecord $target.Path $record
            $copiedBytes+=[decimal]$entry.Bytes
            if ($total -gt 0) { Set-SfsuWorkflowPart $Control Outside ([double](0.2+0.8*$copiedBytes/$total)) } else { Set-SfsuWorkflowPart $Control Outside (0.2+0.8*$number/$entries.Count) }
        }
        $record.Status='Copied'
        if (@($entries | Where-Object { $_.Status -eq 'Failed' }).Count) { $record.Status='CopiedWithWarnings' }
        elseif ($warnings) { $record.Status='CopiedWithWarnings' }
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { $record.Status='Cancelled'; try { Save-SfsuOutsideRecord $target.Path $record; $reference.Status='Cancelled'; Set-SfsuOutsideReference $Backups $reference } catch { }; throw }
        $record.Status='Failed'; $warnings=$true
        Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Warning -Message ('Data outside user profiles was not fully copied: '+$_.Exception.Message) -NextAction 'The profile backups are complete and usable. Copy the missing data by hand or run the backup again after fixing the cause.'
    } finally {
        try { Save-SfsuOutsideRecord $target.Path $record } catch { $warnings=$true }
        $guard.Dispose()
    }
    $reference.Status=$record.Status
    Set-SfsuOutsideReference $Backups $reference
    $warnings
}

function Write-SfsuOutsideBackupCheckpoint($Entry,$Log,[string]$LogName,$Run,[string]$StepId) {
    $name=$Entry.Source; if ($Entry.Kind -eq 'RootFiles') { $name='Files at the top of drive '+$Entry.Drive }
    $copied=$Entry.Files; if ($Log.Parsed) { $copied=$Log.Files.Copied }
    $text=$name+': copied '+(Format-SfsuCount $copied 'file')+' ('+(Format-SfsuBytes $(if ($Log.Parsed) { $Log.Bytes.Copied } else { $Entry.Bytes }))+').'
    if ($Entry.Origin -eq 'Added') { $text+=' This folder was added in the folder review.' }
    if ($Entry.LeftOutByType) { $text+=' Left out '+(Format-SfsuCount $Entry.LeftOutByType 'program, installer, Outlook cache or temporary file')+' ('+(($script:OutsideSkipExtensions | ForEach-Object { $_.TrimStart('*') }) -join ', ')+').' }
    if ($Entry.LeftOutFolders) { $text+=' Left out '+(Format-SfsuCount $Entry.LeftOutFolders 'excluded folder')+' (cloud, toolkit, profile or reviewed exclusions).' }
    $list=@()
    $status='Passed'; $next=''
    if ($Entry.ExitCode -ge 16) {
        $status='Warning'; $text+=' Robocopy stopped with a serious error (exit code '+$Entry.ExitCode+'), so this item may be incomplete.'
    }
    if (($Entry.ExitCode -band 8) -or ($Log.Parsed -and $Log.Files.Failed)) {
        $status='Warning'
        $failed=if ($Log.Parsed) { $Log.Files.Failed } else { $Log.ErrorLines }
        $text+=' '+(Format-SfsuCount $failed 'file')+' could not be copied'
        if ($Log.ErrorLines -gt 50) { $text+='; the first 50 are listed below and the rest are in the original log '+$LogName } else { $text+=' (listed below)' }
        $text+='.'
        $list=@(Get-SfsuRobocopyFailureList $Log)
    }
    if ($Entry.ExitCode -band 4) { $status='Warning'; $text+=' Some names clashed between a file and a folder and were not copied.' }
    if ($Entry.PermissionsNotSaved) {
        $status='Warning'
        $text+=' The owner and permissions of '+(Format-SfsuCount $Entry.PermissionsNotSaved 'item')+' could not be read; those items will get default permissions at restore.'
        $list+=@($Entry.PermissionProblems | ForEach-Object { 'Permissions not saved: '+$_ })
    }
    if (-not $Log.Parsed) { $text+=' '+$Log.Problem+' See the original log '+$LogName+'.' }
    elseif ($Log.Files.Total -ne $Entry.Files+$Entry.LeftOutByType) {
        # Robocopy's total includes the file types it left out.
        $text+=' Robocopy counted '+('{0:N0}' -f $Log.Files.Total)+' files; the permission scan found '+('{0:N0}' -f ($Entry.Files+$Entry.LeftOutByType))+'. Files may have changed during the copy.'
    }
    if ($status -eq 'Warning') { $next='Review the files listed here. See the original log '+$LogName+' for the full detail.' }
    Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status $status -Message $text -NextAction $next -List $list -Details (ConvertTo-Json ([ordered]@{Source=$Entry.Source;Kind=$Entry.Kind;ExitCode=$Entry.ExitCode;Totals=@{Dirs=$Log.Dirs;Files=$Log.Files;Bytes=$Log.Bytes};Log=$LogName}) -Depth 5 -Compress)
}

# ---- Restore -----------------------------------------------------------------

function Read-SfsuOutsideRecord([string]$Folder) {
    $path=Join-Path $Folder 'outside.json'; [void](Assert-SfsuSafePath $path)
    $file=Get-Item -LiteralPath $path -Force -ErrorAction Stop
    if ($file.Length -gt 16MB) { throw 'The record of data outside user profiles is too large.' }
    $stream=[Sfsu.SafeFiles]::Open($path,$false,$false); $reader=New-Object IO.StreamReader($stream)
    try { $record=ConvertFrom-Json ($reader.ReadToEnd()) -ErrorAction Stop } finally { $reader.Dispose() }
    if ($record.Kind -ne 'SfsuOutsideProfiles' -or $record.Version -ne 1 -or [string]$record.Id -notmatch '^[0-9a-f]{32}$' -or [string]$record.SystemDrive -notmatch '^[A-Z]$') { throw 'The record of data outside user profiles is not recognized.' }
    foreach ($item in @($record.Items)) {
        $number=[int]$item.Number
        if ($number -lt 1 -or $item.Kind -notin @('Folder','RootFiles') -or [string]$item.Drive -notmatch '^[A-Z]$' -or [string]$item.Source -notmatch '^[A-Za-z]:\\' -or
            $item.DataFolder -cne ('Data\'+$number) -or $item.PermissionFile -cne ('Permissions\'+$number+'.txt') -or [string]$item.PermissionSha256 -notmatch '^[A-F0-9]{64}$') { throw 'The record of data outside user profiles is damaged.' }
        if ($item.Kind -eq 'RootFiles') { foreach ($name in @($item.Names)) { if ([string]$name -match '[\\/:*?"<>|\x00-\x1f]' -or -not $name) { throw 'The record of data outside user profiles is damaged.' } } }
    }
    $record
}

function Get-SfsuOutsideRestoreSets([object[]]$Plans,[string]$PackageRoot) {
    # Several backups of one run share one copy; it is restored once.
    $sets=[ordered]@{}
    foreach ($plan in @($Plans)) {
        if (-not $plan.Manifest.PSObject.Properties['OutsideProfiles'] -or $null -eq $plan.Manifest.OutsideProfiles) { continue }
        $reference=$plan.Manifest.OutsideProfiles
        if ([string]$reference.Status -eq 'NothingSelected' -or -not $reference.Folder) { continue }
        $id=[string]$reference.Id
        if ($sets.Contains($id)) { $sets[$id].Backups+=@($plan.DisplayName); continue }
        $set=[pscustomobject]@{Id=$id;Folder=[string]$reference.Folder;Path='';Record=$null;Problem='';Backups=@($plan.DisplayName)}
        try {
            if ($id -notmatch '^[0-9a-f]{32}$' -or $set.Folder -notmatch '^[A-Za-z0-9-]+_\d{8}-\d{6}(-\d+)?$') { throw 'The backup refers to data outside user profiles with an unrecognized name.' }
            $set.Path=Join-Path (Join-Path $PackageRoot $script:OutsideRootName) $set.Folder
            if (-not (Test-Path -LiteralPath $set.Path -PathType Container)) { throw ('The folder '+$set.Path+' is missing. It may have been moved or deleted.') }
            $set.Record=Read-SfsuOutsideRecord $set.Path
            if ([string]$set.Record.Id -cne $id) { throw 'The folder holds a different copy than the backup refers to.' }
        } catch { $set.Problem=$_.Exception.Message }
        $sets[$id]=$set
    }
    @($sets.Values)
}

# Bytes the restore will copy: sets not restored here before, items that were
# copied at backup. For planning the progress display only.
function Get-SfsuOutsideRestoreBytes([object[]]$Sets) {
    $total=[double]0
    foreach ($set in @($Sets)) {
        if ($set.Problem -or $null -eq $set.Record) { continue }
        try { if (Get-SfsuOutsideRestoredDate $set.Id) { continue } } catch { }
        foreach ($item in @($set.Record.Items | Where-Object { $_.Status -in @('Copied','CopiedWithWarnings','Failed') })) { $total+=[double]$item.Bytes }
    }
    $total
}

function Get-SfsuOutsideTarget($Item,[string]$SourceSystem,[string]$DestinationSystem,[hashtable]$Reserved) {
    # Items from the old Windows drive go back to the same place on this
    # computer's Windows drive. Items from other drives get a name that says
    # where they came from, numbered if that name is already taken.
    if ($Item.Drive -eq $SourceSystem) {
        if ($Item.Kind -eq 'RootFiles') { return $DestinationSystem+':\' }
        return $DestinationSystem+':'+([string]$Item.Source).Substring(2)
    }
    $leaf=if ($Item.Kind -eq 'RootFiles') { 'Root files' } else { [IO.Path]::GetFileName(([string]$Item.Source).TrimEnd('\')) }
    for ($number=1; $number -le 999; $number++) {
        $label='from '+$Item.Drive+' drive'; if ($number -gt 1) { $label+=' '+$number }
        $candidate=$DestinationSystem+':\'+$leaf+' ('+$label+')'
        if (-not $Reserved.ContainsKey($candidate.ToUpperInvariant()) -and -not (Test-SfsuOutsidePathExists $candidate)) { $Reserved[$candidate.ToUpperInvariant()]=$true; return $candidate }
    }
    throw ('No free folder name was found for '+$Item.Source+'.')
}

function ConvertTo-SfsuOutsideRestorePath([string]$Target,[string]$Relative) {
    if ($Relative -match '(^|\\)\.\.?(\\|$)' -or $Relative -match '[:*?"<>|\x00-\x1f]' -or $Relative.StartsWith('\')) { throw 'The saved permissions file is damaged.' }
    if (-not $Relative) { return $Target.TrimEnd('\') }
    $Target.TrimEnd('\')+'\'+$Relative
}

function New-SfsuOutsidePermissionPlan([string]$File,[string]$Target,[string]$Kind,[string]$PlanFile) {
    # Call before copying. Anything already on this computer keeps its own
    # permissions. The top item, and anything placed into a folder that already
    # existed, gets the saved entries as its own so it looks as it did.
    $kept=0L; $planned=0L
    $reader=New-Object IO.StreamReader($File,[Text.Encoding]::Unicode,$true)
    $writer=New-Object IO.StreamWriter($PlanFile,$false,[Text.Encoding]::Unicode)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not $line) { continue }
            $part=$line.Split("`t")
            if ($part.Count -ne 2 -or -not $part[1].StartsWith('O:')) { throw 'The saved permissions file is damaged.' }
            if ($Kind -eq 'RootFiles' -and ($part[0] -match '\\' -or -not $part[0])) { throw 'The saved permissions file is damaged.' }
            $path=ConvertTo-SfsuOutsideRestorePath $Target $part[0]
            if (Test-SfsuOutsidePathExists $path) { $kept++; continue }
            $own=($Kind -eq 'RootFiles') -or (-not $part[0]) -or (Test-SfsuOutsidePathExists ([IO.Path]::GetDirectoryName($path)))
            $sddl=$part[1]; if ($own) { $sddl=ConvertTo-SfsuOwnSddl $sddl }
            $writer.WriteLine($part[0]+"`t"+$sddl); $planned++
        }
    } finally { $writer.Dispose(); $reader.Dispose() }
    [pscustomobject]@{Planned=$planned;Kept=$kept}
}

function Restore-SfsuOutsidePermissions([string]$PlanFile,[string]$Target) {
    # The plan lists children before their folder, as they were saved.
    $done=0L; $missing=0L; $failed=0L; $problems=New-Object Collections.Generic.List[string]
    $reader=New-Object IO.StreamReader($PlanFile,[Text.Encoding]::Unicode,$true)
    try {
        while ($null -ne ($line=$reader.ReadLine())) {
            if (-not $line) { continue }
            $part=$line.Split("`t"); $path=ConvertTo-SfsuOutsideRestorePath $Target $part[0]
            # A file Robocopy could not copy is already listed as not copied.
            if (-not (Test-SfsuOutsidePathExists $path)) { $missing++; continue }
            try { Write-SfsuItemSecurity $path $part[1]; $done++ }
            catch { $failed++; if ($problems.Count -lt 50) { $problems.Add('Permissions not reapplied: '+$path+' - '+$_.Exception.Message) } }
        }
    } finally { $reader.Dispose() }
    [pscustomobject]@{Done=$done;Missing=$missing;Failed=$failed;Problems=$problems.ToArray()}
}

function Invoke-SfsuOutsideRestore {
    # Returns $true when the restore should end with warnings.
    param([object[]]$Plans,[string]$PackageRoot,$Run,[string]$StepId,$Control)
    $sets=@(Get-SfsuOutsideRestoreSets $Plans $PackageRoot)
    if (-not $sets.Count) {
        Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Passed -Message 'The selected backups have no separately copied data from outside user profiles. Backups made before this change carry that data inside each profile backup.'
        return $false
    }
    $warnings=$false
    $destination=Get-SfsuOutsideSystemDrive
    $planned=Get-SfsuOutsideRestoreBytes $sets; $doneBytes=[decimal]0
    foreach ($set in $sets) {
        Test-SfsuMigrationCancellation $Control
        $who=($set.Backups -join ', ')
        if ($set.Problem) {
            $warnings=$true
            Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Warning -Message ('Data outside user profiles for '+$who+' could not be restored: '+$set.Problem) -NextAction 'The profile restore is not affected. Find the folder under Outside Profiles in the toolkit, or copy that data by hand.'
            continue
        }
        $record=$set.Record
        $restored=Get-SfsuOutsideRestoredDate $set.Id
        if ($restored) {
            Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Passed -Message ('Data outside user profiles from '+$record.SourceComputer+' was already restored on this computer ('+$restored+'). It was not copied again, so changes made since then are kept.')
            continue
        }
        if ($record.Status -notin @('Copied','CopiedWithWarnings')) {
            $warnings=$true
            Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Warning -Message ('The backup copy of data outside user profiles from '+$record.SourceComputer+' did not finish (status '+$record.Status+'). Whatever was copied is restored now.') -NextAction 'Review the original backup report for what was not copied.'
        }
        $items=@($record.Items | Where-Object { $_.Status -in @('Copied','CopiedWithWarnings','Failed') })
        $total=[decimal]0; foreach ($item in $items) { $total+=[decimal]$item.Bytes }
        $free=Get-SfsuOutsideFreeSpace ($destination+':\')
        if ($free -lt $total*[decimal]1.05+[decimal]1GB) {
            $warnings=$true
            Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Warning -Message ('Data outside user profiles was not restored: drive '+$destination+': has '+(Format-SfsuBytes $free)+' free and the data needs about '+(Format-SfsuBytes $total)+' plus working room.') -NextAction 'Free some space, then run the restore of this backup again.'
            continue
        }
        $reserved=@{}; $fatal=$false
        foreach ($item in $items) {
            Test-SfsuMigrationCancellation $Control
            $target=Get-SfsuOutsideTarget $item ([string]$record.SystemDrive) $destination $reserved
            $result=Invoke-SfsuOutsideRestoreItem $set $item $target $Run $StepId $Control
            $doneBytes+=[decimal]$item.Bytes; if ($planned -gt 0) { Set-SfsuWorkflowPart $Control Outside ([double]($doneBytes/[decimal]$planned)) }
            if ($result.Warning) { $warnings=$true }
            if ($result.Fatal) { $fatal=$true }
        }
        if (-not $fatal) {
            $zone=[TimeZoneInfo]::FindSystemTimeZoneById('Pacific Standard Time')
            Set-SfsuOutsideRestoredDate $set.Id ([TimeZoneInfo]::ConvertTime([DateTimeOffset]::UtcNow,$zone).ToString('yyyy-MM-dd HH:mm'))
        }
    }
    $warnings
}

function Invoke-SfsuOutsideRestoreItem($Set,$Item,[string]$Target,$Run,[string]$StepId,$Control) {
    $name=[string]$Item.Source; if ($Item.Kind -eq 'RootFiles') { $name='the files from the top of drive '+$Item.Drive }
    $source=Join-Path $Set.Path $Item.DataFolder
    $permissions=Join-Path $Set.Path $Item.PermissionFile
    $log=Get-SfsuRawLogPath $Run ('outside-'+$Item.Number+'-restore.log')
    $planFile=Join-Path ([IO.Path]::GetTempPath()) ('sfsu-permissions-'+[guid]::NewGuid().ToString('N')+'.txt')
    $label='Restoring '+$name
    Set-SfsuMigrationProgress $Control $label
    $notes=New-Object Collections.Generic.List[string]; $list=@(); $warning=$false
    try {
        if (-not (Test-Path -LiteralPath $source -PathType Container)) { throw ('The copied data for this item is missing from '+$source+'.') }
        $planned=$null
        try {
            [void](Assert-SfsuSafePath $permissions)
            if ((Get-SfsuOutsideFileHash $permissions) -cne [string]$Item.PermissionSha256) { throw 'The saved permissions file changed or is damaged.' }
            $planned=New-SfsuOutsidePermissionPlan $permissions $Target ([string]$Item.Kind) $planFile
        } catch {
            $warning=$true; $planned=$null
            $notes.Add('Saved permissions were not used ('+$_.Exception.Message+'); these items get the default permissions of where they were placed.')
        }
        $arguments=@($source,$Target)
        if ($Item.Kind -eq 'RootFiles') { $arguments+=@('/LEV:1','/NODCOPY') } else { $arguments+=@('/E','/DCOPY:DAT') }
        # Files already here are kept, so changes made since an earlier restore survive.
        $arguments+=@(Get-SfsuRobocopyOptions)+@('/XC','/XN','/XO','/XF')+$script:OutsideSkipExtensions
        $code=Invoke-SfsuRobocopy -Arguments $arguments -Log $log -Run $Run -StepId $StepId -Label $label -Control $Control
        $parsed=Read-SfsuRobocopyLog $log
        $applied=$null
        if ($planned) { $applied=Restore-SfsuOutsidePermissions $planFile $Target }
        $copied=0L; if ($parsed.Parsed) { $copied=$parsed.Files.Copied }
        $text='Restored '+$name+' to '+$Target+': '+(Format-SfsuCount $copied 'file')+' copied'
        if ($parsed.Parsed) { $text+=' ('+(Format-SfsuBytes $parsed.Bytes.Copied)+')' }
        $text+='.'
        if ($Item.Drive -ne $Set.Record.SystemDrive) { $text+=' It came from drive '+$Item.Drive+': of the old computer.' }
        if ($parsed.Parsed -and $parsed.Files.Skipped) { $text+=' '+(Format-SfsuCount $parsed.Files.Skipped 'file was already on this computer and was kept as it was.' 'files were already on this computer and were kept as they were.') }
        if ($planned -and $planned.Kept) { $text+=' Existing files and folders here keep their own permissions.' }
        $fatal=$code -ge 16
        if ($fatal) { $warning=$true; $text+=' Robocopy stopped with a serious error (exit code '+$code+'), so this item may be incomplete.' }
        if (($code -band 8) -or ($parsed.Parsed -and $parsed.Files.Failed)) {
            $warning=$true
            $failed=if ($parsed.Parsed) { $parsed.Files.Failed } else { $parsed.ErrorLines }
            $text+=' '+(Format-SfsuCount $failed 'file')+' could not be restored'
            if ($parsed.ErrorLines -gt 50) { $text+='; the first 50 are listed below and the rest are in the original log '+[IO.Path]::GetFileName($log) } else { $text+=' (listed below)' }
            $text+='.'
            $list+=@(Get-SfsuRobocopyFailureList $parsed)
        }
        if ($code -band 4) { $warning=$true; $text+=' Some names clashed between a file and a folder and were not restored.' }
        if ($applied) {
            if ($applied.Failed) { $warning=$true; $text+=' The saved permissions of '+(Format-SfsuCount $applied.Failed 'item')+' could not be reapplied.'; $list+=@($applied.Problems) }
            else { $text+=' Saved owners and permissions were reapplied to '+(Format-SfsuCount $applied.Done 'item')+'.' }
        }
        foreach ($note in $notes) { $text+=' '+$note }
        if (-not $parsed.Parsed) { $text+=' '+$parsed.Problem+' See the original log '+[IO.Path]::GetFileName($log)+'.' }
        $status='Passed'; $next=''
        if ($warning) { $status='Warning'; $next='Review the items listed here. See the original log '+[IO.Path]::GetFileName($log)+' for the full detail.' }
        Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status $status -Message $text -NextAction $next -List $list -Details (ConvertTo-Json ([ordered]@{Source=$Item.Source;Target=$Target;ExitCode=$code;Totals=@{Dirs=$parsed.Dirs;Files=$parsed.Files;Bytes=$parsed.Bytes};Log=[IO.Path]::GetFileName($log)}) -Depth 5 -Compress)
        [pscustomobject]@{Warning=$warning;Fatal=$fatal}
    } catch {
        if ($_.Exception -is [OperationCanceledException]) { throw }
        Write-SfsuCheckpoint -Run $Run -StepId $StepId -Status Warning -Message ('Could not restore '+$name+': '+$_.Exception.Message) -NextAction 'The profile restore is not affected. Copy this data by hand from the Outside Profiles folder of the toolkit.'
        [pscustomobject]@{Warning=$true;Fatal=$true}
    } finally { if ([IO.File]::Exists($planFile)) { [IO.File]::Delete($planFile) } }
}
