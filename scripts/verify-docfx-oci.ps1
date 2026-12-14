#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ArchivePath,

    [Parameter(Mandatory = $true)]
    [string]$WorkspaceRoot,

    [Parameter(Mandatory = $true)]
    [string]$DocfxConfig,

    [string]$Platforms = 'linux/amd64,linux/arm64',

    [string]$FrameworkViews = 'false',

    [string]$SignAssembly = '',

    [string]$SkipSignAssembly = '',

    [string]$SigningKeyPath = '',

    [string]$VerifyRunActions = 'auto'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
. "$PSScriptRoot/DocfxOciCommon.ps1"

function Get-ExpectedRunActionScripts {
    param(
        [Parameter(Mandatory)]
        [string]$ManifestPath,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [Collections.Generic.List[string]]$Errors
    )

    $doc = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not ($doc -is [System.Collections.IDictionary]) -or
        -not $doc.ContainsKey('schemaVersion') -or [int]$doc['schemaVersion'] -ne 1 -or
        -not $doc.ContainsKey('examples') -or $null -eq $doc['examples'] -or
        ($doc['examples'] -is [string]) -or ($doc['examples'] -is [System.Collections.IDictionary])) {
        throw "Malformed run-actions manifest at '$ManifestPath'."
    }

    $examples = @($doc['examples'])
    if ($examples.Count -eq 0) {
        throw "Run-actions manifest at '$ManifestPath' contains no examples."
    }

    $scripts = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($example in $examples) {
        if (-not ($example -is [System.Collections.IDictionary])) {
            $Errors.Add('Run-actions manifest contains a non-object example entry.')
            continue
        }
        $id = [string]$example['id']
        if ($id -cnotmatch '^[a-f0-9]{24}$' -or -not $seenIds.Add($id)) {
            $Errors.Add("Invalid or duplicate run-action id '$id' in manifest.")
            continue
        }
        $strategy = [string]$example['strategy']
        if ($strategy -cnotin @('standalone', 'repository', 'host')) {
            $Errors.Add("Unsupported run-action strategy '$strategy' for '$id'.")
            continue
        }
        $effectiveFramework = if ($strategy -ceq 'standalone' -and ($example['manifest'] -is [System.Collections.IDictionary]) -and $example['manifest']['framework']) {
            [string]$example['manifest']['framework']
        } elseif ($strategy -ceq 'host' -and ($example['hostHarness'] -is [System.Collections.IDictionary]) -and $example['hostHarness']['framework']) {
            [string]$example['hostHarness']['framework']
        } elseif ($example['framework']) {
            [string]$example['framework']
        } else {
            ''
        }
        $isNetFramework = $effectiveFramework -match '^net4\d+$'

        $activeCount = 0
        $seenTransports = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($transportValue in @($example['transports'])) {
            $transport = [string]$transportValue
            if ($transport -cnotin @('native', 'docker') -or -not $seenTransports.Add($transport)) {
                $Errors.Add("Invalid or duplicate transport '$transport' for '$id'.")
                continue
            }
            if ($isNetFramework -and $transport -ceq 'docker') { continue }
            $null = $scripts.Add("$id/$transport.ps1")
            $activeCount++
        }
        if ($activeCount -eq 0) {
            $Errors.Add("No active transports remain for run-action '$id'.")
        }
    }

    return $scripts
}

