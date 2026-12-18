# Loaded into the main UI scope. Passwords remain in SecureString objects only
# for the active restore request and never enter saved plans or process arguments.
Import-Module (Join-Path $PSScriptRoot 'Sfsu.Policy.psm1')
function Initialize-SfsuAccountChoice($Choice) {
    # The shared palette uses owner drawing for custom-theme combo boxes.
    $Choice.DrawMode='OwnerDrawFixed'; $Choice.ItemHeight=$Choice.Font.Height+6
    $Choice.Add_FontChanged({param($sender,$event) $sender.ItemHeight=$sender.Font.Height+6})
    $Choice.Add_DrawItem({
        param($sender,$event)
        if ($event.Index -lt 0) { return }
        $palette=$script:SfsuUi.Palette; $background=$palette.Background; $foreground=$palette.Foreground
        if ($event.State -band [Windows.Forms.DrawItemState]::Selected) { $background=$palette.Accent; $foreground=$palette.AccentText }
        $brush=New-Object Drawing.SolidBrush($background)
        try { $event.Graphics.FillRectangle($brush,$event.Bounds) } finally { $brush.Dispose() }
        [Windows.Forms.TextRenderer]::DrawText($event.Graphics,[string]$sender.Items[$event.Index],$sender.Font,$event.Bounds,$foreground,([Windows.Forms.TextFormatFlags]::Left -bor [Windows.Forms.TextFormatFlags]::VerticalCenter))
        if ($event.State -band [Windows.Forms.DrawItemState]::Focus) { [Windows.Forms.ControlPaint]::DrawFocusRectangle($event.Graphics,$event.Bounds,$foreground,$background) }
    })
}

function New-SfsuCancellationDialog([string]$Action) {
    $dialog=New-Object Windows.Forms.Form
    $dialog.Text='Confirm cancellation'; $dialog.ClientSize=New-Object Drawing.Size(580,280)
    $dialog.StartPosition='CenterParent'; $dialog.Font=$script:SfsuUi.Form.Font
    $description=New-Object Windows.Forms.Label
    $description.Text='Cancelling stops the migration. Partial backup data will be preserved.'
    if ($Action -eq 'Restore backups') { $description.Text='Cancelling stops the restore. Changes already applied and newly created accounts/profiles remain; the profile may be partially restored.' }
    $dialog.Controls.Add($description)
    $label=New-Object Windows.Forms.Label; $label.Text='Type CANCEL to stop, or choose Keep running:'; $dialog.Controls.Add($label)
    $input=New-Object Windows.Forms.TextBox; $input.AccessibleName='Type CANCEL to confirm cancellation'; $dialog.Controls.Add($input)
    $keep=New-SfsuButton $dialog 'Keep running' 0 150; $keep.DialogResult='Cancel'
    $stop=New-SfsuButton $dialog 'Stop migration' 0 170; $stop.Enabled=$false
    $dialog.CancelButton=$keep; $dialog.AcceptButton=$keep
    $dialog.Tag=[pscustomobject]@{Input=$input;Stop=$stop}
    $input.Add_TextChanged({param($sender,$event) $sender.FindForm().Tag.Stop.Enabled=($sender.Text -ceq 'CANCEL')})
    $stop.Add_Click({param($sender,$event) $window=$sender.FindForm(); if ($window.Tag.Input.Text -ceq 'CANCEL') { $window.DialogResult='OK'; $window.Close() }})
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=3},@{Control=$label;Kind='Label';Lines=1},@{Control=$input;Kind='Input'}) @($keep,$stop)
    Register-SfsuThemedDialog $dialog
    $dialog
}

function Confirm-SfsuMigrationCancellation([string]$Action) {
    $dialog=New-SfsuCancellationDialog $Action
    $owner=$script:SfsuUi.Form
    if ($script:SfsuUi.ProgressWindow -and -not $script:SfsuUi.ProgressWindow.IsDisposed -and $script:SfsuUi.ProgressWindow.Visible) { $owner=$script:SfsuUi.ProgressWindow }
    try { $dialog.ShowDialog($owner) -eq 'OK' } finally { $dialog.Dispose() }
}

