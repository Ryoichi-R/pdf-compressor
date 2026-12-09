# Copyright (c) 2026 Ryoichi-R and contributors
# Licensed under the MIT License.
# See LICENSE in the repository root for the full license text.

<#
.SYNOPSIS
    Validate candidate PDFs before they leave _work.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Normalize-QpdfWarning {
    param([Parameter(Mandatory)][string]$Line)
    $text = $Line -replace '(?i)([A-Za-z]:\\|/)[^\s]+','<path>'
    $text = $text -replace '(?i)offset\s+\d+','offset N'
    $text = $text -replace '(?i)object\s+\d+\s+\d+','object N M'
    $text = $text -replace '(?i)0x[0-9a-f]+','0xADDR'
    $category = if ($text -match '(?i)damaged|recover|xref') { 'damaged-xref' }
               elseif ($text -match '(?i)syntax|parse') { 'syntax' }
               elseif ($text -match '(?i)stream') { 'stream' }
               elseif ($text -match '(?i)encrypt|password') { 'encryption' }
               elseif ($text -match '(?i)linear') { 'linearization' }
               else { 'unclassified-warning' }
    return [pscustomobject]@{ category = $category; severity = if ($category -eq 'unclassified-warning') { 'unknown' } else { 'warning' }; text = $text }
}

function Invoke-QpdfCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$QpdfExe,[Parameter(Mandatory)][string]$PdfPath)
    if (-not (Test-Path -LiteralPath $QpdfExe -PathType Leaf)) {
        return [pscustomobject]@{ status = 'unavailable'; exit_code = $null; warnings = @(); raw = 'qpdf-not-found' }
    }
    try {
        $out = @(& $QpdfExe '--check' '--' $PdfPath 2>&1)
        $rc = [int]$LASTEXITCODE
        $lines = @($out | ForEach-Object { [string]$_ } | Where-Object { $_ -match '(?i)warning|error|damaged|syntax|stream|xref|linear' })
        $warnings = @($lines | ForEach-Object { Normalize-QpdfWarning -Line $_ })
        $status = switch ($rc) { 0 { 'clean' } 3 { 'warning' } 2 { 'error' } default { 'tool-failure' } }
        return [pscustomobject]@{ status = $status; exit_code = $rc; warnings = @($warnings); raw = (($out -join "`n").Substring(0,[math]::Min(4096,(($out -join "`n").Length)))) }
    } catch { return [pscustomobject]@{ status = 'tool-failure'; exit_code = $null; warnings = @([pscustomobject]@{ category = 'unclassified-warning'; severity = 'unknown'; text = $_.Exception.Message }); raw = $_.Exception.Message } }
}

if (-not (Get-Command Get-PdfFeatureStateValue -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'safety-policy.ps1')
}

function Get-ValidationFeaturePolicyAction {
    param([string]$Name,[string]$SafetyMode,[object]$Policy = (Get-SafetyPolicyDefinition))
    Get-SafetyPolicyAction -Policy $Policy -FeatureName $Name -SafetyMode $SafetyMode
}

function Get-AttachmentStreamDigest {
    param([string]$QpdfExe,[string]$PdfPath,[string]$ObjectId)
    $process = [Diagnostics.Process]::new()
    $hash = [Security.Cryptography.SHA256]::Create()
    try {
        $process.StartInfo.FileName = $QpdfExe
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        foreach ($arg in @("--show-object=$ObjectId",'--filtered-stream-data','--',$PdfPath)) {
            $process.StartInfo.ArgumentList.Add($arg)
        }
        [void]$process.Start()
        $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        $digest = $hash.ComputeHash($process.StandardOutput.BaseStream)
        $process.WaitForExit()
        [void]$stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) { throw 'Unable to read attachment stream.' }
        return [BitConverter]::ToString($digest)
    } finally {
        $hash.Dispose()
        $process.Dispose()
    }
}

function Test-AttachmentPreservation {
    param([string]$QpdfExe,[string]$InputPdf,[string]$CandidatePdf,[object]$BeforeFeatures,[object]$AfterFeatures)
    $before = Get-SafetyProperty $BeforeFeatures 'attachment_streams'
    $after = Get-SafetyProperty $AfterFeatures 'attachment_streams'
    if (!$before -or !$after -or !$before.Count -or !$after.Count) { return 'attachment-verification-unavailable' }
    if ($before.Count -ne $after.Count) { return 'feature-loss:attachments' }
    $inputHashes = @{}
    $outputHashes = @{}
    try {
        foreach ($key in $before.Keys) {
            if (!$after.ContainsKey($key)) { return 'feature-loss:attachments' }
            $inputId = $before[$key]
            $outputId = $after[$key]
            if (!$inputHashes.ContainsKey($inputId)) { $inputHashes[$inputId] = Get-AttachmentStreamDigest $QpdfExe $InputPdf $inputId }
            if (!$outputHashes.ContainsKey($outputId)) { $outputHashes[$outputId] = Get-AttachmentStreamDigest $QpdfExe $CandidatePdf $outputId }
            if ($inputHashes[$inputId] -ne $outputHashes[$outputId]) { return 'feature-loss:attachments' }
        }
    } catch { return 'attachment-verification-unavailable' }
    return $null
}

