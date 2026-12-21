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
                # Refuse a folder that holds user profiles (such as C:\Users) as soon as it is picked.
                if ($isInclude) { Assert-SfsuFolderHoldsNoProfiles $path (@($state.Review.Profile.ProfilePath)+@($state.OtherProfiles)) }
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

function Get-SfsuPrinterCategoryLabel($Printer) {
    switch ($Printer.ConnectionType) {
        'TCPIP' { 'Network (TCP/IP)' }
        'IPP' { 'Network (IPP)' }
        'WSD' { 'Network (WSD)' }
        default { 'Check device type' }
    }
}

function New-SfsuPrinterDialog($Review,[string]$Operation) {
    $dialog=New-Object Windows.Forms.Form;$dialog.Text='Choose printers to '+$Operation.ToLowerInvariant();$dialog.ClientSize=New-Object Drawing.Size(900,620)
    $dialog.StartPosition='CenterParent';$dialog.Font=$script:SfsuUi.Form.Font
    $description=New-Object Windows.Forms.Label
    $description.Text='Choose network printers for this computer. Windows connects them without a vendor driver when the printer supports it. USB printers, software printers and print-server printers are handled separately and listed below. Clear every selection to skip printers.'
    $dialog.Controls.Add($description)
    $list=New-Object Windows.Forms.CheckedListBox;$list.CheckOnClick=$true;$list.HorizontalScrollbar=$true;$list.IntegralHeight=$false;$list.AccessibleName='Network printers to migrate';$dialog.Controls.Add($list)
    $choices=@($Review.Printers | Where-Object { $_.Kind -in @('Hardware','Review') })
    foreach ($printer in $choices) {
        $label=$printer.Name+' | '+(Get-SfsuPrinterCategoryLabel $printer)+' | '+$printer.DriverName
        if ($printer.Address) { $label+=' | '+$printer.Address } elseif ($Operation -eq 'Backup') { $label+=' | Address needed' }
        # Saved restore records carry no Selected flag; offer them checked.
        $checked=$true;if ($printer.PSObject.Properties['Selected']) { $checked=[bool]$printer.Selected }
        [void]$list.Items.Add($label,$checked)
    }
    $excluded=New-Object Windows.Forms.Label
    $notes=@()
    $usb=@($Review.Printers | Where-Object Kind -eq 'PlugAndPlay' | ForEach-Object Name)
    if ($usb.Count) { $notes+='USB/local (connect to the new computer; Windows installs it): '+($usb -join ', ') }
    $software=@($Review.Printers | Where-Object Kind -eq 'Software' | ForEach-Object Name)
    if ($software.Count) { $notes+='Software printers (not migrated): '+($software -join ', ') }
    $connections=@($Review.Printers | Where-Object Kind -eq 'Connection' | ForEach-Object Name)
    if ($connections.Count) { $notes+='Print-server printers of the signed-in technician (not migrated; employee print-server printers are read from the employee profile): '+($connections -join ', ') }
    $excluded.Text=$notes -join "`r`n";$dialog.Controls.Add($excluded)
    $drivers=New-Object Windows.Forms.CheckBox;$drivers.Text='Also save driver packages, used only for printers that cannot connect without a vendor driver'
    $drivers.Checked=($Operation -eq 'Backup' -and $Review.PSObject.Properties['SaveDrivers'] -and [bool]$Review.SaveDrivers);$drivers.Visible=($Operation -eq 'Backup')
    $drivers.AccessibleName='Save driver packages as a fallback';$dialog.Controls.Add($drivers)
    $errorLabel=New-Object Windows.Forms.Label;$errorLabel.Text=$Review.Error;Initialize-SfsuAccessibleStatus $errorLabel 'Alert';$dialog.Controls.Add($errorLabel)
    $ok=New-SfsuButton $dialog 'Use this selection' 0 180;$ok.Name='PrimaryAction'
    $cancel=New-SfsuButton $dialog ('Cancel '+$Operation.ToLowerInvariant()) 0 160;$cancel.DialogResult='Cancel'
    $dialog.AcceptButton=$ok;$dialog.CancelButton=$cancel
    $dialog.Tag=[pscustomobject]@{List=$list;Choices=$choices;Selection=@();Review=$Review;SaveDrivers=$drivers}
    $ok.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm();$state=$window.Tag;$selected=@()
        for ($i=0;$i -lt $state.Choices.Count;$i++) { if ($state.List.GetItemChecked($i)) { $selected+=$state.Choices[$i].Name } }
        $state.Selection=$selected;$window.DialogResult='OK';$window.Close()
    })
    $layout=@(@{Control=$description;Kind='Label';Lines=3},@{Control=$list;Kind='TextArea';Lines=11},@{Control=$excluded;Kind='Label';Lines=3;HideWhenEmpty=$true})
    if ($Operation -eq 'Backup') { $layout+=@(@{Control=$drivers;Kind='Input'}) }
    $layout+=@(@{Control=$errorLabel;Kind='Label';Lines=3;HideWhenEmpty=$true})
    Initialize-SfsuDialogLayout $dialog $layout @($cancel,$ok)
    Register-SfsuThemedDialog $dialog;$dialog
}

