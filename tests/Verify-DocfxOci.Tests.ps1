Describe 'DocFX OCI archive content verification' {
    BeforeAll {
        $verifyScript = Join-Path $PSScriptRoot '../scripts/verify-docfx-oci.ps1'

        function dotnet {
            if ($args[0] -eq 'msbuild') {
                $global:LASTEXITCODE = 0
                @{ Properties = $state.MsbuildProperties } | ConvertTo-Json -Depth 10
            }
        }

        function docker {
            if ($args[0] -eq 'run') {
                $global:LASTEXITCODE = 0
                @{ Results = @(@{ rel = 'src/App/App.csproj'; Properties = $state.MsbuildProperties }) } | ConvertTo-Json -Depth 10
            }
        }

        function zstd {
            $outIndex = [Array]::IndexOf($args, '-o') + 1
            $inFile = $args[$outIndex - 2]
            $outFile = $args[$outIndex]
            if ($state.FailZstd) {
                $global:LASTEXITCODE = 1
                return
            }
            $raw = [IO.File]::ReadAllBytes($inFile)
            # Strip 4-byte zstd magic prefix used by our synthetic test layer.
            [IO.File]::WriteAllBytes($outFile, $raw[4..($raw.Length - 1)])
            $global:LASTEXITCODE = 0
        }

        function New-TarBytes([hashtable]$Entries, [switch]$Gzip, [switch]$ZstdPrefix) {
            $rawStream = [IO.MemoryStream]::new()
            $writer = [System.Formats.Tar.TarWriter]::new($rawStream, [System.Formats.Tar.TarEntryFormat]::Pax, $true)
            try {
                foreach ($kv in $Entries.GetEnumerator()) {
                    if ($kv.Value -eq '__DIR__') {
                        $dirEntry = [System.Formats.Tar.PaxTarEntry]::new([System.Formats.Tar.TarEntryType]::Directory, $kv.Key)
                        $writer.WriteEntry($dirEntry)
                        continue
                    }
                    [byte[]]$bytes = if ($kv.Value -is [byte[]]) { $kv.Value } else { [Text.Encoding]::UTF8.GetBytes([string]$kv.Value) }
                    $entry = [System.Formats.Tar.PaxTarEntry]::new([System.Formats.Tar.TarEntryType]::RegularFile, $kv.Key)
                    if ($bytes.Length -gt 0) {
                        $entry.DataStream = [IO.MemoryStream]::new($bytes)
                    }
                    $writer.WriteEntry($entry)
                }
            } finally {
                $writer.Dispose()
            }
            $tarBytes = $rawStream.ToArray()
            $rawStream.Dispose()

            if ($Gzip) {
                $gzStream = [IO.MemoryStream]::new()
                $gz = [IO.Compression.GzipStream]::new($gzStream, [IO.Compression.CompressionLevel]::Fastest, $true)
                $gz.Write($tarBytes, 0, $tarBytes.Length)
                $gz.Dispose()
                $result = $gzStream.ToArray()
                $gzStream.Dispose()
                return ,$result
            }
            if ($ZstdPrefix) {
                $prefix = [byte[]]@(0x28, 0xB5, 0x2F, 0xFD)
                $combined = [byte[]]::new($prefix.Length + $tarBytes.Length)
                [Array]::Copy($prefix, 0, $combined, 0, $prefix.Length)
                [Array]::Copy($tarBytes, 0, $combined, $prefix.Length, $tarBytes.Length)
                return ,$combined
            }
            return ,$tarBytes
        }

        function Get-Sha256Hex([byte[]]$Bytes) {
            return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
        }

        function New-OciArchive {
            param(
                [string]$Path,
                [hashtable[]]$Platforms,
                [switch]$DirectManifests,
                [switch]$IncludeAttestation,
                [switch]$MissingManifestBlob,
                [switch]$MissingPlatformBlob,
                [switch]$MissingLayerBlob,
                [switch]$OmitIndexJson
            )

            $archiveEntries = [ordered]@{}
            $archiveEntries['blobs/'] = '__DIR__'
            $nestedManifestRefs = [Collections.Generic.List[hashtable]]::new()

            foreach ($plat in $Platforms) {
                $layers = [Collections.Generic.List[hashtable]]::new()
                foreach ($layerDef in $plat.Layers) {
                    $layerBytes = $layerDef.Bytes
                    $layerHex = Get-Sha256Hex $layerBytes
                    if (-not $MissingLayerBlob) {
                        $archiveEntries["./blobs/sha256/$layerHex"] = $layerBytes
                    }
                    $layers.Add(@{
                        mediaType = $layerDef.MediaType
                        digest = "sha256:$layerHex"
                        size = $layerBytes.Length
                    })
                }
                if ($plat.BadLayerDigest) {
                    $layers.Add(@{ mediaType = 'application/vnd.oci.image.layer.v1.tar'; digest = 'invalid'; size = 0 })
                }
                $manifestJson = ConvertTo-Json -Depth 20 @{
                    schemaVersion = 2
                    mediaType = 'application/vnd.oci.image.manifest.v1+json'
                    layers = @($layers)
                }
                $manifestBytes = [Text.Encoding]::UTF8.GetBytes($manifestJson)
                $manifestHex = Get-Sha256Hex $manifestBytes
                if (-not $MissingPlatformBlob) {
                    $archiveEntries["blobs/sha256/$manifestHex"] = $manifestBytes
                }
                $platParts = if ($plat.Platform) { $plat.Platform.Split('/') } else { $null }
                $ref = @{
                    mediaType = 'application/vnd.oci.image.manifest.v1+json'
                    digest = "sha256:$manifestHex"
                    size = $manifestBytes.Length
                }
                if ($platParts) {
                    $ref.platform = @{ os = $platParts[0]; architecture = $platParts[1] }
                }
                $nestedManifestRefs.Add($ref)
            }

            if ($IncludeAttestation) {
                $attBytes = [Text.Encoding]::UTF8.GetBytes('{"layers":[]}')
                $attHex = Get-Sha256Hex $attBytes
                $archiveEntries["blobs/sha256/$attHex"] = $attBytes
                $nestedManifestRefs.Add(@{
                    mediaType = 'application/vnd.oci.image.manifest.v1+json'
                    digest = "sha256:$attHex"
                    size = $attBytes.Length
                    platform = @{ os = 'unknown'; architecture = 'unknown' }
                })
            }

            if ($DirectManifests) {
                $indexManifests = @($nestedManifestRefs)
            } else {
                $imageIndexBytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Depth 20 @{
                    schemaVersion = 2
                    mediaType = 'application/vnd.oci.image.index.v1+json'
                    manifests = @($nestedManifestRefs)
                }))
                $imageIndexHex = Get-Sha256Hex $imageIndexBytes
                if (-not $MissingManifestBlob) {
                    $archiveEntries["blobs/sha256/$imageIndexHex"] = $imageIndexBytes
                }
                $indexManifests = @(
                    @{ mediaType = 'application/vnd.oci.image.index.v1+json'; digest = "sha256:$imageIndexHex"; size = $imageIndexBytes.Length }
                    @{ mediaType = 'application/vnd.oci.image.index.v1+json'; digest = 'invalid-digest'; size = 0 }
                )
            }

            if (-not $OmitIndexJson) {
                $archiveEntries['./index.json'] = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -Depth 20 @{
                    schemaVersion = 2
                    mediaType = 'application/vnd.oci.image.index.v1+json'
                    manifests = $indexManifests
                }))
            }

            $tarBytes = New-TarBytes -Entries $archiveEntries
            [IO.File]::WriteAllBytes($Path, [byte[]]$tarBytes)
        }

        function New-ValidSiteFiles([switch]$IncludeSearch, [switch]$IncludeRunActions, [switch]$SingleView) {
            $manifest = if ($SingleView) {
                @{
                    schemaVersion = 1
                    apiPath = '/api/'
                    defaultView = 'net-10.0'
                    viewOrder = @('net-10.0')
                    views = @{
                        'net-10.0' = @{ tfm = 'net10.0'; directory = 'net10'; xref = '/xrefmap.yml?view=net-10.0'; projects = @('App/App.csproj') }
                    }
                    availability = @{ sets = @(@('net-10.0')); pages = @{ 'App.html' = 0 } }
                }
            } else {
                @{
                    schemaVersion = 1
                    apiPath = '/api/'
                    defaultView = 'net-11.0'
                    viewOrder = @('net-11.0', 'net-10.0')
                    views = @{
                        'net-11.0' = @{ tfm = 'net11.0'; directory = 'net11'; xref = '/xrefmap.yml?view=net-11.0'; projects = @('App/App.csproj') }
                        'net-10.0' = @{ tfm = 'net10.0'; directory = 'net10'; xref = '/xrefmap.yml?view=net-10.0'; projects = @('App/App.csproj') }
                    }
                    availability = @{ sets = @(@('net-11.0', 'net-10.0')); pages = @{ 'App.html' = 0 } }
                }
            }
            $nginx = @'
map $arg_view $framework_root {
    ~^net-11\.0$ "";
    ~^net-10\.0$ /_frameworks/net10;
}
server {
    location ^~ /_frameworks/ { return 404; }
    location @framework_fallback { return 302; }
}
'@
            $files = [ordered]@{
                './usr/share/nginx/html/framework-views.json' = (ConvertTo-Json -Depth 20 $manifest)
                'etc/nginx/conf.d/default.conf' = $nginx
                'usr/share/nginx/html/public/framework-view.js' = 'console.log(1);'
                'usr/share/nginx/html/xrefmap.yml' = 'references: []'
                'usr/share/nginx/html/api/App.html' = '<html></html>'
            }
            if (-not $SingleView) {
                $files['usr/share/nginx/html/_frameworks/net10/xrefmap.yml'] = 'references: []'
                $files['usr/share/nginx/html/_frameworks/net10/api/App.html'] = '<html></html>'
            }
            if ($IncludeSearch) {
                $files['usr/share/nginx/html/index.json'] = '{}'
                if (-not $SingleView) {
                    $files['usr/share/nginx/html/_frameworks/net10/index.json'] = '{}'
                }
            }
            if ($IncludeRunActions) {
                $files['usr/share/nginx/html/public/run-actions.js'] = 'export {};'
                $files['usr/share/nginx/html/run-actions/aaaaaaaaaaaaaaaaaaaaaaaa/native.ps1'] = '& { #requires -Version 7.0 }'
                $files['usr/share/nginx/html/run-actions/aaaaaaaaaaaaaaaaaaaaaaaa/docker.ps1'] = '& { #requires -Version 7.0 }'
                $files['usr/share/nginx/html/run-actions/bbbbbbbbbbbbbbbbbbbbbbbb/native.ps1'] = '& { #requires -Version 7.0 }'
                $files['usr/share/nginx/html/run-actions/cccccccccccccccccccccccc/native.ps1'] = '& { #requires -Version 7.0 }'
            }
            return $files
        }
    }

    BeforeEach {
        $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $workspace = Join-Path $root 'repo'
        New-Item -ItemType Directory -Force -Path "$workspace/.docfx", "$workspace/src/App" | Out-Null
        Set-Content -LiteralPath "$workspace/src/App/App.csproj" -Value '<Project />'
        Set-Content -LiteralPath "$workspace/.docfx/docfx.json" -Value @'
{
  "metadata": [
    { "src": [{ "src": "../src", "files": ["App/App.csproj"] }], "dest": "api" }
  ],
  "build": {
    "globalMetadata": { "_enableSearch": true }
  }
}
'@
        $archivePath = Join-Path $root 'site.oci.tar'
        $state = @{
            FailZstd = $false
            MsbuildProperties = @{
                TargetFrameworks = 'net11.0;net10.0'
                TargetFramework = ''
                SignAssembly = 'false'
                SkipSignAssembly = 'true'
                AssemblyOriginatorKeyFile = ''
            }
        }
    }

    It 'verifies a multi-platform framework-views archive with search, whiteouts, zstd, and run-actions' {
        $keyPath = Join-Path $workspace 'app.snk'
        Set-Content -LiteralPath $keyPath -Value 'secret'
        $state.MsbuildProperties.SignAssembly = 'true'
        $state.MsbuildProperties.SkipSignAssembly = 'false'
        $state.MsbuildProperties.AssemblyOriginatorKeyFile = '/docfx-source/app.snk'

        Set-Content -LiteralPath "$workspace/.docfx/run-actions.manifest.json" -Value @'
{
  "schemaVersion": 1,
  "examples": [
    { "id": "aaaaaaaaaaaaaaaaaaaaaaaa", "strategy": "standalone", "manifest": { "framework": "net10.0" }, "transports": ["native", "docker"] },
    { "id": "bbbbbbbbbbbbbbbbbbbbbbbb", "strategy": "host", "hostHarness": { "framework": "net48" }, "transports": ["native", "docker"] },
    { "id": "cccccccccccccccccccccccc", "strategy": "repository", "framework": "net10.0", "transports": ["native"] }
  ]
}
'@
        $baseLayer = New-TarBytes -Gzip -Entries ([ordered]@{
            'usr/share/nginx/html/stale/old.txt' = 'old'
            'usr/share/nginx/html/removed/file.txt' = 'old'
            'top-removed.txt' = 'old'
        })
        $whiteoutLayer = New-TarBytes -ZstdPrefix -Entries ([ordered]@{
            'usr/share/nginx/html/stale/.wh..wh..opq' = ''
            'usr/share/nginx/html/.wh.removed' = ''
            '.wh.top-removed.txt' = ''
        })
        $siteLayer = New-TarBytes -Entries (New-ValidSiteFiles -IncludeSearch -IncludeRunActions)
        New-OciArchive -Path $archivePath -IncludeAttestation -Platforms @(
            @{ Platform = 'linux/amd64'; BadLayerDigest = $true; Layers = @(
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar+gzip'; Bytes = $baseLayer }
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar+zstd'; Bytes = $whiteoutLayer }
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $siteLayer }
            ) }
            @{ Platform = 'linux/arm64'; Layers = @(
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $siteLayer }
            ) }
        )

        & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig "$workspace/.docfx/docfx.json" `
            -FrameworkViews 'true' -SignAssembly 'true' -SigningKeyPath 'app.snk' -VerifyRunActions 'auto'
    }

    It 'verifies legacy archives, direct manifests, and single-TFM framework views' {
        $siteLayer = New-TarBytes -Entries @{ 'usr/share/nginx/html/index.html' = '<html></html>' }
        New-OciArchive -Path $archivePath -DirectManifests -IncludeAttestation -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $siteLayer }) }
            @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $siteLayer }) }
        )
        & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'false' -VerifyRunActions 'false'

        # Issue 2: Legacy docfx.json referencing a solution or assembly (no .csproj) must pass verification.
        Set-Content -LiteralPath "$workspace/App.sln" -Value ''
        Set-Content -LiteralPath "$workspace/.docfx/legacy-sln.json" -Value '{"metadata":[{"src":[{"src":"..","files":["App.sln"]}],"dest":"api"}]}'
        & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/legacy-sln.json' -FrameworkViews 'false' -VerifyRunActions 'false'

        $state.MsbuildProperties.TargetFrameworks = ''
        $state.MsbuildProperties.TargetFramework = 'net10.0'
        # Simulate CI=true evaluating SignAssembly=true with an absent key on an unsigned v1 caller.
        $state.MsbuildProperties.SignAssembly = 'true'
        $state.MsbuildProperties.SkipSignAssembly = 'false'
        $state.MsbuildProperties.AssemblyOriginatorKeyFile = '/docfx-source/not-downloaded.snk'
        Set-Content -LiteralPath "$workspace/.docfx/docfx.json" -Value '{"metadata":[{"src":[{"src":"../src","files":["App/App.csproj"]}],"dest":"api"}],"build":{"postProcessors":["ExtractSearchIndex"]}}'
        $singleLayer = New-TarBytes -Entries (New-ValidSiteFiles -IncludeSearch -SingleView)
        New-OciArchive -Path $archivePath -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $singleLayer }) }
            @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $singleLayer }) }
        )
        & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'true'
    }

    It 'rejects invalid parameters, missing inputs, empty TFM inventory, and missing archive index' {
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'bad' } | Should -Throw '*framework-views*'
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -VerifyRunActions 'bad' } | Should -Throw '*verify-run-actions*'
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' } | Should -Throw '*OCI archive was not found*'

        Set-Content -LiteralPath $archivePath -Value 'data'
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig 'missing.json' } | Should -Throw '*DocFX configuration was not found*'
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -Platforms 'linux/amd64' } | Should -Throw '*must include linux/amd64 and linux/arm64*'

        $state.MsbuildProperties.TargetFrameworks = ''
        $state.MsbuildProperties.TargetFramework = ''
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'true' } | Should -Throw '*empty expected framework inventory*'

        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -VerifyRunActions 'true' } | Should -Throw '*manifest was not found*'

        New-OciArchive -Path $archivePath -OmitIndexJson -Platforms @()
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' } | Should -Throw '*missing index.json*'
    }

    It 'rejects leaked signing keys, missing platforms, missing blobs, and zstd failure' {
        $leakedLayer = New-TarBytes -Entries @{ 'usr/share/nginx/html/aws.snk' = 'secret' }
        New-OciArchive -Path $archivePath -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $leakedLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -ErrorAction SilentlyContinue } | Should -Throw '*failed with 2 error*'

        New-OciArchive -Path $archivePath -MissingManifestBlob -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $leakedLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -ErrorAction SilentlyContinue } | Should -Throw '*failed*'

        New-OciArchive -Path $archivePath -MissingPlatformBlob -Platforms @(
            @{ Platform = $null; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $leakedLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -ErrorAction SilentlyContinue } | Should -Throw '*failed*'

        New-OciArchive -Path $archivePath -DirectManifests -Platforms @(
            @{ Platform = $null; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $leakedLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -ErrorAction SilentlyContinue } | Should -Throw '*failed*'

        New-OciArchive -Path $archivePath -MissingLayerBlob -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $leakedLayer }) }
            @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $leakedLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -ErrorAction SilentlyContinue } | Should -Throw '*failed*'

        $state.FailZstd = $true
        $zstdLayer = New-TarBytes -ZstdPrefix -Entries @{ 'a.txt' = 'b' }
        New-OciArchive -Path $archivePath -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar+zstd'; Bytes = $zstdLayer }) }
            @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar+zstd'; Bytes = $zstdLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' } | Should -Throw '*zstd layer decompression failed*'
    }

    It 'rejects invalid framework-views.json, missing TFMs, and broken NGINX routing' {
        $cases = @(
            @{ 'usr/share/nginx/html/index.html' = 'x' }
            @{ 'usr/share/nginx/html/framework-views.json' = '{'; 'etc/nginx/conf.d/default.conf' = 'broken' }
            @{ 'usr/share/nginx/html/framework-views.json' = '{"schemaVersion":2}' }
            @{ 'usr/share/nginx/html/framework-views.json' = '{"schemaVersion":1,"apiPath":"bad","viewOrder":["a"],"defaultView":"b"}' }
            @{
                'usr/share/nginx/html/framework-views.json' = (ConvertTo-Json -Depth 10 @{
                    schemaVersion = 1
                    apiPath = '/api/'
                    defaultView = 'net-11.0'
                    viewOrder = @('net-11.0', 'net-10.0', 'missing-view')
                    views = @{
                        'net-11.0' = @{ tfm = ''; directory = ''; xref = ''; projects = @() }
                        'net-10.0' = @{ tfm = 'net10.0'; directory = 'net10'; xref = ''; projects = @() }
                    }
                })
                'etc/nginx/conf.d/default.conf' = 'map $arg_view $framework_root {} location ^~ /_frameworks/ {} @framework_fallback'
            }
        )
        foreach ($files in $cases) {
            $layer = New-TarBytes -Entries $files
            New-OciArchive -Path $archivePath -Platforms @(
                @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $layer }) }
                @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $layer }) }
            )
            { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'true' -ErrorAction SilentlyContinue } | Should -Throw '*failed*'
        }
    }

    It 'rejects signing keys deleted in a later layer and non-.snk keys in legacy mode' {
        # Issue 1: Key added in an earlier layer and whited-out in a later layer must still be rejected.
        $earlierLayer = New-TarBytes -Entries @{ 'usr/share/nginx/html/aws.snk' = 'secret'; 'usr/share/nginx/html/index.html' = 'ok' }
        $deleteLayer = New-TarBytes -Entries @{ 'usr/share/nginx/html/.wh.aws.snk' = '' }
        New-OciArchive -Path $archivePath -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $earlierLayer }
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $deleteLayer }
            ) }
            @{ Platform = 'linux/arm64'; Layers = @(
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $earlierLayer }
                @{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $deleteLayer }
            ) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'false' -ErrorAction SilentlyContinue } | Should -Throw '*failed with 2 error*'

        # Issue 2: Non-.snk AssemblyOriginatorKeyFile configured on project must be rejected in legacy mode without signing-key-path.
        $state.MsbuildProperties.AssemblyOriginatorKeyFile = 'signing.key'
        $customKeyLayer = New-TarBytes -Entries @{ 'usr/share/nginx/html/signing.key' = 'secret' }
        New-OciArchive -Path $archivePath -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $customKeyLayer }) }
            @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $customKeyLayer }) }
        )
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -FrameworkViews 'false' -ErrorAction SilentlyContinue } | Should -Throw '*failed with 2 error*'
    }

    It 'rejects malformed run-action manifests and missing run-action assets' {
        $layer = New-TarBytes -Entries @{ 'usr/share/nginx/html/index.html' = 'ok' }
        New-OciArchive -Path $archivePath -Platforms @(
            @{ Platform = 'linux/amd64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $layer }) }
            @{ Platform = 'linux/arm64'; Layers = @(@{ MediaType = 'application/vnd.oci.image.layer.v1.tar'; Bytes = $layer }) }
        )

        Set-Content -LiteralPath "$workspace/.docfx/run-actions.manifest.json" -Value '{"schemaVersion":2}'
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' } | Should -Throw '*Malformed run-actions manifest*'

        Set-Content -LiteralPath "$workspace/.docfx/run-actions.manifest.json" -Value '{"schemaVersion":1,"examples":[]}'
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' } | Should -Throw '*contains no examples*'

        Set-Content -LiteralPath "$workspace/.docfx/run-actions.manifest.json" -Value @'
{
  "schemaVersion": 1,
  "examples": [
    "not-an-object",
    { "id": "bad", "strategy": "standalone", "transports": ["native"] },
    { "id": "aaaaaaaaaaaaaaaaaaaaaaaa", "strategy": "invalid", "transports": ["native"] },
    { "id": "bbbbbbbbbbbbbbbbbbbbbbbb", "strategy": "standalone", "transports": ["ftp", "native", "native"] },
    { "id": "cccccccccccccccccccccccc", "strategy": "host", "hostHarness": { "framework": "net48" }, "transports": ["docker"] }
  ]
}
'@
        { & $verifyScript -ArchivePath $archivePath -WorkspaceRoot $workspace -DocfxConfig '.docfx/docfx.json' -ErrorAction SilentlyContinue } | Should -Throw '*failed*'
    }
}
