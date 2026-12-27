[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Pester shares BeforeAll variables with the tests')]
param()

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'ComplianceStubs.psm1') -Force
    Import-Module "$PSScriptRoot/../LabelHelpers.psm1" -Force
    Mock Write-Host -ModuleName LabelHelpers { }

    function Get-SavedLog {
        $path = "$TestDrive/logs/log.txt"
        Save-Log -Path $path
        Get-Content -Path $path -Raw
    }
}

Describe 'ConvertTo-LabelExportObject' {
    BeforeAll {
        $parentGuid = [guid]::NewGuid()
        $names = @{ $parentGuid.ToString() = 'Confidential' }
    }

    It 'gives a sub-label a Parent\Child path' {
        $label = [pscustomobject]@{ DisplayName = 'Staff'; ParentId = $parentGuid; Guid = [guid]::NewGuid() }

        $result = $label | ConvertTo-LabelExportObject -GuidToDisplayName $names

        $result._LabelPath | Should -BeExactly 'Confidential\Staff'
        $result.ParentLabelDisplayName | Should -BeExactly 'Confidential'
    }

    It 'treats an empty GUID as no parent' {
        $label = [pscustomobject]@{ DisplayName = 'Public'; ParentId = [guid]::Empty; Guid = [guid]::NewGuid() }

        $result = $label | ConvertTo-LabelExportObject -GuidToDisplayName $names

        $result._LabelPath | Should -BeExactly 'Public'
        $result.ParentLabelDisplayName | Should -BeNullOrEmpty
    }

    It 'warns when the parent is not in the export' {
        $missing = [guid]::NewGuid()
        $label = [pscustomobject]@{ DisplayName = 'Orphan'; ParentId = $missing; Guid = [guid]::NewGuid() }

        $null = $label | ConvertTo-LabelExportObject -GuidToDisplayName $names

        Get-SavedLog | Should -Match "\[WARN\] Could not resolve ParentId $missing for label 'Orphan'"
    }
}

Describe 'ConvertTo-PolicyExportObject' {
    It 'resolves labels by GUID, then by name, and marks what it cannot resolve' {
        $policy = [pscustomobject]@{ Name = 'Global'; Guid = [guid]::NewGuid(); Labels = @('guid-1', 'public', 'gone') }

        $result = $policy | ConvertTo-PolicyExportObject -GuidToLabelPath @{ 'guid-1' = 'Confidential\Staff' } -NameToLabelPath @{ public = 'Public' }

        $result.LabelPaths | Should -Be @('Confidential\Staff', 'Public', 'UNRESOLVED:gone')
    }
}

Describe 'Build-NewLabelParameters' {
    It 'leaves out markings that are disabled, even when they have text' {
        $label = [pscustomobject]@{
            DisplayName = 'Public'; Name = 'public'; Tooltip = 'tip'; HeaderEnabled = $false; HeaderText = 'old'
        }

        $result = Build-NewLabelParameters -LabelData $label

        $result.Keys | Sort-Object | Should -Be @('DisplayName', 'Name', 'Tooltip')
    }

    Context 'Encryption' {
        BeforeAll {
            $encrypted = [pscustomobject]@{
                DisplayName = 'Secret'; Name = 'secret'; Tooltip = 'tip'; _HasEncryption = $true; EncryptionEnabled = $true
                EncryptionProtectionType = 'Template'; EncryptionOfflineAccessDays = 0; EncryptionPromptUser = $false
            }
        }

        It 'keeps zero and false, which are real settings' {
            $result = Build-NewLabelParameters -LabelData $encrypted

            $result.EncryptionEnabled | Should -BeTrue
            $result.EncryptionProtectionType | Should -Be 'Template'
            $result.EncryptionOfflineAccessDays | Should -BeExactly 0
            $result.EncryptionPromptUser | Should -BeExactly $false
        }

        It 'drops every encryption setting with -SkipEncryption and says so' {
            $result = Build-NewLabelParameters -LabelData $encrypted -SkipEncryption

            $result.Keys -like 'Encryption*' | Should -BeNullOrEmpty
            Get-SavedLog | Should -Match "Skipping encryption for 'Secret'"
        }
    }
}

Describe 'Build-NewLabelPolicyParameters' {
    It 'uses the target GUIDs and flags scoping for manual remapping' {
        $policy = [pscustomobject]@{ Name = 'Global'; LabelPaths = @('Public'); ExchangeLocation = @('hr@contoso.com') }

        $result = Build-NewLabelPolicyParameters -PolicyData $policy -LabelPathToGuid @{ Public = 'guid-9' }

        $result.Labels | Should -Be @('guid-9')
        $result.Keys | Should -Not -Contain 'ExchangeLocation'
        Get-SavedLog | Should -Match 'needs manual remapping: hr@contoso.com'
    }

    It 'returns no parameters if any requested label is unresolved' {
        $policy = [pscustomobject]@{ Name = 'Global'; LabelPaths = @('Public', 'UNRESOLVED:x', 'Missing', $null) }

        $result = Build-NewLabelPolicyParameters -PolicyData $policy -LabelPathToGuid @{ Public = 'guid-9' }

        $result | Should -BeNullOrEmpty
        Get-SavedLog | Should -Match "DEFER policy 'Global'.*UNRESOLVED:x, Missing, <empty>"
    }

    It 'keeps an intentionally empty label list' {
        $policy = [pscustomobject]@{ Name = 'Empty'; LabelPaths = @() }

        $result = Build-NewLabelPolicyParameters -PolicyData $policy

        $result.Name | Should -Be 'Empty'
        $result.Keys | Should -Contain 'Labels'
        $result.Labels.Count | Should -Be 0
    }
}

Describe 'Connect-ComplianceTenant' {
    It 'stops when the account can connect but not read labels' {
        Set-StubTenant
        Mock Get-Label -ModuleName LabelHelpers { throw 'access denied' }

        { Connect-ComplianceTenant -UserPrincipalName 'admin@contoso.com' } | Should -Throw '*Compliance Administrator*'
    }
}
