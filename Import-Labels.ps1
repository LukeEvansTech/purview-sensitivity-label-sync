#Requires -Version 7.0

<#
.SYNOPSIS
    Imports sensitivity labels and label policies into an M365 tenant from exported JSON files.

.DESCRIPTION
    Exits with 1 when an object could not be created or its advanced settings could not be
    applied, and with 0 otherwise. Run the import again to retry: objects that are still
    waiting for their advanced settings are listed in import-pending.json.

.PARAMETER UserPrincipalName
    UPN of a Compliance Administrator in the target tenant.

.PARAMETER InputDir
    Directory containing labels.json and label-policies.json. Defaults to .\export.

.PARAMETER SkipEncryption
    Skip encryption settings when creating labels (RMS keys/templates don't transfer between tenants).

.PARAMETER SkipPolicies
    Skip importing label policies.

.PARAMETER WhatIf
    Preview changes without creating anything in the target tenant.

.EXAMPLE
    .\Import-Labels.ps1 -UserPrincipalName admin@fabrikam.com -WhatIf
    .\Import-Labels.ps1 -UserPrincipalName admin@fabrikam.com -SkipEncryption
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$UserPrincipalName,

    [string]$InputDir = (Join-Path $PSScriptRoot 'export'),

    [switch]$SkipEncryption,

    [switch]$SkipPolicies
)

$ErrorActionPreference = 'Stop'

# Import shared module
Import-Module (Join-Path $PSScriptRoot 'LabelHelpers.psm1') -Force

Write-Log "=== Sensitivity Label Import ===" -Level INFO
Write-Log "Input directory: $InputDir" -Level INFO
if ($WhatIfPreference) { Write-Log "*** WhatIf mode - no changes will be made ***" -Level WARN }
if ($SkipEncryption)   { Write-Log "Encryption settings will be skipped" -Level WARN }
if ($SkipPolicies)     { Write-Log "Policy import will be skipped" -Level WARN }

# Validate input files
$labelsPath   = Join-Path $InputDir 'labels.json'
$policiesPath = Join-Path $InputDir 'label-policies.json'

if (-not (Test-Path $labelsPath)) {
    Write-Log "Labels file not found: $labelsPath" -Level ERROR
    throw "Labels file not found: $labelsPath"
}

# @() keeps a single object countable. An export of nothing is an empty file, which
# ConvertFrom-Json rejects, so filter it out rather than import one null label.
$labelData = @(Get-Content -Path $labelsPath -Raw | Where-Object { $_ } | ConvertFrom-Json)

Write-Log "Loaded $($labelData.Count) label(s) from $labelsPath" -Level INFO

# Objects this script creates whose advanced settings are not applied yet. An entry is written
# before the object is created and gets its GUID afterwards. Only a matching GUID allows a retry,
# so an object that was there before, or one in another tenant, is never touched.
$tenant = ($UserPrincipalName -split '@')[-1]
$pendingPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath((Join-Path $InputDir 'import-pending.json'))
$pending = [System.Collections.Generic.List[object]]::new()
if (-not $WhatIfPreference -and (Test-Path -LiteralPath $pendingPath)) {
    Get-Content -LiteralPath $pendingPath -Raw | Where-Object { $_ } | ConvertFrom-Json |
        ForEach-Object { $pending.Add($_) }
}
$incomplete = [System.Collections.Generic.List[string]]::new()
$deferred = 0
$pendingUnsaved = $false

function Save-PendingSetting {
    try {
        # Write first, also when nothing is left: a file that cannot be removed then lists nothing.
        # Replace the file in one step, so a failed write does not lose the earlier list.
        # Move-Item -Force deletes the old file first.
        ConvertTo-Json -InputObject $pending.ToArray() | Set-Content -LiteralPath "$pendingPath.tmp" -Encoding utf8
        [IO.File]::Move("$pendingPath.tmp", $pendingPath, $true)
        if ($pending.Count -eq 0) { Remove-Item -LiteralPath $pendingPath }
        $script:pendingUnsaved = $false
    }
    catch {
        Write-Log "  Could not update $pendingPath : $_" -Level ERROR
        $script:pendingUnsaved = $true
    }
}

function Find-PendingSetting {
    param([string]$Kind, [string]$Guid)
    if ($Guid) { $pending | Where-Object { $_.Kind -eq $Kind -and "$($_.Guid)" -eq $Guid } }
}

# An entry without a GUID: the creation was started, but its result is not known. Without -Tenant
# it finds those of any tenant, because one tenant can have administrators in several domains.
function Find-PendingCreation {
    param([string]$Kind, [string]$Name, [string]$Tenant = '*')
    $pending | Where-Object { $_.Kind -eq $Kind -and $_.Name -eq $Name -and $_.Tenant -like $Tenant -and -not $_.Guid } |
        Select-Object -First 1
}

