# Offscreen UI fixtures with synthetic names/passwords. No migration action runs.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repository=Split-Path $PSScriptRoot -Parent
$root=Join-Path $PSScriptRoot ('.work/migration-ui-'+[guid]::NewGuid().ToString('N').Substring(0,8)); [void][IO.Directory]::CreateDirectory($root)
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) }; $script:Assertions++ }
function Assert-Throws([scriptblock]$Action,[string]$Message) { $failed=$false; try { & $Action | Out-Null } catch { $failed=$true }; Assert-True $failed $Message }
function Save-Dialog($Dialog,[string]$Name) {
    $bitmap=New-Object Drawing.Bitmap($Dialog.Width,$Dialog.Height)
    try { $Dialog.DrawToBitmap($bitmap,(New-Object Drawing.Rectangle(0,0,$bitmap.Width,$bitmap.Height))); $bitmap.Save((Join-Path $root $Name)) } finally { $bitmap.Dispose() }
}
$main=. (Join-Path $repository 'App/Scripts/Start-SfsuUsmt.ps1') -BuildUiOnly
try {
    $main.ShowInTaskbar=$false; $main.StartPosition='Manual'; $main.Location=New-Object Drawing.Point(-30000,-30000); $main.Show(); [Windows.Forms.Application]::DoEvents()
    Assert-True ($prepare.Text -eq 'Back up selected profiles' -and $review.Text -eq 'Restore selected backups') 'The main actions clearly invoke capture and restore rather than preparation-only operations.'
    $plan=[pscustomobject]@{AccountName='SyntheticLocal';DisplayName='Synthetic Employee';LocalOptions=$null}
    $dialog=New-SfsuLocalRestoreDialog $plan
    Assert-True ($dialog.Tag.Password.UseSystemPasswordChar -and $dialog.Tag.Confirm.UseSystemPasswordChar -and $dialog.Tag.Password.MaxLength -eq 256) 'Each account has bounded masked password and confirmation fields.'
    Assert-True (-not $dialog.Tag.PSObject.Properties['Enabled'] -and @($dialog.Controls | Where-Object { $_ -is [Windows.Forms.ComboBox] }).Count -eq 1 -and $dialog.Tag.Administrator.SelectedIndex -eq 0) 'Enablement is not asked; administrator membership defaults to No.'
    $dialog.Add_Shown({
        param($sender,$event)
        $state=$sender.Tag
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match 'nonempty') 'Empty passwords cannot advance.'
        $state.Password.Text='Harbor-Password!19'; $state.Confirm.Text='different'
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match 'identical') 'Mismatched password confirmation cannot advance.'
        $state.Password.Text='Short!9'; $state.Confirm.Text=$state.Password.Text
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match '12 characters' -and $null -eq $state.Options) 'Short passwords stay in the dialog with an actionable error.'
        $state.Password.Text='SYNTHETICLOCAL!19'; $state.Confirm.Text=$state.Password.Text
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match 'account name' -and $null -eq $state.Options) 'An account-name match cannot advance the dialog.'
        $state.Password.Text='Harbor-Password!19'; $state.Confirm.Text=$state.Password.Text
        Save-Dialog $sender 'local-account-normal.png'
        $sender.AcceptButton.PerformClick()
    })
    try {
        Assert-True ($dialog.ShowDialog($main) -eq 'OK') 'A complete per-account choice set can be accepted.'
        Assert-True (-not $dialog.Tag.Options.PSObject.Properties['Enabled'] -and -not $dialog.Tag.Options.Administrator -and $dialog.Tag.Options.Password.IsReadOnly()) 'The standard-user choice and a read-only SecureString are transferred without an enablement choice.'
        Assert-True (-not $dialog.Tag.Password.Text -and -not $dialog.Tag.Confirm.Text) 'Accepted passwords are cleared from both text fields.'
        $plan.LocalOptions=$dialog.Tag.Options; $dialog.Tag.Options=$null
    } finally { $dialog.Dispose() }
    $secret=$plan.LocalOptions.Password; Clear-SfsuRestorePasswords @($plan)
    Assert-True ($null -eq $plan.LocalOptions.Password) 'Completed/cancelled plan cleanup clears the retained secret reference.'
    Assert-Throws { $secret.Copy() } 'The transferred SecureString is disposed during cleanup.'

    $dialog=New-SfsuLocalRestoreDialog $plan
    $dialog.Add_Shown({param($sender,$event) $sender.Tag.Password.Text='Another-Harbor!42'; $sender.Tag.Confirm.Text=$sender.Tag.Password.Text; $sender.Tag.Administrator.SelectedIndex=1; $sender.AcceptButton.PerformClick()})
    try { [void]$dialog.ShowDialog($main); Assert-True $dialog.Tag.Options.Administrator 'Administrator choices are supported separately for each account.' } finally { $dialog.Dispose() }
    $dialog=New-SfsuLocalRestoreDialog $plan
    $dialog.Add_Shown({param($sender,$event) $sender.Tag.Password.Text='Cancel-Synthetic!55'; $sender.Tag.Confirm.Text=$sender.Tag.Password.Text; $sender.CancelButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'Cancel' -and $null -eq $dialog.Tag.Options -and -not $dialog.Tag.Password.Text -and -not $dialog.Tag.Confirm.Text) 'Cancelling an account dialog clears its inputs and produces no account settings.' } finally { $dialog.Dispose() }

    # Two local accounts: the second dialog must identify itself and accept its own password.
    $localPlans=@('First','Second' | ForEach-Object { [pscustomobject]@{AccountName="Local$_";DisplayName='Synthetic Employee';AccountType='Local';LocalOptions=$null} })
    $number=0
    foreach ($localPlan in $localPlans) {
        $number++
        $dialog=New-SfsuLocalRestoreDialog $localPlan $number 2
        $dialog.Add_Shown({param($sender,$event) $sender.Tag.Password.Text='Harbor-Password!19'; $sender.Tag.Confirm.Text=$sender.Tag.Password.Text; $sender.AcceptButton.PerformClick()})
        try {
            Assert-True ($dialog.Text -match "$number of 2" -and @($dialog.Controls | Where-Object { $_.Text -match "Account $number of 2: $($localPlan.AccountName)" }).Count -eq 1) 'Each of several local accounts is numbered and named.'
            Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $dialog.Tag.Options.Password.Length -eq 18) 'Every local account accepts its own valid password.'
        } finally { $dialog.Dispose() }
    }

    # Domain accounts share one administrator checklist, unchecked by default.
    $domainPlans=@(
        [pscustomobject]@{AccountName='';DisplayName='First Employee';AccountType='Domain';LocalOptions=$null;DomainOptions=$null;Manifest=[pscustomobject]@{Identity=[pscustomobject]@{SfsuId='900000001'}}},
        [pscustomobject]@{AccountName='';DisplayName='Second Employee';AccountType='Domain';LocalOptions=$null;DomainOptions=$null;Manifest=[pscustomobject]@{Identity=[pscustomobject]@{SfsuId=''}}})
    $dialog=New-SfsuDomainRestoreDialog $domainPlans
    $dialog.Add_Shown({
        param($sender,$event)
        $list=$sender.Tag.List
        Assert-True ($list.Items.Count -eq 2 -and $list.Items[0] -eq '900000001 (First Employee)' -and $list.Items[1] -eq 'Second Employee' -and $list.CheckedItems.Count -eq 0) 'Each domain account is named and unchecked by default.'
        $list.SetItemChecked(1,$true); Save-Dialog $sender 'domain-administrators-normal.png'; $sender.AcceptButton.PerformClick()
    })
    try { Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and -not $dialog.Tag.List.GetItemChecked(0) -and $dialog.Tag.List.GetItemChecked(1)) 'Administrator choices are kept separately for each domain account.' } finally { $dialog.Dispose() }
    $dialog=New-SfsuDomainRestoreDialog $domainPlans
    $dialog.Add_Shown({param($sender,$event) $sender.CancelButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'Cancel') 'The domain administrator screen can cancel the restore.' } finally { $dialog.Dispose() }
    $domainPlans[0].DomainOptions=[pscustomobject]@{Administrator=$false}; $domainPlans[1].DomainOptions=[pscustomobject]@{Administrator=$true}
    $localSummary=[pscustomobject]@{DisplayName='Synthetic Local';AccountType='Local';LocalOptions=[pscustomobject]@{Administrator=$true};DomainOptions=$null}
    $lines=@(Get-SfsuRestoreSummaryLines (@($domainPlans)+@($localSummary)))
    Assert-True ($lines.Count -eq 3 -and $lines[0] -eq '900000001 (First Employee) - Domain account; Administrator: No' -and $lines[1] -eq 'Second Employee - Domain account; Administrator: Yes' -and $lines[2] -eq 'Synthetic Local - Local account; Administrator: Yes') 'The confirmation lists the administrator choice for every account.'

    $profile=[pscustomobject]@{ProfilePath=(Join-Path $root 'Profile');DisplayName='Synthetic Employee'}
    $script:addedInclude=Join-Path $root 'Additional & Files'; $script:addedExclude=Join-Path $script:addedInclude 'Omitted'
    foreach ($path in @($profile.ProfilePath,$script:addedInclude,$script:addedExclude)) { [void][IO.Directory]::CreateDirectory($path) }
    $reviewPlan=[pscustomobject]@{Profile=$profile;CloudRoots=@([pscustomobject]@{Path='D:\Cloud & Files';Source='synthetic provider'});BrowserRoots=@();RedirectedFolders=@('Personal: D:\Shared\Documents');Issues=@('A folder needs review.');Reviewed=$false;AdditionalCloudRoots=@();AdditionalBrowserRoots=@()}
    # Substitute only the native picker response, then exercise real add/remove,
    # acceptance and policy-validation handlers on actual WinForms controls.
    function Select-SfsuCaptureFolder($Owner,[string]$Description,[string]$InitialPath) {
        Assert-True ($Owner -is [Windows.Forms.Form] -and $InitialPath -eq $profile.ProfilePath) 'The directory picker is owned by the review dialog and starts at the selected profile.'
        $script:PickerSelection
    }
    $dialog=New-SfsuCaptureLocationDialog $reviewPlan
    $dialog.Add_Shown({
        param($sender,$event)
        $state=$sender.Tag
        Assert-True ($sender.Text -eq 'Review included and excluded folders' -and @($sender.Controls | Where-Object { $_ -is [Windows.Forms.CheckBox] -or ($_ -is [Windows.Forms.TextBox] -and -not $_.ReadOnly) }).Count -eq 0) 'General folder review has directory-picking actions and no editable path fields or confirmation checkbox.'
        Assert-True ($state.Excluded.Items -contains 'D:\Cloud & Files' -and $state.Included.Items.Count -eq 0) 'Existing excluded folders appear before any additions.'
        $state.Excluded.SelectedIndex=0
        Assert-True (-not $state.RemoveExcluded.Enabled) 'Existing policy exclusions cannot be removed as custom additions.'
        $script:PickerSelection=$null; $state.AddIncluded.PerformClick()
        Assert-True ($state.Included.Items.Count -eq 0 -and -not $state.Error.Text) 'Cancelling the picker leaves the folder list unchanged.'
        $script:PickerSelection='C:\'; $state.AddIncluded.PerformClick()
        Assert-True ($state.Included.Items.Count -eq 0 -and $state.Error.Text -match 'whole volume') 'Invalid folder selection stays in the dialog without changing the list.'
        $script:PickerSelection=$script:addedInclude; $state.AddIncluded.PerformClick(); $state.AddIncluded.PerformClick()
        Assert-True ($state.Included.Items.Count -eq 1 -and $state.Included.Items -contains $script:addedInclude -and -not $state.Error.Text) 'Picking the same inclusion twice displays one literal folder and clears earlier errors.'
        $state.Included.SelectedItem=$script:addedInclude; $state.RemoveIncluded.PerformClick()
        Assert-True ($state.Included.Items.Count -eq 0) 'A mistaken added inclusion can be removed.'
        $state.AddIncluded.PerformClick()
        $script:PickerSelection=$script:addedExclude; $state.AddExcluded.PerformClick()
        Assert-True ($state.Excluded.Items -contains $script:addedExclude -and -not $reviewPlan.Reviewed -and -not $reviewPlan.PSObject.Properties['AdditionalExclusions']) 'Added exclusions appear immediately while the original review stays unchanged before acceptance.'
        $state.Excluded.SelectedItem=$script:addedExclude; $state.RemoveExcluded.PerformClick()
        Assert-True ($state.Excluded.Items -notcontains $script:addedExclude -and $state.Excluded.Items -contains 'D:\Cloud & Files') 'Removing a custom exclusion preserves existing exclusions.'
        $state.AddExcluded.PerformClick()
        Save-Dialog $sender 'capture-locations-normal.png'
        $sender.AcceptButton.PerformClick()
    })
    try {
        Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $reviewPlan.Reviewed -and $reviewPlan.AdditionalInclusions -contains $script:addedInclude -and $reviewPlan.AdditionalExclusions -contains $script:addedExclude) 'Use these folders accepts general inclusion/exclusion choices without a checkbox.'
    } finally { $dialog.Dispose() }
    $beforeCancel=ConvertTo-Json $reviewPlan -Depth 8
    $dialog=New-SfsuCaptureLocationDialog $reviewPlan
    $dialog.Add_Shown({param($sender,$event) $sender.Tag.Included.SelectedIndex=0; $sender.Tag.RemoveIncluded.PerformClick(); $sender.CancelButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'Cancel' -and (ConvertTo-Json $reviewPlan -Depth 8) -ceq $beforeCancel) 'Cancelling an edited review discards all draft changes.' } finally { $dialog.Dispose() }
    $emptyReview=$reviewPlan.PSObject.Copy(); $emptyReview.AdditionalInclusions=@(); $emptyReview.AdditionalExclusions=@(); $emptyReview.Reviewed=$false
    $dialog=New-SfsuCaptureLocationDialog $emptyReview
    $dialog.Add_Shown({param($sender,$event) $sender.AcceptButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $emptyReview.Reviewed) 'Existing folder rules can be accepted without adding a folder or checking a box.' } finally { $dialog.Dispose() }

    $dialog=New-SfsuCancellationDialog 'Restore backups'
    $dialog.Add_Shown({
        param($sender,$event)
        Assert-True (-not $sender.Tag.Stop.Enabled -and $sender.AcceptButton.Text -eq 'Keep running') 'Cancellation defaults to continuing the operation.'
        $sender.Tag.Input.Text='cancel'; Assert-True (-not $sender.Tag.Stop.Enabled) 'Lowercase cancellation does not satisfy the explicit confirmation.'
        $sender.Tag.Input.Text='CANCEL '; Assert-True (-not $sender.Tag.Stop.Enabled) 'Extra characters do not satisfy cancellation.'
        $sender.Tag.Input.Text='CANCEL'; Assert-True $sender.Tag.Stop.Enabled 'Exact CANCEL enables the stop action.'
        Save-Dialog $sender 'cancel-restore-normal.png'; $sender.Tag.Stop.PerformClick()
    })
    try { Assert-True ($dialog.ShowDialog($main) -eq 'OK') 'Typing CANCEL and choosing Stop confirms cancellation.' } finally { $dialog.Dispose() }
    $originalConfirmation=${function:Confirm-SfsuMigrationCancellation}
    function Confirm-SfsuMigrationCancellation([string]$Action) { $script:FixtureConfirmation }
    try {
        $script:SfsuUi.Worker=[PowerShell]::Create(); $script:SfsuUi.Action='Restore backups'; $script:SfsuUi.Cancelled=$false
        $script:SfsuUi.MigrationControl=[hashtable]::Synchronized(@{CancelRequested=$false}); $script:SfsuUi.Cancel.Enabled=$true
        $script:FixtureConfirmation=$false
        $script:SfsuUi.Cancel.PerformClick()
        Assert-True (-not $script:SfsuUi.Cancelled -and -not $script:SfsuUi.MigrationControl.CancelRequested) 'Declining Cancel leaves migration running.'
        $main.Close()
        Assert-True ($main.Visible -and -not $script:SfsuUi.CloseWhenDone -and -not $script:SfsuUi.MigrationControl.CancelRequested) 'Declining window close does not arm later closure or terminate migration.'
        $script:FixtureConfirmation=$true; Request-SfsuUiCancellation $true
        Assert-True ($script:SfsuUi.CloseWhenDone -and $script:SfsuUi.Cancelled -and $script:SfsuUi.MigrationControl.CancelRequested) 'Confirmed close requests native cancellation and closure only after the worker ends.'
    } finally {
        if ($script:SfsuUi.Worker) { $script:SfsuUi.Worker.Dispose() }; $script:SfsuUi.Worker=$null
        $script:SfsuUi.Cancelled=$false; $script:SfsuUi.CloseWhenDone=$false
        ${function:Confirm-SfsuMigrationCancellation}=$originalConfirmation
    }

    $printerReview=[pscustomobject]@{Error='';Reviewed=$false;Printers=@(
        [pscustomobject]@{Name='Department copier';DriverName='Vendor PCL';PortName='IP_lab';ConnectionType='TCPIP';Address='192.0.2.11';Kind='Hardware';Selected=$true},
        [pscustomobject]@{Name='Old printer';DriverName='Vendor PCL';PortName='USB001';ConnectionType='Unknown';Address='';Kind='Hardware';Selected=$true},
        [pscustomobject]@{Name='PDF';DriverName='Microsoft Print To PDF';PortName='PORTPROMPT:';ConnectionType='Unknown';Address='';Kind='Software';Selected=$false})}
    $dialog=New-SfsuPrinterDialog $printerReview Backup
    $dialog.Add_Shown({
        param($sender,$event)
        Assert-True ($sender.Tag.List.Items.Count -eq 2 -and $sender.Tag.List.CheckedItems.Count -eq 2) 'The printer checklist offers hardware and excludes software queues.'
        $sender.Tag.List.SetItemChecked(1,$false)
        Save-Dialog $sender 'printers-normal.png';$sender.AcceptButton.PerformClick()
    })
    try { Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $dialog.Tag.Selection.Count -eq 1 -and $dialog.Tag.Selection[0] -eq 'Department copier') 'A technician can select individual hardware printers.' } finally { $dialog.Dispose() }
    $dialog=New-SfsuPrinterDialog $printerReview Restore
    $dialog.Add_Shown({param($sender,$event) for ($i=0;$i -lt $sender.Tag.List.Items.Count;$i++) { $sender.Tag.List.SetItemChecked($i,$false) };$sender.AcceptButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $dialog.Tag.Selection.Count -eq 0) 'Clearing the checklist explicitly skips printer restore.' } finally { $dialog.Dispose() }
    $dialog=New-SfsuPrinterDialog $printerReview Backup
    $dialog.Add_Shown({param($sender,$event) $sender.Tag.List.SetItemChecked(0,$false);$sender.CancelButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'Cancel' -and $printerReview.Printers[0].Selected -and -not $printerReview.Reviewed) 'Cancelling printer review does not change saved selections.' } finally { $dialog.Dispose() }

    # Back: each backup dialog keeps its choices and the previous step reopens
    # with them. Scripted actions drive the real dialogs through the real loop.
    foreach ($name in @('Existing folder','Second folder')) { [void][IO.Directory]::CreateDirectory((Join-Path $root $name)) }
    $script:backFolder=Join-Path $root 'Existing folder'; $script:secondFolder=Join-Path $root 'Second folder'
    function New-BackReviews {
        $printers=[pscustomobject]@{Error='';Reviewed=$false;SaveDrivers=$true;Printers=@(
            [pscustomobject]@{Name='Lab copier';DriverName='Vendor PCL';ConnectionType='TCPIP';Address='192.0.2.11';Kind='Hardware';Selected=$true;ManualAddress=''},
            [pscustomobject]@{Name='WSD copier';DriverName='Vendor PCL';ConnectionType='WSD';Address='';Kind='Hardware';Selected=$true;ManualAddress=''})}
        $drives=[pscustomobject]@{Reviewed=$false;Drives=@(
            [pscustomobject]@{Letter='C';Root='C:\';IsSystem=$true;FileSystem='NTFS';Selected=$true;Copy=@([pscustomobject]@{Name='Data';IsDirectory=$true;IsFolder=$true});Skip=@();Note=''})}
        foreach ($number in 1,2) {
            [pscustomobject]@{Profile=[pscustomobject]@{ProfilePath=(Join-Path $root "Profile$number");DisplayName="Synthetic Employee $number";ProfileSid="S-1-5-21-1-2-3-100$number"}
                CloudRoots=@();BrowserRoots=@();RedirectedFolders=@();Issues=@();Reviewed=$false;AdditionalCloudRoots=@();AdditionalBrowserRoots=@();AdditionalInclusions=@();AdditionalExclusions=@();OtherProfiles=@();OutsideProfiles=$drives;PrinterReview=$printers}
        }
    }
    $startTask=${function:Start-SfsuUiTask}; $pickFolder=${function:Select-SfsuCaptureFolder}
    $dialogMakers=@{}
    foreach ($name in @('New-SfsuCaptureLocationDialog','New-SfsuOutsideDriveDialog','New-SfsuPrinterDialog','New-SfsuPrinterAddressDialog')) { $dialogMakers[$name]=(Get-Item "function:$name").ScriptBlock }
    function Select-SfsuCaptureFolder($Owner,[string]$Description,[string]$InitialPath) { $script:PickerSelection }
    function Start-SfsuUiTask([string]$Action,[object[]]$Items=@()) { $script:BackStarted=$Action; $script:BackItems=$Items }
    # An exception inside a dialog event would only reach the WinForms handler,
    # so failures are kept and asserted after the loop ends.
    function Add-BackScript($Window) {
        $Window.Add_Shown({
            param($sender,$event)
            try {
                if ($script:BackScript.Count -eq 0) { throw ('Unexpected dialog: '+$sender.Text) }
                $entry=$script:BackScript.Dequeue()
                if ($sender.Text -notmatch $entry.Title) { throw ('Expected '+$entry.Title+' but saw '+$sender.Text) }
                $names=@($sender.SfsuLayout.Buttons | ForEach-Object Text)
                if ($names -notcontains 'Back') { throw ('No Back button in '+$sender.Text) }
                if ($entry.ContainsKey('Do')) { & $entry.Do $sender.Tag $sender }
                (@($sender.SfsuLayout.Buttons | Where-Object Text -eq $entry.Click)[0]).PerformClick()
            } catch { $script:BackFailure=$_.Exception.Message; $sender.DialogResult='Cancel'; $sender.Close() }
        })
        $Window
    }
    function New-SfsuCaptureLocationDialog($Review) { Add-BackScript (& $dialogMakers['New-SfsuCaptureLocationDialog'] $Review) }
    function New-SfsuOutsideDriveDialog($OutsideReview) { Add-BackScript (& $dialogMakers['New-SfsuOutsideDriveDialog'] $OutsideReview) }
    function New-SfsuPrinterDialog($Review,[string]$Operation) { Add-BackScript (& $dialogMakers['New-SfsuPrinterDialog'] $Review $Operation) }
    function New-SfsuPrinterAddressDialog($Printer) { Add-BackScript (& $dialogMakers['New-SfsuPrinterAddressDialog'] $Printer) }
    function Invoke-BackScript($Reviews,[object[]]$Entries) {
        $script:BackScript=New-Object 'Collections.Generic.Queue[object]'; foreach ($entry in $Entries) { $script:BackScript.Enqueue($entry) }
        $script:BackFailure=''; $script:BackStarted=''; $script:BackItems=@()
        Show-SfsuCaptureLocations $Reviews
        Assert-True (-not $script:BackFailure) ('Scripted backup dialogs: '+$script:BackFailure)
        Assert-True ($script:BackScript.Count -eq 0) 'Every expected backup dialog appeared.'
    }
    function Assert-Step([bool]$Value,[string]$Message) { if (-not $Value) { throw $Message } }
    try {
        $script:SfsuUi.BackupChoices=$null
        $folders='Review included'; $drives='Choose drives'; $printers='Choose printers'; $address='Printer address'
        $reviews=@(New-BackReviews)
        Invoke-BackScript $reviews @(
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) $script:PickerSelection=$script:backFolder; $s.AddIncluded.PerformClick()}},
            @{Title=$folders;Click='Back';Do={param($s,$w) $script:PickerSelection=$script:secondFolder; $s.AddExcluded.PerformClick()}},
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) Assert-Step ($s.Review.Profile.DisplayName -eq 'Synthetic Employee 1' -and $s.Included.Items -contains $script:backFolder) 'The first employee folders were lost.'}},
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) Assert-Step ($s.Excluded.Items -contains $script:secondFolder) 'The second employee folders were lost.'}},
            @{Title=$drives;Click='Use this selection';Do={param($s,$w) $s.List.SetItemChecked(0,$false)}},
            @{Title=$printers;Click='Back';Do={param($s,$w) $s.List.SetItemChecked(0,$false); $s.SaveDrivers.Checked=$false}},
            @{Title=$drives;Click='Use this selection';Do={param($s,$w) Assert-Step (-not $s.List.GetItemChecked(0)) 'The drive choice was lost.'}},
            @{Title=$printers;Click='Use this selection';Do={param($s,$w) Assert-Step (-not $s.List.GetItemChecked(0) -and $s.List.GetItemChecked(1) -and -not $s.SaveDrivers.Checked) 'The printer choices were lost.'}},
            @{Title=$address;Click='Back';Do={param($s,$w) $s.Input.Text='192.0.2.50'}},
            @{Title=$printers;Click='Use this selection'},
            @{Title=$address;Click='Use this address';Do={param($s,$w) Assert-Step ($s.Input.Text -eq '192.0.2.50') 'The typed address was lost.'}}
        )
        Assert-True ($script:BackStarted -eq 'Capture profiles' -and @($script:BackItems).Count -eq 2 -and @($reviews | Where-Object { -not $_.Reviewed }).Count -eq 0 -and $reviews[0].OutsideProfiles.Reviewed -and $reviews[0].PrinterReview.Reviewed) 'Going back and forward ends in one capture with every step reviewed.'
        Assert-True (-not $reviews[0].PrinterReview.Printers[0].Selected -and $reviews[0].PrinterReview.Printers[1].ManualAddress -eq '192.0.2.50' -and -not $reviews[0].OutsideProfiles.Drives[0].Selected) 'Final choices match what the technician last saw.'

        $reviews=@(New-BackReviews)
        Invoke-BackScript $reviews @(
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) $script:PickerSelection=$script:backFolder; $s.AddIncluded.PerformClick()}},
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) $script:PickerSelection=$script:secondFolder; $s.AddIncluded.PerformClick()}},
            @{Title=$drives;Click='Use this selection';Do={param($s,$w) $s.List.SetItemChecked(0,$false)}},
            @{Title=$printers;Click='Back';Do={param($s,$w) $s.List.SetItemChecked(1,$false)}},
            @{Title=$drives;Click='Back'},@{Title=$folders;Click='Back'},@{Title=$folders;Click='Back'}
        )
        Assert-True (-not $script:BackStarted -and $script:SfsuUi.Status.Text -match 'profile list') 'Back on the first dialog returns to the profile list without starting a capture.'
        [IO.Directory]::Delete($script:secondFolder)
        $reviews=@(New-BackReviews)
        Invoke-BackScript $reviews @(
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) Assert-Step ($s.Included.Items -contains $script:backFolder -and $s.Error.Text -match 'No longer available') 'Remembered folders or the removed-folder notice are missing.'}},
            @{Title=$folders;Click='Use these folders';Do={param($s,$w) Assert-Step ($s.Included.Items.Count -eq 0 -and -not $s.Error.Text) 'An unavailable folder came back.'}},
            @{Title=$drives;Click='Use this selection';Do={param($s,$w) Assert-Step (-not $s.List.GetItemChecked(0)) 'The remembered drive choice was lost.'}},
            @{Title=$printers;Click='Cancel backup';Do={param($s,$w) Assert-Step ($s.List.GetItemChecked(0) -and -not $s.List.GetItemChecked(1)) 'The remembered printer choice was lost.'}}
        )
        Assert-True (-not $script:BackStarted -and $null -eq $script:SfsuUi.BackupChoices -and $script:SfsuUi.Status.Text -match 'cancelled') 'Cancel still ends the backup and forgets the remembered choices.'
    } finally {
        foreach ($name in $dialogMakers.Keys) { Set-Item "function:$name" $dialogMakers[$name] }
        ${function:Start-SfsuUiTask}=$startTask; ${function:Select-SfsuCaptureFolder}=$pickFolder
        $script:SfsuUi.BackupChoices=$null
    }

    # End-of-restore printer summary: read-only, attention items first.
    $handoffPrinters=@(
        [pscustomobject]@{Name='Department copier';Status='Configured';Details='Synthetic success detail'},
        [pscustomobject]@{Name='Lab printer';Status='Reused';Details=''},
        [pscustomobject]@{Name='Missing driver';Status='ManualSetup';Details='No network address was captured.'},
        [pscustomobject]@{Name='Broken printer';Status='Failed';Details=('x'*300)},
        [pscustomobject]@{Name='Skipped printer';Status='Excluded';Details='Not selected'})
    $dialog=New-SfsuPrinterHandoffDialog $handoffPrinters
    $dialog.Add_Shown({param($sender,$event) Save-Dialog $sender 'printer-handoff-normal.png';$sender.AcceptButton.PerformClick()})
    try {
        $summary=$dialog.Tag.List; $summaryLines=@($summary.Lines)
        Assert-True ($dialog.Text -eq 'Printer migration summary' -and $summary.ReadOnly -and $summary.Multiline -and @($dialog.Controls | Where-Object { $_ -is [Windows.Forms.CheckedListBox] -or $_ -is [Windows.Forms.CheckBox] }).Count -eq 0) 'The printer summary is read-only and asks for no print confirmation.'
        Assert-True ($dialog.Tag.Ready -eq 2 -and $dialog.Tag.Attention -eq 2 -and $dialog.SfsuLayout.Rows[0].Control.Text -match '^2 printer\(s\) set up; 2 need attention\.') 'The summary counts ready printers separately from those needing attention.'
        Assert-True ($summaryLines.Count -eq 4 -and $summaryLines[0] -eq 'Needs manual setup: Missing driver - No network address was captured.' -and $summaryLines[1] -like 'Failed: Broken printer - *') 'Printers needing attention come first, with their reasons.'
        Assert-True ($summaryLines[2] -eq 'Set up: Department copier' -and $summaryLines[3] -eq 'Already set up: Lab printer') 'Configured and reused printers are listed without extra detail.'
        Assert-True ($summaryLines[1] -eq ('Failed: Broken printer - '+('x'*217)+'...')) 'A long reason is shortened in the summary.'
        Assert-True ($summary.Text -notmatch 'Skipped printer') 'Printers excluded from migration are left to the report.'
        Assert-True ($dialog.AcceptButton.Text -eq 'OK' -and $dialog.CancelButton -eq $dialog.AcceptButton) 'OK is the only action and Escape also closes the summary.'
        Assert-True ($dialog.ShowDialog($main) -eq 'OK') 'The summary closes with OK.'
    } finally { $dialog.Dispose() }
    # Render forms in the shared dark theme with 200% text. Layout uses the
    # existing scrollable/accessibility framework and does not save preferences.
    $script:SfsuUi.ThemeId='Dark'; $script:SfsuUi.TextScale=200; Update-SfsuAppearance
    foreach ($kind in @('local','domain','locations','cancel','printers','handoff')) {
        $dialog=if ($kind -eq 'local') { New-SfsuLocalRestoreDialog $plan } elseif ($kind -eq 'domain') { New-SfsuDomainRestoreDialog $domainPlans } elseif ($kind -eq 'cancel') { New-SfsuCancellationDialog 'Restore backups' } elseif ($kind -eq 'printers') { New-SfsuPrinterDialog $printerReview Restore } elseif ($kind -eq 'handoff') { New-SfsuPrinterHandoffDialog $handoffPrinters } else { New-SfsuCaptureLocationDialog $reviewPlan }
        $dialog.Add_Shown({param($sender,$event) Update-SfsuDialogLayout $sender -Force; Save-Dialog $sender ($sender.Text.Replace(' ','-')+'-large.png'); $sender.DialogResult='Cancel'; $sender.Close()})
        try { [void]$dialog.ShowDialog($main); Assert-True ($dialog.AutoScroll -and $dialog.SfsuLayout.Rows.Count -gt 0 -and $dialog.AccessibleName -eq $dialog.Text) 'Large-text migration dialogs keep measured scrollable layout and an accessible name.' } finally { $dialog.Dispose() }
    }
} finally { $main.Dispose() }
Write-Output ("PASS: $script:Assertions migration-UI assertions on PowerShell "+$PSVersionTable.PSVersion)
Write-Output ('Validation artifacts: '+$root)