function New-SfsuLocalRestoreDialog($Plan) {
    $dialog=New-Object Windows.Forms.Form
    $dialog.Text='Recreate local account'; $dialog.ClientSize=New-Object Drawing.Size(600,560)
    $dialog.StartPosition='CenterParent'; $dialog.Font=$script:SfsuUi.Form.Font
    $heading=New-Object Windows.Forms.Label; $heading.Text='Account: '+$Plan.AccountName+'  |  '+$Plan.DisplayName; $dialog.Controls.Add($heading)
    $explanation=New-Object Windows.Forms.Label; $explanation.Text='Choose a new password and the final account settings. The account is created disabled and stays disabled if restore fails.'; $dialog.Controls.Add($explanation)
    $requirements=New-Object Windows.Forms.Label; $requirements.Text=[Sfsu.Engine.LocalPasswords]::Requirements+' Password history cannot be checked here; Windows may enforce additional rules.'; $dialog.Controls.Add($requirements)
    $passwordLabel=New-Object Windows.Forms.Label; $passwordLabel.Text='&Password'; $dialog.Controls.Add($passwordLabel)
    $password=New-Object Windows.Forms.TextBox; $password.UseSystemPasswordChar=$true; $password.MaxLength=256; $password.AccessibleName='New local account password'; $dialog.Controls.Add($password)
    $confirmLabel=New-Object Windows.Forms.Label; $confirmLabel.Text='&Confirm password'; $dialog.Controls.Add($confirmLabel)
    $confirm=New-Object Windows.Forms.TextBox; $confirm.UseSystemPasswordChar=$true; $confirm.MaxLength=256; $confirm.AccessibleName='Confirm new local account password'; $dialog.Controls.Add($confirm)
    $enabledLabel=New-Object Windows.Forms.Label; $enabledLabel.Text='&Enable this account after restore?'; $dialog.Controls.Add($enabledLabel)
    $enabled=New-Object Windows.Forms.ComboBox; $enabled.DropDownStyle='DropDownList'; [void]$enabled.Items.AddRange(@('No - leave disabled','Yes - enable')); $enabled.SelectedIndex=-1; $enabled.AccessibleName='Enable the recreated account after successful restore'; $dialog.Controls.Add($enabled)
    $adminLabel=New-Object Windows.Forms.Label; $adminLabel.Text='Add to local &Administrators?'; $dialog.Controls.Add($adminLabel)
    $admin=New-Object Windows.Forms.ComboBox; $admin.DropDownStyle='DropDownList'; [void]$admin.Items.AddRange(@('No - standard user','Yes - administrator')); $admin.SelectedIndex=0; $admin.AccessibleName='Add the recreated account to local Administrators'; $dialog.Controls.Add($admin)
    Initialize-SfsuAccountChoice $enabled; Initialize-SfsuAccountChoice $admin
    $errorLabel=New-Object Windows.Forms.Label; Initialize-SfsuAccessibleStatus $errorLabel 'Alert'; $dialog.Controls.Add($errorLabel)
    $ok=New-SfsuButton $dialog 'Use these settings' 0 180; $ok.Name='PrimaryAction'
    $cancel=New-SfsuButton $dialog 'Cancel restore' 0 150; $cancel.DialogResult='Cancel'
    $dialog.AcceptButton=$ok; $dialog.CancelButton=$cancel
    $dialog.Tag=[pscustomobject]@{Password=$password;Confirm=$confirm;Enabled=$enabled;Administrator=$admin;Error=$errorLabel;Options=$null;AccountName=$Plan.AccountName;DisplayName=$Plan.DisplayName}
    $ok.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm(); $state=$window.Tag
        if (-not $state.Password.Text -or $state.Password.Text -cne $state.Confirm.Text) { $state.Error.Text='Enter a nonempty password and an identical confirmation.'; Update-SfsuDialogLayout $window; return }
        if ($state.Enabled.SelectedIndex -lt 0 -or $state.Administrator.SelectedIndex -lt 0) { $state.Error.Text='Choose whether the account will be enabled and whether it will be an administrator.'; Update-SfsuDialogLayout $window; return }
        $secure=[Net.NetworkCredential]::new('', $state.Password.Text).SecurePassword; $secure.MakeReadOnly()
        try { $problem=[Sfsu.Engine.LocalPasswords]::Validate($secure,$state.AccountName,$state.DisplayName) } catch { $secure.Dispose(); throw }
        if ($problem) { $secure.Dispose(); $state.Error.Text=$problem; Update-SfsuDialogLayout $window; return }
        $state.Options=[pscustomobject]@{Password=$secure;Enabled=($state.Enabled.SelectedIndex -eq 1);Administrator=($state.Administrator.SelectedIndex -eq 1)}
        $state.Password.Clear(); $state.Confirm.Clear(); $window.DialogResult='OK'; $window.Close()
    })
    $dialog.Add_FormClosed({param($sender,$event) $sender.Tag.Password.Clear(); $sender.Tag.Confirm.Clear(); if ($sender.DialogResult -ne 'OK' -and $null -ne $sender.Tag.Options) { $sender.Tag.Options.Password.Dispose(); $sender.Tag.Options=$null }})
    $dialog.Add_Disposed({param($sender,$event) if ($null -ne $sender.Tag.Options) { $sender.Tag.Options.Password.Dispose(); $sender.Tag.Options=$null }})
    Initialize-SfsuDialogLayout $dialog @(
        @{Control=$heading;Kind='Label';Lines=2},@{Control=$explanation;Kind='Label';Lines=2},@{Control=$requirements;Kind='Label';Lines=9},
        @{Control=$passwordLabel;Kind='Label';Lines=1},@{Control=$password;Kind='Input'},@{Control=$confirmLabel;Kind='Label';Lines=1},@{Control=$confirm;Kind='Input'},
        @{Control=$enabledLabel;Kind='Label';Lines=1},@{Control=$enabled;Kind='Input'},@{Control=$adminLabel;Kind='Label';Lines=1},@{Control=$admin;Kind='Input'},@{Control=$errorLabel;Kind='Label';Lines=2;HideWhenEmpty=$true}
    ) @($cancel,$ok)
    $dialog.Add_Shown({param($sender,$event) [void]$sender.Tag.Password.Focus()})
    Register-SfsuThemedDialog $dialog
    $dialog
}

