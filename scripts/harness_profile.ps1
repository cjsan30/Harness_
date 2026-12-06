# Loaded by harness_common.ps1. Project profile access, configured paths/commands and markdown metadata.
function Get-ProjectObjectProperty {
    param(
        [AllowNull()]
        $Object,
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }

    return $property.Value
}

function Get-ProjectProfilePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir
    )

    $profilePath = Join-HarnessPath (Get-HarnessEngineRoot $RootDir) 'project/configs/project_profile.json'
    if (Test-Path -LiteralPath $profilePath) { return $profilePath }
    return $null
}

function Get-ProjectProfile {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir
    )

    $profilePath = Get-ProjectProfilePath -RootDir $RootDir
    if ([string]::IsNullOrWhiteSpace($profilePath)) {
        return $null
    }

    if ($script:HarnessProjectProfileCache.ContainsKey($profilePath)) {
        return $script:HarnessProjectProfileCache[$profilePath]
    }

    $profile = Get-Content -Raw -Encoding UTF8 -LiteralPath $profilePath | ConvertFrom-Json
    $profile = Set-HarnessProfileLayout $RootDir $profile
    $script:HarnessProjectProfileCache[$profilePath] = $profile
    return $profile
}

function Clear-ProjectProfileCache {
    param(
        [string]$RootDir = ""
    )

    if ([string]::IsNullOrWhiteSpace($RootDir)) {
        $script:HarnessProjectProfileCache.Clear()
        return
    }

    $profilePath = Get-ProjectProfilePath -RootDir $RootDir
    if (-not [string]::IsNullOrWhiteSpace($profilePath) -and $script:HarnessProjectProfileCache.ContainsKey($profilePath)) {
        $script:HarnessProjectProfileCache.Remove($profilePath)
    }
}

function Get-HarnessConfiguredPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$FallbackRelativePath
    )

    $profile = Get-ProjectProfile -RootDir $RootDir
    $harnessConfig = Get-ProjectObjectProperty -Object $profile -Name "harness"
    $relativePath = Get-ProjectObjectProperty -Object $harnessConfig -Name $Name
    if ([string]::IsNullOrWhiteSpace($relativePath)) {
        $relativePath = $FallbackRelativePath
    }

    return Resolve-HarnessEnginePath -RootDir $RootDir -ProjectPath $relativePath -Label ("harness." + $Name)
}

function Get-HarnessConfiguredInteger {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [int]$Fallback
    )

    $profile = Get-ProjectProfile -RootDir $RootDir
    $harnessConfig = Get-ProjectObjectProperty -Object $profile -Name "harness"
    $rawValue = Get-ProjectObjectProperty -Object $harnessConfig -Name $Name
    if ($null -eq $rawValue) {
        return $Fallback
    }

    $parsedValue = 0
    if ([int]::TryParse([string]$rawValue, [ref]$parsedValue)) {
        return $parsedValue
    }

    return $Fallback
}

function Get-ProjectCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [string]$Fallback = ""
    )

    $profile = Get-ProjectProfile -RootDir $RootDir
    $commands = Get-ProjectObjectProperty -Object $profile -Name "commands"
    $value = Get-ProjectObjectProperty -Object $commands -Name $Name
    if ([string]::IsNullOrWhiteSpace($value)) {
        if ($Name -eq 'full_cycle') { return Convert-HarnessLayoutText $RootDir $Fallback }
        return $Fallback
    }

    return [string]$value
}

function Get-DispatchConfigValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [string]$Fallback = ""
    )

    $profile = Get-ProjectProfile -RootDir $RootDir
    $dispatch = Get-ProjectObjectProperty -Object $profile -Name "dispatch"
    $value = Get-ProjectObjectProperty -Object $dispatch -Name $Name
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $Fallback
    }

    return [string]$value
}

function Get-OwnerValidationCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,
        [Parameter(Mandatory = $true)]
        [string]$Owner,
        [string]$Fallback = ""
    )

    $profile = Get-ProjectProfile -RootDir $RootDir
    $owners = Get-ProjectObjectProperty -Object $profile -Name "owners"
    $ownerConfig = Get-ProjectObjectProperty -Object $owners -Name $Owner
    $value = Get-ProjectObjectProperty -Object $ownerConfig -Name "validation"
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $Fallback
    }

    return [string]$value
}

function Get-ProfileStringArray {
    param(
        [AllowNull()]
        $Value
    )

    if ($null -eq $Value) {
        return @()
    }

    if ($Value -is [System.Array]) {
        return @($Value | ForEach-Object { [string]$_ })
    }

    return @([string]$Value)
}

function Get-FailurePatternList {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootDir,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [string[]]$Fallback = @()
    )

    $profile = Get-ProjectProfile -RootDir $RootDir
    $patterns = Get-ProjectObjectProperty -Object $profile -Name "failure_patterns"
    $value = Get-ProjectObjectProperty -Object $patterns -Name $Name
    $list = Get-ProfileStringArray -Value $value
    if ($list.Count -eq 0) {
        return $Fallback
    }

    return $list
}

function Get-MarkdownValue {
    param(
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]]$Content,
        [Parameter(Mandatory = $true)]
        [string]$Key
    )

    if ($null -eq $Content) {
        return ""
    }

    $line = $Content | Where-Object { $_ -match "^- $([Regex]::Escape($Key)): " } | Select-Object -First 1
    if ($null -eq $line) {
        return ""
    }

    return ($line -replace "^- $([Regex]::Escape($Key)): *", "").Trim()
}

function Get-FailureSignature {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FailureType,
        [Parameter(Mandatory = $true)]
        [string]$FailureModule,
        [Parameter(Mandatory = $true)]
        [string]$Task
    )

    return (($FailureType + "|" + $FailureModule + "|" + $Task).ToLowerInvariant()).Trim()
}
