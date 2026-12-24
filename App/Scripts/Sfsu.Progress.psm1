# Worker-side progress only. Publish one immutable snapshot for the UI reader.
Set-StrictMode -Version Latest

function Initialize-SfsuWorkflowProgress($Control,[string]$Operation,[string[]]$Names,[double[]]$Sizes=@()) {
    if (-not $Control) { return }
    $Control.Workflow=@{Operation=$Operation;Names=$Names;Weights=@();Transfer=@($Names | ForEach-Object { 0.0 });Verify=@($Names | ForEach-Object { 0.0 });Index=0;Stage='Preparing';StageText='Preparing migration';Overall=0.0;WeightNote='Calculating profile sizes';Outcome='Running';WeightsAreBytes=$false;OutsideBytes=0.0;Outside=0.0;PrinterCount=0;Printers=0.0}
    Set-SfsuWorkflowWeights $Control $Sizes
    Publish-SfsuWorkflowProgress $Control 'Preparing migration' -1
}

function Set-SfsuWorkflowWeights($Control,[double[]]$Sizes) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $state=$Control.Workflow; $known=@($Sizes | Where-Object { $_ -gt 0 -and -not [double]::IsInfinity($_) -and -not [double]::IsNaN($_) })
    $fallback=1.0; if ($known.Count) { $fallback=[double](($known | Measure-Object -Average).Average) }
    $weights=@(); $missing=0
    for ($i=0;$i -lt $state.Names.Count;$i++) {
        if ($i -lt $Sizes.Count -and $Sizes[$i] -gt 0 -and -not [double]::IsInfinity($Sizes[$i]) -and -not [double]::IsNaN($Sizes[$i])) { $weights+= $Sizes[$i] }
        else { $weights+= $fallback; $missing++ }
    }
    $state.Weights=$weights
    $state.WeightsAreBytes=($missing -eq 0 -and $weights.Count -gt 0)
    $state.WeightNote=if ($missing) { 'Estimated overall; average/equal weight used where size is unavailable' } else { 'Estimated overall; weighted by profile size, not elapsed time' }
}

# The steps after the profiles: data outside user profiles (sized in bytes, like
# the profiles) and printers (a small fixed slice each). Set both before the
# first profile is copied so the overall scale does not change mid-run.
function Set-SfsuWorkflowExtras($Control,[double]$OutsideBytes=0,[int]$PrinterCount=0) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $state=$Control.Workflow
    if ($OutsideBytes -lt 0 -or [double]::IsNaN($OutsideBytes) -or [double]::IsInfinity($OutsideBytes)) { $OutsideBytes=0 }
    $state.OutsideBytes=$OutsideBytes; $state.PrinterCount=[Math]::Max(0,$PrinterCount)
}

# Fraction (0 to 1) of the outside-profile or printer work that is done.
function Set-SfsuWorkflowPart($Control,[ValidateSet('Outside','Printers')][string]$Part,[double]$Fraction) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $state=$Control.Workflow
    if ([double]::IsNaN($Fraction)) { return }
    $state[$Part]=[Math]::Max([double]$state[$Part],[Math]::Min(1.0,[Math]::Max(0.0,$Fraction)))
    Publish-SfsuWorkflowProgress $Control $Control.Message -1
}

# Points of the 5-99 range: printers get 2 each (at most 10). Outside data
# shares the rest with the profiles by bytes when profile sizes are known in
# bytes, and gets a fixed 10 otherwise; profiles always keep at least 5.
function Get-SfsuWorkflowShares($State,[double]$ProfileBytes) {
    $printers=0.0; if ($State.PrinterCount -gt 0) { $printers=[Math]::Min(10.0,2.0*$State.PrinterCount) }
    $rest=94.0-$printers; $outside=0.0
    if ($State.OutsideBytes -gt 0) {
        if ($State.WeightsAreBytes -and $ProfileBytes -gt 0) { $outside=$rest*$State.OutsideBytes/($ProfileBytes+$State.OutsideBytes) }
        else { $outside=10.0 }
        $outside=[Math]::Min($outside,$rest-5.0)
    }
    [pscustomobject]@{Profiles=($rest-$outside);Outside=$outside;Printers=$printers}
}