function Select-SfsuCaptureFolder($Owner,[string]$Description,[string]$InitialPath) {
    $picker=New-Object Windows.Forms.FolderBrowserDialog
    $picker.Description=$Description; $picker.ShowNewFolderButton=$false; $picker.SelectedPath=$InitialPath
    try { if ($picker.ShowDialog($Owner) -eq 'OK') { $picker.SelectedPath } }
    finally { $picker.Dispose() }
}

function Update-SfsuCaptureFolderLists($Dialog) {
    $state=$Dialog.Tag
    $folders=Get-SfsuCaptureFolderPolicy $state.Draft $state.PackageRoot $state.OtherProfiles
    $state.Included.Items.Clear(); $state.Excluded.Items.Clear()
    foreach ($path in $folders.AdditionalInclusions) { [void]$state.Included.Items.Add($path) }
    foreach ($path in $folders.DisplayExcludedFolders) { [void]$state.Excluded.Items.Add($path) }
    $state.Error.Text=''
}

function New-SfsuCaptureLocationDialog($Review) {
    $dialog=New-Object Windows.Forms.Form; $dialog.Text='Review included and excluded folders'; $dialog.ClientSize=New-Object Drawing.Size(760,700)
    $dialog.StartPosition='CenterParent'; $dialog.Font=$script:SfsuUi.Form.Font
    $heading=New-Object Windows.Forms.Label; $heading.Text=$Review.Profile.DisplayName+'  |  '+$Review.Profile.ProfilePath; $dialog.Controls.Add($heading)
    $description=New-Object Windows.Forms.Label; $description.Text='Add folders to include or exclude from this backup, including their subfolders. Exclusions take priority. EXE, MSI, OST and TMP files remain excluded.'; $dialog.Controls.Add($description)
    $excludedLabel=New-Object Windows.Forms.Label; $excludedLabel.Text='Excluded folders (* matches subfolders):'; $dialog.Controls.Add($excludedLabel)
    $excluded=New-Object Windows.Forms.ListBox; $excluded.HorizontalScrollbar=$true; $excluded.IntegralHeight=$false; $excluded.AccessibleName='Excluded folders'; $dialog.Controls.Add($excluded)
    $addExcluded=New-SfsuButton $dialog 'Add excluded folder...' 0 200
    $removeExcluded=New-SfsuButton $dialog 'Remove added exclusion' 0 220; $removeExcluded.Enabled=$false
    $includedLabel=New-Object Windows.Forms.Label; $includedLabel.Text='Additional included folders:'; $dialog.Controls.Add($includedLabel)
    $included=New-Object Windows.Forms.ListBox; $included.HorizontalScrollbar=$true; $included.IntegralHeight=$false; $included.AccessibleName='Additional included folders'; $dialog.Controls.Add($included)
    $addIncluded=New-SfsuButton $dialog 'Add included folder...' 0 200
    $removeIncluded=New-SfsuButton $dialog 'Remove added inclusion' 0 220; $removeIncluded.Enabled=$false
    $errorLabel=New-Object Windows.Forms.Label; Initialize-SfsuAccessibleStatus $errorLabel 'Alert'; $dialog.Controls.Add($errorLabel)
    $ok=New-SfsuButton $dialog 'Use these folders' 0 180; $ok.Name='PrimaryAction'
    $cancel=New-SfsuButton $dialog 'Cancel backup' 0 150; $cancel.DialogResult='Cancel'; $dialog.AcceptButton=$ok; $dialog.CancelButton=$cancel
    $draft=$Review.PSObject.Copy()
    foreach ($name in @('AdditionalInclusions','AdditionalExclusions')) {
        $paths=@(); if ($Review.PSObject.Properties[$name]) { $paths=@($Review.$name) }
        $draft | Add-Member NoteProperty $name $paths -Force
    }
    $others=@(); if ($Review.PSObject.Properties['OtherProfiles']) { $others=@($Review.OtherProfiles) }
    $dialog.Tag=[pscustomobject]@{Review=$Review;Draft=$draft;Included=$included;Excluded=$excluded;AddIncluded=$addIncluded;AddExcluded=$addExcluded;RemoveIncluded=$removeIncluded;RemoveExcluded=$removeExcluded;Error=$errorLabel;PackageRoot=$script:SfsuUi.Root;OtherProfiles=$others}
    $included.Add_SelectedIndexChanged({param($sender,$event) $sender.FindForm().Tag.RemoveIncluded.Enabled=$sender.SelectedIndex -ge 0})
    $excluded.Add_SelectedIndexChanged({param($sender,$event) $sender.FindForm().Tag.RemoveExcluded.Enabled=@($sender.FindForm().Tag.Draft.AdditionalExclusions) -contains [string]$sender.SelectedItem})
    foreach ($button in @($addIncluded,$addExcluded)) {
        $button.Add_Click({
            param($sender,$event)
            $window=$sender.FindForm(); $state=$window.Tag; $isInclude=$sender -eq $state.AddIncluded
            try {
                $selected=Select-SfsuCaptureFolder $window $sender.Text $state.Review.Profile.ProfilePath
                if (-not $selected) { return }
                $path=Resolve-SfsuAdditionalFolder $selected $state.Review.Profile -Include:$isInclude -MustExist
                $property=if ($isInclude) { 'AdditionalInclusions' } else { 'AdditionalExclusions' }
                $state.Draft.$property=@(@($state.Draft.$property)+@($path) | Sort-Object -Unique)
                Update-SfsuCaptureFolderLists $window
            } catch { $state.Error.Text=$_.Exception.Message; Update-SfsuDialogLayout $window }
        })
    }
    foreach ($button in @($removeIncluded,$removeExcluded)) {
        $button.Add_Click({
            param($sender,$event)
            $window=$sender.FindForm(); $state=$window.Tag; $isInclude=$sender -eq $state.RemoveIncluded
            $list=if ($isInclude) { $state.Included } else { $state.Excluded }
            $property=if ($isInclude) { 'AdditionalInclusions' } else { 'AdditionalExclusions' }
            $selected=[string]$list.SelectedItem
            $state.Draft.$property=@($state.Draft.$property | Where-Object { $_ -ine $selected })
            Update-SfsuCaptureFolderLists $window
        })
    }
    $ok.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm(); $state=$window.Tag
        try { Set-SfsuCaptureLocations -Review $state.Review -IncludedFolders @($state.Draft.AdditionalInclusions) -ExcludedFolders @($state.Draft.AdditionalExclusions) | Out-Null; $window.DialogResult='OK'; $window.Close() }
        catch { $state.Error.Text=$_.Exception.Message; Update-SfsuDialogLayout $window }
    })
    Update-SfsuCaptureFolderLists $dialog
    Initialize-SfsuDialogLayout $dialog @(
        @{Control=$heading;Kind='Label';Lines=2},@{Control=$description;Kind='Label';Lines=2},@{Control=$excludedLabel;Kind='Label';Lines=1},@{Control=$excluded;Kind='TextArea';Lines=6},
        @{Control=$addExcluded;Kind='Input'},@{Control=$removeExcluded;Kind='Input'},@{Control=$includedLabel;Kind='Label';Lines=1},@{Control=$included;Kind='TextArea';Lines=3},
        @{Control=$addIncluded;Kind='Input'},@{Control=$removeIncluded;Kind='Input'},@{Control=$errorLabel;Kind='Label';Lines=2;HideWhenEmpty=$true}
    ) @($cancel,$ok)
    Register-SfsuThemedDialog $dialog
    $dialog
}

