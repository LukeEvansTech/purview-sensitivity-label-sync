BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'ComplianceStubs.psm1') -Force
    $exportScript = "$PSScriptRoot/../Export-Labels.ps1"
    $importScript = "$PSScriptRoot/../Import-Labels.ps1"

    function Get-FakeLabel {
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
        $parentA = Get-FakeLabel 'Confidential' -Priority 1 -Extra @{ AdvancedSettings = @{ color = '#FF0000' } }
        $parentB = Get-FakeLabel 'Internal' -Priority 0
        $childA = Get-FakeLabel 'Staff' -ParentId $parentA.Guid -Priority 2
        $childB = Get-FakeLabel 'Staff' -ParentId $parentB.Guid -Priority 3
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

        $internal, $confidential, $confidentialStaff, $internalStaff = Get-StubCreatedLabel
        $internal.DisplayName, $confidential.DisplayName | Should -Be @('Internal', 'Confidential')
        $confidentialStaff.ParentId | Should -Be $confidential.Guid
        $internalStaff.ParentId | Should -Be $internal.Guid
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

        $created = @(Get-StubCreatedLabel)
        (Get-StubCall 'New-LabelPolicy').Labels | Should -Be @($created[3].Guid, $created[1].Guid)
    }

    It 'creates nothing when everything already exists' {
        Set-StubTenant -Label $parentA, $parentB, $childA, $childB -Policy $policy
        $log = Invoke-Import -Path $folder

        Get-StubCall 'New-Label' | Should -BeNullOrEmpty
        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
        ([regex]::Matches($log, '\[SKIP\]')).Count | Should -Be 5
    }

    It 'skips the children of a failed parent and defers its policy until a successful retry' {
        Set-StubTenant -FailOn 'Confidential'
        $log = Invoke-Import -Path $folder

        @(Get-StubCall 'New-Label').DisplayName | Should -Be @('Internal', 'Confidential', 'Staff')
        $log | Should -Match "FAILED to create parent label 'Confidential'"
        $log | Should -Match "parent 'Confidential' not found"
        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
        $log | Should -Match "DEFER policy 'Global'.*Confidential"

        $internal, $internalStaff = Get-StubCreatedLabel
        Set-StubTenant -Label $internal, $internalStaff
        $null = Invoke-Import -Path $folder

        $confidential = @(Get-StubCreatedLabel)[0]
        $policies = @(Get-StubCall 'New-LabelPolicy')
        $policies.Count | Should -Be 1
        $policies[0].Name | Should -Be 'Global'
        $policies[0].Labels | Should -Be @($internalStaff.Guid, $confidential.Guid)
    }

    It 'reports every missing path when none of the policy labels can be created' {
        Set-StubTenant -FailOn 'Internal', 'Confidential'
        $log = Invoke-Import -Path $folder

        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
        $log | Should -Match "DEFER policy 'Global'.*Internal\\Staff, Confidential"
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

Describe 'Policies with unresolved source references' {
    BeforeAll {
        $folder = Join-Path $TestDrive 'unresolved'
        $public = Get-FakeLabel 'Public'
        $incomplete = [pscustomobject]@{
            Name = 'Incomplete'; Guid = [guid]::NewGuid(); Labels = @($public.Guid, 'gone')
            AdvancedSettings = @{ test = 'value' }
        }
        $complete = [pscustomobject]@{ Name = 'Complete'; Guid = [guid]::NewGuid(); Labels = @($public.Guid) }
        Set-StubTenant -Label $public -Policy $incomplete, $complete
        Invoke-Export -Path $folder
    }

    It 'defers only the incomplete policy and leaves its settings alone' {
        Set-StubTenant
        $log = Invoke-Import -Path $folder

        @(Get-StubCall 'New-LabelPolicy').Name | Should -Be 'Complete'
        Get-StubCall 'Set-LabelPolicy' | Should -BeNullOrEmpty
        $log | Should -Match "DEFER policy 'Incomplete'.*UNRESOLVED:gone"
    }

    It 'previews the missing reference and only proposes creating the complete policy' {
        Set-StubTenant
        $log = Invoke-Import -Path $folder -Option @{ WhatIf = $true }

        $log | Should -Match "WHATIF: Would defer policy 'Incomplete'.*UNRESOLVED:gone"
        $log | Should -Not -Match "Would create policy 'Incomplete'"
        $log | Should -Match "WHATIF: Would create policy 'Complete'"
        Get-StubCall 'Connect-IPPSSession' | Should -BeNullOrEmpty
        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
    }
}

Describe 'Advanced settings that could not be applied' {
    BeforeAll {
        $settings = @{ AdvancedSettings = @{ color = '#FF0000' } }
        $parent = Get-FakeLabel 'Confidential' -Extra $settings
        $child = Get-FakeLabel 'Staff' -ParentId $parent.Guid -Extra $settings
        $policy = [pscustomobject](@{ Name = 'Global'; Guid = [guid]::NewGuid(); Labels = @($child.Guid) } + $settings)
        $source = Join-Path $TestDrive 'settings-source'
        Set-StubTenant -Label $parent, $child -Policy $policy
        Invoke-Export -Path $source
    }

    BeforeEach {
        $folder = Join-Path $TestDrive ([guid]::NewGuid())
        Copy-Item -Path $source -Destination $folder -Recurse
        $script:pendingFile = Join-Path $folder 'import-pending.json'
    }

    It 'retries only the outstanding settings of a <Kind>' -ForEach @(
        @{ Kind = 'parent label'; Name = 'Confidential'; Cmdlet = 'Set-Label'; Entry = 'Confidential' }
        @{ Kind = 'sub-label'; Name = 'Staff'; Cmdlet = 'Set-Label'; Entry = 'Confidential\Staff' }
        @{ Kind = 'policy'; Name = 'Global'; Cmdlet = 'Set-LabelPolicy'; Entry = 'Global' }
    ) {
        Set-StubTenant -FailSettingsOn $Name
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match 'FAILED to apply advanced settings'
        $log | Should -Match 'Import incomplete'
        $log | Should -Not -Match 'Import complete'
        @(Get-StubCall 'New-Label').Count | Should -Be 2
        @(Get-StubCall 'New-LabelPolicy').Count | Should -Be 1

        $labels = @(Get-StubCreatedLabel)
        $policies = @(Get-StubCreatedPolicy)
        $target = @($labels | Where-Object DisplayName -EQ $Name) + @($policies | Where-Object Name -EQ $Name)
        $saved = @(Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json)
        $saved.Name | Should -Be $Entry
        $saved.Guid | Should -Be "$($target[0].Guid)"

        # Still refused: the entry stays.
        Set-StubTenant -Label $labels -Policy $policies -FailSettingsOn $Name
        $null = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        @(Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json).Count | Should -Be 1

        Set-StubTenant -Label $labels -Policy $policies
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 0
        $log | Should -Match 'Import complete'
        Get-StubCall 'New-Label' | Should -BeNullOrEmpty
        Get-StubCall 'New-LabelPolicy' | Should -BeNullOrEmpty
        $applied = @(Get-StubCall 'Set-Label') + @(Get-StubCall 'Set-LabelPolicy')
        $applied.Count | Should -Be 1
        $applied[0].AdvancedSettings.color | Should -Be '#FF0000'
        @(Get-StubCall $Cmdlet).Count | Should -Be 1
        $pendingFile | Should -Not -Exist

        # Nothing is outstanding any more.
        Set-StubTenant -Label $labels -Policy $policies
        $null = Invoke-Import -Path $folder
        Get-StubCall $Cmdlet | Should -BeNullOrEmpty
    }

    It 'leaves an object with the same name but another GUID alone' {
        Set-StubTenant -FailSettingsOn 'Confidential', 'Global'
        $null = Invoke-Import -Path $folder
        $before = Get-Content -LiteralPath $pendingFile -Raw

        Set-StubTenant -Label $parent, $child -Policy $policy
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 0
        Get-StubCall 'Set-Label' | Should -BeNullOrEmpty
        Get-StubCall 'Set-LabelPolicy' | Should -BeNullOrEmpty
        ([regex]::Matches($log, '\[SKIP\]')).Count | Should -Be 3
        Get-Content -LiteralPath $pendingFile -Raw | Should -Be $before
    }

    It 'reports an incomplete import when a label cannot be created' {
        Set-StubTenant -FailOn 'Confidential'
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match "Import incomplete: parent label 'Confidential', sub-label 'Confidential\\Staff'"

        # Nothing was created, so the next run creates it and has no doubt left.
        Set-StubTenant
        $null = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 0
        @(Get-StubCall 'Set-Label').Count | Should -Be 2
        $pendingFile | Should -Not -Exist
    }

    It 'does not call an object it may have created complete when <Case>' -ForEach @(
        @{ Case = 'the creation call fails afterwards'; Killed = $false }
        @{ Case = 'the run is killed after the creation'; Killed = $true }
    ) {
        $journal = $pendingFile # GetNewClosure copies local variables only
        $snapshot = "$journal.snapshot"
        $made = [System.Collections.Generic.List[object]]::new()
        $onCreate = {
            $made.Add($args[0])
            if (-not $Killed) { throw 'timeout' }
            # What the disk holds when the process ends here.
            Copy-Item -LiteralPath $journal -Destination "$snapshot.$($made.Count)"
            $args[0]
        }.GetNewClosure()
        Set-StubTenant -OnCreate $onCreate
        $null = Invoke-Import -Path $folder
        if ($Killed) {
            Copy-Item -LiteralPath "$snapshot.1" -Destination $pendingFile
        } else {
            $LASTEXITCODE | Should -Be 1
        }
        $label = $made[0]
        $made.Count | Should -Be ($Killed ? 3 : 1)

        # The label may also be one that the user made, so it is reported and not changed.
        Set-StubTenant -Label $label
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match "Import incomplete: unconfirmed parent label 'Confidential'"
        @(Get-StubCall 'Set-Label').Identity | Should -Not -Contain "$($label.Guid)"

        # The operator confirms it with the GUID from the log.
        $log | Should -Match "set Guid to '$($label.Guid)'"
        ConvertTo-Json @(@{ Kind = 'Label'; Name = 'Confidential'; Guid = "$($label.Guid)" }) | Set-Content -LiteralPath $pendingFile
        Set-StubTenant -Label $label
        $null = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 0
        @(Get-StubCall 'Set-Label').Identity | Should -Contain "$($label.Guid)"
        $pendingFile | Should -Not -Exist
    }

    It 'finds the new objects itself when the creation calls return nothing' {
        Set-StubTenant -OnCreate {}
        $null = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 0
        @(Get-StubCall 'Set-Label').Identity | Should -Be @(Get-StubCreatedLabel).Guid.ForEach([string])
        @(Get-StubCall 'Set-LabelPolicy').Count | Should -Be 1
        $pendingFile | Should -Not -Exist
    }

    It 'does not take a label with another internal name for the new one' {
        Set-StubTenant -OnCreate { $args[0].PSObject.Properties['Name'].Value = 'other' }
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match '0 matching labels were found'
        Get-StubCall 'Set-Label' | Should -BeNullOrEmpty
    }

    It 'does not change a policy when its creation was not confirmed' {
        Set-StubTenant -Label $parent, $child -OnCreate { throw 'timeout' }
        $null = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $made = @(Get-StubCreatedPolicy)
        $made.Count | Should -Be 1

        Set-StubTenant -Label $parent, $child -Policy $made
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match "unconfirmed policy 'Global'"
        Get-StubCall 'Set-LabelPolicy' | Should -BeNullOrEmpty
    }

    It 'stays incomplete when a pending policy is skipped by <Case>' -ForEach @(
        @{ Case = '-SkipPolicies'; Option = @{ SkipPolicies = $true } }
        @{ Case = 'a missing file'; Option = @{} }
    ) {
        Set-StubTenant -FailSettingsOn 'Global'
        $null = Invoke-Import -Path $folder
        Set-StubTenant -Label @(Get-StubCreatedLabel) -Policy @(Get-StubCreatedPolicy)
        if ($Option.Count -eq 0) { Remove-Item -LiteralPath (Join-Path $folder 'label-policies.json') }
        $log = Invoke-Import -Path $folder -Option $Option
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match "Import incomplete: skipped pending policy 'Global'"
    }

    It 'stops before connecting when the pending list cannot be written' {
        $before = '[{"Kind":"Label","Name":"Confidential","Guid":"x"}]'
        Set-Content -LiteralPath $pendingFile -Value $before
        Mock Set-Content { throw 'disk full' } -ParameterFilter { $LiteralPath -like '*import-pending.json*' }
        Set-StubTenant
        { Invoke-Import -Path $folder } | Should -Throw 'Cannot update*import-pending.json*'
        Get-StubCall 'Connect-IPPSSession' | Should -BeNullOrEmpty
        Get-StubCall 'New-Label' | Should -BeNullOrEmpty
        Get-Content -LiteralPath $pendingFile | Should -Be $before
    }

    It 'creates nothing that it could not record first' {
        Mock Set-Content { throw 'disk full' } -ParameterFilter { $LiteralPath -like '*import-pending.json*' -and "$Value" -ne '[]' }
        Set-StubTenant
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        Get-StubCall 'New-Label' | Should -BeNullOrEmpty
        $log | Should -Match "FAILED to create parent label 'Confidential': Not created"
        $log | Should -Match 'Import incomplete: .*update of import-pending.json'
    }

    It 'keeps an unconfirmed label of one tenant when another tenant is imported' {
        Set-StubTenant -OnCreate { throw 'timeout' }
        $null = Invoke-Import -Path $folder
        $label = @(Get-StubCreatedLabel)[0]
        Set-StubTenant
        & $importScript -UserPrincipalName 'admin@other.example' -InputDir $folder 6> $null

        Set-StubTenant -Label $label
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match "earlier run for target.example did not confirm"
        @(Get-StubCall 'Set-Label').Identity | Should -Not -Contain "$($label.Guid)"
    }

    It 'keeps a policy without a GUID on the list when it cannot be configured' {
        Mock New-LabelPolicy {}
        Set-StubTenant -FailSettingsOn 'Global'
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match "Import incomplete: advanced settings of policy 'Global'"
        $saved = @(Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json)
        $saved.Name | Should -Be 'Global'
        $saved.Guid | Should -BeNullOrEmpty
    }

    It 'does not report success or list finished work when the pending list cannot be removed' {
        $script:removals = 0
        Mock Remove-Item {
            if (++$script:removals -gt 1) { throw 'locked' }
            [IO.File]::Delete($LiteralPath)
        } -ParameterFilter { $LiteralPath -like '*import-pending.json' }
        Set-StubTenant
        $log = Invoke-Import -Path $folder
        $LASTEXITCODE | Should -Be 1
        $log | Should -Match 'Import incomplete: update of import-pending.json'
        Get-Content -LiteralPath $pendingFile -Raw | ConvertFrom-Json | Should -BeNullOrEmpty
    }

    It 'ignores the pending list with -WhatIf' {
        Set-StubTenant -FailSettingsOn 'Confidential'
        $null = Invoke-Import -Path $folder
        Set-Content -LiteralPath $pendingFile -Value 'not JSON'
        Set-StubTenant
        $null = Invoke-Import -Path $folder -Option @{ WhatIf = $true }
        $LASTEXITCODE | Should -Be 0
        Get-StubCall 'Set-Label' | Should -BeNullOrEmpty
        $pendingFile | Should -Exist
    }
}

Describe 'Export' {
    It 'asks for the detailed actions, without which markings come back empty' {
        Set-StubTenant -Label (Get-FakeLabel 'Public')
        Invoke-Export -Path (Join-Path $TestDrive 'detail')

        @(Get-StubCall 'Get-Label' | Where-Object IncludeDetailedLabelActions).Count | Should -Be 1
    }
}

Describe 'Import' {
    It 'handles a file with a single label' {
        $folder = Join-Path $TestDrive 'single'
        Set-StubTenant -Label (Get-FakeLabel 'Public')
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
        # The names Get-Label -IncludeDetailedLabelActions uses, the same as New-Label's parameters.
        $marking = @{
            ApplyContentMarkingHeaderEnabled = $true; ApplyContentMarkingHeaderText = 'Top'; ApplyContentMarkingHeaderFontSize = 12
            ApplyContentMarkingHeaderFontName = 'Arial'; ApplyContentMarkingHeaderFontColor = '#000000'; ApplyContentMarkingHeaderAlignment = 'Left'
            ApplyContentMarkingFooterEnabled = $true; ApplyContentMarkingFooterText = 'Bottom'; ApplyContentMarkingFooterFontSize = 8
            ApplyContentMarkingFooterFontName = 'Calibri'; ApplyContentMarkingFooterFontColor = '#FF0000'; ApplyContentMarkingFooterAlignment = 'Right'
            ApplyWaterMarkingEnabled = $true; ApplyWaterMarkingText = 'Draft'; ApplyWaterMarkingFontSize = 48
            ApplyWaterMarkingFontName = 'Arial'; ApplyWaterMarkingFontColor = '#0000FF'; ApplyWaterMarkingLayout = 'Diagonal'
        }
        $folder = Join-Path $TestDrive 'marking'
        Set-StubTenant -Label (Get-FakeLabel 'Marked' -Extra $marking)
        Invoke-Export -Path $folder
        Set-StubTenant
        $log = Invoke-Import -Path $folder -Option @{ SkipPolicies = $true }

        $log | Should -Not -Match 'FAILED'
        $created = Get-StubCall 'New-Label'
        foreach ($name in $marking.Keys) { $created[$name] | Should -Be $marking[$name] -Because $name }
    }
}

Describe '-WhatIf preview' {
    It 'shows sub-labels and policies as they would be created' {
        $folder = Join-Path $TestDrive 'preview'
        $parent = Get-FakeLabel 'Confidential'
        $child = Get-FakeLabel 'Staff' -ParentId $parent.Guid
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
        Set-StubTenant -Label (Get-FakeLabel 'Public')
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
