BeforeAll {
    . (Join-Path $PSScriptRoot '..\..\installer\Installer.Storage.ps1')
}

Describe 'installer capacity and retention contract' {
    It 'uses 2Enew plus headroom for a fresh install' {
        $plan = Get-InstallerCapacityPlan -NewPayloadBytes 400MB -CurrentManagedBytes 0 -ExistingBackupBytes 0 -AvailableBytes 2GB -IsUpdate:$false
        $plan.headroomBytes | Should -Be 256MB
        $plan.requiredAdditionalBytes | Should -Be (800MB + 256MB)
        $plan.sufficient | Should -BeTrue
    }

    It 'uses Enew plus Ecurrent plus headroom for an update' {
        $plan = Get-InstallerCapacityPlan -NewPayloadBytes 400MB -CurrentManagedBytes 390MB -ExistingBackupBytes 390MB -AvailableBytes 900MB -IsUpdate:$true
        $plan.requiredAdditionalBytes | Should -Be (790MB + 256MB)
        $plan.predictedTotalPeakBytes | Should -Be (390MB + 390MB + 400MB + 390MB + 256MB)
        $plan.sufficient | Should -BeFalse
    }

    It 'lists older backups without deleting them' {
        $root = Join-Path $TestDrive 'backups'
        $old = Join-Path $root 'previous-20260101T000000000'
        $new = Join-Path $root 'previous-20260102T000000000'
        [IO.Directory]::CreateDirectory($old) | Out-Null
        [IO.Directory]::CreateDirectory($new) | Out-Null
        [IO.File]::WriteAllText((Join-Path $old 'old.txt'), 'old')
        $plan = Get-InstallerBackupRetentionPlan -BackupRoot $root -PreferredKeepPath $new
        $plan.keep | Should -Be $new
        $plan.cleanupCandidates | Should -Contain $old
        $plan.requiresApproval | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $old 'old.txt') | Should -BeTrue
    }

    It 'deletes only explicitly approved marker-bound backup candidates' {
        $root = Join-Path $TestDrive 'approved-backups'
        $old = Join-Path $root 'previous-20260101T000000000'
        $new = Join-Path $root 'previous-20260102T000000000'
        foreach ($path in @($old,$new)) {
            [IO.Directory]::CreateDirectory($path) | Out-Null
            [IO.File]::WriteAllText((Join-Path $path '.pdf-compressor-install.json'), '{"productId":"pdf-compressor"}')
        }
        $removed = @(Remove-ApprovedInstallerBackups -BackupRoot $root -Candidates @($old))
        $removed | Should -Be @($old)
        Test-Path -LiteralPath $old | Should -BeFalse
        Test-Path -LiteralPath $new | Should -BeTrue
    }

    It 'rejects unmarked, nested, and over-limit cleanup targets before deletion' {
        $root = Join-Path $TestDrive 'rejected-backups'
        $unmarked = Join-Path $root 'previous-20260101T000000000'
        $nested = Join-Path $unmarked 'previous-20260102T000000000'
        [IO.Directory]::CreateDirectory($nested) | Out-Null
        { Remove-ApprovedInstallerBackups -BackupRoot $root -Candidates @($unmarked) } | Should -Throw '*no install marker*'
        { Remove-ApprovedInstallerBackups -BackupRoot $root -Candidates @($nested) } | Should -Throw '*Unsafe backup cleanup target*'
        $many = 1..9 | ForEach-Object { Join-Path $root ("previous-202601{0:D2}T000000000" -f $_) }
        { Remove-ApprovedInstallerBackups -BackupRoot $root -Candidates $many } | Should -Throw '*exceeds the limit*'
        Test-Path -LiteralPath $unmarked | Should -BeTrue
    }
}

Describe 'Installer file ownership and rollback' {
    It 'refuses a destination created after planning and rolls back only its own writes' {
        $root = Join-Path $TestDrive 'managed'
        [void][IO.Directory]::CreateDirectory($root)
        $new = Join-Path $TestDrive 'candidate.txt'
        $old = Join-Path $TestDrive 'original.txt'
        Set-Content -LiteralPath $new -Value 'new'
        Set-Content -LiteralPath $old -Value 'original'
        $newHash = (Get-FileHash -LiteralPath $new).Hash
        $oldHash = (Get-FileHash -LiteralPath $old).Hash
        $replaced = Join-Path $root 'old.txt'
        $created = Join-Path $root 'new.txt'
        $userFile = Join-Path $root 'user.txt'
        [IO.File]::Copy($old,$replaced)
        $changes = [Collections.Generic.List[object]]::new()
        Invoke-InstallerFileChange -Path $replaced -Source $new -ExpectedHash $oldHash -NewHash $newHash -BackupPath $old -Changes $changes
        Invoke-InstallerFileChange -Path $created -Source $new -NewHash $newHash -Changes $changes
        Set-Content -LiteralPath $userFile -Value 'user-owned'
        $userHash = (Get-FileHash -LiteralPath $userFile).Hash
        { Invoke-InstallerFileChange -Path $userFile -Source $new -NewHash $newHash -Changes $changes } | Should -Throw
        Undo-InstallerFileChanges -Changes $changes
        (Get-FileHash -LiteralPath $replaced).Hash | Should -Be $oldHash
        (Get-FileHash -LiteralPath $userFile).Hash | Should -Be $userHash
        Test-Path -LiteralPath $created | Should -BeFalse
    }

    It 'keeps a third-party replacement intact and still restores another removed managed file' {
        $source = Join-Path $TestDrive 'installer-fixture.txt'
        Set-Content -LiteralPath $source -Value 'managed'
        $hash = (Get-FileHash -LiteralPath $source).Hash
        $oldPath = Join-Path $TestDrive 'obsolete.txt'
        $newPath = Join-Path $TestDrive 'introduced.txt'
        [IO.File]::Copy($source,$oldPath)
        $changes = [Collections.Generic.List[object]]::new()
        Invoke-InstallerFileChange -Path $oldPath -ExpectedHash $hash -BackupPath $source -Changes $changes
        Invoke-InstallerFileChange -Path $newPath -Source $source -NewHash $hash -Changes $changes
        Set-Content -LiteralPath $newPath -Value 'user'
        { Undo-InstallerFileChanges -Changes $changes } | Should -Throw
        (Get-Content -LiteralPath $newPath -Raw).Trim() | Should -Be 'user'
        (Get-FileHash -LiteralPath $oldPath).Hash | Should -Be $hash
    }

    It 'classifies nested files and detects a case-insensitive duplicate' {
        $root = Join-Path $TestDrive 'nested'
        [void][IO.Directory]::CreateDirectory($root)
        $entry = @{path='folder\report.txt';sha256=('a' * 64)}
        $result = Get-InstallerManagedFiles -Root $root -Files @($entry) -MarkerName '.marker'
        $result['folder\report.txt'].exists | Should -BeFalse
        { Get-InstallerManagedFiles -Root $root -Files @($entry,@{path='FOLDER\REPORT.TXT';sha256=('a' * 64)}) -MarkerName '.marker' } | Should -Throw
    }

    It 'rejects invalid marker paths <Relative>' -ForEach @(
        @{Relative='..\other.txt'}, @{Relative='C:\other.txt'}, @{Relative='.pdf-compressor-install.json'}
    ) {
        $entry = @{ path=$Relative; sha256=('a' * 64) }
        { Get-InstallerManagedFiles -Root $TestDrive -Files @($entry) -MarkerName '.pdf-compressor-install.json' } | Should -Throw
    }
}
