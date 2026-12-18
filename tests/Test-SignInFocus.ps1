# Real temporary WinForms owners, substituted credential API only. No real
# credential prompt, secrets from a user, SMB, AD, UAC or migration operation.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
$repository=Split-Path $PSScriptRoot -Parent
$module=Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Launch.psm1') -Force -PassThru
$script:Assertions=0
function Assert-True([bool]$Value,[string]$Message) { if (-not $Value) { throw ('FAILED: '+$Message) }; $script:Assertions++ }
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class SignInFocusProbe { [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow(); }'
$native=[IO.File]::ReadAllText((Join-Path $repository 'App/Scripts/Sfsu.Credentials.Native.cs'))
$native=$native.Replace('namespace Sfsu.SignIn','namespace Sfsu.FocusFixture')
$declaration=@'
  [DllImport("credui.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
  static extern int CredUIPromptForWindowsCredentialsW(ref UiInfo info,int error,ref uint package,IntPtr input,uint inputSize,out IntPtr output,out uint outputSize,ref bool save,uint flags);
'@
$replacement=@'
  public static IntPtr LastParent;
  public static bool FailPrompt;
  static int CredUIPromptForWindowsCredentialsW(ref UiInfo info,int error,ref uint package,IntPtr input,uint inputSize,out IntPtr output,out uint outputSize,ref bool save,uint flags) {
   if(FailPrompt) throw new InvalidOperationException("Synthetic credential API failure.");
   LastParent=info.Parent; output=IntPtr.Zero; outputSize=0; return 1223;
  }
'@
$native=$native.Replace("`r`n","`n"); $declaration=$declaration.Replace("`r`n","`n")
if (-not $native.Contains($declaration)) { throw 'Credential API fixture seam missing; no native prompt will be invoked.' }
Add-Type -TypeDefinition ($native.Replace($declaration,$replacement))
$failure=''; try { [void][Sfsu.FocusFixture.Native]::Prompt('Fixture',[IntPtr]::Zero) } catch { $failure=$_.Exception.Message }
Assert-True ($failure -match 'requires an owner') 'The credential API refuses an unowned prompt before calling Windows.'
& $module {
    param($repository)
    Import-Module (Join-Path $repository 'App/Scripts/Sfsu.Identity.psm1') -Force
    $script:IdentityPolicy=Get-SfsuIdentityPolicy
    $script:ForegroundResults=[Collections.Generic.List[bool]]::new()
    function script:Invoke-SfsuWindowsCredentialPrompt([IntPtr]$Owner) {
        $script:SeenOwner=[Windows.Forms.Control]::FromHandle($Owner)
        $script:OwnerValid=$null -ne $script:SeenOwner -and $script:SeenOwner.Visible -and -not $script:SeenOwner.IsDisposed
        $script:OwnerPrivate=-not $script:SeenOwner.ShowInTaskbar -and $script:SeenOwner.Opacity -eq 0 -and -not $script:SeenOwner.TopMost
        $script:ForegroundResults.Add([SignInFocusProbe]::GetForegroundWindow() -eq $Owner)
        # Exercise the actual CREDUI_INFO forwarding/cancellation code with the
        # Windows credential call replaced inside an isolated C# namespace.
        $null=[Sfsu.FocusFixture.Native]::Prompt('Synthetic fixture',$Owner)
        $script:ParentForwarded=[Sfsu.FocusFixture.Native]::LastParent -eq $Owner
        if ($script:Case -eq 'throw') { throw 'Synthetic native prompt failure.' }
        return $script:Candidate
    }
} $repository
$constructor=[Sfsu.FocusFixture.Credential].GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0]
foreach($case in @('cancel','accept','invalid','throw','accept')) {
    $candidate=$null; $secret=$null
    if($case -in @('accept','invalid')) {
        $name=if($case -eq 'invalid') { 'SFSU\invalid' } else { 'campus.user@sfsu.edu' }
        $secret=[Net.NetworkCredential]::new('','SYNTHETIC-focus-secret').SecurePassword; $secret.MakeReadOnly()
        $candidate=$constructor.Invoke(@($name,$secret))
    }
    $result=& $module {
        param($case,$candidate)
        $script:Case=$case; $script:Candidate=$candidate; $credential=$null; $failure=''
        try { $credential=Read-SfsuWindowsCredential '' } catch { $failure=$_.Exception.Message }
        [pscustomobject]@{Credential=$credential;Failure=$failure;Owner=$script:SeenOwner;Valid=$script:OwnerValid;Private=$script:OwnerPrivate;Forwarded=$script:ParentForwarded}
    } $case $candidate
    Assert-True ($result.Valid -and $result.Private -and $result.Forwarded) 'Each initial/retry prompt has a real transparent owner, no taskbar entry or persistent topmost flag, and forwards its handle to CredUI.'
    Assert-True $result.Owner.IsDisposed 'Temporary owner is disposed on every prompt outcome.'
    switch($case) {
        cancel { Assert-True ($null -eq $result.Credential -and -not $result.Failure) 'Cancellation retains the existing manual-mode result.' }
        accept {
            Assert-True ($result.Credential.UserName -eq 'campus.user@sfsu.edu' -and $null -eq $candidate.Password) 'A valid result retains the existing SecureString ownership transfer.'
            $result.Credential.Password.Dispose()
        }
        invalid {
            $disposed=$false; try { [void]$secret.get_Length() } catch { $disposed=$true }
            Assert-True ($result.Failure -and $disposed -and $null -eq $candidate.Password) 'Rejected input still disposes its credential while cleaning the owner.'
        }
        throw { Assert-True ($result.Failure -match 'Synthetic native prompt failure') 'Prompt errors retain their original diagnostic after owner cleanup.' }
    }
}
$observations=@(& $module { $script:ForegroundResults.ToArray() })
# The activation timer must target the actual owned popup after it appears,
# rather than raising only the transparent owner before CredUI opens.
$tokens=$null;$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $repository 'App/Scripts/Sfsu.Launch.psm1'),[ref]$tokens,[ref]$errors)
$invokeCode=$ast.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SfsuWindowsCredentialPrompt'},$true).Extent.Text
. ([scriptblock]::Create($invokeCode.Replace('[Sfsu.SignIn.Native]','[Sfsu.FocusFixture.Native]')))
$owner=New-Object Windows.Forms.Form; $owner.ShowInTaskbar=$false; $owner.StartPosition='Manual'; $owner.Location=New-Object Drawing.Point(-30000,-30000); $owner.Show()
$unrelated=New-Object Windows.Forms.Form; $unrelated.ShowInTaskbar=$false; $unrelated.StartPosition='Manual'; $unrelated.Location=$owner.Location; $unrelated.Show()
$popup=New-Object Windows.Forms.Form; $popup.ShowInTaskbar=$false
$inputBox=New-Object Windows.Forms.TextBox; $popup.Controls.Add($inputBox)
$script:PopupWatch=$null
$closer=New-Object Windows.Forms.Timer; $closer.Interval=250
$script:PopupFailure=''
$closer.Add_Tick({
    param($sender,$event)
    $sender.Stop()
    try { Assert-True ($script:PopupWatch.Attempted -and -not $script:PopupWatch.IsActive) 'Activation finds the real owned popup and stops after one attempt.' }
    catch { $script:PopupFailure=$_.Exception.Message }
    finally { $popup.DialogResult='OK';$popup.Close() }
})
try {
    foreach($failPrompt in @($false,$true)) {
        [Sfsu.FocusFixture.Native]::FailPrompt=$failPrompt; $failure=''
        try { $null=Invoke-SfsuWindowsCredentialPrompt $owner.Handle } catch { $failure=$_.Exception.Message }
        Assert-True (($failPrompt -and $failure -match 'Synthetic credential API failure') -or (-not $failPrompt -and -not $failure)) 'Actual prompt-wrapper cancellation/error outcomes survive the bounded activation timer.'
    }
    [Sfsu.FocusFixture.Native]::FailPrompt=$false
    Assert-True (-not [Sfsu.FocusFixture.Native]::FocusCredentialDialog($owner.Handle)) 'An unrelated visible window is never selected as the credential dialog.'
    $constructor=[Sfsu.FocusFixture.PromptFocus].GetConstructors([Reflection.BindingFlags]'Instance,NonPublic')[0]
    $expired=$constructor.Invoke(@($owner.Handle,1))
    try {
        [Threading.Thread]::Sleep(150)
        Assert-True (-not $expired.IsActive -and -not $expired.Attempted) 'The activation wait expires even when the calling thread does not pump messages.'
    } finally { $expired.Dispose() }
    $cancelled=[Sfsu.FocusFixture.PromptFocus]::new($owner.Handle);$cancelled.Dispose()
    $popup.Add_Shown({$inputBox.Select();$script:PopupWatch=[Sfsu.FocusFixture.PromptFocus]::new($owner.Handle);$closer.Start()})
    [void]$popup.ShowDialog($owner)
    if ($script:PopupFailure) { throw $script:PopupFailure }
    Assert-True (-not $script:PopupWatch.IsActive) 'No activation watcher remains after the popup has been handled.'
    Assert-True (-not $cancelled.IsActive -and -not $cancelled.Attempted) 'Disposed watchers cannot activate a later popup.'
} finally { [Sfsu.FocusFixture.Native]::FailPrompt=$false; $closer.Dispose();if($script:PopupWatch) { $script:PopupWatch.Dispose() };$popup.Dispose();$unrelated.Dispose();$owner.Dispose() }
Write-Output ("PASS: $script:Assertions sign-in ownership/lifecycle assertions on PowerShell "+$PSVersionTable.PSVersion)
Write-Output ('Foreground owner observed in '+@($observations | Where-Object { $_ }).Count+' of '+$observations.Count+' fixture prompts; actual Windows credential-provider focus requires desktop acceptance.')
Remove-Module $module
