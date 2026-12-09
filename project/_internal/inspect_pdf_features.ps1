# Copyright (c) 2026 Ryoichi-R and contributors
# Licensed under the MIT License.
# See LICENSE in the repository root for the full license text.

<#
.SYNOPSIS
    Detect PDF features with explicit four-state results.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:PdfFeatureNames = @('digital_signature','encrypted','pdfa','pdfx','acroform','xfa','annotations','outlines','links','attachments','javascript','tagged','layers')

function New-PdfFeatureState {
    param([Parameter(Mandatory)][string]$State,[Parameter(Mandatory)][string]$Evidence,[string]$Detector = 'qpdf-json',[string]$Version = 'unknown')
    return [pscustomobject]@{ state = $State; evidence = $Evidence; detector = $Detector; detector_version = $Version }
}

function Get-PdfQpdfJsonText {
    param([Parameter(Mandatory)][string]$QpdfExe,[Parameter(Mandatory)][string]$PdfPath,[long]$MaxBytes = 67108864)
    if (-not (Test-Path -LiteralPath $QpdfExe -PathType Leaf)) { return [pscustomobject]@{ state = 'unavailable'; text = $null; reason = 'qpdf-not-found' } }
    $process = $null
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $QpdfExe
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.RedirectStandardError = $true
        [void]$psi.ArgumentList.Add('--json')
        [void]$psi.ArgumentList.Add('--')
        [void]$psi.ArgumentList.Add($PdfPath)
        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $psi
        [void]$process.Start()
        # Drain stderr asynchronously while stdout is bounded and read below.
        # Reading stdout to completion before touching stderr can deadlock when
        # a failing qpdf fills its stderr pipe.
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $reader = $process.StandardOutput
        $builder = [System.Text.StringBuilder]::new()
        $buffer = [char[]]::new(8192)
        $bytesRead = 0L
        $tooLarge = $false
        while (($count = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = [string]::new($buffer, 0, $count)
            $chunkBytes = [Text.Encoding]::UTF8.GetByteCount($chunk)
            if (($bytesRead + $chunkBytes) -gt $MaxBytes) { $tooLarge = $true; break }
            [void]$builder.Append($chunk)
            $bytesRead += $chunkBytes
        }
        if ($tooLarge) {
            try { $process.Kill($true) } catch { try { $process.Kill() } catch {} }
            try { $process.WaitForExit() } catch {}
            try { $null = $stderrTask.GetAwaiter().GetResult() } catch {}
            return [pscustomobject]@{ state = 'indeterminate'; text = $null; reason = 'qpdf-json-limit-exceeded' }
        }
        $process.WaitForExit()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $rc = $process.ExitCode
        $text = $builder.ToString()
        if ($rc -notin @(0,3)) {
            if ($stderr -match '(?i)invalid password|password required|requires a password') { return [pscustomobject]@{ state = 'encrypted'; text = $text; reason = 'encrypted-input' } }
            return [pscustomobject]@{ state = 'indeterminate'; text = $text; reason = 'qpdf-json-failed' }
        }
        return [pscustomobject]@{ state = 'available'; text = $text; reason = 'qpdf-json-ok' }
    } catch { return [pscustomobject]@{ state = 'indeterminate'; text = $null; reason = 'qpdf-json-exception' } }
    finally {
        if ($process) { $process.Dispose() }
    }
}

function Test-PdfFeaturePattern {
    param([Parameter(Mandatory)][string]$Text,[Parameter(Mandatory)][string[]]$Patterns)
    foreach ($pattern in $Patterns) { if ($Text -match $pattern) { return $true } }
    return $false
}

