# Copyright (c) 2026 Ryoichi-R and contributors
# Licensed under the MIT License.
# See LICENSE in the repository root for the full license text.

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Runtime,
    [switch]$NoOpen,
    [switch]$AllowRuntimeSwitch,
    [switch]$ApproveBackupRetentionCleanup,
    # Test-only injection. The shipped root BAT never forwards this switch.
    [Parameter(DontShow)][int]$TestFailAfterFiles = 0,
    [Parameter(DontShow)][long]$TestAvailableBytes = -1
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$ProductId = 'pdf-compressor'
$FolderName = 'PDF Compressor'
$MarkerName = '.pdf-compressor-install.json'
$ExitInvalid = 2
$ExitPayload = 3
$ExitCancelled = 4
$ExitBusy = 8
$ExitRollbackFailed = 9
$ExitCapacity = 10
$ExitRuntimeSwitchRequired = 12

. (Join-Path $PSScriptRoot 'Installer.Storage.ps1')

function Write-InstallerError([string]$Message) {
    [Console]::Error.WriteLine("[ERROR] $Message")
}

function Get-InstallPathHash([string]$Path) {
    $normalized = [IO.Path]::GetFullPath($Path).TrimEnd('\').ToUpperInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString(
            $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized))
        ) -replace '-', '').Substring(0, 24)
    } finally { $sha.Dispose() }
}

