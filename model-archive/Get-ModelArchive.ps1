#Requires -Version 5.1
<#
.SYNOPSIS
    Henter én fastlåst revision af en Hugging Face-model, verificerer den to gange
    uafhængigt og skriver oprindelses- og integritetsfiler.

.DESCRIPTION
    Standard er Qwen/Qwen3.8-27B ved revision 37561816 (manifests\Qwen3.8-27B@37561816.json).

    Trin:
      1. Finder Python 3.10+ og opretter et eget virtuelt miljø med fastlåste versioner
         af huggingface_hub og hf-xet under <Root>\04-Runtimes\hf-cli.
      2. Tjekker ledig diskplads mod det, der mangler at blive hentet.
      3. Downloader med 'hf download' ved den fastlåste revision. Færdige filer hentes
         ikke igen ved nyt forsøg (op til -MaxAttempts forsøg).
      4. Verifikation A: 'hf cache verify' mod Hugging Faces checksums (kræver net).
      5. Verifikation B: SHA-256 af hver fil mod manifestet i dette repo (kræver ikke net).
      6. Skriver SHA256SUMS, PROVENANCE.txt, verification-history.txt og logfiler under
         <Root>\05-Provenance-And-Integrity\<model>.

    Scriptet sletter intet uden -Repair, og -Repair sletter kun filer i modelmappen,
    hvis størrelse eller SHA-256 ikke matcher manifestet.

.PARAMETER Root
    Arkivets rodmappe. Standard: D:\AI-Models

.PARAMETER Manifest
    Sti til et manifest (JSON). Standard: manifests\Qwen3.8-27B@37561816.json ved siden af scriptet.

.PARAMETER DryRun
    Viser hvad der ville blive hentet. Opretter værktøjsmiljøet, men henter ingen modelfiler.

.PARAMETER VerifyOnly
    Springer download over og kører kun verifikation A og B.

.PARAMETER Offline
    Springer alt over, der kræver net (værktøjsopsætning, download, verifikation A).
    Kun verifikation B køres. Kræver ikke Python.

.PARAMETER Repair
    Sletter filer, der fejler verifikation B på størrelse eller hash, henter dem igen
    og verificerer én gang til.

.PARAMETER MaxAttempts
    Antal downloadforsøg. Standard: 5.

.PARAMETER MaxWorkers
    Antal filer, der hentes samtidig. Standard: 1. En afbrudt fil skal hentes forfra,
    så 1 betyder højst én fil (op til ca. 4 GB) tabt pr. afbrydelse.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Get-ModelArchive.ps1 -Root D:\AI-Models -DryRun

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Get-ModelArchive.ps1 -Root D:\AI-Models

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Get-ModelArchive.ps1 -Root D:\AI-Models -VerifyOnly -Offline

.NOTES
    Exit-koder: 0 = alt verificeret, 1 = forudsætning mangler, 2 = download fejlede,
    3 = verifikation fejlede.
#>
[CmdletBinding()]
param(
    [string]$Root = 'D:\AI-Models',
    [string]$Manifest = '',
    [switch]$DryRun,
    [switch]$VerifyOnly,
    [switch]$Offline,
    [switch]$Repair,
    [ValidateRange(1, 20)][int]$MaxAttempts = 5,
    [ValidateRange(1, 16)][int]$MaxWorkers = 1
)

$ErrorActionPreference = 'Stop'

# Værktøjsversioner. Det er disse versioner, scriptet er testet med.
$HubVersion  = '2.5.0'
$XetVersion  = '1.8.0'
$MinPython   = [version]'3.10'
$MarginBytes = [int64]2GB
$Utf8NoBom   = New-Object System.Text.UTF8Encoding $false

# ---------------------------------------------------------------- hjælpefunktioner