function Read-OciLayerFiles {
    param(
        [Parameter(Mandatory)]
        [byte[]]$LayerBytes,

        [string]$MediaType,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [hashtable]$Files,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [Collections.Generic.HashSet[string]]$AllLayerFiles,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [hashtable]$FileContents,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [Collections.Generic.HashSet[string]]$CapturedPaths
    )

    $isGzip = $MediaType -like '*gzip*' -or ($LayerBytes.Length -ge 2 -and $LayerBytes[0] -eq 0x1F -and $LayerBytes[1] -eq 0x8B)
    $isZstd = $MediaType -like '*zstd*' -or ($LayerBytes.Length -ge 4 -and $LayerBytes[0] -eq 0x28 -and $LayerBytes[1] -eq 0xB5 -and $LayerBytes[2] -eq 0x2F -and $LayerBytes[3] -eq 0xFD)

    $layerStream = [IO.MemoryStream]::new($LayerBytes, $false)
    $tarInput = $null
    $tempFiles = [Collections.Generic.List[string]]::new()
    try {
        if ($isGzip) {
            $tarInput = [IO.Compression.GzipStream]::new($layerStream, [IO.Compression.CompressionMode]::Decompress)
        } elseif ($isZstd) {
            $tmpIn = [IO.Path]::GetTempFileName()
            $tmpOut = [IO.Path]::GetTempFileName()
            $tempFiles.Add($tmpIn)
            $tempFiles.Add($tmpOut)
            [IO.File]::WriteAllBytes($tmpIn, $LayerBytes)
            & zstd -d -f -q $tmpIn -o $tmpOut
            if ($LASTEXITCODE -ne 0) {
                throw 'zstd layer decompression failed.'
            }
            $tarInput = [IO.File]::OpenRead($tmpOut)
        } else {
            $tarInput = $layerStream
        }

        $layerReader = [System.Formats.Tar.TarReader]::new($tarInput, $true)
        try {
            while ($null -ne ($entry = $layerReader.GetNextEntry())) {
                $entryPath = $entry.Name.Replace('\', '/')
                if ($entryPath.StartsWith('./', [StringComparison]::Ordinal)) {
                    $entryPath = $entryPath.Substring(2)
                }
                $entryPath = $entryPath.TrimStart('/')
                $entryDir = ([IO.Path]::GetDirectoryName($entryPath) ?? '').Replace('\', '/')
                $entryLeaf = [IO.Path]::GetFileName($entryPath)

                if ($entryLeaf -ceq '.wh..wh..opq' -and $entryDir) {
                    $prefix = "$entryDir/"
                    foreach ($existing in @($Files.Keys | Where-Object { $_.StartsWith($prefix, [StringComparison]::Ordinal) })) {
                        $Files.Remove($existing)
                        $FileContents.Remove($existing)
                    }
                    continue
                }
                if ($entryLeaf.StartsWith('.wh.', [StringComparison]::Ordinal)) {
                    $targetName = $entryLeaf.Substring(4)
                    $targetPath = if ($entryDir) { "$entryDir/$targetName" } else { $targetName }
                    $Files.Remove($targetPath)
                    $FileContents.Remove($targetPath)
                    $dirPrefix = "$targetPath/"
                    foreach ($existing in @($Files.Keys | Where-Object { $_.StartsWith($dirPrefix, [StringComparison]::Ordinal) })) {
                        $Files.Remove($existing)
                        $FileContents.Remove($existing)
                    }
                    continue
                }
                if ($entry.EntryType -eq [System.Formats.Tar.TarEntryType]::RegularFile -or
                    $entry.EntryType -eq [System.Formats.Tar.TarEntryType]::V7RegularFile) {
                    $null = $AllLayerFiles.Add($entryPath)
                    $Files[$entryPath] = $entry.Length
                    if ($CapturedPaths.Contains($entryPath)) {
                        $ms = [IO.MemoryStream]::new()
                        try {
                            if ($null -ne $entry.DataStream) {
                                $entry.DataStream.CopyTo($ms)
                            }
                            $FileContents[$entryPath] = [Text.Encoding]::UTF8.GetString($ms.ToArray())
                        } finally {
                            $ms.Dispose()
                        }
                    }
                }
            }
        } finally {
            $layerReader.Dispose()
        }
    } finally {
        if ($null -ne $tarInput -and $tarInput -ne $layerStream) { $tarInput.Dispose() }
        $layerStream.Dispose()
        foreach ($tmp in $tempFiles) {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        }
    }
}

function Test-FrameworkViewsInManifest {
    param(
        [string]$ManifestJson,
        [Parameter(Mandatory)]
        [string]$ContextLabel,
        [Parameter(Mandatory)]
        [string[]]$ExpectedTfms,
        [Parameter(Mandatory)]
        [string[]]$RequiredViewFiles,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [hashtable]$Files,
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [Collections.Generic.List[string]]$Errors
    )

    if ([string]::IsNullOrWhiteSpace($ManifestJson)) {
        $Errors.Add("${ContextLabel}: missing or empty framework-views.json.")
        return $null
    }

    try {
        $manifest = $ManifestJson | ConvertFrom-Json -AsHashtable
    } catch {
        $Errors.Add("${ContextLabel}: framework-views.json is not valid JSON: $($_.Exception.Message)")
        return $null
    }

    if (-not ($manifest -is [System.Collections.IDictionary]) -or
        -not $manifest.ContainsKey('schemaVersion') -or [int]$manifest['schemaVersion'] -ne 1) {
        $Errors.Add("${ContextLabel}: invalid framework-views.json schemaVersion.")
        return $null
    }

    $apiPath = [string]$manifest['apiPath']
    if ([string]::IsNullOrWhiteSpace($apiPath) -or -not $apiPath.StartsWith('/', [StringComparison]::Ordinal) -or -not $apiPath.EndsWith('/', [StringComparison]::Ordinal)) {
        $Errors.Add("${ContextLabel}: framework-views.json apiPath '$apiPath' must start and end with '/'.")
    }

    $distinctOrder = @($manifest['viewOrder'] | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    $minViews = if ($ExpectedTfms.Count -ge 2) { 2 } else { 1 }
    if ($distinctOrder.Count -lt $minViews) {
        $Errors.Add("${ContextLabel}: framework-views.json must declare at least $minViews distinct framework view(s) (found $($distinctOrder.Count)).")
    }

    $defaultView = [string]$manifest['defaultView']
    if ([string]::IsNullOrWhiteSpace($defaultView) -or ($distinctOrder.Count -gt 0 -and $defaultView -cne $distinctOrder[0])) {
        $Errors.Add("${ContextLabel}: framework-views.json defaultView '$defaultView' must match the first viewOrder entry.")
    }

    $views = if ($manifest['views'] -is [System.Collections.IDictionary]) { $manifest['views'] } else { $null }
    if ($null -eq $views -or $views.Count -lt $minViews) {
        $Errors.Add("${ContextLabel}: framework-views.json must contain at least $minViews view definition(s).")
        return $null
    }

    $fwJs = 'usr/share/nginx/html/public/framework-view.js'
    if (-not $Files.ContainsKey($fwJs) -or $Files[$fwJs] -le 0) {
        $Errors.Add("${ContextLabel}: missing non-empty '$fwJs'.")
    }

    $apiSubPath = $apiPath.Trim('/')
    $discoveredTfms = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($viewId in $distinctOrder) {
        if (-not $views.ContainsKey($viewId) -or -not ($views[$viewId] -is [System.Collections.IDictionary])) {
            $Errors.Add("${ContextLabel}: view '$viewId' in viewOrder is missing from views.")
            continue
        }
        $viewDef = $views[$viewId]
        $tfm = [string]$viewDef['tfm']
        $dir = [string]$viewDef['directory']
        $xref = [string]$viewDef['xref']
        $viewProjects = @($viewDef['projects'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })

        if ([string]::IsNullOrWhiteSpace($tfm)) {
            $Errors.Add("${ContextLabel}: framework view '$viewId' is missing 'tfm'.")
        } else {
            $null = $discoveredTfms.Add($tfm)
        }
        if ([string]::IsNullOrWhiteSpace($dir)) {
            $Errors.Add("${ContextLabel}: framework view '$viewId' is missing 'directory'.")
            continue
        }
        if ([string]::IsNullOrWhiteSpace($xref)) {
            $Errors.Add("${ContextLabel}: framework view '$viewId' is missing 'xref'.")
        }
        if ($viewProjects.Count -eq 0) {
            $Errors.Add("${ContextLabel}: framework view '$viewId' has no documented projects.")
        }

        $viewPrefix = if ($viewId -ceq $defaultView) { 'usr/share/nginx/html' } else { "usr/share/nginx/html/_frameworks/$dir" }
        foreach ($reqFile in $RequiredViewFiles) {
            $fullReq = "$viewPrefix/$reqFile"
            if (-not $Files.ContainsKey($fullReq) -or $Files[$fullReq] -le 0) {
                $Errors.Add("${ContextLabel}: framework view '$viewId' is missing non-empty '$fullReq'.")
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($apiSubPath)) {
            $htmlPrefix = "$viewPrefix/$apiSubPath/"
            $hasHtml = $false
            foreach ($k in $Files.Keys) {
                if ($k.StartsWith($htmlPrefix, [StringComparison]::Ordinal) -and $k.EndsWith('.html', [StringComparison]::Ordinal) -and $Files[$k] -gt 0) {
                    $hasHtml = $true
                    break
                }
            }
            if (-not $hasHtml) {
                $Errors.Add("${ContextLabel}: framework view '$viewId' has no rendered HTML pages under '$htmlPrefix'.")
            }
        }
    }

    foreach ($expectedTfm in $ExpectedTfms) {
        if (-not $discoveredTfms.Contains($expectedTfm)) {
            $Errors.Add("${ContextLabel}: framework-views.json is missing required TFM '$expectedTfm' (found: $(($discoveredTfms | Sort-Object) -join ', ')).")
        }
    }

    $availability = if ($manifest['availability'] -is [System.Collections.IDictionary]) { $manifest['availability'] } else { $null }
    $availSets = if ($null -ne $availability) { @($availability['sets'] | Where-Object { $null -ne $_ }) } else { @() }
    $availPages = if ($null -ne $availability -and ($availability['pages'] -is [System.Collections.IDictionary])) { $availability['pages'] } else { $null }
    if ($availSets.Count -eq 0 -or $null -eq $availPages -or $availPages.Count -eq 0) {
        $Errors.Add("${ContextLabel}: framework-views.json must contain non-empty availability.sets and availability.pages.")
    }

    return $manifest
}

$frameworkViewsEnabled = $false
if (-not [bool]::TryParse($FrameworkViews, [ref]$frameworkViewsEnabled)) {
    throw "Set framework-views to 'true' or 'false'."
}
if ($VerifyRunActions -cnotin @('auto', 'true', 'false')) {
    throw "Set verify-run-actions to 'auto', 'true', or 'false'."
}

$archiveFullPath = [IO.Path]::GetFullPath($ArchivePath)
if (-not (Test-Path -LiteralPath $archiveFullPath -PathType Leaf) -or (Get-Item -LiteralPath $archiveFullPath).Length -eq 0) {
    throw "OCI archive was not found or is empty: $archiveFullPath"
}

$workspaceRootFull = [IO.Path]::GetFullPath($WorkspaceRoot)
$docfxConfigPath = if ([IO.Path]::IsPathRooted($DocfxConfig)) {
    [IO.Path]::GetFullPath($DocfxConfig)
} else {
    [IO.Path]::GetFullPath((Join-Path $workspaceRootFull $DocfxConfig))
}
if (-not (Test-Path -LiteralPath $docfxConfigPath -PathType Leaf)) {
    throw "DocFX configuration was not found: $docfxConfigPath"
}

$platformList = @($Platforms.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
if (-not ($platformList -contains 'linux/amd64') -or -not ($platformList -contains 'linux/arm64')) {
    throw 'The DocFX OCI artifact must include linux/amd64 and linux/arm64.'
}

$signingConfig = Resolve-SigningConfiguration `
    -SignAssembly $SignAssembly `
    -SkipSignAssembly $SkipSignAssembly `
    -SigningKeyPath $SigningKeyPath `
    -WorkspaceRoot $workspaceRootFull `
    -FrameworkViewsEnabled $frameworkViewsEnabled

$docfxRoot = Split-Path -Parent $docfxConfigPath
$docfxConfigObj = Get-Content -LiteralPath $docfxConfigPath -Raw | ConvertFrom-Json -AsHashtable
$requiredViewFiles = [Collections.Generic.List[string]]::new()
$requiredViewFiles.Add('xrefmap.yml')
if ($docfxConfigObj -is [System.Collections.IDictionary] -and ($docfxConfigObj['build'] -is [System.Collections.IDictionary])) {
    $buildSection = $docfxConfigObj['build']
    $globalMetadata = $buildSection['globalMetadata']
    $enableSearch = ($globalMetadata -is [System.Collections.IDictionary]) -and ($globalMetadata['_enableSearch'] -is [bool]) -and $globalMetadata['_enableSearch']
    $hasSearchProcessor = @($buildSection['postProcessors']) -ccontains 'ExtractSearchIndex'
    if ($enableSearch -or $hasSearchProcessor) {
        $requiredViewFiles.Add('index.json')
    }
}

$expectedTfms = @()
$forbiddenKeyNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
if ($signingConfig.KeyFileName) {
    $null = $forbiddenKeyNames.Add($signingConfig.KeyFileName)
}
$shouldEvaluateProjects = $frameworkViewsEnabled -or ($docfxConfigObj -is [System.Collections.IDictionary] -and $docfxConfigObj.ContainsKey('metadata'))
if ($shouldEvaluateProjects) {
    $evaluation = Get-EvaluatedDocfxProjects `
        -DocfxConfigPath $docfxConfigPath `
        -SigningConfig $signingConfig `
        -WorkspaceRoot $workspaceRootFull `
        -FrameworkViewsEnabled $frameworkViewsEnabled
    foreach ($keyPath in $evaluation.SigningKeyPaths) {
        $null = $forbiddenKeyNames.Add((Split-Path -Leaf $keyPath))
    }
    if ($frameworkViewsEnabled) {
        $expectedTfms = @($evaluation.TargetFrameworks)
        if ($expectedTfms.Count -eq 0) {
            throw "No target frameworks were discovered from MSBuild evaluation of '$docfxConfigPath'; an empty expected framework inventory cannot pass multi-framework validation."
        }
    }
}

$errors = [Collections.Generic.List[string]]::new()
$runActionsManifestPath = Join-Path $docfxRoot 'run-actions.manifest.json'
$shouldVerifyRunActions = ($VerifyRunActions -ceq 'true') -or ($VerifyRunActions -ceq 'auto' -and (Test-Path -LiteralPath $runActionsManifestPath -PathType Leaf))
$expectedScripts = $null
if ($shouldVerifyRunActions) {
    if (-not (Test-Path -LiteralPath $runActionsManifestPath -PathType Leaf)) {
        throw "Run-actions verification was requested, but manifest was not found: $runActionsManifestPath"
    }
    $expectedScripts = Get-ExpectedRunActionScripts -ManifestPath $runActionsManifestPath -Errors $errors
}

# Read OCI layout blobs from archive.
$blobs = @{}
$archiveStream = [IO.File]::OpenRead($archiveFullPath)
try {
    $tarReader = [System.Formats.Tar.TarReader]::new($archiveStream, $true)
    try {
        while ($null -ne ($entry = $tarReader.GetNextEntry())) {
            if ($entry.EntryType -ne [System.Formats.Tar.TarEntryType]::RegularFile -and
                $entry.EntryType -ne [System.Formats.Tar.TarEntryType]::V7RegularFile) {
                continue
            }
            $name = $entry.Name.Replace('\', '/')
            if ($name.StartsWith('./', [StringComparison]::Ordinal)) {
                $name = $name.Substring(2)
            }
            if ($name -ceq 'index.json' -or $name.StartsWith('blobs/sha256/', [StringComparison]::Ordinal)) {
                $ms = [IO.MemoryStream]::new()
                try {
                    if ($null -ne $entry.DataStream) {
                        $entry.DataStream.CopyTo($ms)
                    }
                    $blobs[$name] = $ms.ToArray()
                } finally {
                    $ms.Dispose()
                }
            }
        }
    } finally {
        $tarReader.Dispose()
    }
} finally {
    $archiveStream.Dispose()
}

if (-not $blobs.ContainsKey('index.json')) {
    throw "OCI archive '$archiveFullPath' is missing index.json."
}

$indexDoc = [Text.Encoding]::UTF8.GetString($blobs['index.json']) | ConvertFrom-Json -AsHashtable
$platformManifests = [Collections.Generic.List[hashtable]]::new()
$seenManifestDigests = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

foreach ($mRef in @($indexDoc['manifests'])) {
    $digest = [string]$mRef['digest']
    if ($digest -cnotmatch '^sha256:([a-f0-9]{64})$') { continue }
    $blobKey = "blobs/sha256/$($Matches[1])"
    if (-not $blobs.ContainsKey($blobKey)) {
        $errors.Add("OCI archive '$archiveFullPath' is missing manifest blob '$blobKey'.")
        continue
    }
    $mObj = [Text.Encoding]::UTF8.GetString($blobs[$blobKey]) | ConvertFrom-Json -AsHashtable
    if ($mObj.ContainsKey('manifests')) {
        foreach ($nested in @($mObj['manifests'])) {
            $p = $nested['platform']
            if ($p -and $p['os'] -ceq 'unknown' -and $p['architecture'] -ceq 'unknown') { continue }
            if ([string]$nested['digest'] -cmatch '^sha256:([a-f0-9]{64})$') {
                $hex = $Matches[1]
                $plat = if ($p -and $p['os'] -and $p['architecture']) { "$($p['os'])/$($p['architecture'])" } else { 'unknown' }
                if ($seenManifestDigests.Add("$plat@$hex")) {
                    $platformManifests.Add(@{ Digest = $hex; Platform = $plat })
                }
            }
        }
    } elseif ($mObj.ContainsKey('layers')) {
        $p = $mRef['platform']
        if ($p -and $p['os'] -ceq 'unknown' -and $p['architecture'] -ceq 'unknown') { continue }
        $hex = $digest.Substring(7)
        $plat = if ($p -and $p['os'] -and $p['architecture']) { "$($p['os'])/$($p['architecture'])" } else { 'unknown' }
        if ($seenManifestDigests.Add("$plat@$hex")) {
            $platformManifests.Add(@{ Digest = $hex; Platform = $plat })
        }
    }
}

$foundPlatforms = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($pm in $platformManifests) {
    $null = $foundPlatforms.Add($pm.Platform)
}
foreach ($requiredPlatform in $platformList) {
    if (-not $foundPlatforms.Contains($requiredPlatform)) {
        $errors.Add("OCI archive '$archiveFullPath' is missing required platform manifest '$requiredPlatform'.")
    }
}

$capturedPaths = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$null = $capturedPaths.Add('usr/share/nginx/html/framework-views.json')
$null = $capturedPaths.Add('etc/nginx/conf.d/default.conf')

foreach ($pm in $platformManifests) {
    $manifestHex = $pm.Digest
    $manifestLabel = "OCI manifest '$($pm.Platform)' ($manifestHex)"
    $mBlobKey = "blobs/sha256/$manifestHex"
    if (-not $blobs.ContainsKey($mBlobKey)) {
        $errors.Add("OCI archive '$archiveFullPath' is missing platform manifest blob '$mBlobKey'.")
        continue
    }
    $manifestDoc = [Text.Encoding]::UTF8.GetString($blobs[$mBlobKey]) | ConvertFrom-Json -AsHashtable
    $files = @{}
    $allLayerFiles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $fileContents = @{}

    foreach ($layer in @($manifestDoc['layers'])) {
        $layerDigest = [string]$layer['digest']
        if ($layerDigest -cnotmatch '^sha256:([a-f0-9]{64})$') { continue }
        $layerKey = "blobs/sha256/$($Matches[1])"
        if (-not $blobs.ContainsKey($layerKey)) {
            $errors.Add("OCI archive '$archiveFullPath' is missing layer blob '$layerKey' for $manifestLabel.")
            continue
        }
        Read-OciLayerFiles `
            -LayerBytes $blobs[$layerKey] `
            -MediaType ([string]$layer['mediaType']) `
            -Files $files `
            -AllLayerFiles $allLayerFiles `
            -FileContents $fileContents `
            -CapturedPaths $capturedPaths
    }

    foreach ($filePath in $allLayerFiles) {
        $leafName = [IO.Path]::GetFileName($filePath)
        if ($leafName.EndsWith('.snk', [StringComparison]::OrdinalIgnoreCase) -or $forbiddenKeyNames.Contains($leafName)) {
            $errors.Add("${manifestLabel}: private signing key '$filePath' must not be packaged in the runtime image.")
        }
    }

    if ($frameworkViewsEnabled) {
        $fwManifestJson = if ($fileContents.ContainsKey('usr/share/nginx/html/framework-views.json')) {
            $fileContents['usr/share/nginx/html/framework-views.json']
        } else {
            ''
        }
        $parsedManifest = Test-FrameworkViewsInManifest `
            -ManifestJson $fwManifestJson `
            -ContextLabel $manifestLabel `
            -ExpectedTfms $expectedTfms `
            -RequiredViewFiles @($requiredViewFiles) `
            -Files $files `
            -Errors $errors

        $nginxConfPath = 'etc/nginx/conf.d/default.conf'
        $nginxConf = if ($fileContents.ContainsKey($nginxConfPath)) { $fileContents[$nginxConfPath] } else { '' }
        if ([string]::IsNullOrWhiteSpace($nginxConf)) {
            $errors.Add("${manifestLabel}: missing or empty '$nginxConfPath'.")
        } else {
            foreach ($directive in @('map $arg_view $framework_root', 'location ^~ /_frameworks/', '@framework_fallback')) {
                if ($nginxConf.IndexOf($directive, [StringComparison]::Ordinal) -lt 0) {
                    $errors.Add("${manifestLabel}: '$nginxConfPath' is missing framework-view routing directive '$directive'.")
                }
            }
            if ($null -ne $parsedManifest -and ($parsedManifest['views'] -is [System.Collections.IDictionary])) {
                $defView = [string]$parsedManifest['defaultView']
                foreach ($vEntry in $parsedManifest['views'].GetEnumerator()) {
                    if ($vEntry.Key -ceq $defView) { continue }
                    $vDir = [string]$vEntry.Value['directory']
                    if (-not [string]::IsNullOrWhiteSpace($vDir) -and $nginxConf.IndexOf("/_frameworks/$vDir", [StringComparison]::Ordinal) -lt 0) {
                        $errors.Add("${manifestLabel}: '$nginxConfPath' is missing route for framework view '$($vEntry.Key)' (/_frameworks/$vDir).")
                    }
                }
            }
        }
    }

    if ($shouldVerifyRunActions) {
        $jsPath = 'usr/share/nginx/html/public/run-actions.js'
        if (-not $files.ContainsKey($jsPath) -or $files[$jsPath] -le 0) {
            $errors.Add("${manifestLabel}: missing non-empty '$jsPath'.")
        }
        foreach ($relScript in $expectedScripts) {
            $ociScriptPath = "usr/share/nginx/html/run-actions/$relScript"
            if (-not $files.ContainsKey($ociScriptPath) -or $files[$ociScriptPath] -le 0) {
                $errors.Add("${manifestLabel}: missing non-empty '$ociScriptPath'.")
            }
        }
    }
}

if ($errors.Count -gt 0) {
    foreach ($err in $errors) {
        Write-Error $err -ErrorAction Continue
    }
    throw "DocFX OCI archive verification failed with $($errors.Count) error(s)."
}

$summaryParts = [Collections.Generic.List[string]]::new()
$summaryParts.Add("platforms: $(($foundPlatforms | Sort-Object) -join ', ')")
if ($frameworkViewsEnabled) {
    $summaryParts.Add("frameworks: $($expectedTfms -join ', ')")
}
if ($shouldVerifyRunActions) {
    $summaryParts.Add("run-actions: $($expectedScripts.Count)")
}
Write-Host "Verified DocFX OCI archive '$archiveFullPath' ($($summaryParts -join '; '))."