function New-SfsuPrinterAddressDialog($Printer) {
    $dialog=New-Object Windows.Forms.Form;$dialog.Text='Printer address needed';$dialog.ClientSize=New-Object Drawing.Size(620,330)
    $dialog.StartPosition='CenterParent';$dialog.Font=$script:SfsuUi.Form.Font
    $description=New-Object Windows.Forms.Label
    $description.Text='Windows did not reveal a network address for '+$Printer.Name+' ('+$Printer.DriverName+'). Type its IP address or hostname, shown on the printer''s control panel or configuration page. Skip saves the printer without an address; it will need manual setup.'
    $dialog.Controls.Add($description)
    $label=New-Object Windows.Forms.Label;$label.Text='&IP address or hostname';$dialog.Controls.Add($label)
    $addressBox=New-Object Windows.Forms.TextBox;$addressBox.MaxLength=255;$addressBox.AccessibleName='Printer IP address or hostname';$dialog.Controls.Add($addressBox)
    $errorLabel=New-Object Windows.Forms.Label;$errorLabel.Text='';Initialize-SfsuAccessibleStatus $errorLabel 'Alert';$dialog.Controls.Add($errorLabel)
    $ok=New-SfsuButton $dialog 'Use this address' 0 170;$ok.Name='PrimaryAction'
    $skip=New-SfsuButton $dialog 'Skip' 0 120;$skip.DialogResult='Ignore'
    $dialog.AcceptButton=$ok;$dialog.CancelButton=$skip
    $dialog.Tag=[pscustomobject]@{Input=$addressBox;Error=$errorLabel;Address=''}
    $ok.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm();$state=$window.Tag;$value=$state.Input.Text.Trim()
        if (-not (Test-SfsuPrinterAddress $value)) { $state.Error.Text='Enter an IP address or a hostname such as printer.example.edu, without http:// or a path.';Update-SfsuDialogLayout $window;return }
        $state.Address=$value;$window.DialogResult='OK';$window.Close()
    })
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=4},@{Control=$label;Kind='Label';Lines=1},@{Control=$addressBox;Kind='Input'},@{Control=$errorLabel;Kind='Label';Lines=2;HideWhenEmpty=$true}) @($skip,$ok)
    $dialog.Add_Shown({param($sender,$event) [void]$sender.Tag.Input.Focus()})
    Register-SfsuThemedDialog $dialog;$dialog
}

