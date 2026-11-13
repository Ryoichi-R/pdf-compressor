# Copyright (c) 2026 Ryoichi-R and contributors
# Licensed under the MIT License.
# See LICENSE in the repository root for the full license text.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-InstallerCapacityPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][long]$NewPayloadBytes,
        [Parameter(Mandatory)][long]$CurrentManagedBytes,
        [Parameter(Mandatory)][long]$ExistingBackupBytes,
        [Parameter(Mandatory)][long]$AvailableBytes,
        [Parameter(Mandatory)][bool]$IsUpdate
    )
    foreach ($value in @($NewPayloadBytes, $CurrentManagedBytes, $ExistingBackupBytes, $AvailableBytes)) {
        if ($value -lt 0) { throw 'Capacity inputs must be non-negative.' }
    }
    $headroom = [long][math]::Max(256MB, [math]::Ceiling($NewPayloadBytes * 0.10))
    $requiredAdditional = if ($IsUpdate) {
        [long]($NewPayloadBytes + $CurrentManagedBytes + $headroom)
    } else {
        [long](2 * $NewPayloadBytes + $headroom)
    }
    $secondCopy = if ($IsUpdate) { $CurrentManagedBytes } else { $NewPayloadBytes }
    $predictedTotalPeak = [long]($CurrentManagedBytes + $ExistingBackupBytes + $NewPayloadBytes + $secondCopy + $headroom)
    [pscustomobject]@{
        newPayloadBytes = $NewPayloadBytes
        currentManagedBytes = $CurrentManagedBytes
        existingBackupBytes = $ExistingBackupBytes
        headroomBytes = $headroom
        requiredAdditionalBytes = $requiredAdditional
        predictedTotalPeakBytes = $predictedTotalPeak
        availableBytes = $AvailableBytes
        sufficient = $AvailableBytes -ge $requiredAdditional
    }
}

function Get-DirectoryFileBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return [long]0 }
    $total = [long]0
    foreach ($file in @(Get-ChildItem -LiteralPath $Path -File -Recurse -Force -ErrorAction Stop)) { $total += [long]$file.Length }
    return $total
}

function Get-InstallerBackupRetentionPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BackupRoot,
        [string]$PreferredKeepPath
    )
    $root = [IO.Path]::GetFullPath($BackupRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        return [pscustomobject]@{ keep = $null; cleanupCandidates = @(); requiresApproval = $false }
    }
    $candidates = @(Get-ChildItem -LiteralPath $root -Directory -Force | Where-Object { $_.Name -like 'previous-*' } | Sort-Object Name -Descending)
    $keep = if ($PreferredKeepPath) { [IO.Path]::GetFullPath($PreferredKeepPath).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) } elseif ($candidates.Count -gt 0) { $candidates[0].FullName } else { $null }
    $cleanup = @($candidates | Where-Object { $_.FullName -ne $keep } | ForEach-Object {
        $full = [IO.Path]::GetFullPath($_.FullName).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
        if (-not $full.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
            ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe backup retention candidate: $full"
        }
        $full
    })
    [pscustomobject]@{ keep = $keep; cleanupCandidates = $cleanup; requiresApproval = $cleanup.Count -gt 0 }
}

function Remove-ApprovedInstallerBackups {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BackupRoot,
        [Parameter(Mandatory)][string[]]$Candidates,
        [ValidateRange(1, 32)][int]$MaxCount = 8
    )
    $root = [IO.Path]::GetFullPath($BackupRoot).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw "Backup root does not exist: $root"
    }
    $targets = @($Candidates | Sort-Object -Unique)
    if ($targets.Count -gt $MaxCount) {
        throw "Backup cleanup candidate count exceeds the limit: $($targets.Count) > $MaxCount"
    }

    # Validate the complete set before deleting any candidate. Only direct,
    # marker-bound previous-* children of the exact backup root are eligible.
    $validated = @(
        foreach ($candidate in $targets) {
            $full = [IO.Path]::GetFullPath($candidate).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
            $parent = [IO.Path]::GetFullPath((Split-Path -Parent $full)).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
            $leaf = Split-Path -Leaf $full
            if ($parent -ne $root -or $leaf -notmatch '^previous-\d{8}T\d{9}$') {
                throw "Unsafe backup cleanup target: $full"
            }
            if (-not (Test-Path -LiteralPath $full -PathType Container)) {
                throw "Backup cleanup target does not exist: $full"
            }
            $items = @(Get-Item -LiteralPath $full -Force) + @(Get-ChildItem -LiteralPath $full -Recurse -Force -ErrorAction Stop)
            if (@($items | Where-Object { ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0 }).Count -gt 0) {
                throw "Backup cleanup target contains a reparse point: $full"
            }
            $markerPath = Join-Path $full '.pdf-compressor-install.json'
            if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
                throw "Backup cleanup target has no install marker: $full"
            }
            $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
            if ($marker.productId -ne 'pdf-compressor') {
                throw "Backup cleanup target marker is invalid: $full"
            }
            $full
        }
    )
    foreach ($target in $validated) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
    }
    return @($validated)
}