function Add-PendingCreation {
    param([string]$Kind, [string]$Name, [object]$Settings)
    if (-not $Settings -or @($Settings.PSObject.Properties).Count -eq 0) { return }
    if (Find-PendingCreation -Kind $Kind -Name $Name -Tenant $tenant) { return }
    $entry = [pscustomobject]@{ Kind = $Kind; Name = $Name; Tenant = $tenant; Guid = '' }
    $pending.Add($entry)
    Save-PendingSetting
    if ($pendingUnsaved) {
        $null = $pending.Remove($entry)
        throw "Not created, because $pendingPath could not be updated"
    }
}

# For a New-Label call that succeeded without returning the label.
function Get-CreatedLabel {
    param([string]$DisplayName, [string]$InternalName, [string]$ParentId = [Guid]::Empty)
    $found = @(Get-Label -ErrorAction Stop | Where-Object {
            $_.DisplayName -eq $DisplayName -and $_.Name -eq $InternalName -and [string]($_.ParentId ? $_.ParentId : [Guid]::Empty) -eq $ParentId
        })
    if ($found.Count -ne 1) { throw "New-Label returned nothing and $($found.Count) matching labels were found" }
    $found[0]
}

function Resume-AdvancedSetting {
    param([string]$Kind, [string]$Name, [string]$Guid, [object]$Settings, [string]$Description)
    if (Find-PendingSetting -Kind $Kind -Guid $Guid) {
        Write-Log "Retrying advanced settings of $Description..." -Level INFO
        Sync-AdvancedSetting -Kind $Kind -Name $Name -Guid $Guid -Settings $Settings
    } elseif ($entry = (Find-PendingCreation -Kind $Kind -Name $Name -Tenant $tenant) ?? (Find-PendingCreation -Kind $Kind -Name $Name)) {
        Write-Log "NOT CHANGED: $Description exists, but an earlier run for $($entry.Tenant) did not confirm that it created it. If it did, set Guid to '$Guid' for '$Name' (tenant $($entry.Tenant)) in $pendingPath. If not, remove that entry. Then run the import again." -Level ERROR
        $incomplete.Add("unconfirmed $Description")
    } else {
        Write-Log "SKIP $Description - already exists in target tenant" -Level SKIP
    }
}

# Applies AdvancedSettings in a separate call, because New-Label and New-LabelPolicy do not
# support them. Add-PendingCreation has recorded the object, so an interrupted run can be picked up.
function Sync-AdvancedSetting {
    param([string]$Kind, [string]$Name, [string]$Guid, [object]$Settings)

    $advSettings = @{}
    if ($Settings) {
        foreach ($prop in $Settings.PSObject.Properties) { $advSettings[$prop.Name] = $prop.Value }
    }
    $entry = (Find-PendingSetting -Kind $Kind -Guid $Guid) ?? (Find-PendingCreation -Kind $Kind -Name $Name -Tenant $tenant)
    if ($advSettings.Count -gt 0) {
        if ("$($entry.Guid)" -ne $Guid) {
            $entry.Guid = $Guid
            Save-PendingSetting
        }
        try {
            # Module functions do not see this script's $ErrorActionPreference.
            if ($Kind -eq 'Label') {
                Set-Label -Identity $Guid -AdvancedSettings $advSettings -ErrorAction Stop
            } else {
                Set-LabelPolicy -Identity $Name -AdvancedSettings $advSettings -ErrorAction Stop
            }
        }
        catch {
            Write-Log "  FAILED to apply advanced settings to $($Kind.ToLower()) '$Name': $_" -Level ERROR
            $incomplete.Add("advanced settings of $($Kind.ToLower()) '$Name'")
            return
        }
        Write-Log "  Applied $($advSettings.Count) advanced setting(s) to $($Kind.ToLower()) '$Name'" -Level SUCCESS
    }
    if ($entry) {
        $null = $pending.Remove($entry)
        Save-PendingSetting
    }
}

# Connect to target tenant
if (-not $WhatIfPreference) {
    # Without the list, a later run would skip an object whose settings were not applied.
    Save-PendingSetting
    if ($pendingUnsaved) { throw "Cannot update $pendingPath. Nothing was imported." }
    Connect-ComplianceTenant -UserPrincipalName $UserPrincipalName
}

