[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string[]] $Query,

    [string] $ProgramDirectory,

    [ValidateRange(1, 200)]
    [int] $Limit = 20
)

$ErrorActionPreference = 'Stop'
$terms = @($Query | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($terms.Count -eq 0) {
    throw 'Provide at least one API name or fragment.'
}

if (-not $ProgramDirectory) {
    $roots = @($env:ProgramFiles, $env:ProgramW6432, [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')) |
        Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } |
        Select-Object -Unique
    $candidates = @(
        foreach ($root in $roots) {
            Get-ChildItem -LiteralPath $root -Directory -Filter 'T-FLEX CAD*' |
                Where-Object { $_.Name -match '(?<!\d)18(?!\d)' } |
                ForEach-Object {
                    $program = Join-Path $_.FullName 'Program'
                    if (Test-Path -LiteralPath (Join-Path $program 'TFlexAPI3D.xml') -PathType Leaf) {
                        $program
                    }
                }
        }
    ) | Sort-Object -Unique
    if (@($candidates).Count -ne 1) {
        throw 'Pass -ProgramDirectory pointing to the Program folder of the intended T-FLEX CAD 18 installation.'
    }

    $ProgramDirectory = @($candidates)[0]
}

if (-not (Test-Path -LiteralPath $ProgramDirectory -PathType Container)) {
    throw "Program folder does not exist: $ProgramDirectory"
}

$xmlNames = 'TFlexAPI.xml', 'TFlexAPI3D.xml', 'TFlexAPIData.xml', 'TFlexCommandAPI.xml'
$settings = [System.Xml.XmlReaderSettings]::new()
$settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
$settings.XmlResolver = $null
$rows = 0
$filesRead = 0

foreach ($name in $xmlNames) {
    $file = Join-Path $ProgramDirectory $name
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        continue
    }

    $reader = [System.Xml.XmlReader]::Create((Convert-Path -LiteralPath $file), $settings)
    try {
        $doc = [System.Xml.XmlDocument]::new()
        $doc.Load($reader)
    } finally {
        $reader.Dispose()
    }

    $filesRead++
    foreach ($member in $doc.SelectNodes('/doc/members/member')) {
        $signature = $member.GetAttribute('name')
        foreach ($term in $terms) {
            if ($signature.IndexOf($term, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
                continue
            }

            $summary = $member.SelectSingleNode('summary')
            $summaryText = ''
            if ($null -ne $summary) {
                $summaryText = ($summary.InnerText -replace '\s+', ' ').Trim()
            }

            [pscustomobject]@{
                Source = $name
                Signature = $signature
                Summary = $summaryText
            }
            $rows++
            break
        }

        if ($rows -ge $Limit) {
            return
        }
    }
}

if ($filesRead -eq 0) {
    throw "No T-FLEX API XML documentation was found in $ProgramDirectory."
}

if ($rows -eq 0) {
    Write-Verbose 'No matches in the installed XML documentation. The assembly may document fewer members than it exposes.'
}