function New-SfsuOutsideDriveDialog($OutsideReview) {
    # One checklist for the whole backup run (D117): data outside user profiles
    # is copied once and shared by every selected user's backup.
    $dialog=New-Object Windows.Forms.Form; $dialog.Text='Choose drives to copy'; $dialog.ClientSize=New-Object Drawing.Size(820,560)
    $dialog.StartPosition='CenterParent'; $dialog.Font=$script:SfsuUi.Form.Font
    $description=New-Object Windows.Forms.Label
    $description.Text='Besides each user profile, the backup copies files and folders that people created elsewhere on these drives. They are copied once for all selected users, with their owners and permissions. Windows, program, setup and profile folders are skipped. Uncheck a drive to leave it out. Folders added in the folder review are always copied.'
    $dialog.Controls.Add($description)
    $list=New-Object Windows.Forms.CheckedListBox; $list.CheckOnClick=$true; $list.HorizontalScrollbar=$true; $list.IntegralHeight=$false; $list.AccessibleName='Drives to copy'; $dialog.Controls.Add($list)
    $choices=@($OutsideReview.Drives | Where-Object { @($_.Copy).Count -gt 0 })
    foreach ($drive in $choices) { [void]$list.Items.Add((Get-SfsuOutsideDriveSummary $drive),[bool]$drive.Selected) }
    $notes=@()
    $empty=@($OutsideReview.Drives | Where-Object { @($_.Copy).Count -eq 0 } | ForEach-Object { $_.Letter+':' })
    if ($empty.Count) { $notes+='Nothing to copy on: '+($empty -join ', ') }
    foreach ($drive in @($OutsideReview.Drives)) {
        $skipped=@($drive.Skip | ForEach-Object Name)
        if ($skipped.Count) { $notes+='Skipped on '+$drive.Letter+': '+($skipped -join ', ') }
        if ($drive.Note) { $notes+=$drive.Letter+': '+$drive.Note }
    }
    $skippedLabel=New-Object Windows.Forms.Label; $skippedLabel.Text=$notes -join "`r`n"; $dialog.Controls.Add($skippedLabel)
    $ok=New-SfsuButton $dialog 'Use this selection' 0 180; $ok.Name='PrimaryAction'
    $cancel=New-SfsuButton $dialog 'Cancel backup' 0 150; $cancel.DialogResult='Cancel'
    $dialog.AcceptButton=$ok; $dialog.CancelButton=$cancel
    $dialog.Tag=[pscustomobject]@{List=$list;Choices=$choices;Review=$OutsideReview}
    $ok.Add_Click({
        param($sender,$event)
        $window=$sender.FindForm(); $state=$window.Tag
        for ($i=0; $i -lt $state.Choices.Count; $i++) { $state.Choices[$i].Selected=$state.List.GetItemChecked($i) }
        $state.Review.Reviewed=$true; $window.DialogResult='OK'; $window.Close()
    })
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=4},@{Control=$list;Kind='TextArea';Lines=6},@{Control=$skippedLabel;Kind='Label';Lines=6;HideWhenEmpty=$true}) @($cancel,$ok)
    Register-SfsuThemedDialog $dialog; $dialog
}