# Get existing labels in target tenant for idempotency
# Key by _LabelPath (Parent\Child) to handle duplicate DisplayNames across parents
$existingLabelsByPath = @{}
$targetLabelPathToGuid = @{}
$targetParentDnToGuid = @{}  # parent DisplayName -> GUID
if (-not $WhatIfPreference) {
    $targetLabels = Get-Label
    # First pass: index parents
    $guidToDn = @{}
    foreach ($lbl in $targetLabels) {
        $guidToDn[$lbl.Guid.ToString()] = $lbl.DisplayName
    }
    foreach ($lbl in $targetLabels) {
        $parentDn = $null
        if ($lbl.ParentId -and $lbl.ParentId -ne [Guid]::Empty) {
            $parentDn = $guidToDn[$lbl.ParentId.ToString()]
        }
        $path = if ($parentDn) { "$parentDn\$($lbl.DisplayName)" } else { $lbl.DisplayName }
        $existingLabelsByPath[$path] = $lbl
        $targetLabelPathToGuid[$path] = $lbl.Guid.ToString()
        if (-not $parentDn) {
            $targetParentDnToGuid[$lbl.DisplayName] = $lbl.Guid.ToString()
        }
    }
    Write-Log "Target tenant has $($existingLabelsByPath.Count) existing label(s)." -Level INFO
}

# Separate parents and children
$parentData = $labelData | Where-Object { -not $_.ParentLabelDisplayName }
$childData  = $labelData | Where-Object { $_.ParentLabelDisplayName }

# --- Phase 1: Parent Labels ---
Write-Log "`n--- Phase 1: Parent Labels ($($parentData.Count)) ---" -Level INFO

foreach ($label in $parentData) {
    $dn = $label.DisplayName
    $path = $label._LabelPath

    if ($existingLabelsByPath.ContainsKey($path)) {
        $guid = [string]$existingLabelsByPath[$path].Guid
        Resume-AdvancedSetting -Kind Label -Name $path -Guid $guid -Settings $label.AdvancedSettings -Description "parent label '$dn'"
        continue
    }

    $params = Build-NewLabelParameters -LabelData $label -SkipEncryption:$SkipEncryption

    if ($WhatIfPreference) {
        # Stand-in GUIDs, so the sub-label and policy previews can find this label
        $targetParentDnToGuid[$dn] = $targetLabelPathToGuid[$path] = [Guid]::Empty.ToString()
        Write-Log "WHATIF: Would create parent label '$dn'" -Level INFO
        Write-Log "  Parameters: $($params.Keys -join ', ')" -Level INFO
        continue
    }

    Write-Log "Creating parent label '$dn'..." -Level INFO
    try {
        Add-PendingCreation -Kind Label -Name $path -Settings $label.AdvancedSettings
        $newLabel = New-Label @params -ErrorAction Stop
        if (-not $newLabel) { $newLabel = Get-CreatedLabel -DisplayName $dn -InternalName $label.Name }
        $targetLabelPathToGuid[$path] = $newLabel.Guid.ToString()
        $targetParentDnToGuid[$dn] = $newLabel.Guid.ToString()
        $existingLabelsByPath[$path] = $newLabel
        Write-Log "  Created '$dn' (GUID: $($newLabel.Guid))" -Level SUCCESS
    }
    catch {
        Write-Log "  FAILED to create parent label '$dn': $_" -Level ERROR
        $incomplete.Add("parent label '$dn'")
        continue
    }
    Sync-AdvancedSetting -Kind Label -Name $path -Guid $newLabel.Guid -Settings $label.AdvancedSettings
}

# --- Phase 2: Sub-Labels ---
Write-Log "`n--- Phase 2: Sub-Labels ($($childData.Count)) ---" -Level INFO

