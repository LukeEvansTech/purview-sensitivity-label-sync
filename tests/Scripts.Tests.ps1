BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'ComplianceStubs.psm1') -Force
    $exportScript = Join-Path $PSScriptRoot '..' 'Export-Labels.ps1'
    $importScript = Join-Path $PSScriptRoot '..' 'Import-Labels.ps1'

    function New-TenantLabel {
        param([string]$DisplayName, [object]$ParentId = [guid]::Empty, [int]$Priority = 0, [hashtable]$Extra = @{})
        [pscustomobject](@{
                DisplayName = $DisplayName; Name = "name-$DisplayName"; Tooltip = 'tip'
                Guid = [guid]::NewGuid(); ParentId = $ParentId; Priority = $Priority
            } + $Extra)
    }

    function Invoke-Export {
        param([string]$Path)
        & $exportScript -UserPrincipalName 'admin@source.example' -OutputDir $Path 6> $null
    }

    function Invoke-Import {
        param([string]$Path, [hashtable]$Option = @{})
        & $importScript -UserPrincipalName 'admin@target.example' -InputDir $Path @Option 6> $null
        Get-Content -Path (Join-Path $Path 'import-log.txt') -Raw
    }
}

Describe 'Export then import' {
    BeforeAll {
        $parentA = New-TenantLabel 'Confidential' -Priority 1 -Extra @{ AdvancedSettings = @{ color = '#FF0000' } }
        $parentB = New-TenantLabel 'Internal' -Priority 0
        $childA = New-TenantLabel 'Staff' -ParentId $parentA.Guid -Priority 2
        $childB = New-TenantLabel 'Staff' -ParentId $parentB.Guid -Priority 3
        $policy = [pscustomobject]@{
            Name = 'Global'; Guid = [guid]::NewGuid(); Labels = @($childB.Guid, 'name-Confidential'); ExchangeLocation = 'All'
        }
        $folder = Join-Path $TestDrive 'full'
        Set-StubTenant -Label $childA, $parentA, $childB, $parentB -Policy $policy
        Invoke-Export -Path $folder
    }

    It 'exports parents before sub-labels, each group by priority' {
        $labels = Get-Content -Path (Join-Path $folder 'labels.json') -Raw | ConvertFrom-Json

        $labels._LabelPath | Should -Be @('Internal', 'Confidential', 'Confidential\Staff', 'Internal\Staff')
    }

    It 'creates each sub-label under its own parent in the target tenant' {
        Set-StubTenant
        $null = Invoke-Import -Path $folder

        $created = @(Get-StubCall 'New-Label')
        $created.DisplayName | Should -Be @('Internal', 'Confidential', 'Staff', 'Staff')
        $created[2].ParentId | Should -Not -Be $created[3].ParentId
        $created.ParentId | Should -Not -Contain $parentA.Guid.ToString()
    }

    It 'applies advanced settings after creating the label' {
        Set-StubTenant
        $null = Invoke-Import -Path $folder

        $applied = @(Get-StubCall 'Set-Label')
        $applied.Count | Should -Be 1
        $applied[0].AdvancedSettings.color | Should -Be '#FF0000'
    }

    It 'points the policy at the labels it just created' {
        Set-StubTenant
        $null = Invoke-Import -Path $folder

        $labels = (Get-StubCall 'New-LabelPolicy').Labels
        $labels.Count | Should -Be 2
        $labels | Should -Not -Contain $childB.Guid.ToString()
    }

    It 'creates nothing when everything already exists' {
        Set-StubTenant -Label $parentA, $parentB, $childA, $childB -Policy $policy
        $log = Invoke-Import -Path $folder

        Get-StubCall 'New-Label' | Should -BeNullOrEmpty
        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
        ([regex]::Matches($log, '\[SKIP\]')).Count | Should -Be 5
    }

    It 'carries on after a label fails, but skips the sub-labels of a failed parent' {
        Set-StubTenant -FailOn 'Confidential'
        $log = Invoke-Import -Path $folder

        @(Get-StubCall 'New-Label').DisplayName | Should -Be @('Internal', 'Confidential', 'Staff')
        $log | Should -Match "FAILED to create parent label 'Confidential'"
        $log | Should -Match "parent 'Confidential' not found"
    }

    It 'changes nothing and does not connect with -WhatIf' {
        Set-StubTenant
        $null = Invoke-Import -Path $folder -Option @{ WhatIf = $true }

        foreach ($cmdlet in 'Connect-IPPSSession', 'New-Label', 'Set-Label', 'New-LabelPolicy', 'Set-LabelPolicy') {
            Get-StubCall $cmdlet | Should -BeNullOrEmpty -Because "$cmdlet must not run"
        }
    }

    It 'leaves policies alone with -SkipPolicies' {
        Set-StubTenant
        $null = Invoke-Import -Path $folder -Option @{ SkipPolicies = $true }

        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
    }
}

