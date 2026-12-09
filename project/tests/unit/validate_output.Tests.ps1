Set-StrictMode -Version Latest

BeforeAll {
    $internalRoot = Join-Path $PSScriptRoot '..\..\_internal'
    . (Join-Path $internalRoot 'tool-resolver.ps1')
    . (Join-Path $internalRoot 'pdf-structure.ps1')
    . (Join-Path $internalRoot 'validate_output.ps1')
    . (Join-Path $internalRoot 'inspect_pdf_features.ps1')
    function New-KnownFeatureResult {
        $features = @{}
        foreach ($name in (Get-SafetyPolicyDefinition).features.PSObject.Properties.Name) { $features[$name] = 'absent' }
        return $features
    }
    $script:qpdf = Find-ToolExecutable -Name 'qpdf'
    $script:fixture = Join-Path $PSScriptRoot '..\fixtures\pdf\minimal-text.pdf'
}

Describe 'Validate-CompressedPdf' -Tag 'ExternalTool' {
    It 'accepts a valid unchanged candidate after qpdf check' {
        if (-not $script:qpdf) {
            Set-ItResult -Skipped -Because 'qpdf is not available'
            return
        }
        $before = [pscustomobject]@{ status = 'verified'; page_count = 1; pages = @([pscustomobject]@{ media_box = @(0,0,612,792); crop_box = @(0,0,612,792); rotate = 0 }) }
        $after = [pscustomobject]@{ status = 'verified'; page_count = 1; pages = @([pscustomobject]@{ media_box = @(0,0,612,792); crop_box = @(0,0,612,792); rotate = 0 }) }
        $result = Validate-CompressedPdf -InputPdf $script:fixture -CandidatePdf $script:fixture -QpdfExe $script:qpdf -PdfInfoExe 'unused' -BeforeStructure $before -AfterStructure $after -BeforeFeatures (New-KnownFeatureResult) -AfterFeatures (New-KnownFeatureResult) -SafetyMode Safe
        $result.accepted | Should -BeTrue
        $result.status | Should -Be 'verified'
        $result.reasons | Should -BeNullOrEmpty
    }

    It 'rejects an invalid candidate PDF' {
        if (-not $script:qpdf) {
            Set-ItResult -Skipped -Because 'qpdf is not available'
            return
        }
        $candidate = Join-Path $TestDrive 'invalid.pdf'
        Set-Content -LiteralPath $candidate -Value 'not a PDF' -Encoding ascii
        $result = Validate-CompressedPdf -InputPdf $script:fixture -CandidatePdf $candidate -QpdfExe $script:qpdf -PdfInfoExe 'unused' -SafetyMode Safe
        $result.accepted | Should -BeFalse
        $result.status | Should -BeIn @('rejected','tool-failure')
        ($result.reasons -join ';') | Should -Match 'qpdf-output-'
    }

    It 'uses data policy to reject Safe loss of preserve features' {
        if (-not $script:qpdf) {
            Set-ItResult -Skipped -Because 'qpdf is not available'
            return
        }
        $before = [pscustomobject]@{ status = 'verified'; page_count = 1; pages = @([pscustomobject]@{ media_box = @(0,0,612,792); crop_box = @(0,0,612,792); rotate = 0 }) }
        $after = $before
        $beforeFeatures = New-KnownFeatureResult; $beforeFeatures.attachments = 'present'
        $afterFeatures = New-KnownFeatureResult
        $result = Validate-CompressedPdf -InputPdf $script:fixture -CandidatePdf $script:fixture -QpdfExe $script:qpdf -PdfInfoExe 'unused' -BeforeStructure $before -AfterStructure $after -BeforeFeatures $beforeFeatures -AfterFeatures $afterFeatures -SafetyMode Safe
        $result.accepted | Should -BeFalse
        $result.status | Should -Be 'rejected'
        $result.reasons | Should -Contain 'feature-loss:attachments'
    }

    It 'records Off-mode feature loss without rejecting the candidate' {
        if (-not $script:qpdf) {
            Set-ItResult -Skipped -Because 'qpdf is not available'
            return
        }
        $before = [pscustomobject]@{ status = 'verified'; page_count = 1; pages = @([pscustomobject]@{ media_box = @(0,0,612,792); crop_box = @(0,0,612,792); rotate = 0 }) }
        $after = $before
        $beforeFeatures = New-KnownFeatureResult; $beforeFeatures.attachments = 'present'
        $afterFeatures = New-KnownFeatureResult
        $result = Validate-CompressedPdf -InputPdf $script:fixture -CandidatePdf $script:fixture -QpdfExe $script:qpdf -PdfInfoExe 'unused' -BeforeStructure $before -AfterStructure $after -BeforeFeatures $beforeFeatures -AfterFeatures $afterFeatures -SafetyMode Off
        $result.accepted | Should -BeTrue
        $result.status | Should -Be 'verified'
        $result.reasons | Should -Contain 'feature-loss-recorded:attachments'
    }

    It 'checks attachment keys, names and decoded bytes across qpdf rewrites' {
        $pdfinfo = Find-ToolExecutable -Name 'pdfinfo'
        if (!$script:qpdf -or !$pdfinfo) { Set-ItResult -Skipped -Because 'qpdf and pdfinfo are required'; return }
        $a = Join-Path $TestDrive 'a.txt'
        $b = Join-Path $TestDrive 'b.txt'
        $source = Join-Path $TestDrive 'attachments.pdf'
        $candidate = Join-Path $TestDrive 'candidate.pdf'
        [IO.File]::WriteAllText($a,'A')
        [IO.File]::WriteAllText($b,'B')
        & $script:qpdf $script:fixture --add-attachment $a -- --add-attachment $b -- $source
        $LASTEXITCODE | Should -Be 0
        $original = Get-PdfFeatures -PdfPath $source -QpdfExe $script:qpdf -PdfInfoExe $pdfinfo
        $original.features.attachments.state | Should -Be 'present'
        $snapshot = [pscustomobject]@{ status = 'verified'; page_count = 1; pages = @([pscustomobject]@{ media_box = @(0,0,612,792); crop_box = @(0,0,612,792); rotate = 0 }) }
        $validation = @{ InputPdf = $source; CandidatePdf = $candidate; QpdfExe = $script:qpdf; PdfInfoExe = 'unused'; BeforeStructure = $snapshot; AfterStructure = $snapshot; BeforeFeatures = $original; SafetyMode = 'Safe' }
        foreach ($case in @('rewritten','missing','replaced','renamed')) {
            [string[]]$options = switch ($case) {
                'rewritten' { '--object-streams=generate' }
                'missing' { '--remove-attachment=b.txt' }
                'replaced' { '--add-attachment'; $a; '--key=b.txt'; '--filename=b.txt'; '--replace'; '--' }
                'renamed' { '--add-attachment'; $b; '--key=b.txt'; '--filename=new.txt'; '--replace'; '--' }
            }
            & $script:qpdf $source @options $candidate
            $LASTEXITCODE | Should -Be 0
            $after = Get-PdfFeatures -PdfPath $candidate -QpdfExe $script:qpdf -PdfInfoExe $pdfinfo
            $result = Validate-CompressedPdf @validation -AfterFeatures $after
            $result.accepted | Should -Be ($case -eq 'rewritten') -Because $case
            if ($case -ne 'rewritten') { $result.reasons | Should -Contain 'feature-loss:attachments' }
        }
        # Move the file specs from the names tree to the catalog's /AF array.
        # qpdf then reports no named attachments, but the PDF still embeds files.
        $qjson = (& $script:qpdf --json $source | Out-String) | ConvertFrom-Json -AsHashtable
        $objects = $qjson.qpdf[1]
        $catalog = $objects['obj:' + $objects.trailer.value['/Root']].value
        $catalog.Remove('/Names')
        $catalog['/AF'] = @($qjson.attachments.Values | ForEach-Object { $_.filespec })
        $patch = Join-Path $TestDrive 'associated.json'
        @{ qpdf = $qjson.qpdf } | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $patch -Encoding utf8
        & $script:qpdf $source "--update-from-json=$patch" $candidate
        $LASTEXITCODE | Should -Be 0
        $associated = Get-PdfFeatures -PdfPath $candidate -QpdfExe $script:qpdf -PdfInfoExe $pdfinfo
        $associated.features.attachments.state | Should -Be 'present'
        $associated.attachment_streams | Should -BeNullOrEmpty
        (Validate-CompressedPdf @validation -AfterFeatures $associated).reasons | Should -Contain 'attachment-verification-unavailable'

        $after.attachment_streams = $null
        (Validate-CompressedPdf @validation -AfterFeatures $after).reasons | Should -Contain 'attachment-verification-unavailable'
    }
}
