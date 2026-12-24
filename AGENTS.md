# AGENTS.md

This file provides guidance to AI coding agents when working with code in this repository.

## What this is

**M365LabelSync** — a small PowerShell tool for exporting sensitivity labels and label policies from one Microsoft 365 tenant and importing them into another, via the Security & Compliance (`Connect-IPPSSession`) PowerShell surface.

Public docs: <https://lukeevanstech.github.io/purview-sensitivity-label-sync/>
Repository: <https://github.com/LukeEvansTech/purview-sensitivity-label-sync>

Read `README.md` before changing anything: it holds the prerequisites, file structure, `_LabelPath` matching, import phases, idempotency and cross-tenant caveats. This file captures the _why_ and non-obvious internals that aren't derivable by reading the scripts.

## Architecture

`LabelHelpers.psm1` holds the property-mapping functions: `ConvertTo-LabelExportObject`, `ConvertTo-PolicyExportObject`, `Build-NewLabelParameters`, `Build-NewLabelPolicyParameters`.

## Key design decisions (non-obvious)

- **Policy label references resolve by both GUID and Name** — the export builds two lookup tables (`guidToLabelPath` + `nameToLabelPath`). See `Export-Labels.ps1` and `ConvertTo-PolicyExportObject`.
- **Single-object JSON unwrap** — `Import-Labels.ps1` re-wraps the deserialized data in `@(...)` (see lines around 62 and 207) because `ConvertFrom-Json` returns a bare object, not a 1-element array, when the source JSON contains exactly one label or policy. Removing those guards silently breaks single-item imports.
- **`Get-Label -IncludeDetailedLabelActions` is load-bearing** — the flag in `Export-Labels.ps1` is what populates content-marking and encryption properties. Without it the export still succeeds but silently produces labels with empty `HeaderText`/`WatermarkText`/`Encryption*` fields. Don't drop it.

## Testing / verification

Run `Invoke-Pester -Path ./tests` (offline; `tests/ComplianceStubs.psm1` stands in for the tenant). The stubs declare only documented parameters, so a parameter the real cmdlet would reject fails there too: add new ones from the cmdlet's reference page. Then verify against a tenant with the `-WhatIf` preview and the re-run check in `README.md`.

- The saved log files (`export-log.txt` / `import-log.txt`) are the primary signal; `Write-Log` entries are both printed and buffered for `Save-Log` to flush at the end.

## Conventions

- `Write-Log` is the only acceptable way to surface status — do not use bare `Write-Host`. It writes coloured output _and_ buffers entries for `Save-Log`.
- When adding a new label property to the export, update both `ConvertTo-LabelExportObject` (export side) and `Build-NewLabelParameters` (import side) together.
- Both scripts load the shared module via `Import-Module ... LabelHelpers.psm1 -Force`. The `-Force` is load-bearing — PowerShell caches imported modules per-session, so edits to `LabelHelpers.psm1` won't take effect without it.
- `Connect-ComplianceTenant` runs a no-op `Get-Label` after `Connect-IPPSSession` as a verification probe — it surfaces a missing Compliance Administrator role immediately rather than letting downstream cmdlets fail with less-obvious errors. Keep the probe when refactoring connection logic.