function Publish-SfsuWorkflowProgress($Control,[string]$Message,[int]$Percent=-1) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $state=$Control.Workflow; $total=0.0; $transfer=0.0; $verify=0.0
    for ($i=0;$i -lt $state.Weights.Count;$i++) {
        $total+=$state.Weights[$i]; $transfer+=$state.Weights[$i]*$state.Transfer[$i]; $verify+=$state.Weights[$i]*$state.Verify[$i]
    }
    $overall=0.0
    if ($state.Stage -ne 'Preparing' -and $total -gt 0) {
        # Within the profiles' share, copying and verifying keep their old ratio.
        $shares=Get-SfsuWorkflowShares $state $total
        if ($state.Operation -eq 'Backup') { $profiles=(85*$transfer/$total+9*$verify/$total)/94 }
        else { $profiles=(84*$transfer/$total+10*$verify/$total)/94 }
        $overall=5+$shares.Profiles*$profiles+$shares.Outside*$state.Outside+$shares.Printers*$state.Printers
    }
    # Native progress can reset or disappear. Never rewind the overall display;
    # only a successful terminal result may consume the final one percent.
    $state.Overall=[Math]::Max([double]$state.Overall,[Math]::Min(99.0,[double]$overall))
    if ($state.Outcome -in @('Completed','CompletedWithWarnings')) { $state.Overall=100.0 }
    $name=''; if ($state.Index -gt 0 -and $state.Index -le $state.Names.Count) { $name=$state.Names[$state.Index-1] }
    $Control.ProgressSnapshot=[pscustomobject]@{Message=$Message;Percent=$Percent;OverallPercent=$state.Overall;ProfileIndex=$state.Index;ProfileCount=$state.Names.Count;ProfileName=$name;Stage=$state.StageText;Outcome=$state.Outcome;WeightNote=$state.WeightNote}
}

function Set-SfsuWorkflowStage($Control,[string]$Stage,[int]$Index=0,[string]$Text='') {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $Control.Workflow.Stage=$Stage; $Control.Workflow.Index=$Index; $Control.Workflow.StageText=$Text
    $Control.Message=$Text; $Control.Percent=-1
    Publish-SfsuWorkflowProgress $Control $Text -1
}

function Update-SfsuWorkflowNativeProgress($Control,[string]$Message,[int]$Percent=-1) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $state=$Control.Workflow
    if ($Percent -ge 0 -and $state.Index -gt 0 -and $state.Index -le $state.Names.Count -and $state.Stage -in @('Transfer','Verify')) {
        $values=$state[$state.Stage]; $i=$state.Index-1
        $values[$i]=[Math]::Max($values[$i],[Math]::Min(100,$Percent)/100.0)
    }
    Publish-SfsuWorkflowProgress $Control $Message $Percent
}

function Complete-SfsuWorkflowStage($Control) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    Update-SfsuWorkflowNativeProgress $Control $Control.Workflow.StageText 100
}

function Complete-SfsuWorkflowProgress($Control,[string]$Outcome) {
    if (-not $Control -or -not $Control.ContainsKey('Workflow')) { return }
    $Control.Workflow.Outcome=$Outcome
    Publish-SfsuWorkflowProgress $Control $Control.Message $Control.Percent
}

Export-ModuleMember -Function Initialize-SfsuWorkflowProgress,Set-SfsuWorkflowWeights,Set-SfsuWorkflowExtras,Set-SfsuWorkflowPart,Set-SfsuWorkflowStage,Update-SfsuWorkflowNativeProgress,Complete-SfsuWorkflowStage,Complete-SfsuWorkflowProgress