function Write-Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "   OK: $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "   $Text" }
function Write-Warn2([string]$Text) { Write-Host "   ADVARSEL: $Text" -ForegroundColor Yellow }
function Stop-Run([int]$Code, [string]$Text) {
    Write-Host "   FEJL: $Text" -ForegroundColor Red
    exit $Code
}

function Format-Bytes([double]$Bytes) {
    '{0:N2} GB ({1:N2} GiB)' -f ($Bytes / 1e9), ($Bytes / 1GB)
}

function Join-Parts([string[]]$Parts) { [System.IO.Path]::Combine($Parts) }

function Write-Text([string]$Path, [string]$Text) { [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom) }
function Add-Text([string]$Path, [string]$Text)   { [System.IO.File]::AppendAllText($Path, $Text, $Utf8NoBom) }

# Kører et eksternt program og samler stdout+stderr som tekst.
# ErrorActionPreference sættes midlertidigt til Continue, fordi Windows PowerShell 5.1
# ellers gør hver stderr-linje (fx advarsler fra hf) til en fejl, der stopper scriptet.
function Invoke-Capture([string]$Exe, [string[]]$Arguments) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
        return [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines }
    } finally {
        $ErrorActionPreference = $old
    }
}

function Find-Python {
    $candidates = @(
        @{ Exe = 'py';      Pre = @('-3') },
        @{ Exe = 'python3'; Pre = @() },
        @{ Exe = 'python';  Pre = @() }
    )
    foreach ($c in $candidates) {
        if (-not (Get-Command $c.Exe -CommandType Application -ErrorAction SilentlyContinue)) { continue }
        $r = Invoke-Capture $c.Exe (@($c.Pre) + @('-c', "import sys; print('%d.%d.%d' % sys.version_info[:3])"))
        $out = ($r.Lines -join '').Trim()
        if ($r.Code -eq 0 -and $out -match '^\d+\.\d+\.\d+$' -and [version]$out -ge $MinPython) {
            return [pscustomobject]@{ Exe = $c.Exe; Pre = @($c.Pre); Version = $out }
        }
    }
    return $null
}

function Get-VenvFile([string]$Dir, [string]$Name) {
    foreach ($p in @((Join-Parts @($Dir, 'Scripts', "$Name.exe")), (Join-Parts @($Dir, 'bin', $Name)))) {
        if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    }
    return $null
}

function Get-ToolVersions([string]$VenvPython) {
    if (-not $VenvPython) { return '' }
    $r = Invoke-Capture $VenvPython @('-c', "from importlib.metadata import version as v; print(v('huggingface_hub'), v('hf-xet'))")
    if ($r.Code -ne 0) { return '' }
    return ($r.Lines -join ' ').Trim()
}

function Get-FreeBytes([string]$Path) {
    $drive = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($Path))
    if (-not $drive.IsReady) { return $null }
    return [int64]$drive.AvailableFreeSpace
}

function Get-LocalPath([string]$Dir, [string]$RelPath) {
    Join-Parts @($Dir, ($RelPath -replace '/', [System.IO.Path]::DirectorySeparatorChar))
}