foreach ($label in $childData) {
    $dn = $label.DisplayName
    $parentDn = $label.ParentLabelDisplayName
    $path = $label._LabelPath

    if ($existingLabelsByPath.ContainsKey($path)) {
        $guid = [string]$existingLabelsByPath[$path].Guid
        Resume-AdvancedSetting -Kind Label -Name $path -Guid $guid -Settings $label.AdvancedSettings -Description "sub-label '$path'"
        continue
    }

    # Resolve parent GUID in target tenant
    $parentGuid = $targetParentDnToGuid[$parentDn]
    if (-not $parentGuid) {
        Write-Log "  SKIP sub-label '$path' - parent '$parentDn' not found in target tenant" -Level ERROR
        $incomplete.Add("sub-label '$path'")
        continue
    }

    $params = Build-NewLabelParameters -LabelData $label -SkipEncryption:$SkipEncryption -ParentId $parentGuid

    if ($WhatIfPreference) {
        $targetLabelPathToGuid[$path] = [Guid]::Empty.ToString()
        Write-Log "WHATIF: Would create sub-label '$path'" -Level INFO
        Write-Log "  Parameters: $($params.Keys -join ', ')" -Level INFO
        continue
    }

    Write-Log "Creating sub-label '$path'..." -Level INFO
    try {
        Add-PendingCreation -Kind Label -Name $path -Settings $label.AdvancedSettings
        $newLabel = New-Label @params -ErrorAction Stop
        if (-not $newLabel) { $newLabel = Get-CreatedLabel -DisplayName $dn -InternalName $label.Name -ParentId $parentGuid }
        $targetLabelPathToGuid[$path] = $newLabel.Guid.ToString()
        $existingLabelsByPath[$path] = $newLabel
        Write-Log "  Created '$path' (GUID: $($newLabel.Guid))" -Level SUCCESS
    }
    catch {
        Write-Log "  FAILED to create sub-label '$path': $_" -Level ERROR
        $incomplete.Add("sub-label '$path'")
        continue
    }
    Sync-AdvancedSetting -Kind Label -Name $path -Guid $newLabel.Guid -Settings $label.AdvancedSettings
}

# --- Phase 3: Policies ---
$policyData = @()
if ($SkipPolicies) {
    Write-Log "`n--- Phase 3: Policies - SKIPPED ---" -Level WARN
}
else {
    if (-not (Test-Path $policiesPath)) {
        Write-Log "Policies file not found: $policiesPath - skipping policy import" -Level WARN
    }
    else {
        $policyData = @(Get-Content -Path $policiesPath -Raw | Where-Object { $_ } | ConvertFrom-Json)

        Write-Log "`n--- Phase 3: Policies ($($policyData.Count)) ---" -Level INFO

        # Get existing policies for idempotency
        $existingPolicies = @{}
        if (-not $WhatIfPreference) {
            $targetPolicies = Get-LabelPolicy
            foreach ($pol in $targetPolicies) {
                $existingPolicies[$pol.Name] = $pol
            }
        }

        foreach ($policy in $policyData) {
            $pName = $policy.Name

            if ($existingPolicies.ContainsKey($pName)) {
                $guid = [string]$existingPolicies[$pName].Guid
                Resume-AdvancedSetting -Kind Policy -Name $pName -Guid $guid -Settings $policy.AdvancedSettings -Description "policy '$pName'"
                continue
            }

            $params = Build-NewLabelPolicyParameters -PolicyData $policy -LabelPathToGuid $targetLabelPathToGuid -Preview:$WhatIfPreference
            if ($null -eq $params) {
                $deferred++
                continue
            }

            if ($WhatIfPreference) {
                Write-Log "WHATIF: Would create policy '$pName'" -Level INFO
                Write-Log "  Labels: $($policy.LabelPaths -join ', ')" -Level INFO
                continue
            }

            Write-Log "Creating policy '$pName'..." -Level INFO
            try {
                Add-PendingCreation -Kind Policy -Name $pName -Settings $policy.AdvancedSettings
                $newPolicy = New-LabelPolicy @params -ErrorAction Stop
                Write-Log "  Created policy '$pName'" -Level SUCCESS
            }
            catch {
                Write-Log "  FAILED to create policy '$pName': $_" -Level ERROR
                $incomplete.Add("policy '$pName'")
                continue
            }
            $guid = [string]$newPolicy.Guid
            if (-not $guid) {
                $guid = try { [string](Get-LabelPolicy | Where-Object Name -EQ $pName).Guid } catch { '' }
            }
            Sync-AdvancedSetting -Kind Policy -Name $pName -Guid $guid -Settings $policy.AdvancedSettings
        }
    }
}

# Pending objects that this run did not look at
foreach ($entry in $pending) {
    if ($entry.Name -notin ($entry.Kind -eq 'Label' ? $labelData._LabelPath : $policyData.Name)) {
        $incomplete.Add("skipped pending $($entry.Kind.ToLower()) '$($entry.Name)'")
    }
}

# Log the outcome before saving, so the file has it too
if ($deferred -gt 0) {
    Write-Log "`n$deferred policy(ies) deferred - see the DEFER entries above." -Level WARN
}
if ($pendingUnsaved) { $incomplete.Add('update of import-pending.json') }
if ($incomplete.Count -gt 0) {
    Write-Log "`nImport incomplete: $($incomplete -join ', '). Correct the cause and run the import again." -Level ERROR
} else {
    Write-Log "`nImport complete." -Level SUCCESS
}

$logPath = Join-Path $InputDir 'import-log.txt'
Save-Log -Path $logPath

if ($incomplete.Count -gt 0) { exit 1 } else { exit 0 }
