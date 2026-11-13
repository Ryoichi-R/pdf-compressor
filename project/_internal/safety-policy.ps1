# Copyright (c) 2026 Ryoichi-R and contributors
# Licensed under the MIT License.
# See LICENSE in the repository root for the full license text.

<#
.SYNOPSIS
    Shared Safe/Warn/Off policy decisions.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:SafetyPolicyPath = Join-Path $PSScriptRoot 'data\safety-policy.json'

function Get-SafetyPolicyDefinition {
    if (-not (Test-Path -LiteralPath $script:SafetyPolicyPath -PathType Leaf)) {
        throw "safety-policy: policy file not found '$script:SafetyPolicyPath'."
    }
    return Get-Content -LiteralPath $script:SafetyPolicyPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Get-SafetyProperty {
    param([object]$Object,[string]$Name)
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
}

function Get-PdfFeatureStateValue {
    param([object]$Features,[string]$Name)
    $container = Get-SafetyProperty $Features 'features'
    if ($null -eq $container) { $container = $Features }
    $entry = Get-SafetyProperty $container $Name
    $state = if ($entry -is [string]) { $entry } else { Get-SafetyProperty $entry 'state' }
    if ($state -in @('present','absent','indeterminate','unavailable')) { return $state }
    return 'unavailable'
}

function Select-StrongerVerification {
    param([string]$Current,[string]$Proposed)
    $order = @('not-run','verified','warning','indeterminate','unavailable','rejected')
    if ([array]::IndexOf($order,$Proposed) -gt [array]::IndexOf($order,$Current)) { return $Proposed }
    return $Current
}

function Select-StrongerSafetyAction {
    param([string]$Current,[string]$Proposed)
    $order = @('continue','confirm','unavailable','skip')
    if ([array]::IndexOf($order,$Proposed) -gt [array]::IndexOf($order,$Current)) { return $Proposed }
    return $Current
}

function Get-SafetyPolicyAction {
    param([Parameter(Mandatory)][object]$Policy,[Parameter(Mandatory)][string]$FeatureName,[Parameter(Mandatory)][ValidateSet('Safe','Warn','Off')][string]$SafetyMode)
    if ($null -eq $Policy.features -or -not $Policy.features.PSObject.Properties[$FeatureName]) { return 'record' }
    $definition = $Policy.features.$FeatureName
    if ($definition.PSObject.Properties[$SafetyMode]) { return [string]$definition.$SafetyMode }
    return 'record'
}

function Get-SafetyDecision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Features,
        [ValidateSet('Safe','Warn','Off')][string]$SafetyMode = 'Safe',
        [Parameter(Mandatory)][string]$StrategyId,
        [switch]$AllowSignedPdf,
        [switch]$AllowFullPageRaster,
        [switch]$AllowReducedVerification
    )
    $warnings = @()
    $reasons = @()
    $action = 'continue'
    $verification = 'verified'
    $policy = Get-SafetyPolicyDefinition
    $rasterStrategyIds = @($policy.raster_strategy_ids)
    $regenerationStrategyIds = @($policy.regeneration_strategy_ids)
    $requiredDetectionFeatures = @($policy.required_detection_features)
    $signature = Get-PdfFeatureStateValue -Features $Features -Name 'digital_signature'
    $encrypted = Get-PdfFeatureStateValue -Features $Features -Name 'encrypted'
    $policyFeatureNames = @($policy.features.PSObject.Properties | ForEach-Object { [string]$_.Name })
    $indeterminate = @()
    $preserveFeatures = @()
    $presentFeatures = @()

    if ($encrypted -eq 'present') {
        $action = Select-StrongerSafetyAction $action 'skip'; $reasons += 'encrypted'; $verification = Select-StrongerVerification $verification 'rejected'
    }
    if ($signature -eq 'present') {
        $presentFeatures += 'digital_signature'
        if (-not $AllowSignedPdf) {
            $action = Select-StrongerSafetyAction $action 'skip'; $reasons += 'signed-pdf'; $verification = Select-StrongerVerification $verification 'rejected'
        } else {
            $warnings += 'signed-pdf-explicitly-allowed-signature-not-preserved'; $reasons += 'signed-pdf-allowed'; $verification = Select-StrongerVerification $verification 'warning'
        }
    }

    foreach ($name in $policyFeatureNames | Where-Object { $_ -notin @('digital_signature','encrypted') }) {
        $state = Get-PdfFeatureStateValue -Features $Features -Name $name
        $directive = Get-SafetyPolicyAction -Policy $policy -FeatureName $name -SafetyMode $SafetyMode
        if ($state -eq 'present') {
            $presentFeatures += $name
            switch ($directive) {
                'skip' {
                    $action = Select-StrongerSafetyAction $action 'skip'; $verification = Select-StrongerVerification $verification 'rejected'; $reasons += "feature-policy-skip:$name"
                }
                'confirm' {
                    if ($SafetyMode -eq 'Safe') {
                        $action = Select-StrongerSafetyAction $action 'skip'; $verification = Select-StrongerVerification $verification 'rejected'; $reasons += "feature-policy-confirm:$name"
                    } elseif (-not $AllowReducedVerification) {
                        $action = Select-StrongerSafetyAction $action 'confirm'; $verification = Select-StrongerVerification $verification 'indeterminate'; $reasons += "feature-policy-confirm:$name"; $warnings += "feature-confirmation-required:$name"
                    } else {
                        $verification = Select-StrongerVerification $verification 'warning'; $warnings += "feature-confirmation-accepted:$name"
                    }
                }
                'warn' { $warnings += "feature-present:$name" }
                'preserve' { $preserveFeatures += $name }
                default { }
            }
        } elseif ($state -in @('indeterminate','unavailable') -and $name -notin $requiredDetectionFeatures -and ($directive -eq 'preserve' -or ($SafetyMode -eq 'Warn' -and $directive -ne 'record'))) {
            $indeterminate += $name
        }
    }

    if ($StrategyId -in $regenerationStrategyIds -or $StrategyId -eq 'ocr') {
        foreach ($name in @('pdfa','pdfx')) {
            if ((Get-PdfFeatureStateValue -Features $Features -Name $name) -eq 'present') {
                if ($SafetyMode -eq 'Safe') {
                    $action = Select-StrongerSafetyAction $action 'skip'
                    $verification = Select-StrongerVerification $verification 'rejected'
                }
                $preserveFeatures += $name
                $warnings += "standards-regeneration-warning:$name"
                $reasons += "standards-preservation-required:$name"
                if ($verification -eq 'verified') { $verification = Select-StrongerVerification $verification 'warning' }
            }
        }
    }

    if ($StrategyId -in $rasterStrategyIds -and -not $AllowFullPageRaster) {
        $action = Select-StrongerSafetyAction $action 'skip'; $reasons += 'full-page-raster-consent-required'; $verification = Select-StrongerVerification $verification 'rejected'
    }

    # A full-page raster destroys interactive/semantic structures even when
    # the operator has consented to rasterization. The per-feature Safe/Warn/
    # Off action in safety-policy.json determines whether that loss is blocked,
    # confirmed, or merely recorded.
    if ($StrategyId -in $rasterStrategyIds -and $AllowFullPageRaster) {
        foreach ($name in $presentFeatures | Where-Object { $_ -notin @('digital_signature','encrypted') } | Select-Object -Unique) {
            $directive = Get-SafetyPolicyAction -Policy $policy -FeatureName $name -SafetyMode $SafetyMode
            if ($directive -eq 'record') { continue }
            $reasons += "full-page-raster-feature:$name"
            if ($SafetyMode -eq 'Safe') {
                $action = Select-StrongerSafetyAction $action 'skip'; $verification = Select-StrongerVerification $verification 'rejected'
            } elseif ($SafetyMode -eq 'Warn' -and -not $AllowReducedVerification) {
                $action = Select-StrongerSafetyAction $action 'confirm'; $verification = Select-StrongerVerification $verification 'indeterminate'; $warnings += "full-page-raster-feature-confirmation-required:$name"
            } else {
                $verification = Select-StrongerVerification $verification 'warning'; $warnings += "full-page-raster-feature-risk:$name"
            }
        }
    }

    foreach ($name in (@($requiredDetectionFeatures) + @($indeterminate))) {
        $state = Get-PdfFeatureStateValue -Features $Features -Name $name
        if ($state -notin @('unavailable','indeterminate')) { continue }
        $reasons += "feature-$($state):$name"
        $verification = Select-StrongerVerification $verification $state
        if ($SafetyMode -eq 'Safe') {
            $action = Select-StrongerSafetyAction $action 'unavailable'
        } elseif ($SafetyMode -eq 'Warn' -and !$AllowReducedVerification) {
            $action = Select-StrongerSafetyAction $action 'confirm'
            $warnings += 'reduced-verification-consent-required'
        } else {
            $warnings += 'reduced-verification-accepted'
        }
    }
    return [pscustomobject]@{
        action = $action
        allowed = ($action -eq 'continue')
        safety_mode = $SafetyMode
        verification_status = $verification
        policy_reason = if ($reasons.Count -gt 0) { $reasons -join ';' } else { 'safe-to-process' }
        reasons = @($reasons)
        warnings = @($warnings)
        allow_signed_pdf = [bool]$AllowSignedPdf
        allow_full_page_raster = [bool]$AllowFullPageRaster
        preserve_features = @($preserveFeatures | Select-Object -Unique)
        policy_version = [string]$policy.version
        policy_source = 'data/safety-policy.json'
    }
}

function Test-SafetyPolicy {
    param(
        [Parameter(Mandatory)][object]$Features,
        [ValidateSet('Safe','Warn','Off')][string]$SafetyMode = 'Safe',
        [Parameter(Mandatory)][string]$StrategyId,
        [switch]$AllowSignedPdf,
        [switch]$AllowFullPageRaster,
        [switch]$AllowReducedVerification
    )
    return Get-SafetyDecision @PSBoundParameters
}