# Verifikation B: størrelse og SHA-256 for hver fil i manifestet, plus ukendte filer.
function Test-AgainstManifest($Files, [string]$Dir, [int64]$Total) {
    $known = @{}
    $done = [int64]0
    foreach ($f in $Files) {
        $rel = [string]$f.path
        $known[$rel.ToLowerInvariant()] = $true
        $p = Get-LocalPath $Dir $rel
        $pct = [int](100.0 * $done / [math]::Max([double]1, [double]$Total))
        Write-Progress -Activity 'Verifikation B: SHA-256 mod manifest' -Status $rel -PercentComplete $pct
        $status = 'OK'
        $actual = ''
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
            $status = 'MISSING'
        } else {
            $len = (Get-Item -LiteralPath $p -Force).Length
            if ($len -ne [int64]$f.bytes) {
                $status = 'SIZE-MISMATCH'
                $actual = "$len bytes"
            } else {
                $actual = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actual -ne ([string]$f.sha256).ToLowerInvariant()) { $status = 'HASH-MISMATCH' }
            }
        }
        $done += [int64]$f.bytes
        [pscustomobject]@{
            Status = $status; Path = $rel; Bytes = [int64]$f.bytes
            ExpectedSha256 = [string]$f.sha256; Actual = $actual; FullPath = $p
        }
    }
    Write-Progress -Activity 'Verifikation B: SHA-256 mod manifest' -Completed
    if (Test-Path -LiteralPath $Dir -PathType Container) {
        $prefix = $Dir.TrimEnd('\', '/').Length + 1
        foreach ($item in (Get-ChildItem -LiteralPath $Dir -Recurse -File -Force)) {
            $rel = $item.FullName.Substring($prefix) -replace '\\', '/'
            if ($rel -like '.cache/*') { continue }   # hf's egne metadata til genoptagelse
            if (-not $known.ContainsKey($rel.ToLowerInvariant())) {
                [pscustomobject]@{
                    Status = 'EXTRA'; Path = $rel; Bytes = [int64]$item.Length
                    ExpectedSha256 = ''; Actual = ''; FullPath = $item.FullName
                }
            }
        }
    }
}

# ---------------------------------------------------------------- manifest og stier

if ($DryRun -and ($VerifyOnly -or $Offline)) { Stop-Run 1 '-DryRun kan ikke kombineres med -VerifyOnly eller -Offline.' }
if ($Repair -and $Offline) { Stop-Run 1 '-Repair kræver net og kan ikke kombineres med -Offline.' }

if (-not $Manifest) { $Manifest = Join-Parts @($PSScriptRoot, 'manifests', 'Qwen3.8-27B@37561816.json') }

Write-Step 'Manifest'
if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) { Stop-Run 1 "Manifestet findes ikke: $Manifest" }
$m = Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($k in @('repo', 'revision', 'folderName', 'files')) {
    if (-not $m.$k) { Stop-Run 1 "Manifestet mangler feltet '$k'." }
}
if ($m.revision -notmatch '^[0-9a-f]{40}$') { Stop-Run 1 'Manifestets revision er ikke en fuld commit-hash (40 hex-tegn).' }
foreach ($f in $m.files) {
    $p = [string]$f.path
    if ([System.IO.Path]::IsPathRooted($p) -or ($p -split '[\\/]' -contains '..') -or $p -like '.cache/*') {
        Stop-Run 1 "Ugyldig sti i manifestet: $p"
    }
    if ([string]$f.sha256 -notmatch '^[0-9a-fA-F]{64}$') { Stop-Run 1 "Ugyldig sha256 i manifestet for: $p" }
}
$Files       = @($m.files)
$TotalBytes  = [int64]0
foreach ($f in $Files) { $TotalBytes += [int64]$f.bytes }
$ManifestSha = (Get-FileHash -LiteralPath $Manifest -Algorithm SHA256).Hash.ToLowerInvariant()

$RootFull = [System.IO.Path]::GetFullPath($Root)
$ModelDir = Join-Parts @($RootFull, '01-Original-Weights', $m.folderName)
$ToolDir  = Join-Parts @($RootFull, '04-Runtimes', 'hf-cli')
$XetCache = Join-Parts @($RootFull, '04-Runtimes', 'hf-xet-cache')
$ProvDir  = Join-Parts @($RootFull, '05-Provenance-And-Integrity', $m.folderName)
$Stamp    = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$RunDir   = Join-Parts @($ProvDir, 'runs', $Stamp)

Write-Note "Model:     $($m.repo)"
Write-Note "Revision:  $($m.revision)"
Write-Note "Filer:     $($Files.Count), i alt $(Format-Bytes $TotalBytes)"
Write-Note "Modelmappe: $ModelDir"
Write-Note "Manifest-SHA-256: $ManifestSha"

if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $RunDir | Out-Null }

