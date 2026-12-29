# Import-Labels.ps1

Imports sensitivity labels and label policies into an M365 tenant from exported JSON files.

## Parameters

| Parameter            | Required | Default    | Description                                                  |
| -------------------- | -------- | ---------- | ------------------------------------------------------------ |
| `-UserPrincipalName` | Yes      | N/A        | UPN of a Compliance Administrator in the target tenant       |
| `-InputDir`          | No       | `.\export` | Directory containing `labels.json` and `label-policies.json` |
| `-SkipEncryption`    | No       | `$false`   | Skip encryption settings when creating labels                |
| `-SkipPolicies`      | No       | `$false`   | Skip importing label policies                                |
| `-WhatIf`            | No       | `$false`   | Preview changes without creating anything                    |

## Usage

```powershell
# Preview changes
.\Import-Labels.ps1 -UserPrincipalName admin@fabrikam.com -WhatIf

# Import without encryption (recommended for cross-tenant)
.\Import-Labels.ps1 -UserPrincipalName admin@fabrikam.com -SkipEncryption

# Import everything (only if encryption is configured in target)
.\Import-Labels.ps1 -UserPrincipalName admin@fabrikam.com

# Import labels only, skip policies
.\Import-Labels.ps1 -UserPrincipalName admin@fabrikam.com -SkipEncryption -SkipPolicies
```

## Import phases

### Phase 1: Parent labels

Creates top-level labels first. Each label is matched against the target tenant by `_LabelPath` (which equals `DisplayName` for parents). If a match is found, the label is skipped.

### Phase 2: Sub-labels

Creates child labels, resolving `ParentId` by looking up the parent's DisplayName in the target tenant. Matched by `_LabelPath` (e.g. `Confidential\All Employees`).

### Phase 3: Policies

The import skips policies that already exist by `Name`. For each new policy, every entry in `LabelPaths` must resolve to a target label GUID. If any are missing, the import logs `DEFER` with the policy name and missing paths, then continues with other policies.

Check `import-log.txt` for failed labels and correct any `UNRESOLVED:` references in the export before retrying. The next run creates the deferred policy once all its labels resolve. Review any incomplete policies created by earlier versions manually, as the import skips existing policies.

`-WhatIf` checks paths against the exported labels without connecting to the target tenant. It reports which policies it would defer based on those files.

## AdvancedSettings

`New-Label` and `New-LabelPolicy` do not support the `-AdvancedSettings` parameter. After creating each label/policy, the script applies advanced settings via `Set-Label` or `Set-LabelPolicy`.

If that second step fails, the label or policy stays in `import-pending.json` in the input directory. Run the import again to retry: it applies only the outstanding settings and does not create the object again. Entries are matched by GUID, so an object that was there before the import, or one in another tenant, is not changed. The file is removed when nothing is outstanding.

The import stops before it connects if it cannot write this file. If the file cannot be updated later in the run, an object that needs an entry is not created and the script exits with 1.

Each entry is written before the object is created, and gets the GUID afterwards. If an earlier run did not confirm that it created an object, for example after a timeout or an interrupted run, the import does not change that object. It exits with 1 and the log explains how to confirm or remove the entry. The script also exits with 1 when the file lists an object that the run did not look at, for example a policy with `-SkipPolicies`.

## Exit code

The script saves the log and then exits with 1 when a label or policy could not be created or its advanced settings could not be applied, or when `import-pending.json` could not be updated. Otherwise it exits with 0. A deferred policy alone does not change the exit code.

## Idempotency

The import is fully idempotent. Re-running against the same target tenant will skip all existing labels and policies, logging each as `SKIP`.
