#requires -Version 7.0

function Test-PathInsideRoot {
    param(
        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string]$Candidate
    )

    $relative = [IO.Path]::GetRelativePath([IO.Path]::GetFullPath($Root), [IO.Path]::GetFullPath($Candidate)).Replace('\', '/')
    return (-not [IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and -not $relative.StartsWith('../', [StringComparison]::Ordinal))
}

function Resolve-SigningConfiguration {
    param(
        [string]$SignAssembly = '',
        [string]$SkipSignAssembly = '',
        [string]$SigningKeyPath = '',
        [Parameter(Mandatory)]
        [string]$WorkspaceRoot,
        [bool]$FrameworkViewsEnabled = $false
    )

    $hasSign = -not [string]::IsNullOrWhiteSpace($SignAssembly)
    $signBool = $false
    if ($hasSign -and -not [bool]::TryParse($SignAssembly.Trim(), [ref]$signBool)) {
        throw "Set sign-assembly to 'true' or 'false'."
    }

    $hasSkip = -not [string]::IsNullOrWhiteSpace($SkipSignAssembly)
    $skipBool = $false
    if ($hasSkip -and -not [bool]::TryParse($SkipSignAssembly.Trim(), [ref]$skipBool)) {
        throw "Set skip-sign-assembly to 'true' or 'false'."
    }

    if ($hasSign -and $signBool -and $hasSkip -and $skipBool) {
        throw "Contradictory signing configuration: sign-assembly cannot be 'true' when skip-sign-assembly is 'true'."
    }

    $hasKey = -not [string]::IsNullOrWhiteSpace($SigningKeyPath)
    $signingDisabled = ($hasSign -and -not $signBool) -or ($hasSkip -and $skipBool)
    if ($signingDisabled -and $hasKey) {
        throw 'Contradictory signing configuration: signing-key-path cannot be set when assembly signing is disabled.'
    }

    $overrides = [ordered]@{}
    if ($hasSign) {
        $overrides['SignAssembly'] = if ($signBool) { 'true' } else { 'false' }
        if ($hasSkip) {
            $overrides['SkipSignAssembly'] = if ($skipBool) { 'true' } else { 'false' }
        } else {
            $overrides['SkipSignAssembly'] = if ($signBool) { 'false' } else { 'true' }
        }
    } elseif ($hasSkip) {
        $overrides['SkipSignAssembly'] = if ($skipBool) { 'true' } else { 'false' }
        if ($skipBool) {
            $overrides['SignAssembly'] = 'false'
        }
    }

    $keyFullPath = $null
    $keyRelativePath = $null
    $keyFileName = $null
    if ($hasKey) {
        $trimmedKey = $SigningKeyPath.Trim()
        $keyFullPath = if ([IO.Path]::IsPathRooted($trimmedKey)) {
            [IO.Path]::GetFullPath($trimmedKey)
        } else {
            [IO.Path]::GetFullPath((Join-Path $WorkspaceRoot $trimmedKey))
        }
        if ($FrameworkViewsEnabled -and -not (Test-PathInsideRoot -Root $WorkspaceRoot -Candidate $keyFullPath)) {
            throw 'Framework views require signing-key-path inside the checked-out workspace.'
        }
        if (-not (Test-Path -LiteralPath $keyFullPath -PathType Leaf) -or (Get-Item -LiteralPath $keyFullPath).Length -eq 0) {
            throw "Strong-name signing key was not found or is empty: $keyFullPath"
        }
        if (Test-PathInsideRoot -Root $WorkspaceRoot -Candidate $keyFullPath) {
            $keyRelativePath = [IO.Path]::GetRelativePath([IO.Path]::GetFullPath($WorkspaceRoot), $keyFullPath).Replace('\', '/')
        }
        $keyFileName = Split-Path -Leaf $keyFullPath
    }

    return @{
        Overrides = $overrides
        KeyFullPath = $keyFullPath
        KeyRelativePath = $keyRelativePath
        KeyFileName = $keyFileName
        HasExplicitSigning = ($overrides.Count -gt 0 -or $hasKey)
    }
}

function ConvertTo-DocfxGlobRegex {
    param(
        [Parameter(Mandatory)]
        [string]$Pattern
    )

    $normalized = $Pattern.Replace('\', '/')
    if ($normalized.StartsWith('./', [StringComparison]::Ordinal)) {
        $normalized = $normalized.Substring(2)
    }
    $token = $normalized.Replace('**/', '__GLOB_DIR__').Replace('**', '__GLOB_ANY__').Replace('*', '__GLOB_SEG__').Replace('?', '__GLOB_ONE__')
    $escaped = [regex]::Escape($token)
    $regexText = '^' + $escaped.Replace('__GLOB_DIR__', '(?:.+/)?').Replace('__GLOB_ANY__', '.*').Replace('__GLOB_SEG__', '[^/]*').Replace('__GLOB_ONE__', '[^/]') + '$'
    return [regex]::new($regexText, [Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Get-DocfxMetadataProjects {
    param(
        [Parameter(Mandatory)]
        [string]$DocfxConfigPath,

        [System.Collections.IDictionary]$SigningOverrides = @{},

        [switch]$RequireProjects
    )

    $docfxDir = Split-Path -Parent ([IO.Path]::GetFullPath($DocfxConfigPath))
    $config = Get-Content -LiteralPath $DocfxConfigPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not ($config -is [System.Collections.IDictionary]) -or -not $config.ContainsKey('metadata')) {
        throw "DocFX configuration '$DocfxConfigPath' does not define a metadata section."
    }

    $metadataGroups = @($config['metadata'])
    if ($metadataGroups.Count -eq 0) {
        throw "DocFX configuration '$DocfxConfigPath' has an empty metadata section."
    }

    $projectExtensions = @('.csproj', '.fsproj', '.vbproj')
    $resolved = [Collections.Generic.List[hashtable]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)

    foreach ($group in $metadataGroups) {
        $effectiveProps = [ordered]@{}
        if ($group.ContainsKey('properties') -and ($group['properties'] -is [System.Collections.IDictionary])) {
            foreach ($entry in $group['properties'].GetEnumerator()) {
                $effectiveProps[[string]$entry.Key] = [string]$entry.Value
            }
        }
        if (-not $effectiveProps.Contains('Configuration')) {
            $effectiveProps['Configuration'] = 'Release'
        }
        foreach ($entry in $SigningOverrides.GetEnumerator()) {
            $effectiveProps[[string]$entry.Key] = [string]$entry.Value
        }

        $signProp = $false
        $skipProp = $false
        $hasSignProp = $effectiveProps.Contains('SignAssembly') -and [bool]::TryParse([string]$effectiveProps['SignAssembly'], [ref]$signProp)
        $hasSkipProp = $effectiveProps.Contains('SkipSignAssembly') -and [bool]::TryParse([string]$effectiveProps['SkipSignAssembly'], [ref]$skipProp)
        if ($hasSignProp -and $signProp -and $hasSkipProp -and $skipProp) {
            throw "Contradictory signing configuration in DocFX metadata properties: SignAssembly cannot be 'true' when SkipSignAssembly is 'true'."
        }

        $groupMatched = 0
        $srcMappings = @($group['src'])
        foreach ($mapping in $srcMappings) {
            if (-not ($mapping -is [System.Collections.IDictionary])) { continue }
            $baseDir = if ($mapping.ContainsKey('src') -and -not [string]::IsNullOrWhiteSpace([string]$mapping['src'])) {
                [IO.Path]::GetFullPath([string]$mapping['src'], $docfxDir)
            } else {
                $docfxDir
            }
            if (-not (Test-Path -LiteralPath $baseDir -PathType Container)) { continue }

            $includeRegexes = @($mapping['files'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ConvertTo-DocfxGlobRegex -Pattern ([string]$_) })
            $excludeRegexes = @($mapping['exclude'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ConvertTo-DocfxGlobRegex -Pattern ([string]$_) })
            if ($includeRegexes.Count -eq 0) { continue }

            $candidates = Get-ChildItem -LiteralPath $baseDir -Recurse -File | Where-Object {
                $projectExtensions -contains $_.Extension.ToLowerInvariant()
            }
            foreach ($candidate in $candidates) {
                $relPath = [IO.Path]::GetRelativePath($baseDir, $candidate.FullName).Replace('\', '/')
                $included = $false
                foreach ($rx in $includeRegexes) {
                    if ($rx.IsMatch($relPath)) { $included = $true; break }
                }
                if (-not $included) { continue }
                $excluded = $false
                foreach ($rx in $excludeRegexes) {
                    if ($rx.IsMatch($relPath)) { $excluded = $true; break }
                }
                if ($excluded) { continue }

                $groupMatched++
                $fullProject = [IO.Path]::GetFullPath($candidate.FullName)
                if ($seen.Add($fullProject)) {
                    $resolved.Add(@{
                        Path = $fullProject
                        Properties = $effectiveProps
                    })
                }
            }
        }

        if ($RequireProjects -and $groupMatched -eq 0) {
            throw "No MSBuild projects matched DocFX metadata destination '$($group['dest'])'."
        }
    }

    return @($resolved)
}

function Read-MSBuildPropertyJson {
    param(
        [string[]]$Output,
        [Parameter(Mandatory)]
        [string]$ProjectPath
    )

    $outputText = ($Output -join "`n").Replace("`r`n", "`n")
    $jsonMatch = [regex]::Match($outputText, '(?ms)^\{\n.*?^\}$')
    if (-not $jsonMatch.Success) {
        throw "MSBuild did not return evaluation JSON for '$ProjectPath'."
    }
    return ($jsonMatch.Value | ConvertFrom-Json -AsHashtable)
}

function Get-EvaluatedDocfxProjects {
    param(
        [Parameter(Mandatory)]
        [string]$DocfxConfigPath,

        [Parameter(Mandatory)]
        [hashtable]$SigningConfig,

        [Parameter(Mandatory)]
        [string]$WorkspaceRoot,

        [bool]$FrameworkViewsEnabled = $false,

        [switch]$ValidateSigningKeys
    )

    $projects = @(Get-DocfxMetadataProjects -DocfxConfigPath $DocfxConfigPath -SigningOverrides $SigningConfig.Overrides -RequireProjects:$FrameworkViewsEnabled)
    $workspaceFull = [IO.Path]::GetFullPath($WorkspaceRoot)
    $evaluationsByPath = @{}

    if ($FrameworkViewsEnabled) {
        $specList = [Collections.Generic.List[hashtable]]::new()
        foreach ($project in $projects) {
            if (-not (Test-PathInsideRoot -Root $workspaceFull -Candidate $project.Path)) {
                throw "Framework views require documented project '$($project.Path)' inside the checked-out workspace."
            }
            $relProject = [IO.Path]::GetRelativePath($workspaceFull, $project.Path).Replace('\', '/')
            $props = [ordered]@{}
            foreach ($entry in $project.Properties.GetEnumerator()) {
                $props[$entry.Key] = $entry.Value
            }
            if ($SigningConfig.KeyRelativePath) {
                $props['AssemblyOriginatorKeyFile'] = "/docfx-source/$($SigningConfig.KeyRelativePath)"
            }
            $specList.Add(@{ rel = $relProject; path = $project.Path; properties = $props })
        }

        $specJson = ConvertTo-Json -InputObject @($specList) -Depth 10 -Compress
        $evalCommand = @'
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$items = @(ConvertFrom-Json -InputObject $env:DOCFX_EVAL_SPEC -AsHashtable)
$results = foreach ($item in $items) {
    $projPath = "/docfx-source/$($item['rel'])"
    $msArgs = @('msbuild', $projPath, '-nologo', '-getProperty:TargetFrameworks,TargetFramework,SignAssembly,SkipSignAssembly,AssemblyOriginatorKeyFile')
    foreach ($kv in $item['properties'].GetEnumerator()) {
        $msArgs += "-p:$($kv.Key)=$($kv.Value)"
    }
    $out = @(& dotnet @msArgs 2>&1 | ForEach-Object { [string]$_ })
    if ($LASTEXITCODE -ne 0) {
        throw "MSBuild evaluation failed for '$projPath': $($out -join "`n")"
    }
    $text = ($out -join "`n").Replace("`r`n", "`n")
    $m = [regex]::Match($text, '(?ms)^\{\n.*?^\}$')
    if (-not $m.Success) {
        throw "MSBuild did not return evaluation JSON for '$projPath'."
    }
    @{ rel = $item['rel']; Properties = ($m.Value | ConvertFrom-Json -AsHashtable)['Properties'] }
}
ConvertTo-Json -InputObject @{ Results = @($results) } -Depth 10
'@
        $containerOutput = @(& docker run --rm --mount "type=bind,source=$workspaceFull,target=/docfx-source,readonly" `
            --env "DOCFX_EVAL_SPEC=$specJson" --entrypoint pwsh `
            -- 'codebeltnet/docfx:2' -NoProfile -NonInteractive -Command $evalCommand 2>&1 | ForEach-Object { [string]$_ })
        if ($LASTEXITCODE -ne 0) {
            throw "MSBuild evaluation failed in builder image 'codebeltnet/docfx:2': $($containerOutput -join "`n")"
        }
        $parsedContainer = Read-MSBuildPropertyJson -Output $containerOutput -ProjectPath $DocfxConfigPath
        foreach ($entry in @($parsedContainer['Results'])) {
            $relKey = [string]$entry['rel']
            $matched = $specList | Where-Object { $_.rel -ceq $relKey } | Select-Object -First 1
            if ($matched) {
                $evaluationsByPath[$matched.path] = $entry['Properties']
            }
        }
    } else {
        foreach ($project in $projects) {
            $msbuildArgs = [Collections.Generic.List[string]]::new()
            $msbuildArgs.Add('msbuild')
            $msbuildArgs.Add($project.Path)
            $msbuildArgs.Add('-nologo')
            $msbuildArgs.Add('-getProperty:TargetFrameworks,TargetFramework,SignAssembly,SkipSignAssembly,AssemblyOriginatorKeyFile')
            foreach ($entry in $project.Properties.GetEnumerator()) {
                $msbuildArgs.Add("-p:$($entry.Key)=$($entry.Value)")
            }
            if ($SigningConfig.KeyFullPath) {
                $msbuildArgs.Add("-p:AssemblyOriginatorKeyFile=$($SigningConfig.KeyFullPath)")
            }

            $evaluationOutput = @(& dotnet @msbuildArgs 2>&1 | ForEach-Object { [string]$_ })
            if ($LASTEXITCODE -ne 0) {
                throw "MSBuild evaluation failed for '$($project.Path)'."
            }
            $evaluationsByPath[$project.Path] = (Read-MSBuildPropertyJson -Output $evaluationOutput -ProjectPath $project.Path)['Properties']
        }
    }

    $tfms = [Collections.Generic.List[string]]::new()
    $keyPaths = [Collections.Generic.List[string]]::new()
    $evaluatedProjects = [Collections.Generic.List[hashtable]]::new()

    foreach ($project in $projects) {
        $evaluated = $evaluationsByPath[$project.Path]

        $rawTargets = if (-not [string]::IsNullOrWhiteSpace([string]$evaluated['TargetFramework'])) {
            [string]$evaluated['TargetFramework']
        } else {
            [string]$evaluated['TargetFrameworks']
        }
        $projectTfms = @($rawTargets.Split(';') | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
        foreach ($tfm in $projectTfms) {
            if (-not $tfms.Contains($tfm)) {
                $tfms.Add($tfm)
            }
        }

        $evalSign = $false
        $evalSkip = $false
        $hasEvalSign = [bool]::TryParse([string]$evaluated['SignAssembly'], [ref]$evalSign)
        $hasEvalSkip = [bool]::TryParse([string]$evaluated['SkipSignAssembly'], [ref]$evalSkip)
        if ($hasEvalSign -and $evalSign -and $hasEvalSkip -and $evalSkip) {
            throw "Contradictory signing configuration evaluated for '$($project.Path)': SignAssembly is 'true' while SkipSignAssembly is 'true'."
        }

        $resolvedKey = $null
        $rawKey = [string]$evaluated['AssemblyOriginatorKeyFile']
        $keyInsideWorkspace = $true
        if (-not [string]::IsNullOrWhiteSpace($rawKey)) {
            if ($FrameworkViewsEnabled) {
                $normalizedKey = $rawKey.Replace('\', '/')
                if ($normalizedKey.StartsWith('/docfx-source/', [StringComparison]::Ordinal)) {
                    $resolvedKey = [IO.Path]::GetFullPath((Join-Path $workspaceFull $normalizedKey.Substring('/docfx-source/'.Length)))
                    $keyInsideWorkspace = Test-PathInsideRoot -Root $workspaceFull -Candidate $resolvedKey
                } elseif ($normalizedKey.StartsWith('/', [StringComparison]::Ordinal)) {
                    $resolvedKey = $rawKey
                    $keyInsideWorkspace = $false
                } else {
                    $resolvedKey = [IO.Path]::GetFullPath($normalizedKey, (Split-Path -Parent $project.Path))
                    $keyInsideWorkspace = Test-PathInsideRoot -Root $workspaceFull -Candidate $resolvedKey
                }
            } else {
                $resolvedKey = [IO.Path]::GetFullPath($rawKey, (Split-Path -Parent $project.Path))
            }
            if (-not $keyPaths.Contains($resolvedKey)) {
                $keyPaths.Add($resolvedKey)
            }
        }
        if ($ValidateSigningKeys -and $hasEvalSign -and $evalSign) {
            if ([string]::IsNullOrWhiteSpace($rawKey)) {
                throw "Assembly signing is enabled for '$($project.Path)', but AssemblyOriginatorKeyFile is not configured."
            }
            if ($FrameworkViewsEnabled -and -not $keyInsideWorkspace) {
                throw "Framework views require the signing key '$resolvedKey' to reside inside the checked-out workspace."
            }
            if (-not (Test-Path -LiteralPath $resolvedKey -PathType Leaf) -or (Get-Item -LiteralPath $resolvedKey).Length -eq 0) {
                throw "Strong-name signing key required by '$($project.Path)' was not found or is empty: $resolvedKey"
            }
        }

        $evaluatedProjects.Add(@{
            Path = $project.Path
            TargetFrameworks = $projectTfms
            SignAssembly = ($hasEvalSign -and $evalSign)
            SigningKeyPath = $resolvedKey
        })
    }

    return @{
        Projects = @($evaluatedProjects)
        TargetFrameworks = @($tfms)
        SigningKeyPaths = @($keyPaths)
    }
}