function Assert-LocalPlainDirectory([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { throw "Folder does not exist: $full" }
    if ($full.StartsWith('\\') -or $full.StartsWith('\\?\') -or $full.StartsWith('\\.\')) {
        throw 'UNC and device paths are not supported.'
    }
    $current = Get-Item -LiteralPath $full -Force
    while ($current) {
        if (($current.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Reparse points are not supported: $($current.FullName)"
        }
        $current = $current.Parent
    }
    return $full.TrimEnd('\')
}

function Select-InstallParent {
    Add-Type -AssemblyName System.Windows.Forms
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'PDF Compressor のインストール先となる親フォルダーを選択してください。'
    $dialog.ShowNewFolderButton = $true
    try {
        if ($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return $null }
        return $dialog.SelectedPath
    } finally { $dialog.Dispose() }
}

if ($Runtime -notin @('win-x64', 'win-arm64')) {
    Write-InstallerError "Unknown runtime token: $Runtime"
    exit $ExitInvalid
}

$parent = $env:PDF_COMPRESSOR_INSTALL_PARENT
if ([string]::IsNullOrWhiteSpace($parent)) { $parent = Select-InstallParent }
if ([string]::IsNullOrWhiteSpace($parent)) { exit $ExitCancelled }
try { $parent = Assert-LocalPlainDirectory $parent } catch { Write-InstallerError $_.Exception.Message; exit $ExitInvalid }
$installRoot = Join-Path $parent $FolderName
$installHash = Get-InstallPathHash $installRoot
$localAppData = [Environment]::GetFolderPath('LocalApplicationData')
$stateRoot = Join-Path $localAppData "$ProductId\runtime-state\$installHash"
$backupRoot = Join-Path $localAppData "$ProductId\backups\$installHash"
[IO.Directory]::CreateDirectory($stateRoot) | Out-Null
[IO.Directory]::CreateDirectory($backupRoot) | Out-Null

$gate = New-Object Threading.Mutex($false, "Local\PdfCompressor-Update-$installHash")
$ownsGate = $false
$staging = Join-Path ([System.IO.Path]::GetTempPath()) ("pdf-compressor-install-" + [Guid]::NewGuid().ToString('N'))
$backup = $null
$oldMarker = $null
$newFiles = @()
$changes = [System.Collections.Generic.List[object]]::new()
try {
    $ownsGate = $gate.WaitOne(0)
    if (-not $ownsGate) { Write-InstallerError 'Another update or application launch is active.'; exit $ExitBusy }
    $leases = @(Get-ChildItem -LiteralPath $stateRoot -Filter 'lease-*.lock' -File -ErrorAction SilentlyContinue)
    foreach ($lease in $leases) {
        try {
            $probe = [IO.File]::Open($lease.FullName, 'Open', 'ReadWrite', 'None')
            $probe.Dispose()
            Remove-Item -LiteralPath $lease.FullName -Force
        } catch [IO.IOException] {
            Write-InstallerError 'PDF Compressor is currently running. Close it before updating.'
            exit $ExitBusy
        }
    }

    [IO.Directory]::CreateDirectory($staging) | Out-Null
    $manifestPath = Join-Path $PSScriptRoot 'payload\payload-manifest.json'
    try {
        & (Join-Path $PSScriptRoot 'Test-Payload.ps1') -ManifestPath $manifestPath -Runtime $Runtime -ExtractTo $staging | Out-Null
    } catch {
        Write-InstallerError "Payload verification failed: $($_.Exception.Message)"
        exit $ExitPayload
    }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $newFiles = @($manifest.payloads.$Runtime.files)

    $isUpdate = Test-Path -LiteralPath $installRoot
    $markerPath = Join-Path $installRoot $MarkerName
    $markerHash = $null
    $oldFiles = @{}
    $currentBytes = 0L
    try {
        if ($isUpdate) {
            if (!(Get-InstallerFileState -Path $markerPath)) { throw "Refusing to update an unowned folder: $installRoot" }
            $markerBytes = [IO.File]::ReadAllBytes($markerPath)
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $markerHash = [BitConverter]::ToString($sha.ComputeHash($markerBytes)).Replace('-', '') }
            finally { $sha.Dispose() }
            $oldMarker = [Text.Encoding]::UTF8.GetString($markerBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
            if ($oldMarker.productId -ne $ProductId -or $oldMarker.schemaVersion -ne 1) { throw 'Invalid install marker.' }
            if ($oldMarker.PSObject.Properties['runtime'] -and $oldMarker.runtime -ne $Runtime -and -not $AllowRuntimeSwitch) {
                Write-InstallerError ("Installed runtime is {0}; requested runtime is {1}. Re-run with explicit runtime-switch approval." -f $oldMarker.runtime, $Runtime)
                exit $ExitRuntimeSwitchRequired
            }
            $oldFiles = Get-InstallerManagedFiles -Root $installRoot -Files @($oldMarker.managedFiles) -MarkerName $MarkerName
        }
        $newManaged = Get-InstallerManagedFiles -Root $installRoot -Files $newFiles -MarkerName $MarkerName
        foreach ($entry in $newManaged.Values) {
            if ($entry.exists -and (!$oldFiles.ContainsKey($entry.path) -or !$oldFiles[$entry.path].exists)) {
                throw "Unmanaged file conflicts with payload: $($entry.path)"
            }
        }
        foreach ($entry in $oldFiles.Values) {
            if (!$entry.exists) { continue }
            Assert-InstallerFileHash -Path $entry.full -ExpectedHash $entry.sha256
            $currentBytes += [IO.FileInfo]::new($entry.full).Length
        }
    } catch {
        Write-InstallerError $_.Exception.Message
        exit $ExitInvalid
    }
    $newBytes = [long](($newFiles | Measure-Object -Property length -Sum).Sum)
    $existingBackupBytes = Get-DirectoryFileBytes -Path $backupRoot
    $availableBytes = if ($TestAvailableBytes -ge 0) { $TestAvailableBytes } else { [long]([IO.DriveInfo]::new([IO.Path]::GetPathRoot($installRoot))).AvailableFreeSpace }
    $capacity = Get-InstallerCapacityPlan -NewPayloadBytes $newBytes -CurrentManagedBytes $currentBytes -ExistingBackupBytes $existingBackupBytes -AvailableBytes $availableBytes -IsUpdate:$isUpdate
    Write-Host ("容量診断: Enew={0} Ecurrent={1} Bexisting={2} H={3} requiredAdditional={4} available={5} predictedTotalPeak={6}" -f $capacity.newPayloadBytes,$capacity.currentManagedBytes,$capacity.existingBackupBytes,$capacity.headroomBytes,$capacity.requiredAdditionalBytes,$capacity.availableBytes,$capacity.predictedTotalPeakBytes)
    if (-not $capacity.sufficient) {
        Write-InstallerError ("Insufficient free space. Required additional bytes: {0}; available bytes: {1}." -f $capacity.requiredAdditionalBytes, $capacity.availableBytes)
        exit $ExitCapacity
    }

    if ($isUpdate) {
        Assert-InstallerFileHash -Path $markerPath -ExpectedHash $markerHash
        $backup = Join-Path $backupRoot ('previous-' + (Get-Date -Format 'yyyyMMddTHHmmssfff'))
        [void][IO.Directory]::CreateDirectory($backup)
        foreach ($entry in $oldFiles.Values) {
            if (!$entry.exists) { continue }
            Assert-InstallerFileHash -Path $entry.full -ExpectedHash $entry.sha256
            $destination = Join-Path $backup $entry.path
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
            [IO.File]::Copy($entry.full, $destination, $false)
            Assert-InstallerFileHash -Path $destination -ExpectedHash $entry.sha256
        }
        [IO.File]::WriteAllBytes((Join-Path $backup $MarkerName), $markerBytes)
        Assert-InstallerFileHash -Path $markerPath -ExpectedHash $markerHash
    } else {
        if (Test-Path -LiteralPath $installRoot) { throw 'The install folder appeared during setup.' }
        [void][IO.Directory]::CreateDirectory($installRoot)
    }

    $copiedCount = 0
    foreach ($file in $newFiles) {
        $entry = $newManaged[([string]$file.path).Replace('/', '\')]
        $prior = $oldFiles[$entry.path]
        $expected = if ($prior -and $prior.exists) { $prior.sha256 } else { $null }
        $backupFile = if ($expected) { Join-Path $backup $entry.path } else { $null }
        Invoke-InstallerFileChange -Path $entry.full -Source (Join-Path $staging $entry.path) -ExpectedHash $expected -NewHash $entry.sha256 -BackupPath $backupFile -Changes $changes
        $copiedCount++
        if ($TestFailAfterFiles -gt 0 -and $copiedCount -ge $TestFailAfterFiles) {
            throw "Test-only injected failure after $copiedCount managed files."
        }
    }
    foreach ($entry in $oldFiles.Values) {
        if ($entry.exists -and !$newManaged.ContainsKey($entry.path)) {
            Invoke-InstallerFileChange -Path $entry.full -ExpectedHash $entry.sha256 -BackupPath (Join-Path $backup $entry.path) -Changes $changes
        }
    }
    $marker = [ordered]@{
        schemaVersion = 1
        productId = $ProductId
        runtime = $Runtime
        installedAt = [DateTimeOffset]::Now.ToString('o')
        payloadSha256 = $manifest.payloads.$Runtime.sha256
        buildId = if ($manifest.schemaVersion -eq 3) { $manifest.payloads.$Runtime.build.buildId } elseif ($manifest.schemaVersion -eq 2) { $manifest.buildId } else { $null }
        managedFiles = $newFiles
    }
    $stagedMarker = Join-Path $staging $MarkerName
    $marker | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $stagedMarker -Encoding UTF8
    $backupMarkerPath = if ($backup) { Join-Path $backup $MarkerName } else { $null }
    Invoke-InstallerFileChange -Path $markerPath -Source $stagedMarker -ExpectedHash $markerHash -NewHash (Get-FileHash -LiteralPath $stagedMarker).Hash -BackupPath $backupMarkerPath -Changes $changes
    foreach ($file in $newFiles) {
        $dest = Join-Path $installRoot $file.path
        if ((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $file.sha256) {
            throw "Post-install verification failed: $($file.path)"
        }
    }
    $retention = Get-InstallerBackupRetentionPlan -BackupRoot $backupRoot -PreferredKeepPath $backup
    if ($retention.requiresApproval) {
        if ($ApproveBackupRetentionCleanup) {
            $removed = @(Remove-ApprovedInstallerBackups -BackupRoot $backupRoot -Candidates $retention.cleanupCandidates)
            Write-Host ("backup retention cleanup completed: {0} older backup(s); retained path: {1}" -f $removed.Count, $retention.keep)
        } else {
            Write-Host ("backup retention cleanup pending approval: {0} older backup(s); retained path: {1}" -f $retention.cleanupCandidates.Count, $retention.keep)
        }
    }
    Write-Host "インストール／更新が完了しました: $installRoot"
    Write-Host '起動ファイル: PdfCompressor.App.exe'
    if (-not $NoOpen) {
        Start-Process explorer.exe -ArgumentList @("/select,`"$(Join-Path $installRoot 'PdfCompressor.App.exe')`"")
    }
    exit 0
} catch {
    Write-InstallerError "Installation failed: $($_.Exception.Message)"
    if ($changes.Count) {
        try { Undo-InstallerFileChanges -Changes $changes }
        catch {
            Write-InstallerError "Rollback also failed: $($_.Exception.Message). Backup retained at: $backup"
            exit $ExitRollbackFailed
        }
    }
    exit 1
} finally {
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    if ($ownsGate) { try { $gate.ReleaseMutex() } catch [ApplicationException] {} }
    $gate.Dispose()
}
