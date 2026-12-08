# Zip-Project.ps1
# Zips the IT Admin Toolkit project, excluding build artifacts, venv, cache, etc.
# Usage: Right-click > Run with PowerShell, or: .\Zip-Project.ps1

$ProjectRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$ZipName = "IT-Admin-Toolkit-Source.zip"
$ZipPath = Join-Path $ProjectRoot $ZipName

# Remove old zip if it exists
if (Test-Path $ZipPath) {
    Remove-Item $ZipPath -Force
    Write-Host "Removed old $ZipName" -ForegroundColor Yellow
}

# Folders to EXCLUDE
$ExcludeDirs = @(
    '.venv', 'venv', 'env', '__pycache__', '.git', '.github',
    'build', 'dist', '.vs', '.vscode', '.idea', 'node_modules',
    '*.egg-info', '.mypy_cache', '.pytest_cache', '.tox'
)

# File patterns to EXCLUDE
$ExcludeFiles = @(
    '*.pyc', '*.pyo', '*.pyd', '*.spec', '*.exe', '*.dll',
    '*.log', '*.tmp', '*.bak', '.DS_Store', 'Thumbs.db',
    'desktop.ini', $ZipName
)

Write-Host ""
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "  IT Admin Toolkit - Project Zipper" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Project: $ProjectRoot" -ForegroundColor White
Write-Host ""

# Collect all files
$AllFiles = Get-ChildItem -Path $ProjectRoot -Recurse -File

# Filter out excluded dirs and file patterns
$FilteredFiles = $AllFiles | Where-Object {
    $include = $true
    $relativePath = $_.FullName.Substring($ProjectRoot.Length + 1)
    
    foreach ($dir in $ExcludeDirs) {
        if ($dir.Contains('*')) {
            $pattern = $dir.Replace('.', '\.').Replace('*', '.*')
            if ($relativePath -match "(^|\\)$pattern(\\|$)") {
                $include = $false; break
            }
        } else {
            if ($relativePath -like "$dir\*" -or $relativePath -like "*\$dir\*") {
                $include = $false; break
            }
        }
    }
    
    if ($include) {
        foreach ($pattern in $ExcludeFiles) {
            if ($_.Name -like $pattern) {
                $include = $false; break
            }
        }
    }
    $include
}

$fileCount = ($FilteredFiles | Measure-Object).Count
$totalSizeMB = [math]::Round(($FilteredFiles | Measure-Object -Property Length -Sum).Sum / 1MB, 2)
Write-Host "Found $fileCount files to zip ($totalSizeMB MB)" -ForegroundColor Green

# Show files being included
$FilteredFiles | ForEach-Object {
    $rel = $_.FullName.Substring($ProjectRoot.Length + 1)
    Write-Host "  $rel" -ForegroundColor DarkGray
}

# Create the zip
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($ZipPath, 'Create')

$FilteredFiles | ForEach-Object {
    $relativePath = $_.FullName.Substring($ProjectRoot.Length + 1)
    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
        $zip, $_.FullName, $relativePath,
        [System.IO.Compression.CompressionLevel]::Optimal
    ) | Out-Null
}
$zip.Dispose()

$zipSize = [math]::Round((Get-Item $ZipPath).Length / 1MB, 2)
Write-Host ""
Write-Host "Done! Created: $ZipPath" -ForegroundColor Green
Write-Host "Size: $zipSize MB ($fileCount files)" -ForegroundColor White
Write-Host ""
Write-Host "Upload this file to the Hatz chat!" -ForegroundColor Cyan

explorer.exe /select, $ZipPath

Write-Host "Press any key to exit..."
$null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")