function Get-PdfJsonPropertyStates {
    param([object]$Object,[Parameter(Mandatory)][string[]]$Names,[int]$Depth = 0)
    if ($null -eq $Object -or $Depth -gt 24) { return @() }
    $wanted = @($Names | ForEach-Object { $_.ToLowerInvariant() })
    if ($Object -is [System.Collections.IEnumerable] -and $Object -isnot [string]) {
        $found = foreach ($entry in $Object) { Get-PdfJsonPropertyStates -Object $entry -Names $Names -Depth ($Depth + 1) }
        return @($found)
    }
    $found = @()
    foreach ($property in @($Object.PSObject.Properties)) {
        if ($wanted -contains $property.Name.ToLowerInvariant()) {
            $found += [pscustomobject]@{ name = $property.Name; value = $property.Value }
        }
        if ($null -ne $property.Value -and $property.Value -isnot [string]) {
            $found += @(Get-PdfJsonPropertyStates -Object $property.Value -Names $Names -Depth ($Depth + 1))
        }
    }
    return @($found)
}

function Get-PdfJsonBooleanState {
    param([Parameter(Mandatory)][object]$Object,[Parameter(Mandatory)][string[]]$Names)
    $matches = @(Get-PdfJsonPropertyStates -Object $Object -Names $Names)
    foreach ($match in $matches) {
        if ($match.value -is [bool]) { return [pscustomobject]@{ found = $true; value = [bool]$match.value } }
    }
    return [pscustomobject]@{ found = $false; value = $false }
}

function Get-PdfJsonContainerPresence {
    param([Parameter(Mandatory)][object]$Object,[Parameter(Mandatory)][string[]]$Names)
    $matches = @(Get-PdfJsonPropertyStates -Object $Object -Names $Names)
    if ($matches.Count -eq 0) { return [pscustomobject]@{ found = $false; present = $false } }
    foreach ($match in $matches) {
        $value = $match.value
        if ($null -eq $value) { continue }
        if ($value -is [string]) { if (-not [string]::IsNullOrWhiteSpace($value)) { return [pscustomobject]@{ found = $true; present = $true } } }
        elseif ($value -is [System.Collections.IEnumerable] -and $value -isnot [string]) { if (@($value).Count -gt 0) { return [pscustomobject]@{ found = $true; present = $true } } }
        elseif (@($value.PSObject.Properties).Count -gt 0) { return [pscustomobject]@{ found = $true; present = $true } }
    }
    return [pscustomobject]@{ found = $true; present = $false }
}

function Get-PdfXmpDeclarations {
    param([string]$Xml)
    $result = @{ pdfa = $false; pdfx = $false }
    if ([string]::IsNullOrWhiteSpace($Xml)) { return $result }
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 1048576
    $reader = [Xml.XmlReader]::Create([IO.StringReader]::new($Xml), $settings)
    try {
        while ($reader.Read()) {
            if ($reader.NodeType -ne [Xml.XmlNodeType]::Element) { continue }
            do {
                if ($reader.NamespaceURI -eq 'http://www.aiim.org/pdfa/ns/id/' -and $reader.LocalName -in @('part','conformance','rev','amd')) {
                    $result.pdfa = $true
                }
                if ($reader.NamespaceURI -eq 'http://www.npes.org/pdfx/ns/id/' -and $reader.LocalName -in @('GTS_PDFXVersion','GTS_PDFXConformance')) {
                    $result.pdfx = $true
                }
            } while ($reader.MoveToNextAttribute())
            [void]$reader.MoveToElement()
        }
        return $result
    } finally { $reader.Dispose() }
}