# ---------------------------------------------------------------- værktøj

$hf = $null
$py = $null
$ToolVersions = ''
if (-not $Offline) {
    Write-Step 'Værktøj (Python + huggingface_hub)'
    $py = Find-Python
    if (-not $py) {
        Stop-Run 1 "Fandt ikke Python $MinPython eller nyere (prøvede 'py -3', 'python3', 'python'). Installér fra https://www.python.org/downloads/windows/ og kør scriptet igen."
    }
    Write-Ok "Python $($py.Version) ($($py.Exe))"

    $want = "$HubVersion $XetVersion"
    $vpy = Get-VenvFile $ToolDir 'python'
    $ToolVersions = Get-ToolVersions $vpy
    if ($ToolVersions -ne $want) {
        if (-not $vpy) {
            Write-Note "Opretter virtuelt miljø: $ToolDir"
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $ToolDir) | Out-Null
            & $py.Exe @(@($py.Pre) + @('-m', 'venv', $ToolDir))
            if ($LASTEXITCODE -ne 0) { Stop-Run 1 "Kunne ikke oprette virtuelt miljø (kode $LASTEXITCODE)." }
            $vpy = Get-VenvFile $ToolDir 'python'
        }
        Write-Note "Installerer huggingface_hub==$HubVersion og hf-xet==$XetVersion"
        & $vpy -m pip install --disable-pip-version-check --quiet "huggingface_hub==$HubVersion" "hf-xet==$XetVersion"
        if ($LASTEXITCODE -ne 0) { Stop-Run 1 "pip install fejlede (kode $LASTEXITCODE)." }
        $ToolVersions = Get-ToolVersions $vpy
        if ($ToolVersions -ne $want) { Stop-Run 1 "Forventede versionerne '$want', fik '$ToolVersions'." }
    }
    $hf = Get-VenvFile $ToolDir 'hf'
    if (-not $hf) { Stop-Run 1 "Fandt ikke hf i $ToolDir." }
    Write-Ok "huggingface_hub og hf-xet: $ToolVersions"

    $env:HF_XET_HIGH_PERFORMANCE    = '1'        # Xet-overførsel med flere samtidige forbindelser
    $env:HF_XET_CACHE               = $XetCache  # Xet-cache på arkivdrevet i stedet for C:
    $env:HF_HUB_DISABLE_TELEMETRY   = '1'
    $env:HF_HUB_DISABLE_UPDATE_CHECK = '1'
}

# ---------------------------------------------------------------- download

# Resultatet lægges i $script:DownloadOk i stedet for at blive returneret. Bruges en
# funktions returværdi i fx 'if (...)', opsamler PowerShell også hf's output, så
# progressbaren forsvinder og en fejl kan blive læst som succes.
function Invoke-Download {
    $script:DownloadOk = $false
    Write-Step $(if ($DryRun) { 'Download (dry-run: intet hentes)' } else { 'Download' })

    $missing = [int64]0
    foreach ($f in $Files) {
        $p = Get-LocalPath $ModelDir ([string]$f.path)
        if (-not ((Test-Path -LiteralPath $p -PathType Leaf) -and (Get-Item -LiteralPath $p -Force).Length -eq [int64]$f.bytes)) {
            $missing += [int64]$f.bytes
        }
    }
    $need = $missing + $MarginBytes
    $free = Get-FreeBytes $RootFull
    Write-Note "Mangler at hente: $(Format-Bytes $missing)"
    if ($null -eq $free) {
        $msg = "Drevet for $RootFull er ikke tilgængeligt."
        if ($DryRun) { Write-Warn2 $msg } else { Stop-Run 1 $msg }
    } elseif ($free -lt $need) {
        $msg = "For lidt plads: $(Format-Bytes $free) ledig, $(Format-Bytes $need) krævet (inkl. 2 GiB margen)."
        if ($DryRun) { Write-Warn2 $msg } else { Stop-Run 1 $msg }
    } else {
        Write-Ok "Ledig plads: $(Format-Bytes $free)"
    }

    $dlArgs = @('download', [string]$m.repo, '--revision', [string]$m.revision, '--local-dir', $ModelDir, '--max-workers', "$MaxWorkers")
    if ($DryRun) { $dlArgs += '--dry-run' }

    for ($i = 1; $i -le $MaxAttempts; $i++) {
        Write-Note "Forsøg $i af $MaxAttempts"
        & $hf @dlArgs
        $code = $LASTEXITCODE
        if ($code -eq 0) { $script:DownloadOk = $true; return }
        if ($i -lt $MaxAttempts) {
            $wait = 30 * $i
            Write-Warn2 "hf download stoppede med kode $code. Nyt forsøg om $wait sekunder. Færdige filer hentes ikke igen."
            Start-Sleep -Seconds $wait
        }
    }
}