function Show-SfsuCaptureLocations([object[]]$Reviews) {
    foreach ($review in $Reviews) {
        $dialog=New-SfsuCaptureLocationDialog $review
        try { if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Backup cancelled before capture. No employee data was copied.'; return } }
        finally { $dialog.Dispose() }
    }
    if ($Reviews.Count -and $Reviews[0].PSObject.Properties['OutsideProfiles']) {
        $outside=$Reviews[0].OutsideProfiles
        if (@($outside.Drives | Where-Object { @($_.Copy).Count -gt 0 }).Count) {
            $dialog=New-SfsuOutsideDriveDialog $outside
            try { if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Backup cancelled before capture. No employee data was copied.'; return } }
            finally { $dialog.Dispose() }
        } else { $outside.Reviewed=$true }
    }
    if ($Reviews.Count -and $Reviews[0].PSObject.Properties['PrinterReview']) {
        $printerReview=$Reviews[0].PrinterReview
        $dialog=New-SfsuPrinterDialog $printerReview Backup
        try {
            if ($dialog.ShowDialog($script:SfsuUi.Form) -ne 'OK') { $script:SfsuUi.Status.Text='Backup cancelled before capture.';return }
            foreach ($printer in $printerReview.Printers) { $printer.Selected=($printer.Kind -in @('Hardware','Review') -and $printer.Name -in $dialog.Tag.Selection) }
            if ($printerReview.PSObject.Properties['SaveDrivers']) { $printerReview.SaveDrivers=[bool]$dialog.Tag.SaveDrivers.Checked }
            foreach ($printer in @($printerReview.Printers | Where-Object { $_.Selected -and (Test-SfsuPrinterNeedsAddress $_) })) {
                $addressDialog=New-SfsuPrinterAddressDialog $printer
                try { if ($addressDialog.ShowDialog($script:SfsuUi.Form) -eq 'OK' -and $printer.PSObject.Properties['ManualAddress']) { $printer.ManualAddress=$addressDialog.Tag.Address } }
                finally { $addressDialog.Dispose() }
            }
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

function Get-SfsuPrinterSummaryLines([object[]]$Printers) {
    # One line per printer outcome, most actionable first. Excluded/Captured
    # entries are left to the report.
    $labels=[ordered]@{
        ManualSetup='Needs manual setup';Deferred='Not reachable - set up later';Conflict='Existing printer kept';Failed='Failed';Unavailable='Not available'
        Configured='Set up';Reused='Already set up';Reminder='Note'
    }
    $lines=@()
    foreach ($status in $labels.Keys) {
        foreach ($item in @($Printers | Where-Object { $_.Status -eq $status } | Sort-Object Name -Unique)) {
            $line=$labels[$status]+': '+$item.Name
            if ($status -in @('ManualSetup','Deferred','Conflict','Failed','Unavailable','Reminder') -and $item.Details) {
                $detail=[string]$item.Details;if ($detail.Length -gt 220) { $detail=$detail.Substring(0,217)+'...' }
                $line+=' - '+$detail
            }
            $lines+=$line
        }
    }
    $lines
}

function Get-SfsuPrinterSummaryCounts([object[]]$Printers) {
    $ready=@($Printers | Where-Object { $_.Status -in @('Configured','Reused') } | Sort-Object Name -Unique).Count
    $attention=@($Printers | Where-Object { $_.Status -in @('ManualSetup','Deferred','Conflict','Failed','Unavailable') } | Sort-Object Name -Unique).Count
    [pscustomobject]@{Ready=$ready;Attention=$attention}
}

function New-SfsuPrinterHandoffDialog([object[]]$Printers) {
    $dialog=New-Object Windows.Forms.Form;$dialog.Text='Printer migration summary';$dialog.ClientSize=New-Object Drawing.Size(850,490)
    $dialog.StartPosition='CenterParent';$dialog.Font=$script:SfsuUi.Form.Font
    $counts=Get-SfsuPrinterSummaryCounts $Printers
    $description=New-Object Windows.Forms.Label
    $description.Text=[string]$counts.Ready+' printer(s) set up; '+[string]$counts.Attention+' need attention. Full details are in the restore report.'
    $dialog.Controls.Add($description)
    $list=New-Object Windows.Forms.TextBox;$list.Multiline=$true;$list.ReadOnly=$true;$list.ScrollBars='Vertical';$list.WordWrap=$true
    $list.Text=(@(Get-SfsuPrinterSummaryLines $Printers) -join "`r`n");$list.AccessibleName='Printer migration results';$dialog.Controls.Add($list)
    $ok=New-SfsuButton $dialog 'OK' 0 120;$ok.Name='PrimaryAction';$ok.DialogResult='OK'
    $dialog.AcceptButton=$ok;$dialog.CancelButton=$ok
    $dialog.Tag=[pscustomobject]@{List=$list;Ready=$counts.Ready;Attention=$counts.Attention}
    Initialize-SfsuDialogLayout $dialog @(@{Control=$description;Kind='Label';Lines=2},@{Control=$list;Kind='TextArea';Lines=12}) @($ok)
    Register-SfsuThemedDialog $dialog;$dialog
}

function Show-SfsuPrinterHandoff([object[]]$Printers) {
    # End-of-restore printer summary (no test-page confirmation step).
    if (-not @($Printers | Where-Object { $_.Status -notin @('Excluded','Captured') }).Count) { return }
    $dialog=New-SfsuPrinterHandoffDialog $Printers
    $owner=$script:SfsuUi.Form
    if ($script:SfsuUi.ProgressWindow -and -not $script:SfsuUi.ProgressWindow.IsDisposed -and $script:SfsuUi.ProgressWindow.Visible) { $owner=$script:SfsuUi.ProgressWindow }
    try {
        [void]$dialog.ShowDialog($owner)
        $script:SfsuUi.Status.Text='Printers: '+[string]$dialog.Tag.Ready+' set up, '+[string]$dialog.Tag.Attention+' need attention. See the restore report for details.'
    } finally { $dialog.Dispose() }
}