function Clear-SfsuRestorePasswords([object[]]$Plans) {
    foreach ($plan in $Plans) {
        if ($plan.PSObject.Properties['LocalOptions'] -and $null -ne $plan.LocalOptions -and $null -ne $plan.LocalOptions.Password) { $plan.LocalOptions.Password.Dispose(); $plan.LocalOptions.Password=$null }
    }
}

function New-SfsuSignOutDialog([string]$Message) {
    $dialog=New-Object Windows.Forms.Form; $dialog.Text='Sign out required'; $dialog.ClientSize=New-Object Drawing.Size(600,280)
    $dialog.StartPosition='CenterParent'; $dialog.Font=$script:SfsuUi.Form.Font; $dialog.ControlBox=$false
    $description=New-Object Windows.Forms.Label; $description.Text=$Message; $dialog.Controls.Add($description)
    $ok=New-SfsuButton $dialog 'OK' 0 120; $ok.Name='PrimaryAction'; $ok.DialogResult='OK'
    $dialog.AcceptButton=$ok; $dialog.CancelButton=$ok
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=5}) @($ok)
    Register-SfsuThemedDialog $dialog; $dialog
}

function Show-SfsuSignOutRequired([string]$Message) {
    $owner=$script:SfsuUi.Form
    if ($script:SfsuUi.ProgressWindow -and -not $script:SfsuUi.ProgressWindow.IsDisposed -and $script:SfsuUi.ProgressWindow.Visible) { $owner=$script:SfsuUi.ProgressWindow }
    $dialog=New-SfsuSignOutDialog $Message
    try { [void]$dialog.ShowDialog($owner) } finally { $dialog.Dispose() }
}

