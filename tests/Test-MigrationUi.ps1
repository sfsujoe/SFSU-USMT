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
    Assert-True ($dialog.Tag.Enabled.SelectedIndex -eq -1 -and $dialog.Tag.Administrator.SelectedIndex -eq 0) 'Enablement requires an explicit choice; administrator membership defaults to No.'
    $dialog.Add_Shown({
        param($sender,$event)
        $state=$sender.Tag
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match 'nonempty') 'Empty passwords cannot advance.'
        $state.Password.Text='Harbor-Password!19'; $state.Confirm.Text='different'
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match 'identical') 'Mismatched password confirmation cannot advance.'
        $state.Confirm.Text=$state.Password.Text
        $sender.AcceptButton.PerformClick(); Assert-True ($state.Error.Text -match 'Choose whether') 'A password alone cannot silently choose account enablement.'
        $state.Enabled.SelectedIndex=0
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
        Assert-True (-not $dialog.Tag.Options.Enabled -and -not $dialog.Tag.Options.Administrator -and $dialog.Tag.Options.Password.IsReadOnly()) 'Disabled/standard choices and a read-only SecureString are transferred independently.'
        Assert-True (-not $dialog.Tag.Password.Text -and -not $dialog.Tag.Confirm.Text) 'Accepted passwords are cleared from both text fields.'
        $plan.LocalOptions=$dialog.Tag.Options; $dialog.Tag.Options=$null
    } finally { $dialog.Dispose() }
    $secret=$plan.LocalOptions.Password; Clear-SfsuRestorePasswords @($plan)
    Assert-True ($null -eq $plan.LocalOptions.Password) 'Completed/cancelled plan cleanup clears the retained secret reference.'
    Assert-Throws { $secret.Copy() } 'The transferred SecureString is disposed during cleanup.'

    $dialog=New-SfsuLocalRestoreDialog $plan
    $dialog.Add_Shown({param($sender,$event) $sender.Tag.Password.Text='Another-Harbor!42'; $sender.Tag.Confirm.Text=$sender.Tag.Password.Text; $sender.Tag.Enabled.SelectedIndex=1; $sender.Tag.Administrator.SelectedIndex=1; $sender.AcceptButton.PerformClick()})
    try { [void]$dialog.ShowDialog($main); Assert-True ($dialog.Tag.Options.Enabled -and $dialog.Tag.Options.Administrator) 'Enabled/administrator choices are supported separately for each account.' } finally { $dialog.Dispose() }
    $dialog=New-SfsuLocalRestoreDialog $plan
    $dialog.Add_Shown({param($sender,$event) $sender.Tag.Password.Text='Cancel-Synthetic!55'; $sender.Tag.Confirm.Text=$sender.Tag.Password.Text; $sender.CancelButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'Cancel' -and $null -eq $dialog.Tag.Options -and -not $dialog.Tag.Password.Text -and -not $dialog.Tag.Confirm.Text) 'Cancelling an account dialog clears its inputs and produces no account settings.' } finally { $dialog.Dispose() }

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
        [pscustomobject]@{Name='Department copier';DriverName='Vendor PCL';PortName='IP_lab';Address='192.0.2.11';Kind='Hardware';Selected=$true},
        [pscustomobject]@{Name='Old printer';DriverName='Vendor PCL';PortName='USB001';Address='';Kind='Hardware';Selected=$true},
        [pscustomobject]@{Name='PDF';DriverName='Microsoft Print To PDF';PortName='PORTPROMPT:';Address='';Kind='Software';Selected=$false})}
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

    $handoffPrinters=@([pscustomobject]@{Name='Department copier';Status='Configured'},[pscustomobject]@{Name='Lab printer';Status='Reused'},[pscustomobject]@{Name='Missing driver';Status='ManualSetup'})
    $dialog=New-SfsuPrinterHandoffDialog $handoffPrinters
    $dialog.Add_Shown({
        param($sender,$event)
        Assert-True ($sender.Tag.List.Items.Count -eq 2 -and $sender.Tag.List.CheckedItems.Count -eq 0 -and -not $sender.AcceptButton.Enabled) 'Only configured/reused queues appear; physical-output confirmation starts unchecked.'
        $sender.Tag.List.SetItemChecked(0,$true)
        Assert-True (-not $sender.AcceptButton.Enabled -and -not $sender.Tag.Confirmed) 'One printed page cannot confirm a different printer.'
        $sender.Tag.List.SetItemChecked(1,$true)
        Assert-True $sender.AcceptButton.Enabled 'Confirmation becomes available after all listed pages are explicitly checked.'
        $sender.Tag.List.SetItemChecked(0,$false)
        Assert-True (-not $sender.AcceptButton.Enabled) 'Unchecking a page removes the ability to confirm all printers.'
        $sender.Tag.List.SetItemChecked(0,$true)
        Save-Dialog $sender 'printer-handoff-normal.png';$sender.AcceptButton.PerformClick()
    })
    try { Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $dialog.Tag.Confirmed) 'Technician acknowledgement confirms physical output without submitting a print job.' } finally { $dialog.Dispose() }
    $dialog=New-SfsuPrinterHandoffDialog $handoffPrinters
    $dialog.Add_Shown({param($sender,$event) $sender.CancelButton.PerformClick()})
    try { Assert-True ($dialog.ShowDialog($main) -eq 'Cancel' -and -not $dialog.Tag.Confirmed) 'Deferral/closing cannot manufacture physical-printing evidence.' } finally { $dialog.Dispose() }

    # Render forms in the shared dark theme with 200% text. Layout uses the
    # existing scrollable/accessibility framework and does not save preferences.
    $script:SfsuUi.ThemeId='Dark'; $script:SfsuUi.TextScale=200; Update-SfsuAppearance
    foreach ($kind in @('local','locations','cancel','printers','handoff')) {
        $dialog=if ($kind -eq 'local') { New-SfsuLocalRestoreDialog $plan } elseif ($kind -eq 'cancel') { New-SfsuCancellationDialog 'Restore backups' } elseif ($kind -eq 'printers') { New-SfsuPrinterDialog $printerReview Restore } elseif ($kind -eq 'handoff') { New-SfsuPrinterHandoffDialog $handoffPrinters } else { New-SfsuCaptureLocationDialog $reviewPlan }
        $dialog.Add_Shown({param($sender,$event) Update-SfsuDialogLayout $sender -Force; Save-Dialog $sender ($sender.Text.Replace(' ','-')+'-large.png'); $sender.DialogResult='Cancel'; $sender.Close()})
        try { [void]$dialog.ShowDialog($main); Assert-True ($dialog.AutoScroll -and $dialog.SfsuLayout.Rows.Count -gt 0 -and $dialog.AccessibleName -eq $dialog.Text) 'Large-text migration dialogs keep measured scrollable layout and an accessible name.' } finally { $dialog.Dispose() }
    }
} finally { $main.Dispose() }
Write-Output ("PASS: $script:Assertions migration-UI assertions on PowerShell "+$PSVersionTable.PSVersion)
Write-Output ('Validation artifacts: '+$root)
