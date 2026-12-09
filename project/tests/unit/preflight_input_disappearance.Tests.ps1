BeforeAll {
    $previousSkipMain = $env:PDFCOMP_SKIP_MAIN
    $env:PDFCOMP_SKIP_MAIN = '1'
    . (Join-Path $PSScriptRoot '..\..\_internal\compress.ps1')
    if ($null -eq $previousSkipMain) { Remove-Item Env:PDFCOMP_SKIP_MAIN -ErrorAction SilentlyContinue }
    else { $env:PDFCOMP_SKIP_MAIN = $previousSkipMain }

    function Write-DiagnosisManifest {
        param([string]$Path,[string[]]$InputPaths)
        @{
            version = '1.0'
            defaults = @{ mode = 'auto'; safety_mode = 'Safe'; target_bytes = $null; ocr = @{ enabled = $false; languages = @() } }
            items = @($InputPaths | ForEach-Object { @{ input_path = $_ } })
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
    }

    # Write-StatusJsonLine has an OrderedDictionary parameter that Pester cannot
    # wrap in a mock hook. Replace it in this scope to record the status events.
    function Write-StatusJsonLine { param($Payload) $script:events.Add([pscustomobject]$Payload) }

    function Get-AnalysisEvents { @($script:events | Where-Object { $_.event -eq 'analysis' }) }
    function Get-SummaryEvent { @($script:events | Where-Object { $_.event -eq 'summary' })[0] }
}

# F04: 個別入力の消失・読取不能は、どの時点で起きても1件分の失敗analysisになり、前後の正常項目の診断を止めない。
Describe 'preflight diagnosis survives an input that disappears (F04)' {
    BeforeEach {
        $script:events = [Collections.Generic.List[object]]::new()
        $script:inputRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($script:inputRoot) | Out-Null
        $script:first = Join-Path $script:inputRoot '1-first.pdf'
        $script:mid = Join-Path $script:inputRoot '2-mid.pdf'
        $script:last = Join-Path $script:inputRoot '3-last.pdf'
        foreach ($path in @($script:first, $script:mid, $script:last)) { [IO.File]::WriteAllBytes($path, [byte[]]::new(1000)) }
        $script:WorkRoot = Join-Path $TestDrive 'work'
        [IO.Directory]::CreateDirectory($script:WorkRoot) | Out-Null
        $script:outputRoot = Join-Path $TestDrive 'out'
        $script:logPath = Join-Path $TestDrive 'log.jsonl'

        Mock Assert-WritePathInsideTool { param($TargetPath) $TargetPath }
        Mock Invoke-WorkDirCleanup { }
        Mock Get-ResolvedTools {
            [pscustomobject]@{
                qpdf = 'missing-qpdf'; pdfinfo = 'missing-pdfinfo'; pdfimages = 'missing-pdfimages'; pdfsig = 'missing-pdfsig'; pdfdetach = 'missing-pdfdetach'; ghostscript = 'missing-ghostscript'
                capabilities = [pscustomobject]@{
                    missing_required = @(); safe_ready = $true
                    entries = @{ qpdf = [pscustomobject]@{ found = $true; path = 'missing-qpdf' } }
                }
            }
        }
        Mock Get-Strategies { [pscustomobject]@{ allowed_dpi = @(120,150,180); strategies = @() } }
        Mock Select-CompressionStrategy { [pscustomobject]@{ strategy_id = 'qpdf-lossless'; reason = 'unit-f04'; fallback = $null } }
        Mock Get-PdfMetrics {
            if (-not (Test-Path -LiteralPath $PdfPath)) { throw [IO.FileNotFoundException]::new("vanished: $PdfPath") }
            [pscustomobject]@{ error = $null; pageCount = 1; fileSize = 1000; imageCount = 0; imageBytes = 0; imageRatio = 0; avgDpi = $null; hasImages = $false; encodings = @{}; pageImageDensity = 0; warnings = @() }
        }
    }

    It 'reports the missing item and both neighbours when it vanished <When>' -ForEach @(
        @{ When = 'before the manifest was read'; Point = 'before-read' }
        @{ When = 'after enumeration, during normalization'; Point = 'normalizing' }
        @{ When = 'after the manifest was fixed, before Main opened it'; Point = 'before-get-item' }
        @{ When = 'after diagnosis started'; Point = 'diagnosing' }
    ) {
        $mainArgs = @{ OutputRoot = $script:outputRoot; LogPath = $script:logPath; PreflightOnly = $true; StatusJson = $true }
        switch ($Point) {
            'before-read' {
                $manifest = Join-Path $TestDrive 'before-read.json'
                Write-DiagnosisManifest -Path $manifest -InputPaths @($script:first, $script:mid, $script:last)
                Remove-Item -LiteralPath $script:mid
                $mainArgs.InputManifest = $manifest
            }
            'normalizing' {
                Mock ConvertTo-AbsolutePdfInput {
                    if ($InputPath -eq $script:mid) { Remove-Item -LiteralPath $InputPath }
                    (Assert-InputPathReadable -InputPath $InputPath).path
                }
                $mainArgs.InputPath = $script:inputRoot
            }
            'before-get-item' {
                $script:prebuilt = New-InputManifestFromPath -InputPath $script:inputRoot
                Remove-Item -LiteralPath $script:mid
                Mock New-InputManifestFromPath { $script:prebuilt }
                $mainArgs.InputPath = $script:inputRoot
            }
            'diagnosing' {
                Mock Get-PdfMetrics {
                    if ($PdfPath -eq $script:mid) { Remove-Item -LiteralPath $PdfPath -ErrorAction SilentlyContinue; throw [IO.FileNotFoundException]::new("vanished: $PdfPath") }
                    [pscustomobject]@{ error = $null; pageCount = 1; fileSize = 1000; imageCount = 0; imageBytes = 0; imageRatio = 0; avgDpi = $null; hasImages = $false; encodings = @{}; pageImageDensity = 0; warnings = @() }
                }
                $mainArgs.InputPath = $script:inputRoot
            }
        }

        Invoke-PdfCompressorMain @mainArgs | Should -Be 1

        $analyses = Get-AnalysisEvents
        $analyses.Count | Should -Be 3
        @($analyses.file) | Should -Be @($script:first, $script:mid, $script:last)
        $failed = @($analyses | Where-Object status -eq 'fail')
        $failed.Count | Should -Be 1
        $failed[0].file | Should -Be $script:mid
        $failed[0].safety_action | Should -Be 'unavailable'
        $failed[0].verification_status | Should -Be 'not-run'
        $failed[0].page_count | Should -BeNullOrEmpty
        @($analyses | Where-Object { $_.file -ne $script:mid -and $_.status -eq 'fail' }).Count | Should -Be 0
        $summary = Get-SummaryEvent
        $summary.analyzed | Should -Be 3
        $summary.failed | Should -Be 1
    }

    It 'diagnoses readable siblings when one directory cannot be listed' {
        $blocked = Join-Path $script:inputRoot 'blocked'
        $open = Join-Path $script:inputRoot 'open'
        [IO.Directory]::CreateDirectory($blocked) | Out-Null
        [IO.Directory]::CreateDirectory($open) | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $blocked 'hidden.pdf'), [byte[]]::new(1000))
        [IO.File]::WriteAllBytes((Join-Path $open 'visible.pdf'), [byte[]]::new(1000))
        Mock Get-ChildItem -ParameterFilter { $LiteralPath -eq $blocked } { throw [UnauthorizedAccessException]::new("denied: $blocked") }

        Invoke-PdfCompressorMain -InputPath $script:inputRoot -OutputRoot $script:outputRoot -LogPath $script:logPath -PreflightOnly -StatusJson | Should -Be 1

        $analyses = Get-AnalysisEvents
        $analyses.Count | Should -Be 5
        $failed = @($analyses | Where-Object status -eq 'fail')
        $failed.Count | Should -Be 1
        $failed[0].file | Should -Be $blocked
        @($analyses.file) | Should -Contain (Join-Path $open 'visible.pdf')
        @($analyses.file) | Should -Not -Contain (Join-Path $blocked 'hidden.pdf')
        (Get-SummaryEvent).failed | Should -Be 1
    }

    It 'returns 1 with one failed analysis per item when every input disappears before reading' {
        $manifest = Join-Path $TestDrive 'all-missing.json'
        Write-DiagnosisManifest -Path $manifest -InputPaths @($script:first, $script:mid, $script:last)
        Remove-Item -LiteralPath $script:first, $script:mid, $script:last
        Invoke-PdfCompressorMain -InputManifest $manifest -OutputRoot $script:outputRoot -LogPath $script:logPath -PreflightOnly -StatusJson | Should -Be 1
        @(Get-AnalysisEvents | Where-Object status -eq 'fail').Count | Should -Be 3
        (Get-SummaryEvent).failed | Should -Be 3
    }

    It 'returns 0 and three analyses when nothing disappears' {
        Invoke-PdfCompressorMain -InputPath $script:inputRoot -OutputRoot $script:outputRoot -LogPath $script:logPath -PreflightOnly -StatusJson | Should -Be 0
        @(Get-AnalysisEvents).Count | Should -Be 3
        (Get-SummaryEvent).failed | Should -Be 0
    }

    It 'still stops the whole run for <Name> instead of treating it as one item' -ForEach @(
        @{ Name = 'a UNC input'; Expected = 3; Kind = 'unc' }
        @{ Name = 'malformed manifest JSON'; Expected = 3; Kind = 'json' }
        @{ Name = 'a manifest risk consent without acceptance'; Expected = 3; Kind = 'consent' }
        @{ Name = 'missing required tools'; Expected = 2; Kind = 'tools' }
    ) {
        $mainArgs = @{ OutputRoot = $script:outputRoot; LogPath = $script:logPath; PreflightOnly = $true; StatusJson = $true }
        switch ($Kind) {
            'unc' { $mainArgs.InputPath = '\\server\share\input.pdf' }
            'json' {
                $manifest = Join-Path $TestDrive 'broken.json'
                Set-Content -LiteralPath $manifest -Value '{ not json'
                $mainArgs.InputManifest = $manifest
            }
            'consent' {
                $manifest = Join-Path $TestDrive 'consent.json'
                @{
                    version = '1.0'
                    defaults = @{ mode = 'auto'; safety_mode = 'Safe'; target_bytes = $null; ocr = @{ enabled = $false; languages = @() } }
                    items = @(@{ input_path = $script:first; allow_signed_pdf = $true })
                } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $manifest -Encoding UTF8
                $mainArgs.InputManifest = $manifest
            }
            'tools' {
                Mock Get-ResolvedTools { [pscustomobject]@{ capabilities = [pscustomobject]@{ missing_required = @('qpdf'); safe_ready = $false } } }
                $mainArgs.InputPath = $script:inputRoot
            }
        }
        Invoke-PdfCompressorMain @mainArgs | Should -Be $Expected
        @(Get-AnalysisEvents).Count | Should -Be 0
    }
}