function New-SfsuPrinterDialog($Review,[string]$Operation) {
    $dialog=New-Object Windows.Forms.Form;$dialog.Text='Choose printers to '+$Operation.ToLowerInvariant();$dialog.ClientSize=New-Object Drawing.Size(900,580)
    $dialog.StartPosition='CenterParent';$dialog.Font=$script:SfsuUi.Form.Font
    $description=New-Object Windows.Forms.Label
    $description.Text='Choose hardware printers for this computer. Software printers are excluded. Clear every selection to skip printers.'
    if ($Operation -eq 'Restore') { $description.Text+=' After setup, print a Windows test page and confirm the page came out before handoff.' }
    $dialog.Controls.Add($description)
    $list=New-Object Windows.Forms.CheckedListBox;$list.CheckOnClick=$true;$list.HorizontalScrollbar=$true;$list.IntegralHeight=$false;$list.AccessibleName='Hardware printers to migrate';$dialog.Controls.Add($list)
    $choices=@($Review.Printers | Where-Object { $_.Kind -notin @('Software','Connection') })
    foreach ($printer in $choices) {
        $label=$printer.Name+' | '+$printer.DriverName+' | '+$printer.PortName
        if ($printer.Address) { $label+=' | '+$printer.Address }
        if ($printer.Kind -eq 'Review') { $label+=' | Check device type' }
        [void]$list.Items.Add($label,[bool]$printer.Selected)
    }
    $excluded=New-Object Windows.Forms.Label
    $names=@($Review.Printers | Where-Object { $_.Kind -in @('Software','Connection') } | ForEach-Object Name)
    $excluded.Text='Excluded: '+($names -join ', ');if (-not $names.Count) { $excluded.Text='' };$dialog.Controls.Add($excluded)
    $errorLabel=New-Object Windows.Forms.Label;$errorLabel.Text=$Review.Error;Initialize-SfsuAccessibleStatus $errorLabel 'Alert';$dialog.Controls.Add($errorLabel)
    $ok=New-SfsuButton $dialog 'Use this selection' 0 180;$ok.Name='PrimaryAction'
    $cancel=New-SfsuButton $dialog ('Cancel '+$Operation.ToLowerInvariant()) 0 160;$cancel.DialogResult='Cancel'
    $dialog.AcceptButton=$ok;$dialog.CancelButton=$cancel
    $dialog.Tag=[pscustomobject]@{List=$list;Choices=$choices;Selection=@();Review=$Review}
    $ok.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm();$state=$window.Tag;$selected=@()
        for ($i=0;$i -lt $state.Choices.Count;$i++) { if ($state.List.GetItemChecked($i)) { $selected+=$state.Choices[$i].Name } }
        $state.Selection=$selected;$window.DialogResult='OK';$window.Close()
    })
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=3},@{Control=$list;Kind='TextArea';Lines=12},@{Control=$excluded;Kind='Label';Lines=3;HideWhenEmpty=$true},@{Control=$errorLabel;Kind='Label';Lines=3;HideWhenEmpty=$true}) @($cancel,$ok)
    Register-SfsuThemedDialog $dialog;$dialog
}