function Get-InstallerManagedFiles {
    param([string]$Root,[object[]]$Files,[string]$MarkerName)

    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $managed = @{}
    foreach ($entry in $Files) {
        $relative = ([string]$entry.path).Replace('/', '\')
        if (!$relative -or [IO.Path]::IsPathRooted($relative) -or
            $relative -match '[<>:"|?*\x00-\x1f]' -or $relative -ieq $MarkerName -or
            [string]$entry.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
            throw "Invalid managed path: $relative"
        }
        foreach ($segment in $relative.Split('\')) {
            if (!$segment -or $segment -match '[. ]$' -or
                $segment -match '^(CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(\.|$)') {
                throw "Invalid managed path: $relative"
            }
        }
        if ($managed.ContainsKey($relative)) { throw "Duplicate managed path: $relative" }
        $full = [IO.Path]::GetFullPath((Join-Path $rootFull $relative))
        if (!$full.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "Managed path is outside the installation: $relative"
        }
        $existing = Get-InstallerFileState -Path $full
        $managed[$relative] = [pscustomobject]@{ path = $relative; full = $full; sha256 = [string]$entry.sha256; exists = $existing }
    }
    foreach ($relative in @($managed.Keys)) {
        $parent = [IO.Path]::GetDirectoryName($relative)
        while ($parent) {
            if ($managed.ContainsKey($parent)) { throw "Managed file conflicts with its parent: $relative" }
            $parent = [IO.Path]::GetDirectoryName($parent)
        }
    }
    return $managed
}

function Get-InstallerFileState {
    param([string]$Path)
    $exists = $false
    $current = $Path
    while ($current) {
        try { $attributes = [IO.File]::GetAttributes($current) }
        catch [IO.FileNotFoundException] { $current = [IO.Path]::GetDirectoryName($current); continue }
        catch [IO.DirectoryNotFoundException] { $current = [IO.Path]::GetDirectoryName($current); continue }
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (($attributes -band [IO.FileAttributes]::Directory) -ne 0) -ne ($current -ne $Path)) {
            throw "Unexpected file type or reparse point: $current"
        }
        if ($current -eq $Path) { $exists = $true }
        $current = [IO.Path]::GetDirectoryName($current)
    }
    return $exists
}

function Assert-InstallerFileHash {
    param([string]$Path,[string]$ExpectedHash)
    $exists = Get-InstallerFileState -Path $Path
    if ($ExpectedHash) {
        if (!$exists -or (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ine $ExpectedHash) {
            throw "File changed during installation: $Path"
        }
    } elseif ($exists) {
        throw "Unmanaged file appeared during installation: $Path"
    }
}

function Invoke-InstallerFileChange {
    param([string]$Path,[string]$Source,[string]$ExpectedHash,[string]$NewHash,[string]$BackupPath,
        [System.Collections.Generic.List[object]]$Changes)
    Assert-InstallerFileHash -Path $Path -ExpectedHash $ExpectedHash
    if ($Source) {
        $parent = [IO.Path]::GetDirectoryName($Path)
        [void][IO.Directory]::CreateDirectory($parent)
        $temporary = Join-Path $parent ('.pdfcomp-' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::Copy($Source, $temporary, $false)
            Assert-InstallerFileHash -Path $temporary -ExpectedHash $NewHash
            Assert-InstallerFileHash -Path $Path -ExpectedHash $ExpectedHash
            if ($ExpectedHash) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
            else { [IO.File]::Move($temporary, $Path) }
        } finally {
            if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
        }
    } else {
        [IO.File]::Delete($Path)
    }
    $Changes.Add([pscustomobject]@{ path = $Path; new_hash = $NewHash; old_hash = $ExpectedHash; backup = $BackupPath })
}

function Undo-InstallerFileChanges {
    param([System.Collections.Generic.List[object]]$Changes)
    $failures = @()
    for ($i = $Changes.Count - 1; $i -ge 0; $i--) {
        $change = $Changes[$i]
        try {
            if ($change.old_hash) {
                $unused = [System.Collections.Generic.List[object]]::new()
                Invoke-InstallerFileChange -Path $change.path -Source $change.backup -ExpectedHash $change.new_hash -NewHash $change.old_hash -Changes $unused
            } else {
                Assert-InstallerFileHash -Path $change.path -ExpectedHash $change.new_hash
                [IO.File]::Delete($change.path)
            }
        } catch { $failures += $_.Exception.Message }
    }
    if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
}