Describe 'Export' {
    It 'asks for the detailed actions, without which markings come back empty' {
        Set-StubTenant -Label (New-TenantLabel 'Public')
        Invoke-Export -Path (Join-Path $TestDrive 'detail')

        @(Get-StubCall 'Get-Label' | Where-Object IncludeDetailedLabelActions).Count | Should -Be 1
    }
}

Describe 'Import' {
    It 'handles a file with a single label' {
        $folder = Join-Path $TestDrive 'single'
        Set-StubTenant -Label (New-TenantLabel 'Public')
        Invoke-Export -Path $folder
        Set-StubTenant
        $null = Invoke-Import -Path $folder -Option @{ SkipPolicies = $true }

        @(Get-StubCall 'New-Label').DisplayName | Should -Be 'Public'
    }

    It 'stops before connecting when labels.json is missing' {
        Set-StubTenant
        { Invoke-Import -Path (Join-Path $TestDrive 'nowhere') } | Should -Throw 'Labels file not found*'

        Get-StubCall 'Connect-IPPSSession' | Should -BeNullOrEmpty
    }
}

Describe 'Content marking' {
    It 'survives a round trip to a new tenant' {
        $marking = @{
            HeaderEnabled = $true; HeaderText = 'Top'; HeaderFontSize = 12; HeaderFontColor = '#000000'; HeaderAlignment = 'Left'
            FooterEnabled = $true; FooterText = 'Bottom'; FooterFontName = 'Calibri'
            WatermarkEnabled = $true; WatermarkText = 'Draft'; WatermarkLayout = 'Diagonal'
        }
        $folder = Join-Path $TestDrive 'marking'
        Set-StubTenant -Label (New-TenantLabel 'Marked' -Extra $marking)
        Invoke-Export -Path $folder
        Set-StubTenant
        $log = Invoke-Import -Path $folder -Option @{ SkipPolicies = $true }

        $log | Should -Not -Match 'FAILED'
        $created = Get-StubCall 'New-Label'
        $created.ApplyContentMarkingHeaderEnabled | Should -BeTrue
        $created.ApplyContentMarkingHeaderText | Should -Be 'Top'
        $created.ApplyContentMarkingHeaderFontSize | Should -Be 12
        $created.ApplyContentMarkingFooterText | Should -Be 'Bottom'
        $created.ApplyContentMarkingFooterFontName | Should -Be 'Calibri'
        $created.ApplyWaterMarkingText | Should -Be 'Draft'
        $created.ApplyWaterMarkingLayout | Should -Be 'Diagonal'
    }
}

Describe '-WhatIf preview' {
    It 'shows sub-labels and policies as they would be created' {
        $folder = Join-Path $TestDrive 'preview'
        $parent = New-TenantLabel 'Confidential'
        $child = New-TenantLabel 'Staff' -ParentId $parent.Guid
        Set-StubTenant -Label $parent, $child -Policy ([pscustomobject]@{ Name = 'Global'; Guid = [guid]::NewGuid(); Labels = @($child.Guid) })
        Invoke-Export -Path $folder
        $log = Invoke-Import -Path $folder -Option @{ WhatIf = $true }

        $log | Should -Match ([regex]::Escape("WHATIF: Would create sub-label 'Confidential\Staff'"))
        $log | Should -Match "WHATIF: Would create policy 'Global'"
        $log | Should -Not -Match 'not found in target tenant'
    }
}

Describe 'An export with nothing in it' {
    It 'imports labels when the source tenant had no policies' {
        $folder = Join-Path $TestDrive 'no-policies'
        Set-StubTenant -Label (New-TenantLabel 'Public')
        Invoke-Export -Path $folder
        Set-StubTenant
        $log = Invoke-Import -Path $folder

        @(Get-StubCall 'New-Label').DisplayName | Should -Be 'Public'
        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
        $log | Should -Match 'Phase 3: Policies \(0\)'
    }

    It 'imports nothing from <Name>' -ForEach @(
        @{ Name = 'an empty file'; Content = '' }
        @{ Name = 'an empty list'; Content = '[]' }
    ) {
        $folder = (New-Item -Path (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory).FullName
        Set-Content -Path (Join-Path $folder 'labels.json') -Value $Content -NoNewline
        Set-StubTenant
        $log = Invoke-Import -Path $folder

        Get-StubCall 'New-Label' | Should -BeNullOrEmpty
        $log | Should -Match 'Loaded 0 label'
    }
}