function Validate-CompressedPdf {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InputPdf,
        [Parameter(Mandatory)][string]$CandidatePdf,
        [Parameter(Mandatory)][string]$QpdfExe,
        [Parameter(Mandatory)][string]$PdfInfoExe,
        [object]$BeforeStructure,
        [object]$AfterStructure,
        [object]$BeforeFeatures,
        [object]$AfterFeatures,
        [ValidateSet('Safe','Warn','Off')][string]$SafetyMode = 'Safe',
        [ValidateRange(0.01, 1.0)][decimal]$StructureBoxTolerance = 0.01
    )
    $inputCheck = Invoke-QpdfCheck -QpdfExe $QpdfExe -PdfPath $InputPdf
    $outputCheck = Invoke-QpdfCheck -QpdfExe $QpdfExe -PdfPath $CandidatePdf
    $reasons = @()
    $status = 'verified'
    if ($inputCheck.status -eq 'unavailable') { $status = 'unavailable'; $reasons += 'qpdf-input-unavailable' }
    elseif ($inputCheck.status -in @('error','tool-failure')) { $status = 'rejected'; $reasons += "qpdf-input-$($inputCheck.status)" }
    if ($outputCheck.status -eq 'unavailable') { $status = Select-StrongerVerification $status 'unavailable'; $reasons += 'qpdf-unavailable' }
    elseif ($outputCheck.status -in @('error','tool-failure')) { $status = 'rejected'; $reasons += "qpdf-output-$($outputCheck.status)" }
    elseif ($outputCheck.status -eq 'warning') {
        $inputCategories = @($inputCheck.warnings | ForEach-Object { $_.category })
        $newWarnings = @($outputCheck.warnings | Where-Object { $inputCategories -notcontains $_.category })
        $unknownWarnings = @($outputCheck.warnings | Where-Object { $_.severity -eq 'unknown' })
        if ($unknownWarnings.Count -gt 0) {
            $reasons += 'unclassified-qpdf-warning'
            if ($SafetyMode -eq 'Safe') { $status = 'rejected' }
            elseif ($status -eq 'verified') { $status = 'warning' }
        }
        if ($newWarnings.Count -gt 0) {
            if ($SafetyMode -eq 'Safe') { $status = 'rejected' }
            elseif ($status -eq 'verified') { $status = 'warning' }
            $reasons += @($newWarnings | ForEach-Object { "new-qpdf-warning:$($_.category)" })
        }
    }
    $structure = $null
    if ($BeforeStructure -and $AfterStructure -and $BeforeStructure.status -eq 'verified' -and $AfterStructure.status -eq 'verified') {
        $structure = Compare-PdfStructureSnapshot -Before $BeforeStructure -After $AfterStructure -Tolerance $StructureBoxTolerance
        if (!$structure.equal) { $status = 'rejected'; $reasons += @($structure.reasons) }
    } else {
        $structureStatus = if (!$BeforeStructure -or !$AfterStructure -or 'unavailable' -in @($BeforeStructure.status,$AfterStructure.status)) { 'unavailable' } else { 'indeterminate' }
        $status = Select-StrongerVerification $status $structureStatus
        if ($SafetyMode -eq 'Safe') { $status = 'rejected' }
        $reasons += "structure-$structureStatus"
    }

    $policy = Get-SafetyPolicyDefinition
    $losses = @()
    $syntaxAvailable = 'unavailable' -notin @($inputCheck.status,$outputCheck.status)
    foreach ($name in $policy.features.PSObject.Properties.Name) {
        $before = Get-PdfFeatureStateValue -Features $BeforeFeatures -Name $name
        $after = Get-PdfFeatureStateValue -Features $AfterFeatures -Name $name
        $directive = Get-ValidationFeaturePolicyAction -Policy $policy -Name $name -SafetyMode $SafetyMode
        if ($name -in $policy.required_detection_features -or $directive -eq 'preserve' -or
            ($SafetyMode -ne 'Safe' -and $directive -ne 'record')) {
            foreach ($state in @($before,$after) | Select-Object -Unique) {
                if ($state -in @('unavailable','indeterminate')) {
                    $status = Select-StrongerVerification $status $state
                    $reasons += "feature-$($state):$name"
                    if ($SafetyMode -eq 'Safe') { $status = 'rejected' }
                }
            }
        }
        if ($name -eq 'attachments' -and $before -eq 'present' -and $after -eq 'present' -and $directive -eq 'preserve') {
            $problem = Test-AttachmentPreservation $QpdfExe $InputPdf $CandidatePdf $BeforeFeatures $AfterFeatures
            if ($problem) {
                $reasons += $problem
                if ($problem -eq 'feature-loss:attachments') { $losses += $name }
                $status = 'rejected'
            }
        }
        if ($before -eq 'present' -and $after -eq 'absent' -and $name -notin $policy.required_detection_features) {
            switch ($directive) {
                'preserve' { $losses += $name; $reasons += "feature-loss:$name"; if ($SafetyMode -eq 'Safe') { $status = 'rejected' } }
                'warn' { $reasons += "feature-loss-warning:$name"; $status = Select-StrongerVerification $status 'warning' }
                'confirm' { $reasons += "feature-loss-confirmation:$name"; $status = Select-StrongerVerification $status 'warning' }
                default { $reasons += "feature-loss-recorded:$name" }
            }
        }
    }
    if ((Get-PdfFeatureStateValue -Features $BeforeFeatures -Name 'digital_signature') -eq 'present') {
        $reasons += 'signature-preservation-not-claimed'
        $status = Select-StrongerVerification $status 'warning'
    }
    return [pscustomobject]@{
        status = $status
        verification_status = $status
        accepted = ($syntaxAvailable -and ($status -in @('verified','warning') -or ($SafetyMode -ne 'Safe' -and $status -in @('indeterminate','unavailable'))))
        qpdf_check = [pscustomobject]@{ input_exit = $inputCheck.exit_code; output_exit = $outputCheck.exit_code; input_status = $inputCheck.status; output_status = $outputCheck.status; new_warnings = @($reasons | Where-Object { $_ -like 'new-qpdf-warning:*' }) }
        structure = $structure
        features = [pscustomobject]@{ losses = @($losses) }
        reasons = @($reasons)
    }
}