function Invoke-HubVerify {
    Write-Step 'Verifikation A: hf cache verify (Hugging Faces checksums)'
    Write-Note 'Hasher alle filer. Det tager typisk flere minutter.'
    $r = Invoke-Capture $hf @('cache', 'verify', [string]$m.repo, '--revision', [string]$m.revision,
        '--local-dir', $ModelDir, '--fail-on-missing-files', '--fail-on-extra-files')
    $r.Lines | ForEach-Object { Write-Note $_ }
    Write-Text (Join-Parts @($RunDir, 'verify-A-hub.log')) (($r.Lines -join "`n") + "`n" + "exit=$($r.Code)`n")
    if ($r.Code -eq 0) { Write-Ok 'Alle filer matcher Hugging Faces checksums.' }
    else { Write-Host "   FEJLET (exit $($r.Code))." -ForegroundColor Red }
    return ($r.Code -eq 0)
}

function Invoke-ManifestVerify {
    Write-Step 'Verifikation B: SHA-256 mod manifestet i repoet (offline)'
    $res = @(Test-AgainstManifest $Files $ModelDir $TotalBytes)
    $res | Select-Object Status, Path, Bytes, ExpectedSha256, Actual |
        Export-Csv -LiteralPath (Join-Parts @($RunDir, 'verify-B-manifest.csv')) -NoTypeInformation -Encoding UTF8
    $okCount = @($res | Where-Object { $_.Status -eq 'OK' }).Count
    $bad = @($res | Where-Object { $_.Status -ne 'OK' })
    if ($bad.Count -eq 0) {
        Write-Ok "$okCount af $($Files.Count) filer matcher manifestet."
    } else {
        Write-Host "   FEJLET: $okCount af $($Files.Count) OK. Afvigelser:" -ForegroundColor Red
        $bad | ForEach-Object { Write-Note ("{0,-14} {1}" -f $_.Status, $_.Path) }
    }
    return $res
}

if (-not $VerifyOnly -and -not $Offline) {
    Invoke-Download
    if (-not $script:DownloadOk) { Stop-Run 2 "Download fejlede efter $MaxAttempts forsøg. Kør scriptet igen; færdige filer hentes ikke igen." }
}

if ($DryRun) {
    Write-Step 'Dry-run færdig'
    Write-Note 'Ingen modelfiler er hentet. Kør uden -DryRun for at hente.'
    exit 0
}

# ---------------------------------------------------------------- verifikation

$hubOk = $null
if (-not $Offline) { $hubOk = Invoke-HubVerify }
$results = @(Invoke-ManifestVerify)

