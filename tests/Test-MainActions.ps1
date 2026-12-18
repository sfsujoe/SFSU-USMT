# Real offscreen WinForms, with synthetic rows and worker services only.
# No live inventory, account operations, printer export, AD or USMT execution.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
trap { [Console]::Error.WriteLine($_.ScriptStackTrace); break }
$repository=Split-Path $PSScriptRoot -Parent
$root=Join-Path $PSScriptRoot ('.work/main-actions-'+[guid]::NewGuid().ToString('N').Substring(0,8))
$scripts=Join-Path $root 'App/Scripts'; [void][IO.Directory]::CreateDirectory($scripts)
Get-ChildItem (Join-Path $repository 'App/Scripts') -File | Copy-Item -Destination $scripts
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) }; $script:Assertions++ }
function Save-Window($Window,[string]$Name) {
    $bitmap=New-Object Drawing.Bitmap($Window.Width,$Window.Height)
    try { $Window.DrawToBitmap($bitmap,(New-Object Drawing.Rectangle(0,0,$bitmap.Width,$bitmap.Height))); $bitmap.Save((Join-Path $root $Name)) } finally { $bitmap.Dispose() }
}
function Send-Key($Window,$Keys) {
    $event=New-Object Windows.Forms.KeyEventArgs($Keys)
    $method=[Windows.Forms.Control].GetMethod('OnKeyDown',[Reflection.BindingFlags]'Instance,NonPublic')
    [void]$method.Invoke($Window.PSObject.BaseObject,[object[]]@($event.PSObject.BaseObject)); $event
}
$main=. (Join-Path $scripts 'Start-SfsuUsmt.ps1') -BuildUiOnly
$main.ShowInTaskbar=$false; $main.StartPosition='Manual'; $main.Location=New-Object Drawing.Point(-30000,-30000)
$main.Show(); [Windows.Forms.Application]::DoEvents(); $script:SfsuUi.AppearanceTimer.Stop()
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class MainActionsWindow { [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr window); }'
$startTask=${function:Start-SfsuUiTask}; $themeChooser=${function:Show-SfsuThemeChooser}
try {
    function Start-SfsuUiTask([string]$Action,[object[]]$Items=@()) { $script:RequestedAction=$Action }
    function Show-SfsuThemeChooser { $script:ThemeOpened=$true }
    Assert-True ($prepare.Parent -eq $primaryActions -and $review.Parent -eq $primaryActions -and $footer.GetPositionFromControl($primaryActions).Column -eq 1 -and $footer.GetPositionFromControl($primaryActions).Row -eq 1) 'Both migration actions occupy the bottom-right footer cell.'
    Assert-True ($chooseTheme.Parent -eq $cancelTask.Parent -and $footerTaskActions.Controls.GetChildIndex($chooseTheme) -eq $footerTaskActions.Controls.GetChildIndex($cancelTask)+1) 'Theme & Font immediately follows Cancel task in visual and keyboard order.'
    $script:ThemeOpened=$false; $key=Send-Key $main ([Windows.Forms.Keys]::Alt -bor [Windows.Forms.Keys]::T)
    Assert-True ($key.Handled -and $script:ThemeOpened) 'Alt+T still opens the theme chooser.'
    $profile=[pscustomobject]@{DisplayName='Synthetic User';AccountType='Local';AccountName='Fixture';SfsuId='';ProfilePath='C:\Users\Fixture';ProfileSid='S-1-5-21-1-2-3-1001';IdentitySource='Manual';ManualConfirmed=$true;IdentityStatus='Manually entered'}
    Set-SfsuProfileRows @($profile); $profiles.Rows[0].Cells['Selected'].Value=$true
    [void]$backups.Rows.Add([object[]]@($true,'','Fixture','Synthetic User',[DateTime]::UtcNow,'Fixture','Captured','')); $backups.Rows[0].Tag=[pscustomobject]@{Path='C:\SyntheticBackup'}
    foreach ($scale in @(100,200)) {
        $script:SfsuUi.TextScale=$scale; $script:SfsuUi.ThemeId=if ($scale -eq 200) { 'Dark' } else { 'Classic' }; Update-SfsuAppearance
        foreach ($width in @(1120,760)) {
            $main.ClientSize=New-Object Drawing.Size($width,900)
            foreach ($tab in @(0,1)) {
                $tabs.SelectedIndex=$tab; [Windows.Forms.Application]::DoEvents(); Update-SfsuMainLayout -Force
                $active=if ($tab -eq 0) { $prepare } else { $review }; $inactive=if ($tab -eq 0) { $review } else { $prepare }
                Assert-True ($active.Visible -and -not $inactive.Visible -and $active.Enabled) 'Only the active tab action is visible and enabled while idle.'
                Assert-True ($primaryActions.Right -le $footer.ClientSize.Width -and $active.Right -le $primaryActions.ClientSize.Width -and $active.Height -ge $active.Font.Height) 'The primary action fits its footer at normal/large text and normal/narrow widths.'
                Assert-True ($chooseTheme.Top -eq $cancelTask.Top -and $chooseTheme.Left -ge $cancelTask.Right -and $footerTaskActions.Right -le $footerActions.ClientSize.Width) 'Theme stays to the right of Cancel even when the footer wraps at enlarged text.'
                $key=Send-Key $main ([Windows.Forms.Keys]::Alt -bor [Windows.Forms.Keys]::P)
                $expected=if ($tab -eq 0) { 'Review capture locations' } else { 'Review restore selection' }
                Assert-True ($key.Handled -and $script:RequestedAction -eq $expected) 'Alt+P invokes the selected tab action with the selected synthetic row.'
                $script:SfsuUi.Worker=[PowerShell]::Create(); Update-SfsuPrimaryAction
                $script:RequestedAction=''; [void](Send-Key $main ([Windows.Forms.Keys]::Alt -bor [Windows.Forms.Keys]::P))
                Assert-True (-not $prepare.Enabled -and -not $review.Enabled -and -not $script:RequestedAction) 'Moved footer actions and Alt+P cannot start another operation while busy.'
                $script:SfsuUi.Worker.Dispose(); $script:SfsuUi.Worker=$null; Update-SfsuPrimaryAction
                Save-Window $main ('footer-'+$scale+'-'+$width+'-'+$tab+'.png')
            }
        }
    }
    & {
        $prepare=[pscustomobject]@{Meaning='Caller data, not a backup button'}
        $review=[pscustomobject]@{Meaning='Caller data, not a restore button'}
        foreach ($tab in @(0,1)) {
            $tabs.SelectedIndex=$tab; Update-SfsuPrimaryAction
            $key=Send-Key $main ([Windows.Forms.Keys]::Alt -bor [Windows.Forms.Keys]::P)
            $expected=if ($tab -eq 0) { 'Review capture locations' } else { 'Review restore selection' }
            Assert-True ($key.Handled -and $script:RequestedAction -eq $expected) 'Caller variables named prepare/review cannot replace the active migration button or its shortcut.'
        }
    }
    $message="Backup cannot continue because this profile is signed in or still in use:`r`n`r`nSynthetic User (C:\Users\Fixture)`r`n`r`nSign out this user, choose Refresh profiles, and try again. Locking or disconnecting the session does not sign the user out."
    foreach ($scale in @(100,200)) {
        $script:SfsuUi.TextScale=$scale; Update-SfsuAppearance
        $dialog=New-SfsuSignOutDialog $message
        $dialog.ShowInTaskbar=$false
        $script:DialogFailure=''
        $dialog.Add_Shown({
            param($sender,$event)
            try {
            Assert-True ($sender.Modal -and $sender.Owner -eq $main -and -not [MainActionsWindow]::IsWindowEnabled($main.Handle)) 'The sign-out notification is modal and disables its native owner window until acknowledged.'
            Assert-True ($sender.Text -eq 'Sign out required' -and -not $sender.ControlBox -and $sender.AcceptButton.Text -eq 'OK') 'Sign-out notification requires an explicit acknowledgement and has a clear title.'
            Assert-True ($sender.SfsuLayout.Rows[0].Control.Text -match 'Synthetic User.*Fixture' -and $sender.SfsuLayout.Rows[0].Control.Text -match 'Refresh profiles') 'The dialog identifies the blocked profile and explains recovery.'
            Save-Window $sender ('sign-out-'+$script:SfsuUi.TextScale+'.png')
            } catch { $script:DialogFailure=$_.Exception.Message }
            finally { $sender.AcceptButton.PerformClick() }
        })
        try { Assert-True ($dialog.ShowDialog($main) -eq 'OK' -and $main.Enabled) 'Acknowledgement returns control without starting an automatic retry.'; if ($script:DialogFailure) { throw $script:DialogFailure } } finally { $dialog.Dispose() }
    }
    $newDialog=${function:New-SfsuSignOutDialog}
    $progressOwner=New-SfsuMigrationProgressWindow 'Capture profiles'
    $progressOwner.WindowState='Normal'; $progressOwner.StartPosition='Manual'; $progressOwner.Location=New-Object Drawing.Point(-30000,-30000); $progressOwner.ShowInTaskbar=$false
    $progressOwner.TopMost=$true; $progressOwner.Show($main); $script:SfsuUi.ProgressWindow=$progressOwner
    function New-SfsuSignOutDialog([string]$Message) {
        $window=& $newDialog $Message
        $window.ShowInTaskbar=$false
        $window.Add_Shown({
            param($sender,$event)
            try { Assert-True ($sender.Modal -and $sender.Owner -eq $progressOwner -and -not [MainActionsWindow]::IsWindowEnabled($progressOwner.Handle)) 'A late blocker opens above and disables the visible topmost progress owner.' }
            catch { $script:DialogFailure=$_.Exception.Message }
            finally { $sender.AcceptButton.PerformClick() }
        })
        $window
    }
    try { $script:DialogFailure=''; Show-SfsuSignOutRequired $message; if ($script:DialogFailure) { throw $script:DialogFailure } }
    finally { ${function:New-SfsuSignOutDialog}=$newDialog; $progressOwner.Tag.Running=$false; $progressOwner.Dispose(); $script:SfsuUi.ProgressWindow=$null }
    ${function:Start-SfsuUiTask}=$startTask
    # Substitute only worker services in the isolated package. Exercise the real
    # async result/timer cleanup and acknowledgement path for both backup stages.
    [IO.File]::WriteAllText((Join-Path $scripts 'Sfsu.Engine.psm1'),@'
function Invoke-SfsuCaptureReview {
 param($PackageRoot,$Profiles)
 [pscustomobject]@{BlockedProfileMessage='Synthetic User is signed in. Sign out and refresh profiles.';ReportPath=(Join-Path $PackageRoot 'report.html')}
}
function Invoke-SfsuCapture {
 param($PackageRoot,$Reviews,$Control)
 [pscustomobject]@{BlockedProfileMessage='Synthetic User became loaded before capture.';Outcome='Failed';ReportPath=(Join-Path $PackageRoot 'report.html');Errors=@('Synthetic loaded profile')}
}
Export-ModuleMember -Function Invoke-SfsuCaptureReview,Invoke-SfsuCapture
'@)
    $showBlocked=${function:Show-SfsuSignOutRequired}; $showProgress=${function:Show-SfsuMigrationProgressWindow}; $showLocations=${function:Show-SfsuCaptureLocations}
    function Show-SfsuSignOutRequired([string]$Message) {
        $script:Notifications++
        Assert-True ($null -eq $script:SfsuUi.Worker -and $script:SfsuUi.Tabs.Enabled -and -not $script:SfsuUi.Cancel.Enabled -and $prepare.Enabled) 'The acknowledgement opens after worker cleanup and restores footer state.'
        Assert-True ($Message -match 'Synthetic User' -and $script:SfsuUi.Open.Enabled) 'The worker result retains profile details and its report link.'
    }
    function Show-SfsuMigrationProgressWindow { }
    function Show-SfsuCaptureLocations { throw 'A blocked review must not advance to folder or printer selection.' }
    try {
        $tabs.SelectedIndex=0; $script:Notifications=0
        foreach ($action in @('Review capture locations','Capture profiles')) {
            Start-SfsuUiTask $action @()
            Assert-True (-not $prepare.Enabled -and -not $review.Enabled) 'Starting a real background task disables both relocated migration actions.'
            $deadline=[DateTime]::UtcNow.AddSeconds(15)
            while ($script:SfsuUi.Worker -and [DateTime]::UtcNow -lt $deadline) { [Windows.Forms.Application]::DoEvents(); [Threading.Thread]::Sleep(20) }
            Assert-True ($null -eq $script:SfsuUi.Worker -and $script:SfsuUi.Status.Text -match 'sign out') 'The worker finishes with a visible sign-out status.'
        }
        Assert-True ($script:Notifications -eq 2) 'Planning and late capture blockers each produce one acknowledgement request.'
        [IO.File]::WriteAllText((Join-Path $scripts 'Sfsu.Engine.psm1'),"function Invoke-SfsuCaptureReview { throw 'Synthetic unavailable path.' }; Export-ModuleMember -Function Invoke-SfsuCaptureReview")
        Start-SfsuUiTask 'Review capture locations' @()
        $deadline=[DateTime]::UtcNow.AddSeconds(15)
        while ($script:SfsuUi.Worker -and [DateTime]::UtcNow -lt $deadline) { [Windows.Forms.Application]::DoEvents(); [Threading.Thread]::Sleep(20) }
        Assert-True ($null -eq $script:SfsuUi.Worker -and $script:Notifications -eq 2 -and $script:SfsuUi.Status.Text -match 'unavailable path') 'An unrelated task failure keeps its own diagnostic and does not show a sign-out notification.'
    } finally { ${function:Show-SfsuSignOutRequired}=$showBlocked; ${function:Show-SfsuMigrationProgressWindow}=$showProgress; ${function:Show-SfsuCaptureLocations}=$showLocations }
    # Continue through both actual review loops with auto-acknowledged fixture
    # dialogs, then the real task launcher. Local review data must not shadow
    # the main-window Restore button while visibility/busy state is updated.
    [IO.File]::WriteAllText((Join-Path $scripts 'Sfsu.Engine.psm1'),@'
function Invoke-SfsuCapture {
 param($PackageRoot,$Reviews,$Control)
 [pscustomobject]@{Outcome='Completed';ReportPath=(Join-Path $PackageRoot 'report.html');Errors=@()}
}
Export-ModuleMember -Function Invoke-SfsuCapture
'@)
    $locationDialog=${function:New-SfsuCaptureLocationDialog}; $printerDialog=${function:New-SfsuPrinterDialog}
    function New-SfsuCaptureLocationDialog($Review) {
        $window=New-Object Windows.Forms.Form; $button=New-SfsuButton $window 'Use these folders' 0 180; $button.DialogResult='OK'; $window.AcceptButton=$button
        $window.ShowInTaskbar=$false; $window.Add_Shown({ param($sender,$event) $sender.AcceptButton.PerformClick() }); $window
    }
    function New-SfsuPrinterDialog($Review,[string]$Operation) {
        $window=New-SfsuCaptureLocationDialog $Review; $window.Tag=[pscustomobject]@{Selection=@()}; $window
    }
    function Show-SfsuMigrationProgressWindow { }
    try {
        $selection=[pscustomobject]@{Profile=$profile;PrinterReview=[pscustomobject]@{Printers=@();Reviewed=$false}}
        Show-SfsuCaptureLocations @($selection)
        Assert-True ($script:SfsuUi.Worker -and -not $prepare.Enabled -and -not $review.Enabled -and $selection.PrinterReview.Reviewed) 'Completing folder/printer reviews starts capture without confusing review data with the Restore button.'
        $deadline=[DateTime]::UtcNow.AddSeconds(15)
        while ($script:SfsuUi.Worker -and [DateTime]::UtcNow -lt $deadline) { [Windows.Forms.Application]::DoEvents(); [Threading.Thread]::Sleep(20) }
        Assert-True ($null -eq $script:SfsuUi.Worker -and $prepare.Enabled -and $script:SfsuUi.Status.Text -match 'Capture completed') 'Capture launched from review restores button state when its synthetic worker completes.'
    } finally { ${function:New-SfsuCaptureLocationDialog}=$locationDialog; ${function:New-SfsuPrinterDialog}=$printerDialog; ${function:Show-SfsuMigrationProgressWindow}=$showProgress }
    $handoffFunction=${function:Show-SfsuPrinterHandoff}
    function Show-SfsuPrinterHandoff([object[]]$Printers) {
        $script:HandoffCalls++
        Assert-True ($null -eq $script:SfsuUi.Worker -and $script:SfsuUi.Tabs.Enabled -and $script:SfsuUi.ActiveRestorePlans.Count -eq 0) 'Printer output confirmation follows worker and password cleanup.'
        Assert-True ($Printers.Count -eq 1 -and $Printers[0].Name -eq 'Synthetic copier' -and $Printers[0].Status -eq 'Configured') 'Only the current worker printer results enter the handoff.'
    }
    function Show-SfsuMigrationProgressWindow { }
    try {
        $script:HandoffCalls=0
        foreach ($outcome in @('Completed','CompletedWithWarnings','Failed','Cancelled')) {
            $source='function Invoke-SfsuRestore { param($PackageRoot,$Backups,$Control) [pscustomobject]@{Outcome="OUTCOME";ReportPath=(Join-Path $PackageRoot "report.html");PrinterResults=@([pscustomobject]@{Name="Synthetic copier";Status="Configured"})} }; Export-ModuleMember -Function Invoke-SfsuRestore'
            [IO.File]::WriteAllText((Join-Path $scripts 'Sfsu.Engine.psm1'),$source.Replace('OUTCOME',$outcome))
            Start-SfsuUiTask 'Restore backups' @()
            $deadline=[DateTime]::UtcNow.AddSeconds(15)
            while ($script:SfsuUi.Worker -and [DateTime]::UtcNow -lt $deadline) { [Windows.Forms.Application]::DoEvents(); [Threading.Thread]::Sleep(20) }
            Assert-True ($null -eq $script:SfsuUi.Worker -and $script:SfsuUi.Status.Text -match ('Restore '+$outcome.Replace('CompletedWithWarnings','completed with warnings'))) 'Restore completion retains the actual migration result.'
        }
        Assert-True ($script:HandoffCalls -eq 2) 'Only completed restores open printer-output confirmation; failed/cancelled work cannot claim handoff.'
    } finally { ${function:Show-SfsuPrinterHandoff}=$handoffFunction;${function:Show-SfsuMigrationProgressWindow}=$showProgress }
} finally {
    ${function:Start-SfsuUiTask}=$startTask; ${function:Show-SfsuThemeChooser}=$themeChooser
    $main.Dispose()
}
Write-Output ("PASS: $script:Assertions main-action/sign-out assertions on PowerShell "+$PSVersionTable.PSVersion)
Write-Output ('Validation artifacts: '+$root)