function Get-PdfXmpMetadata {
    param([string]$PdfInfoExe,[string]$PdfPath,[int]$TimeoutMs = 10000,[int]$MaxBytes = 1048576)
    if (!$PdfInfoExe -or !(Test-Path -LiteralPath $PdfInfoExe -PathType Leaf)) {
        return @{ state = 'unavailable'; reason = 'pdfinfo-not-found'; declarations = @{} }
    }
    $process = [Diagnostics.Process]::new()
    $started = $false
    $deadline = [Threading.CancellationTokenSource]::new($TimeoutMs)
    $buffer = [byte[]]::new(8192)
    $bytes = [IO.MemoryStream]::new()
    try {
        $process.StartInfo.FileName = $PdfInfoExe
        $process.StartInfo.UseShellExecute = $false
        $process.StartInfo.CreateNoWindow = $true
        $process.StartInfo.RedirectStandardOutput = $true
        $process.StartInfo.RedirectStandardError = $true
        $process.StartInfo.ArgumentList.Add('-meta')
        $process.StartInfo.ArgumentList.Add($PdfPath)
        $started = $process.Start()
        $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null, $deadline.Token)
        $stdout = $process.StandardOutput.BaseStream
        while (($count = $stdout.ReadAsync($buffer,0,$buffer.Length,$deadline.Token).GetAwaiter().GetResult()) -gt 0) {
            if ($bytes.Length + $count -gt $MaxBytes) {
                return @{ state = 'indeterminate'; reason = 'xmp-limit-exceeded'; declarations = @{} }
            }
            $bytes.Write($buffer,0,$count)
        }
        [void]$process.WaitForExitAsync($deadline.Token).GetAwaiter().GetResult()
        [void]$stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            return @{ state = 'indeterminate'; reason = 'pdfinfo-meta-failed'; declarations = @{} }
        }
        $xml = [Text.UTF8Encoding]::new($false,$true).GetString($bytes.ToArray()).TrimStart([char]0xFEFF)
        return @{ state = 'available'; reason = 'pdfinfo-meta'; declarations = Get-PdfXmpDeclarations -Xml $xml }
    } catch {
        $reason = if ($deadline.IsCancellationRequested) { 'xmp-timeout' } else { 'xmp-read-failed' }
        return @{ state = 'indeterminate'; reason = $reason; declarations = @{} }
    } finally {
        if ($started -and !$process.HasExited) { try { $process.Kill($true) } catch {} }
        $bytes.Dispose()
        $process.Dispose()
        $deadline.Dispose()
    }
}

function Get-PdfAttachmentStreams {
    param([object]$Json)
    # Object numbers are local to a PDF. Match on attachment key, file-spec
    # variant and file name, then compare the decoded bytes of each stream.
    $streams = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    try {
        $objects = $Json.qpdf[1]
        $indexedSpecs = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($entry in $Json.attachments.PSObject.Properties) {
            [void]$indexedSpecs.Add([string]$entry.Value.filespec)
            $fileSpec = $objects.PSObject.Properties['obj:' + $entry.Value.filespec].Value.value
            $embedded = $fileSpec.'/EF'
            if ($embedded -is [string]) { $embedded = $objects.PSObject.Properties['obj:' + $embedded].Value.value }
            if (!$embedded -or !@($embedded.PSObject.Properties).Count) { return $null }
            foreach ($variant in $embedded.PSObject.Properties) {
                $reference = [string]$variant.Value
                if ($reference -notmatch '^(\d+) (\d+) R$') { return $null }
                $objectId = $Matches[1] + ',' + $Matches[2]
                if (!$objects.PSObject.Properties['obj:' + $reference].Value.PSObject.Properties['stream']) { return $null }
                $filename = $fileSpec.PSObject.Properties[$variant.Name]
                $name = if ($filename) { [string]$filename.Value } else { $null }
                $key = ConvertTo-Json -InputObject @($entry.Name,$variant.Name,$name) -Compress
                $streams.Add($key,$objectId)
            }
        }
        # Associated files and file-attachment annotations can have file specs
        # outside the EmbeddedFiles name tree. An incomplete inventory is unsafe.
        $allEmbedded = @(Get-PdfJsonPropertyStates -Object $objects -Names @('/EF'))
        if ($indexedSpecs.Count -ne $allEmbedded.Count) { return $null }
    } catch { return $null }
    if ($streams.Count) { return ,$streams }
}

