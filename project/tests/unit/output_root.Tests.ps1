BeforeAll {
    $env:PDFCOMP_SKIP_MAIN = '1'
    . (Join-Path $PSScriptRoot '..\..\_internal' 'compress.ps1')

    $script:OutRoot = Join-Path ([System.IO.Path]::GetTempPath()) "pdfcomp-outroot-$([Guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $script:OutRoot -Force | Out-Null

    function Resolve-TestOutputPath {
        param(
            [Parameter(Mandatory)][System.IO.FileInfo]$Pdf,
            [Parameter(Mandatory)][string]$SourceRoot,
            [Parameter(Mandatory)][string]$OutputRoot,
            [Parameter(Mandatory)][bool]$UseOutsideOutputRoot,
            [Parameter(Mandatory)][ref]$SeenMap
        )
        $context = New-OutputPathContext -SourceRoot $SourceRoot -OutputRoot $OutputRoot -UseOutsideOutputRoot $UseOutsideOutputRoot
        Resolve-OutputPath -Pdf $Pdf -Context $context -SeenMap $SeenMap
    }
}

AfterAll {
    if (Test-Path -LiteralPath $script:OutRoot) {
        Remove-Item -LiteralPath $script:OutRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    Remove-Item Env:PDFCOMP_SKIP_MAIN -ErrorAction SilentlyContinue
}

# このファイルは Windows のパス意味論（ドライブレター root、末尾スペース/ドットの禁止、
# バックスラッシュ区切り）に対する Resolve-OutputPath の挙動を検証する。
# 非 Windows では path-guard が drive-letter root を要求して例外になり前提が成立しない。
Describe 'Resolve-OutputPath sanitization collision (P1-1)' -Tag 'WindowsOnly' {
    BeforeEach {
        $script:SeenMap = @{}
    }

    It 'two source files whose stems sanitize to the same name resolve to distinct outputs' {
        # 'foo .pdf' (trailing space in stem) and 'foo.pdf' both sanitize to
        # safeStem='foo'. The trailing space is stripped by ConvertTo-SafeSegment.
        $pdfA = [System.IO.FileInfo]::new('C:\src\dir\foo .pdf')
        $pdfB = [System.IO.FileInfo]::new('C:\src\dir\foo.pdf')

        $outA = Resolve-TestOutputPath -Pdf $pdfA -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)
        $outB = Resolve-TestOutputPath -Pdf $pdfB -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)

        $outA | Should -Not -BeNullOrEmpty
        $outB | Should -Not -BeNullOrEmpty
        $outA | Should -Not -Be $outB
        # Same registered key only once, both leaves stored.
        $script:SeenMap.Keys.Count | Should -Be 2
        # The transformed stem has a stable suffix even when resolved first.
        $leafA = Split-Path -Leaf $outA
        $leafB = Split-Path -Leaf $outB
        ($leafA + $leafB) | Should -Match 'foo~[0-9a-f]{12}\.compressed\.pdf'
    }

    It 'two source files in differently-named directories that sanitize to the same dir resolve distinctly' {
        # 'a .' (trailing space+dot trimmed) and 'a' both sanitize to 'a'.
        $pdfA = [System.IO.FileInfo]::new('C:\src\dir\a .\file.pdf')
        $pdfB = [System.IO.FileInfo]::new('C:\src\dir\a\file.pdf')

        $outA = Resolve-TestOutputPath -Pdf $pdfA -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)
        $outB = Resolve-TestOutputPath -Pdf $pdfB -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)

        $outA | Should -Not -Be $outB
    }

    It 'same source file processed twice does not double-register (idempotent)' {
        $pdf = [System.IO.FileInfo]::new('C:\src\dir\only.pdf')
        $out1 = Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)
        $out2 = Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)

        $out1 | Should -Be $out2
        $script:SeenMap.Keys.Count | Should -Be 1
    }

    It 'default OutputRoot branch also detects sanitization collisions (UseOutsideOutputRoot=$false)' {
        # Two files with stems that collapse to the same sanitized name.
        $pdfA = [System.IO.FileInfo]::new('C:\src\dir\bar .pdf')
        $pdfB = [System.IO.FileInfo]::new('C:\src\dir\bar.pdf')

        # Default branch calls Assert-WritePathInsideTool; stub it to bypass
        # the tool-root requirement so we can use a temp output root.
        function Assert-WritePathInsideTool { param($TargetPath) return $TargetPath }

        $outA = Resolve-TestOutputPath -Pdf $pdfA -SourceRoot $pdfA.DirectoryName -OutputRoot $script:OutRoot -UseOutsideOutputRoot $false -SeenMap ([ref]$script:SeenMap)
        $outB = Resolve-TestOutputPath -Pdf $pdfB -SourceRoot $pdfB.DirectoryName -OutputRoot $script:OutRoot -UseOutsideOutputRoot $false -SeenMap ([ref]$script:SeenMap)

        $outA | Should -Not -Be $outB
    }
}

Describe 'Resolve-OutputPath mirroring under explicit OutputRoot (P1-1 regression)' -Tag 'WindowsOnly' {
    BeforeEach {
        $script:SeenMap = @{}
    }

    It 'preserves relative subdirectories under -OutputRoot' {
        $pdf = [System.IO.FileInfo]::new('C:\src\dir\sub\nested\paper.pdf')
        $out = Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)

        $origin = Get-OutputOriginId $pdf
        $out | Should -Match ([regex]::Escape((Join-Path $script:OutRoot ($origin + '\src\dir\sub\nested\paper.compressed.pdf'))))
    }

    It 'uses the absolute input hierarchy for a single file' {
        $pdf = [System.IO.FileInfo]::new('C:\src\dir\onlyfile.pdf')
        $out = Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$script:SeenMap)

        $origin = Get-OutputOriginId $pdf
        $out | Should -Be (Join-Path $script:OutRoot ($origin + '\src\dir\onlyfile.compressed.pdf'))
    }
}