function Show-SfsuCaptureLocations([object[]]$Reviews) {
    foreach ($review in $Reviews) {
        $dialog=New-SfsuCaptureLocationDialog $review
        try { if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Backup cancelled before capture. No employee data was copied.'; return } }
        finally { $dialog.Dispose() }
    }
    if ($Reviews.Count -and $Reviews[0].PSObject.Properties['PrinterReview']) {
        $printerReview=$Reviews[0].PrinterReview
        $dialog=New-SfsuPrinterDialog $printerReview Backup
        try {
            if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Backup cancelled before capture.';return }
            foreach ($printer in $printerReview.Printers) { $printer.Selected=($printer.Kind -notin @('Software','Connection') -and $printer.Name -in $dialog.Tag.Selection) }
            $printerReview.Reviewed=$true
            foreach ($review in $Reviews) { $review.PrinterReview=$printerReview }
        } finally { $dialog.Dispose() }
    }
    Start-SfsuUiTask 'Capture profiles' $Reviews
}

function Show-SfsuRestoreSettings([object[]]$Plans) {
    $started=$false
    try {
        # One computer-level checklist, even when several employee backups share
        # a source inventory. Source identity remains in each plan for conflict checks.
        $printerChoices=@{};$printerErrors=@()
        foreach ($plan in $Plans) {
            if (-not $plan.PSObject.Properties['PrinterReview']) { continue }
            if ($plan.PrinterReview.Error) { $printerErrors+=$plan.PrinterReview.Error }
            foreach ($printer in $plan.PrinterReview.Printers) { if (-not $printerChoices.ContainsKey($printer.Name)) { $printerChoices[$printer.Name]=$printer } }
        }
        if ($printerChoices.Count -or $printerErrors.Count) {
            $printerReview=[pscustomobject]@{Printers=@($printerChoices.Values | Sort-Object Name);Error=($printerErrors -join ' ');Reviewed=$false}
            $dialog=New-SfsuPrinterDialog $printerReview Restore
            try {
                if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Restore cancelled before account/data changes.';return }
                foreach ($plan in $Plans) {
                    if ($plan.PSObject.Properties['PrinterReview']) { $plan.PrinterSelection=@($plan.PrinterReview.Printers | Where-Object { $_.Name -in $dialog.Tag.Selection } | ForEach-Object Name) }
                }
            } finally { $dialog.Dispose() }
        }
        foreach ($plan in $Plans) {
            if ($plan.AccountType -ne 'Local') { continue }
            $dialog=New-SfsuLocalRestoreDialog $plan
            try {
                if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Restore cancelled before account/data changes.'; return }
                $plan.LocalOptions=$dialog.Tag.Options; $dialog.Tag.Options=$null
            } finally { $dialog.Dispose() }
        }
        $summary=@('Restore these backups? All targets will be checked again before account/data changes.','')+@($Plans | ForEach-Object {
            $text=$_.DisplayName+' ('+$_.AccountType+')'
            if ($_.AccountType -eq 'Local') { $text+='; Enabled='+$_.LocalOptions.Enabled+'; Administrator='+$_.LocalOptions.Administrator }
            $text
        })
        if ([Windows.Forms.MessageBox]::Show($script:SfsuUi.Form,($summary -join "`r`n"),'Restore selected backups','OKCancel','Question') -ne 'OK') { $script:SfsuUi.Status.Text='Restore cancelled before account/data changes.'; return }
        $script:SfsuUi.ActiveRestorePlans=$Plans
        Start-SfsuUiTask 'Restore backups' $Plans; $started=$true
    } finally { if (-not $started) { Clear-SfsuRestorePasswords $Plans; $script:SfsuUi.ActiveRestorePlans=@() } }
}

function New-SfsuPrinterHandoffDialog([object[]]$Printers) {
    $dialog=New-Object Windows.Forms.Form;$dialog.Text='Confirm printer output';$dialog.ClientSize=New-Object Drawing.Size(850,490)
    $dialog.StartPosition='CenterParent';$dialog.Font=$script:SfsuUi.Form.Font
    $description=New-Object Windows.Forms.Label
    $description.Text='These printers are configured. Print a Windows test page for each, then check its name only after you see the page come out. Confirm physical output before handing the computer back.'
    $dialog.Controls.Add($description)
    $list=New-Object Windows.Forms.CheckedListBox;$list.CheckOnClick=$true;$list.HorizontalScrollbar=$true;$list.IntegralHeight=$false
    $list.AccessibleName='Printers with physical test-page output confirmed';$dialog.Controls.Add($list)
    $choices=@($Printers | Where-Object { $_.Status -in @('Configured','Reused') } | Sort-Object Name -Unique)
    foreach ($printer in $choices) { [void]$list.Items.Add($printer.Name,$false) }
    $confirm=New-SfsuButton $dialog 'Confirm printed output' 0 190;$confirm.Name='PrimaryAction';$confirm.Enabled=$false
    $later=New-SfsuButton $dialog 'Leave unconfirmed' 0 180;$later.DialogResult='Cancel'
    $dialog.AcceptButton=$confirm;$dialog.CancelButton=$later
    $dialog.Tag=[pscustomobject]@{List=$list;Choices=$choices;Confirmed=$false;Confirm=$confirm}
    $list.Add_ItemCheck({
        param($sender,$event)
        $count=$sender.CheckedItems.Count
        if ($event.NewValue -eq [Windows.Forms.CheckState]::Checked -and $event.CurrentValue -ne [Windows.Forms.CheckState]::Checked) { $count++ }
        elseif ($event.NewValue -ne [Windows.Forms.CheckState]::Checked -and $event.CurrentValue -eq [Windows.Forms.CheckState]::Checked) { $count-- }
        $sender.FindForm().Tag.Confirm.Enabled=($count -eq $sender.Items.Count -and $count -gt 0)
    })
    $confirm.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm()
        if ($window.Tag.List.CheckedItems.Count -ne $window.Tag.List.Items.Count -or $window.Tag.List.Items.Count -eq 0) { return }
        $window.Tag.Confirmed=$true;$window.DialogResult='OK';$window.Close()
    })
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=4},@{Control=$list;Kind='TextArea';Lines=10}) @($later,$confirm)
    Register-SfsuThemedDialog $dialog;$dialog
}

function Show-SfsuPrinterHandoff([object[]]$Printers) {
    if (-not @($Printers | Where-Object { $_.Status -in @('Configured','Reused') }).Count) { return }
    $dialog=New-SfsuPrinterHandoffDialog $Printers
    $owner=$script:SfsuUi.Form
    if ($script:SfsuUi.ProgressWindow -and -not $script:SfsuUi.ProgressWindow.IsDisposed -and $script:SfsuUi.ProgressWindow.Visible) { $owner=$script:SfsuUi.ProgressWindow }
    try {
        if ($dialog.ShowDialog($owner) -eq 'OK' -and $dialog.Tag.Confirmed) { $script:SfsuUi.Status.Text='Technician confirmed physical test-page output for the listed printers. Migration report records configuration results.' }
        else { $script:SfsuUi.Status.Text='Printers configured; physical output remains unconfirmed. Confirm test-page output before handoff.' }
    } finally { $dialog.Dispose() }
}