function Get-PdfFeatures {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PdfPath,
        [Parameter(Mandatory)][string]$QpdfExe,
        [string]$PdfSigExe,
        [string]$PdfDetachExe,
        [string]$PdfInfoExe
    )
    $json = Get-PdfQpdfJsonText -QpdfExe $QpdfExe -PdfPath $PdfPath
    $features = [ordered]@{}
    foreach ($name in $script:PdfFeatureNames) {
        $features[$name] = New-PdfFeatureState -State 'unavailable' -Evidence 'qpdf unavailable' -Version 'unknown'
    }
    if ($json.state -eq 'unavailable') {
        return [pscustomobject]@{ detector = 'qpdf-json'; detector_version = 'unavailable'; features = $features; warnings = @('qpdf-unavailable') }
    }
    if ($json.state -eq 'encrypted') {
        $features.encrypted = New-PdfFeatureState -State 'present' -Evidence 'qpdf reported encrypted/password protected input'
        foreach ($name in $script:PdfFeatureNames | Where-Object { $_ -ne 'encrypted' }) {
            $features[$name] = New-PdfFeatureState -State 'indeterminate' -Evidence 'encrypted input prevents feature inspection'
        }
        return [pscustomobject]@{ detector = 'qpdf-json'; detector_version = 'available'; features = $features; warnings = @('encrypted-input') }
    }
    if ($json.state -ne 'available' -or [string]::IsNullOrEmpty($json.text)) {
        foreach ($name in $script:PdfFeatureNames) { $features[$name] = New-PdfFeatureState -State 'indeterminate' -Evidence $json.reason }
        return [pscustomobject]@{ detector = 'qpdf-json'; detector_version = 'unknown'; features = $features; warnings = @($json.reason) }
    }
    $text = $json.text
    $parsedJson = $null
    try { $parsedJson = $text | ConvertFrom-Json -ErrorAction Stop } catch {
        foreach ($name in $script:PdfFeatureNames) { $features[$name] = New-PdfFeatureState -State 'indeterminate' -Evidence 'qpdf JSON parse failed' }
        return [pscustomobject]@{ detector = 'qpdf-json'; detector_version = 'unknown'; features = $features; warnings = @('qpdf-json-invalid') }
    }
    $versionValue = $null
    $versionMatches = @(Get-PdfJsonPropertyStates -Object $parsedJson -Names @('version','jsonversion'))
    $versionEntry = $versionMatches | Where-Object { $_.name -in @('version','jsonversion') } | Select-Object -First 1
    if ($versionEntry) { $versionValue = $versionEntry.value }
    $version = if ($null -ne $versionValue) { [string]$versionValue } else { 'unknown' }
    # qpdf currently publishes JSON version 2.  Keep unknown keys forward
    # compatible, but do not interpret an unknown JSON schema as feature
    # absence: the safe result is indeterminate until the schema is supported.
    $knownJsonVersion = $version -in @('1','2')
    if (-not $knownJsonVersion) {
        foreach ($name in $script:PdfFeatureNames) {
            $features[$name] = New-PdfFeatureState -State 'indeterminate' -Evidence 'unsupported qpdf JSON version' -Version $version
        }
        return [pscustomobject]@{ detector = 'qpdf-json'; detector_version = $version; features = $features; warnings = @('qpdf-json-version-unknown') }
    }
    $encryptedSignal = Get-PdfJsonBooleanState -Object $parsedJson -Names @('encrypted')
    $encryptedState = if ($encryptedSignal.found) {
        if ($encryptedSignal.value) { 'present' } else { 'absent' }
    } elseif ($text -match '(?i)/Encrypt') { 'present' } else { 'indeterminate' }
    $features.encrypted = New-PdfFeatureState -State $encryptedState -Evidence 'qpdf JSON encrypted boolean or explicit encryption marker' -Version $version
    $signature = Test-PdfFeaturePattern $text @('SigFlags[^0-9]*[13579]','"(?:/)?FT"\s*:\s*"(?:/)?Sig"','/DocMDP','/UR3','"(?:/)?Sig"')
    $signatureState = if ($signature) { 'present' } else { 'absent' }
    $features.digital_signature = New-PdfFeatureState -State $signatureState -Evidence 'qpdf JSON signature object/permission inspection' -Version $version
    $signals = @{
        acroform = @{ boolean = @('hasacroform'); patterns = @('/AcroForm') }
        xfa = @{ patterns = @('/XFA') }
        annotations = @{ containers = @('annotations','annots'); patterns = @('/Annots') }
        outlines = @{ containers = @('outlines'); patterns = @('/Outlines') }
        links = @{ containers = @('links'); patterns = @('/Link') }
        attachments = @{ containers = @('attachments','embeddedfiles'); patterns = @('/EmbeddedFiles') }
        javascript = @{ boolean = @('hasjavascript'); patterns = @('/JavaScript','/JS') }
        tagged = @{ boolean = @('tagged'); patterns = @('/StructTreeRoot','/MarkInfo') }
        layers = @{ boolean = @('hasocproperties','haslayers'); patterns = @('/OCProperties','/OCG') }
    }
    foreach ($name in $signals.Keys) {
        $definition = $signals[$name]
        $featureState = 'absent'
        $evidence = 'qpdf JSON exact feature signal inspection'
        if ($definition.ContainsKey('boolean')) {
            $booleanSignal = Get-PdfJsonBooleanState -Object $parsedJson -Names $definition.boolean
            if ($booleanSignal.found) { $featureState = if ($booleanSignal.value) { 'present' } else { 'absent' } }
            elseif (Test-PdfFeaturePattern -Text $text -Patterns $definition.patterns) { $featureState = 'present'; $evidence = 'qpdf JSON explicit structural marker' }
            else { $featureState = 'absent'; $evidence = 'qpdf JSON exact signal not present' }
        } elseif ($definition.ContainsKey('containers')) {
            $containerSignal = Get-PdfJsonContainerPresence -Object $parsedJson -Names $definition.containers
            if ($containerSignal.found) { $featureState = if ($containerSignal.present) { 'present' } else { 'absent' } }
            elseif (Test-PdfFeaturePattern -Text $text -Patterns $definition.patterns) { $featureState = 'present'; $evidence = 'qpdf JSON explicit structural marker' }
            else { $featureState = 'absent' }
        } elseif (Test-PdfFeaturePattern -Text $text -Patterns $definition.patterns) {
            $featureState = 'present'; $evidence = 'qpdf JSON explicit metadata marker'
        }
        $features[$name] = New-PdfFeatureState -State $featureState -Evidence $evidence -Version $version
    }
    $metadata = if ($PSBoundParameters.ContainsKey('PdfInfoExe')) {
        Get-PdfXmpMetadata -PdfInfoExe $PdfInfoExe -PdfPath $PdfPath
    } else {
        @{ state = 'unavailable'; reason = 'pdfinfo-not-requested'; declarations = @{} }
    }
    $pdfx = @(Get-PdfJsonPropertyStates -Object $parsedJson -Names @('/GTS_PDFXVersion','/GTS_PDFXConformance') |
        Where-Object { $_.value -is [string] -and $_.value -match '^(u:)?PDF/X' })
    foreach ($name in @('pdfa','pdfx')) {
        $state = if ($metadata.declarations[$name] -or ($name -eq 'pdfx' -and $pdfx.Count)) { 'present' }
                 elseif ($metadata.state -eq 'available') { 'absent' }
                 else { $metadata.state }
        $features[$name] = New-PdfFeatureState -State $state -Evidence $metadata.reason -Detector 'pdfinfo-meta' -Version $version
        $features[$name] | Add-Member -NotePropertyName conformance_status -NotePropertyValue 'not-run'
    }
    $warnings = @()
    if ($version -eq 'unknown') { $warnings += 'qpdf-json-version-unknown' }
    if ($PdfSigExe -and (Test-Path -LiteralPath $PdfSigExe)) {
        try {
            $sigOut = @(& $PdfSigExe '--' $PdfPath 2>&1)
            if (($sigOut -join "`n") -match '(?i)no signatures') { $warnings += 'pdfsig-reported-no-signatures' }
            elseif (($sigOut -join "`n") -match '(?i)signature') { $features.digital_signature.evidence += '; pdfsig supplementary detector' }
        } catch { $warnings += 'pdfsig-failed' }
    }
    if ($features.attachments.state -eq 'absent' -and $text -cmatch '"/EF"\s*:') {
        $features.attachments = New-PdfFeatureState -State 'present' -Evidence 'embedded file specification' -Version $version
    }
    $attachmentStreams = if ($features.attachments.state -eq 'present') { Get-PdfAttachmentStreams -Json $parsedJson }
    return [pscustomobject]@{ detector = 'qpdf-json'; detector_version = $version; features = $features; warnings = @($warnings); attachment_streams = $attachmentStreams }
}