# F01: 出力先は処理順・入力ルート・同一run内の遭遇順に依存しない。
Describe 'Resolve-OutputPath order-independent sanitization (F01)' -Tag 'WindowsOnly' {
    BeforeAll {
        function Resolve-IsolatedRun {
            param([string[]]$Paths,[string]$SourceRoot)
            $seen = @{}
            $result = @{}
            foreach ($path in $Paths) {
                $result[$path] = Resolve-TestOutputPath -Pdf ([IO.FileInfo]::new($path)) -SourceRoot $SourceRoot -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$seen)
            }
            return $result
        }
    }

    It 'keeps <Plain> and its sanitized twin <Transformed> distinct in either order and in separate runs' -ForEach @(
        @{ Transformed = 'C:\src\dir\report..pdf'; Plain = 'C:\src\dir\report.pdf'; PlainLeaf = 'report.compressed.pdf' }
        @{ Transformed = 'C:\src\dir\con.pdf';     Plain = 'C:\src\dir\con_.pdf';   PlainLeaf = 'con_.compressed.pdf' }
    ) {
        $forward = Resolve-IsolatedRun -Paths @($Transformed, $Plain) -SourceRoot 'C:\src\dir'
        $reverse = Resolve-IsolatedRun -Paths @($Plain, $Transformed) -SourceRoot 'C:\src\dir'
        $transformedOnly = Resolve-IsolatedRun -Paths @($Transformed) -SourceRoot 'C:\src'
        $plainOnly = Resolve-IsolatedRun -Paths @($Plain) -SourceRoot 'C:\'

        $forward[$Transformed] | Should -Not -Be $forward[$Plain]
        $reverse[$Transformed] | Should -Be $forward[$Transformed]
        $reverse[$Plain] | Should -Be $forward[$Plain]
        $transformedOnly[$Transformed] | Should -Be $forward[$Transformed]
        $plainOnly[$Plain] | Should -Be $forward[$Plain]
        Split-Path -Leaf $forward[$Plain] | Should -Be $PlainLeaf
        Split-Path -Leaf $forward[$Transformed] | Should -Match '~[0-9a-f]{12}\.compressed\.pdf$'
    }

    It 'reserves the generated suffix so an existing stem cannot alias a transformed name' {
        $transformed = 'C:\src\dir\report..pdf'
        $suffixed = (Resolve-IsolatedRun -Paths @($transformed) -SourceRoot 'C:\src\dir')[$transformed]
        $stem = (Split-Path -Leaf $suffixed) -replace '\.compressed\.pdf$', ''
        $lookalike = "C:\src\dir\$stem.pdf"

        $lookalikeOut = (Resolve-IsolatedRun -Paths @($lookalike) -SourceRoot 'C:\src\dir')[$lookalike]
        $lookalikeOut | Should -Not -Be $suffixed
        Split-Path -Leaf $lookalikeOut | Should -Match "^$([regex]::Escape($stem))~[0-9a-f]{12}\.compressed\.pdf$"
    }

    It 'rejects two different inputs that resolve to the same target in one run' {
        $seen = @{ }
        $pdf = [IO.FileInfo]::new('C:\src\dir\same.pdf')
        $target = Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$seen)
        $key = @($seen.Keys)[0]
        $seen[$key] = 'c:\another\input.pdf'

        { Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\src\dir' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$seen) } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*different inputs resolve*'
        $target | Should -Not -BeNullOrEmpty
    }
}

Describe 'Resolve-OutputPath transaction path length (F01)' -Tag 'WindowsOnly' {
    It 'fails during resolution, before any output or temporary file exists, when the target is too long' {
        $seen = @{}
        $deep = 'C:\src\' + ((1..12 | ForEach-Object { 'segment-' + ('x' * 12) }) -join '\') + '\long.pdf'
        $outputRoot = Join-Path $TestDrive 'out'
        { Resolve-TestOutputPath -Pdf ([IO.FileInfo]::new($deep)) -SourceRoot 'C:\src' -OutputRoot $outputRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$seen) } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*too long*'
        Test-Path -LiteralPath $outputRoot | Should -BeFalse
        $seen.Count | Should -Be 0
    }

    It 'rejects a leaf whose transaction journal name would exceed the file-name limit' {
        $seen = @{}
        $pdf = [IO.FileInfo]::new('C:\s\' + ('n' * 200) + '.pdf')
        { Resolve-TestOutputPath -Pdf $pdf -SourceRoot 'C:\s' -OutputRoot 'C:\o' -UseOutsideOutputRoot $true -SeenMap ([ref]$seen) } |
            Should -Throw -ExceptionType ([PathGuardException]) -ExpectedMessage '*too long*'
    }

    It 'accepts an ordinary nested path' {
        $seen = @{}
        $out = Resolve-TestOutputPath -Pdf ([IO.FileInfo]::new('C:\src\a\b\c.pdf')) -SourceRoot 'C:\src' -OutputRoot $script:OutRoot -UseOutsideOutputRoot $true -SeenMap ([ref]$seen)
        $out.Length | Should -BeLessThan 260
    }
}
