BeforeAll {
    $env:PDFCOMP_SKIP_MAIN = '1'
    $internal = Join-Path $PSScriptRoot '..\..\_internal'
    . (Join-Path $internal 'compress.ps1')
    . (Join-Path $internal 'gui-queue.ps1')
    Remove-Item Env:PDFCOMP_SKIP_MAIN -ErrorAction SilentlyContinue

    # The GUI entry point is a script function inside gui.ps1, whose top level
    # builds WinForms controls. Load only Add-GuiInputPaths and stub the UI.
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $internal 'gui.ps1'), [ref]$tokens, [ref]$errors)
    $definition = $ast.Find({ param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Add-GuiInputPaths'
        }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
    function Write-LogUI { param([string]$Message) $script:GuiLog.Add($Message) }
    function Get-GuiModeId { 'auto' }
    function Get-GuiTargetBytes { $null }
    function Update-GuiQueueView { }
    function Update-SafetyConfirmationGate { }
    function Update-RunGate { }

    function Reset-GuiQueue {
        $script:GuiLog = [Collections.Generic.List[string]]::new()
        $script:QueuePaths = [Collections.Generic.List[string]]::new()
        $script:Queue = New-GuiQueueState
        $script:ChildProc = $null
        $script:PreflightTimer = [pscustomobject]@{} |
            Add-Member -MemberType ScriptMethod -Name Stop -Value { } -PassThru |
            Add-Member -MemberType ScriptMethod -Name Start -Value { } -PassThru
        $script:txtInput = [pscustomobject]@{ Text = '' }
        $script:cmbSafety = [pscustomobject]@{ SelectedItem = 'Safe' }
    }

    function New-CaseSensitiveDirectory {
        param([Parameter(Mandatory)][string]$Path)
        [IO.Directory]::CreateDirectory($Path) | Out-Null
        $null = & fsutil.exe file setCaseSensitiveInfo $Path enable 2>&1
        if ($LASTEXITCODE -ne 0) { return $false }
        $query = (& fsutil.exe file queryCaseSensitiveInfo $Path 2>&1) -join ' '
        return $query -match 'enabled'
    }

    function Write-ManifestFile {
        param([string]$Path,[string[]]$InputPaths)
        $items = @($InputPaths | ForEach-Object { @{ input_path = $_ } })
        @{
            version = '1.0'
            defaults = @{ mode = 'auto'; safety_mode = 'Safe'; target_bytes = $null; ocr = @{ enabled = $false; languages = @() } }
            items = $items
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
    }

    function Get-TreeSnapshot {
        param([string]$Root)
        @(Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName | ForEach-Object {
                '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
            })
    }
}

# F01 項目9: 大小文字を区別するディレクトリは重複排除の前に入力境界で拒否する。
# 実機fixtureは専用の新規フォルダーだけに作り、既存フォルダーの設定は変えない。
Describe 'case-sensitive input directories on a real fixture (F01)' -Tag 'WindowsOnly' {
    BeforeAll {
        $script:fixtureRoot = Join-Path $TestDrive 'cs-real'
        $script:csDir = Join-Path $script:fixtureRoot 'pair'
        $script:csSingle = Join-Path $script:fixtureRoot 'single'
        $script:csParent = Join-Path $script:fixtureRoot 'parent'
        $script:csChild = Join-Path $script:csParent 'plain-child'
        $script:fixtureReady = (New-CaseSensitiveDirectory -Path $script:csDir) -and
            (New-CaseSensitiveDirectory -Path $script:csSingle) -and
            (New-CaseSensitiveDirectory -Path $script:csParent)
        if ($script:fixtureReady) {
            Set-Content -LiteralPath (Join-Path $script:csDir 'A.pdf') -Value '%PDF-1.4 upper' -NoNewline
            Set-Content -LiteralPath (Join-Path $script:csDir 'a.pdf') -Value '%PDF-1.4 lower' -NoNewline
            Set-Content -LiteralPath (Join-Path $script:csSingle 'only.pdf') -Value '%PDF-1.4 single' -NoNewline
            [IO.Directory]::CreateDirectory($script:csChild) | Out-Null
            $null = & fsutil.exe file setCaseSensitiveInfo $script:csChild disable 2>&1
            Set-Content -LiteralPath (Join-Path $script:csChild 'nested.pdf') -Value '%PDF-1.4 nested' -NoNewline
            $script:before = Get-TreeSnapshot -Root $script:fixtureRoot
        }
    }

    BeforeEach {
        if (-not $script:fixtureReady) {
            Set-ItResult -Skipped -Because 'NOT_RUN: this host cannot create a case-sensitive directory with fsutil'
        }
    }

    AfterAll {
        if ($script:fixtureReady) {
            # Removing the fixture must not depend on the case-sensitive flag.
            foreach ($dir in @($script:csChild, $script:csParent, $script:csSingle, $script:csDir)) {
                if (Test-Path -LiteralPath $dir) { $null = & fsutil.exe file setCaseSensitiveInfo $dir disable 2>&1 }
            }
        }
    }

    It 'creates A.pdf and a.pdf as two distinct files' {
        @(Get-ChildItem -LiteralPath $script:csDir -File).Count | Should -Be 2
    }

    It 'rejects the guard for a file, its directory and a file below a case-sensitive ancestor' {
        { Assert-InputPathReadable -InputPath (Join-Path $script:csDir 'A.pdf') } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
        { Assert-InputPathReadable -InputPath $script:csDir -AllowDirectory } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
        { Assert-InputPathReadable -InputPath (Join-Path $script:csChild 'nested.pdf') } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
    }

    It 'rejects CLI enumeration of <Name> before de-duplication' -ForEach @(
        @{ Name = 'the folder'; Leaf = '' }
        @{ Name = 'A.pdf alone'; Leaf = 'A.pdf' }
        @{ Name = 'a.pdf alone'; Leaf = 'a.pdf' }
    ) {
        $target = if ($Leaf) { Join-Path $script:csDir $Leaf } else { $script:csDir }
        { New-InputManifestFromPath -InputPath $target } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
    }

    It 'rejects a single file that has no case-only twin' {
        { New-InputManifestFromPath -InputPath (Join-Path $script:csSingle 'only.pdf') } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
        { New-InputManifestFromPath -InputPath $script:csParent } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
    }

    It 'rejects an existing manifest listing <Order>' -ForEach @(
        @{ Order = 'A then a'; Leaves = @('A.pdf', 'a.pdf') }
        @{ Order = 'a then A'; Leaves = @('a.pdf', 'A.pdf') }
        @{ Order = 'only a';   Leaves = @('a.pdf') }
    ) {
        $manifest = Join-Path $TestDrive "manifest-$([guid]::NewGuid().ToString('N')).json"
        Write-ManifestFile -Path $manifest -InputPaths @($Leaves | ForEach-Object { Join-Path $script:csDir $_ })
        { Read-InputManifest -Path $manifest } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*case-sensitive directory*'
    }

    It 'returns input-contract exit code 3 from the CLI for a folder and for a manifest' {
        Invoke-PdfCompressorMain -InputPath $script:csDir | Should -Be 3
        $manifest = Join-Path $TestDrive 'cli-manifest.json'
        Write-ManifestFile -Path $manifest -InputPaths @((Join-Path $script:csDir 'A.pdf'), (Join-Path $script:csDir 'a.pdf'))
        Invoke-PdfCompressorMain -InputManifest $manifest | Should -Be 3
    }

    It 'does not queue any GUI item for the folder, either file, or a nested file' {
        Reset-GuiQueue
        Add-GuiInputPaths -Paths @($script:csDir, (Join-Path $script:csDir 'a.pdf'), (Join-Path $script:csDir 'A.pdf'), (Join-Path $script:csChild 'nested.pdf'))
        $script:QueuePaths.Count | Should -Be 0
        @($script:Queue.items).Count | Should -Be 0
        @($script:GuiLog | Where-Object { $_ -like '*case-sensitive directory*' }).Count | Should -Be 4
    }

    It 'leaves the inputs unchanged and creates no output beside them' {
        Get-TreeSnapshot -Root $script:fixtureRoot | Should -Be $script:before
        @(Get-ChildItem -LiteralPath $script:fixtureRoot -Recurse -Filter '*.compressed.pdf').Count | Should -Be 0
    }
}

# 実機で属性を付けられない環境でも、3つの入口が共通検査を重複排除より前に通すことを確認する。
Describe 'case-sensitive rejection through every input entry point (simulated, F01)' {
    BeforeAll {
        $script:simDir = Join-Path $TestDrive 'cs-simulated'
        [IO.Directory]::CreateDirectory($script:simDir) | Out-Null
        Set-Content -LiteralPath (Join-Path $script:simDir 'Doc.pdf') -Value '%PDF-1.4 sim' -NoNewline
    }

    BeforeEach {
        Mock Assert-InputDirectoryCaseInsensitive {
            if ($Path -eq $script:simDir) { throw [PathGuardException]::new("input-guard: case-sensitive directory is unsupported ($Path).") }
        }
    }

    It 'rejects the CLI folder, the CLI file and a manifest' {
        { New-InputManifestFromPath -InputPath $script:simDir } | Should -Throw -ExceptionType ([PathGuardException])
        { New-InputManifestFromPath -InputPath (Join-Path $script:simDir 'Doc.pdf') } | Should -Throw -ExceptionType ([PathGuardException])
        $manifest = Join-Path $TestDrive 'simulated.json'
        Write-ManifestFile -Path $manifest -InputPaths @((Join-Path $script:simDir 'Doc.pdf'), (Join-Path $script:simDir 'doc.pdf'))
        { Read-InputManifest -Path $manifest } | Should -Throw -ExceptionType ([PathGuardException])
    }

    It 'keeps the GUI queue empty' {
        Reset-GuiQueue
        Add-GuiInputPaths -Paths @($script:simDir, (Join-Path $script:simDir 'Doc.pdf'))
        $script:QueuePaths.Count | Should -Be 0
        @($script:GuiLog | Where-Object { $_ -like '*case-sensitive directory*' }).Count | Should -Be 2
    }
}

Describe 'ordinary case-insensitive directories keep de-duplication (F01)' {
    It 'collapses two spellings of the same file into one item in the CLI manifest, an existing manifest and the GUI' {
        $dir = Join-Path $TestDrive 'plain'
        [IO.Directory]::CreateDirectory($dir) | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'Same.pdf') -Value '%PDF-1.4 same' -NoNewline
        $manifest = Join-Path $TestDrive 'plain.json'
        Write-ManifestFile -Path $manifest -InputPaths @((Join-Path $dir 'Same.pdf'), (Join-Path $dir 'SAME.pdf'), (Join-Path $dir 'same.pdf'))

        @((New-InputManifestFromPath -InputPath $dir).items).Count | Should -Be 1
        @((Read-InputManifest -Path $manifest).items).Count | Should -Be 1
        Reset-GuiQueue
        Add-GuiInputPaths -Paths @((Join-Path $dir 'Same.pdf'), (Join-Path $dir 'same.pdf'))
        $script:QueuePaths.Count | Should -Be 1
    }
}
