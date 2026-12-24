# Offline stand-ins for the Security & Compliance cmdlets the scripts call.
# The parameters are the documented ones, so a call the real cmdlet would
# reject fails here too: https://learn.microsoft.com/powershell/module/exchangepowershell/new-label
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Copies the shape of the real cmdlets')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'Copies the shape of the real cmdlets')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSProvideCommentHelp', '', Justification = 'Copies the shape of the real cmdlets')]
param()

$script:Calls = [System.Collections.Generic.List[pscustomobject]]::new()
$script:Created = [System.Collections.Generic.List[pscustomobject]]::new()
$script:Labels = @()
$script:Policies = @()
$script:FailOn = @()

# Sets what the tenant holds, and the label DisplayNames New-Label refuses.
function Set-StubTenant {
    param([object[]]$Label = @(), [object[]]$Policy = @(), [string[]]$FailOn = @())
    $script:Calls.Clear()
    $script:Created.Clear()
    $script:Labels = $Label
    $script:Policies = $Policy
    $script:FailOn = $FailOn
}

# Returns the bound parameters of each call to one cmdlet.
function Get-StubCall {
    param([Parameter(Mandatory)][string]$Name)
    $script:Calls | Where-Object Name -EQ $Name | ForEach-Object Bound
}

# Returns the labels New-Label made, in order.
function Get-StubCreatedLabel { $script:Created }

function Add-StubCall {
    param([string]$Name, [System.Collections.IDictionary]$Bound)
    $script:Calls.Add([pscustomobject]@{ Name = $Name; Bound = @{} + $Bound })
}

function Connect-IPPSSession {
    [CmdletBinding()]
    param([string]$UserPrincipalName)
    Add-StubCall 'Connect-IPPSSession' $PSBoundParameters
}

function Get-Label {
    [CmdletBinding()]
    param([switch]$IncludeDetailedLabelActions)
    Add-StubCall 'Get-Label' $PSBoundParameters
    $script:Labels
}

function Get-LabelPolicy {
    [CmdletBinding()]
    param()
    $script:Policies
}

function New-Label {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$Tooltip,
        [string]$Comment,
        [object]$ContentType,
        [string]$ParentId,
        [bool]$ApplyContentMarkingHeaderEnabled,
        [string]$ApplyContentMarkingHeaderText,
        [string]$ApplyContentMarkingHeaderFontName,
        [int]$ApplyContentMarkingHeaderFontSize,
        [string]$ApplyContentMarkingHeaderFontColor,
        [string]$ApplyContentMarkingHeaderAlignment,
        [bool]$ApplyContentMarkingFooterEnabled,
        [string]$ApplyContentMarkingFooterText,
        [string]$ApplyContentMarkingFooterFontName,
        [int]$ApplyContentMarkingFooterFontSize,
        [string]$ApplyContentMarkingFooterFontColor,
        [string]$ApplyContentMarkingFooterAlignment,
        [bool]$ApplyWaterMarkingEnabled,
        [string]$ApplyWaterMarkingText,
        [string]$ApplyWaterMarkingFontName,
        [int]$ApplyWaterMarkingFontSize,
        [string]$ApplyWaterMarkingFontColor,
        [string]$ApplyWaterMarkingLayout,
        [bool]$EncryptionEnabled,
        [string]$EncryptionProtectionType,
        [bool]$EncryptionDoNotForward,
        [bool]$EncryptionEncryptOnly,
        [object]$EncryptionRightsDefinitions,
        [string]$EncryptionContentExpiredOnDateInDaysOrNever,
        [int]$EncryptionOfflineAccessDays,
        [bool]$EncryptionPromptUser
    )
    Add-StubCall 'New-Label' $PSBoundParameters
    if ($DisplayName -in $script:FailOn) { throw "New-Label refused '$DisplayName'" }
    $script:Created.Add([pscustomobject]@{ Guid = [guid]::NewGuid(); DisplayName = $DisplayName; ParentId = $ParentId })
    $script:Created[-1]
}

function Set-Label {
    [CmdletBinding()]
    param([string]$Identity, [hashtable]$AdvancedSettings)
    Add-StubCall 'Set-Label' $PSBoundParameters
}

function New-LabelPolicy {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Labels, [string]$Comment)
    Add-StubCall 'New-LabelPolicy' $PSBoundParameters
}

function Set-LabelPolicy {
    [CmdletBinding()]
    param([string]$Identity, [hashtable]$AdvancedSettings)
    Add-StubCall 'Set-LabelPolicy' $PSBoundParameters
}

Export-ModuleMember -Function '*-Stub*', 'Connect-IPPSSession', '*-Label', '*-LabelPolicy'