$broken = @($results | Where-Object { $_.Status -in @('SIZE-MISMATCH', 'HASH-MISMATCH') })
if ($broken.Count -gt 0) {
    if ($Repair) {
        Write-Step "Reparation: sletter $($broken.Count) fil(er), der ikke matcher manifestet"
        foreach ($b in $broken) {
            Write-Note "Sletter $($b.Path)"
            Remove-Item -LiteralPath $b.FullPath -Force
        }
        Invoke-Download
        if (-not $script:DownloadOk) { Stop-Run 2 'Download under reparation fejlede. Kør scriptet igen med -Repair.' }
        $hubOk = Invoke-HubVerify
        $results = @(Invoke-ManifestVerify)
    } else {
        Write-Warn2 'Filer med forkert størrelse eller hash. Kør igen med -Repair for at slette og hente netop dem igen.'
    }
}

# ---------------------------------------------------------------- oprindelse og historik

$okFiles = @($results | Where-Object { $_.Status -eq 'OK' })
$manifestOk = ($okFiles.Count -eq $Files.Count) -and (@($results | Where-Object { $_.Status -ne 'OK' }).Count -eq 0)
$hubText = 'skipped (offline)'
if ($null -ne $hubOk) { $hubText = $(if ($hubOk) { 'passed' } else { 'FAILED' }) }
$extraCount = @($results | Where-Object { $_.Status -eq 'EXTRA' }).Count
$manText = "$(if ($manifestOk) { 'passed' } else { 'FAILED' }) ($($okFiles.Count)/$($Files.Count) files OK$(if ($extraCount) { ", $extraCount extra" }))"
$allOk = $manifestOk -and ($hubOk -ne $false)
$nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

Add-Text (Join-Parts @($ProvDir, 'verification-history.txt')) ("{0}  A={1}  B={2}  run=runs/{3}`n" -f $nowUtc, $hubText, $manText, $Stamp)

if ($allOk) {
    $sumsPath = Join-Parts @($ProvDir, 'SHA256SUMS')
    $provPath = Join-Parts @($ProvDir, 'PROVENANCE.txt')
    if (-not (Test-Path -LiteralPath $sumsPath)) {
        $sums = ($okFiles | Sort-Object Path | ForEach-Object { "$($_.Actual)  $($_.Path)" }) -join "`n"
        Write-Text $sumsPath ($sums + "`n")
    }
    if (-not (Test-Path -LiteralPath $provPath)) {
        $prov = @(
            "Repository:        $($m.repo)"
            "Revision:          $($m.revision)"
            "Revision date:     $($m.revisionDate)"
            "Source:            https://huggingface.co/$($m.repo)/tree/$($m.revision)"
            "License (manifest): $($m.license)  (see LICENSE in the model folder)"
            "Archived (UTC):    $nowUtc"
            "Files:             $($Files.Count)"
            "Bytes:             $TotalBytes"
            "Model folder:      01-Original-Weights/$($m.folderName)"
            "Manifest:          $(Split-Path -Leaf $Manifest)  sha256=$ManifestSha"
            "Tools:             PowerShell $($PSVersionTable.PSVersion); Python $(if ($py) { $py.Version } else { 'n/a' }); huggingface_hub+hf-xet $(if ($ToolVersions) { $ToolVersions } else { 'n/a' })"
            "Verification A:    hf cache verify --fail-on-missing-files --fail-on-extra-files: $hubText"
            "Verification B:    SHA-256 vs manifest: $manText"
        ) -join "`n"
        Write-Text $provPath ($prov + "`n")
        Copy-Item -LiteralPath $Manifest -Destination (Join-Parts @($ProvDir, (Split-Path -Leaf $Manifest))) -Force
    }
}

Write-Step 'Resultat'
Write-Note "Verifikation A (Hugging Face): $hubText"
Write-Note "Verifikation B (manifest):     $manText"
Write-Note "Logs:  $RunDir"
if ($allOk) {
    Write-Ok "Arkivet er komplet og verificeret: $ModelDir"
    Write-Note "Oprindelse: $(Join-Parts @($ProvDir, 'PROVENANCE.txt'))"
    exit 0
}
Stop-Run 3 'Arkivet er ikke verificeret. Se afvigelserne ovenfor og logfilerne.'
