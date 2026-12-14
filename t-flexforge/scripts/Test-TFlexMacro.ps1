#requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $MacroPath,

    [Parameter(Mandatory)]
    [string] $ProgramDirectory,

    [string] $CompilerPath = (Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'),

    [string] $WorkspaceDirectory = (Join-Path (Get-Location).Path 'T-flexForge_WorkSpace')
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) {
    throw 'The preflight needs Windows and the target T-FLEX CAD installation.'
}

$macro = Get-Item -LiteralPath $MacroPath
if ($macro.PSIsContainer -or $macro.Extension -ine '.cs') {
    throw 'Pass a single C# macro file to -MacroPath.'
}

$program = Get-Item -LiteralPath $ProgramDirectory
if (-not $program.PSIsContainer) {
    throw 'Pass the T-FLEX CAD Program directory to -ProgramDirectory.'
}

$references = foreach ($name in 'TFlexAPI.dll', 'TFlexAPI3D.dll') {
    $reference = Join-Path $program.FullName $name
    if (-not (Test-Path -LiteralPath $reference -PathType Leaf)) {
        throw "Missing target assembly: $reference"
    }
    "/reference:$reference"
}

$compiler = Get-Item -LiteralPath $CompilerPath
if ($compiler.PSIsContainer -or $compiler.Name -ine 'csc.exe') {
    throw 'Pass the target-compatible C# compiler executable to -CompilerPath.'
}

Add-Type -Path (Join-Path $PSHOME 'Microsoft.CodeAnalysis.dll')
Add-Type -Path (Join-Path $PSHOME 'Microsoft.CodeAnalysis.CSharp.dll')

$source = [IO.File]::ReadAllText($macro.FullName, [Text.UTF8Encoding]::new($false, $true))
$tree = [Microsoft.CodeAnalysis.CSharp.CSharpSyntaxTree]::ParseText($source)
$syntax = $tree.GetRoot()
$syntaxErrors = @($tree.GetDiagnostics() | Where-Object Severity -EQ Error)
if ($syntaxErrors.Count -gt 0) {
    throw ($syntaxErrors -join [Environment]::NewLine)
}

$commentKinds = @(
    [int][Microsoft.CodeAnalysis.CSharp.SyntaxKind]::SingleLineCommentTrivia
    [int][Microsoft.CodeAnalysis.CSharp.SyntaxKind]::MultiLineCommentTrivia
    [int][Microsoft.CodeAnalysis.CSharp.SyntaxKind]::SingleLineDocumentationCommentTrivia
    [int][Microsoft.CodeAnalysis.CSharp.SyntaxKind]::MultiLineDocumentationCommentTrivia
)

$violations = [Collections.Generic.List[string]]::new()
$review = [Collections.Generic.List[string]]::new()
$semanticModel = $null
foreach ($item in $syntax.DescendantTrivia()) {
    if ($item.RawKind -in $commentKinds) {
        $line = $tree.GetLineSpan($item.Span).StartLinePosition.Line + 1
        $violations.Add("Line $line uses a C# comment.")
    }
}

foreach ($node in $syntax.DescendantNodes()) {
    if ($node -is [Microsoft.CodeAnalysis.CSharp.Syntax.InvocationExpressionSyntax]) {
        $expression = $node.Expression
        $method = switch ($expression) {
            { $_ -is [Microsoft.CodeAnalysis.CSharp.Syntax.SimpleNameSyntax] } { $_.Identifier.ValueText }
            { $_ -is [Microsoft.CodeAnalysis.CSharp.Syntax.MemberAccessExpressionSyntax] -or
              $_ -is [Microsoft.CodeAnalysis.CSharp.Syntax.MemberBindingExpressionSyntax] } { $_.Name.Identifier.ValueText }
        }

        if ($method -in 'CreateFixed', 'AddToLibrary') {
            $line = $tree.GetLineSpan($node.Span).StartLinePosition.Line + 1
            if ($method -eq 'AddToLibrary') {
                $violations.Add("Line $line calls AddToLibrary.")
                continue
            }

            $pointArgument = @($node.ArgumentList.Arguments | Where-Object {
                $_.Expression.ToString() -match '(?:^|[.:])\s*(?:Start|End)\s*$'
            })
            if ($pointArgument.Count -gt 0) {
                $violations.Add("Line $line applies CreateFixed to a segment endpoint.")
                continue
            }

            if ($null -eq $semanticModel) {
                $baseLibrary = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\mscorlib.dll'
                $analysisReferences = [Microsoft.CodeAnalysis.MetadataReference[]]@(
                    [Microsoft.CodeAnalysis.MetadataReference]::CreateFromFile($baseLibrary)
                    foreach ($name in 'TFlexAPI.dll', 'TFlexAPI3D.dll') {
                        [Microsoft.CodeAnalysis.MetadataReference]::CreateFromFile((Join-Path $program.FullName $name))
                    }
                )
                $analysis = [Microsoft.CodeAnalysis.CSharp.CSharpCompilation]::Create(
                    'TFlexMacroPreflight', [Microsoft.CodeAnalysis.SyntaxTree[]]@($tree), $analysisReferences)
                $semanticModel = $analysis.GetSemanticModel($tree)
            }

            $fixesNode = $false
            foreach ($argument in $node.ArgumentList.Arguments) {
                $type = $semanticModel.GetTypeInfo($argument.Expression).Type
                while ($null -ne $type) {
                    if ($type.Name -eq 'Node' -and $type.ContainingNamespace.ToString() -eq 'TFlex.Model.Model2D') {
                        $fixesNode = $true
                        break
                    }
                    $type = $type.BaseType
                }
            }
            if ($fixesNode) {
                $violations.Add("Line $line applies CreateFixed to a T-FLEX 2D node.")
            } else {
                $review.Add("Line $line uses CreateFixed. Check that the target is neither a point nor a segment endpoint.")
            }
        }
        continue
    }

    if ($node -is [Microsoft.CodeAnalysis.CSharp.Syntax.ObjectCreationExpressionSyntax]) {
        $typeName = $node.Type.ToString()
        if ($typeName -match '(?:^|[.:])\w*(?:Node3D|Workplane|Node|Profile)$') {
            $line = $tree.GetLineSpan($node.Span).StartLinePosition.Line + 1
            $review.Add("Line $line creates $typeName. Verify its role and actual consumer before delivery.")
        }
    }
}

foreach ($item in $review) {
    Write-Warning $item
}
if ($violations.Count -gt 0) {
    throw ($violations -join [Environment]::NewLine)
}

[void][IO.Directory]::CreateDirectory($WorkspaceDirectory)
$output = Join-Path (Resolve-Path -LiteralPath $WorkspaceDirectory).Path ("preflight-" + [Guid]::NewGuid().ToString('N') + '.dll')
try {
    & $compiler.FullName /nologo /noconfig /utf8output /platform:x64 /target:library /warnaserror @references "/out:$output" $macro.FullName
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $output -PathType Leaf)) {
        throw "C# compilation failed (exit code $LASTEXITCODE)."
    }
} finally {
    if (Test-Path -LiteralPath $output -PathType Leaf) {
        Remove-Item -LiteralPath $output
    }
}

$version = (Get-Item -LiteralPath (Join-Path $program.FullName 'TFlexAPI3D.dll')).VersionInfo.FileVersion
Write-Output "C# preflight passed against T-FLEX CAD $version. The macro was compiled only."
