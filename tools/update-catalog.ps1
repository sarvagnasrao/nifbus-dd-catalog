#Requires -Version 7
<#
.SYNOPSIS
    Maintains vendor-catalog.json for NI-FBUS DD Installer.

.DESCRIPTION
    Default run (requests only HEAD, downloads nothing):
    1. Merges "learned links" files exported from the app (Settings > Downloads > Export learned links...) into the
       catalog without duplicates (same zipUrl = same entry), under the company each link was learned for. A merged link
       must be https, on the catalog's allowedHosts and of an allowed file type (.ffo .sym .ff5 .sy5 .cff or .zip).
    2. Sends one HEAD request to every zipUrl and prints the result for each link.
    3. Sets "updated" to today's date (UTC) when anything changed, and prints a summary.

    With -FillDetails (a person runs it and agrees to the vendor's terms; never run it unattended):
    4. For packages of a company named in -AcceptTermsFor, prints that company's software agreement (from the catalog's
       "terms") and continues only if the person at the keyboard types I AGREE. Packages without terms need no agreement.
    5. Downloads each package that lacks details and fills in sha256, size, the manufacturer ID and device type(s) read
       from the DD files inside, and the DD file list. A zip with no DD files is dropped from the catalog.

    The tool only requests the zipUrl addresses in the catalog or in the merged files. It never reads or scrapes vendor
    web pages, and never gets past a bot check, a sign-in or vendor terms.

.EXAMPLE
    ./tools/update-catalog.ps1
    ./tools/update-catalog.ps1 -Merge ~/Downloads/vendor-catalog.local.json
    ./tools/update-catalog.ps1 -FillDetails -AcceptTermsFor Yokogawa
#>
[CmdletBinding()]
param(
    # The catalog to update (default: vendor-catalog.json next to the tools folder).
    [string] $Catalog = (Join-Path $PSScriptRoot '..' 'vendor-catalog.json'),

    # Exported learned-links files (vendor-catalog.local.json) to merge.
    [string[]] $Merge = @(),

    # Download packages that lack sha256/size/IDs and fill them in. Needs a person at the keyboard.
    [switch] $FillDetails,

    # Companies whose software terms you will read and agree to (for example Yokogawa). Their packages are skipped otherwise.
    [string[]] $AcceptTermsFor = @(),

    # Seconds between requests to the same host (be polite).
    [double] $Delay = 1.0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression

$UserAgent = 'NIFBUS-DD-Installer-catalog-tool/1.1 (+catalog maintenance)'
$AllowedTypes = @('.ffo', '.sym', '.ff5', '.sy5', '.cff', '.zip')
$DdTypes = @('.ffo', '.sym', '.ff5', '.sy5', '.cff')
$lastByHost = @{}

function Wait-Turn([uri] $u) {
    $last = $lastByHost[$u.Host]
    if ($last) {
        $wait = $Delay - ((Get-Date) - $last).TotalSeconds
        if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
    }
    $lastByHost[$u.Host] = Get-Date
}

function Test-Link([string] $url, $hosts) {
    $u = $null
    if (-not [uri]::TryCreate($url, [UriKind]::Absolute, [ref] $u) -or $u.Scheme -ne 'https') { return 'not https' }
    if ($hosts -notcontains $u.Host) { return "$($u.Host) is not on allowedHosts" }
    $ext = [IO.Path]::GetExtension([uri]::UnescapeDataString($u.AbsolutePath)).ToLowerInvariant()
    if ($AllowedTypes -notcontains $ext) { return "file type '$ext' is not allowed" }
    return $null
}

function Get-Head([string] $url) {
    Wait-Turn ([uri] $url)
    try {
        $r = Invoke-WebRequest -Uri $url -Method Head -UserAgent $UserAgent -MaximumRedirection 5 -TimeoutSec 20 -SkipHttpErrorCheck
        $blocked = $r.Headers.ContainsKey('cf-mitigated') -or $r.Headers.ContainsKey('x-amzn-waf-action')
        $len = if ($r.Headers.ContainsKey('Content-Length')) { [long] ($r.Headers['Content-Length'] | Select-Object -First 1) } else { $null }
        return [pscustomobject]@{ Status = [int] $r.StatusCode; Blocked = $blocked; Length = $len; Error = $null }
    }
    catch {
        return [pscustomobject]@{ Status = 0; Blocked = $false; Length = $null; Error = $_.Exception.Message }
    }
}

# DD files inside a zip (nested zips one level deep): names, and manufacturer ID / device type from the folder path
# (MMMMMM/TTTT/file) or from the .cff text. PHASE0: CFF key spellings follow the FF specification; confirm on real files.
function Read-DdInfo([string] $path) {
    $names = [System.Collections.Generic.List[string]]::new()
    $ids = [System.Collections.Generic.HashSet[string]]::new()
    $types = [System.Collections.Generic.HashSet[string]]::new()
    function Walk([IO.Stream] $stream, [int] $depth) {
        $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
        try {
            foreach ($e in $zip.Entries) {
                if ($e.Name.Length -eq 0) { continue }
                $full = $e.FullName.Replace('\', '/')
                if ($full.StartsWith('/') -or $full.Contains(':') -or ($full.Split('/') -contains '..')) { continue } # zip-slip: never used
                $ext = [IO.Path]::GetExtension($e.Name).ToLowerInvariant()
                if ($ext -eq '.zip' -and $depth -lt 2) {
                    $ms = [IO.MemoryStream]::new(); $s = $e.Open(); $s.CopyTo($ms); $s.Dispose(); $ms.Position = 0
                    Walk $ms ($depth + 1); $ms.Dispose(); continue
                }
                if ($DdTypes -notcontains $ext) { continue }
                $names.Add($e.Name)
                if ($full -match '(?i)(?:^|/)([0-9A-F]{6})/([0-9A-F]{4})/[^/]+$') { [void] $ids.Add($Matches[1].ToUpperInvariant()); [void] $types.Add($Matches[2].ToUpperInvariant()) }
                if ($ext -eq '.cff') {
                    $r = [IO.StreamReader]::new($e.Open()); $text = $r.ReadToEnd(); $r.Dispose()
                    if ($text -match '(?im)^\s*Manufac\w*\s*=\s*(?:0x)?([0-9A-F]+)') { [void] $ids.Add(('{0:X6}' -f [Convert]::ToInt32($Matches[1], 16))) }
                    if ($text -match '(?im)^\s*Dev\w*_?Type\s*=\s*(?:0x)?([0-9A-F]+)') { [void] $types.Add(('{0:X4}' -f [Convert]::ToInt32($Matches[1], 16))) }
                }
            }
        }
        finally { $zip.Dispose() }
    }
    $fs = [IO.File]::OpenRead($path)
    try { Walk $fs 0 } finally { $fs.Dispose() }
    return [pscustomobject]@{ Names = @($names | Sort-Object -Unique); Ids = @($ids); Types = @($types | Sort-Object) }
}

# ---- Load ----
$catalogPath = (Resolve-Path $Catalog).Path
$data = Get-Content $catalogPath -Raw | ConvertFrom-Json -AsHashtable
$hosts = @($data['allowedHosts'])
if ($hosts.Count -eq 0) { throw "The catalog has no allowedHosts; nothing can be checked." }
$entries = [System.Collections.Generic.List[object]]::new()
foreach ($e in $data['entries']) { $entries.Add($e) }
$changed = $false
$summary = [ordered]@{ Merged = 0; Duplicates = 0; Refused = 0; Ok = 0; Dead = 0; Blocked = 0; Filled = 0; Dropped = 0; DownloadFailed = 0 }

# ---- 1. Merge learned links (under the company they were learned for) ----
foreach ($file in $Merge) {
    $learned = Get-Content (Resolve-Path $file).Path -Raw | ConvertFrom-Json -AsHashtable
    $progress = @($learned['targetProgress'] | Where-Object { $_ })
    if ($progress.Count -gt 0) {
        $byStatus = $progress | Group-Object { $_['status'] } | ForEach-Object { "$($_.Count) $($_.Name)" }
        Write-Host "Learn-target progress in ${file}: $($byStatus -join ', ')"
    }
    foreach ($l in @($learned['entries'])) {
        $url = [string] $l['zipUrl']
        $problem = Test-Link $url $hosts
        if ($problem) { Write-Warning "Not merged ($problem): $url"; $summary.Refused++; continue }
        if (-not $l['vendorId']) { Write-Warning "Not merged (no company): $url"; $summary.Refused++; continue }
        if ($entries | Where-Object { [string]::Equals([string] $_['zipUrl'], $url, [StringComparison]::OrdinalIgnoreCase) }) { $summary.Duplicates++; continue }
        $l.Remove('learnedUtc')  # keeps vendorId (the company it was learned for, e.g. abb) and terms (yokogawa for Yokogawa's copies)
        $entries.Add($l)
        $summary.Merged++
        $changed = $true
        Write-Host "Merged: $($l['vendorId']) · $($l['product']) → $url"
    }
}

# ---- 2. HEAD every link ----
$dead = @()
Write-Host ''
Write-Host 'HEAD check:'
foreach ($e in $entries) {
    $url = [string] $e['zipUrl']
    $name = if ($e['deviceName']) { $e['deviceName'] } else { $e['product'] }
    $problem = Test-Link $url $hosts
    if ($problem) { $dead += "$name — $url ($problem)"; $summary.Dead++; Write-Host "  REFUSED  $name ($problem)"; continue }
    $h = Get-Head $url
    if ($h.Blocked) { $dead += "$name — $url (bot check: open it in a browser yourself)"; $summary.Blocked++; Write-Host "  BLOCKED  $name"; continue }
    if ($h.Status -eq 200) { $summary.Ok++; Write-Host ("  200      {0}{1}" -f $name, $(if ($h.Length) { " · $($h.Length) bytes" } else { '' })); continue }
    $why = if ($h.Error) { $h.Error } else { "HTTP $($h.Status)" }
    $dead += "$name — $url ($why)"; $summary.Dead++; Write-Host "  DEAD     $name ($why)"
}

# ---- 3. Fill details (person at the keyboard only) ----
if ($FillDetails) {
    if ([Console]::IsInputRedirected) { throw '-FillDetails needs a person at the keyboard to read and agree to vendor terms; input is redirected.' }
    $agreed = @{}
    foreach ($company in $AcceptTermsFor) {
        $key = $company.Trim().ToLowerInvariant()
        $terms = @($data['terms']) | Where-Object { $_['key'] -eq $key } | Select-Object -First 1
        if (-not $terms) { Write-Warning "The catalog has no terms for '$company'; its packages are skipped."; continue }
        Write-Host ''
        Write-Host "=== $($terms['title']) ==="
        Write-Host $terms['summary']
        Write-Host "Full agreement: $($terms['url'])"
        Write-Host 'Read the full agreement at that address before you agree.'
        $answer = Read-Host "Type I AGREE to accept $company's software agreement and download its packages"
        if ($answer -ceq 'I AGREE') { $agreed[$key] = $true; Write-Host "Agreed for $company." }
        else { Write-Host "Not agreed: $company's packages are skipped." }
    }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('catalog-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    $drop = @()
    try {
        foreach ($e in $entries) {
            if ($e['sha256'] -and $e['size'] -and $e['manufacturerId'] -and @($e['ddFiles']).Count -gt 0) { continue }
            $url = [string] $e['zipUrl']
            if (Test-Link $url $hosts) { continue }
            if ($dead | Where-Object { $_.Contains(" — $url ") }) { continue }
            if ($e['terms'] -and -not $agreed[[string] $e['terms']]) {
                Write-Host "Skipped (terms '$($e['terms'])' not agreed): $url"
                continue
            }
            $file = Join-Path $tmp 'package.bin'
            Wait-Turn ([uri] $url)
            try {
                Invoke-WebRequest -Uri $url -UserAgent $UserAgent -OutFile $file -MaximumRedirection 5 -TimeoutSec 600
                $e['sha256'] = (Get-FileHash $file -Algorithm SHA256).Hash.ToLowerInvariant()
                $e['size'] = (Get-Item $file).Length
                $info = if ($url.ToLowerInvariant().EndsWith('.zip')) { Read-DdInfo $file } else { [pscustomobject]@{ Names = @([IO.Path]::GetFileName(([uri] $url).AbsolutePath)); Ids = @(); Types = @() } }
                if ($info.Names.Count -eq 0) {
                    Write-Warning "No DD files in the zip, entry dropped: $url"
                    $drop += $e; $summary.Dropped++; $changed = $true
                    continue
                }
                $e['ddFiles'] = $info.Names
                if ($info.Ids.Count -eq 1) { $e['manufacturerId'] = $info.Ids[0] }
                elseif ($info.Ids.Count -gt 1) { Write-Warning "Several manufacturer IDs in $url ($($info.Ids -join ', ')); left empty." }
                if ($info.Types.Count -eq 1) { $e['deviceType'] = $info.Types[0] }
                if ($info.Types.Count -gt 0) { $e['deviceTypes'] = $info.Types }
                if ($e.ContainsKey('notes') -and ([string] $e['notes']).StartsWith('PHASE0: confirm FF')) { $e.Remove('notes') }
                $summary.Filled++
                $changed = $true
                Write-Host "Filled: $url · $($e['size']) bytes · $($info.Names.Count) DD files · mfr $($info.Ids -join ',') · type $($info.Types -join ',')"
            }
            catch {
                Write-Warning "Download failed, details left empty: $url ($($_.Exception.Message))"
                $summary.DownloadFailed++
            }
            finally {
                Remove-Item $file -ErrorAction SilentlyContinue
            }
        }
    }
    finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    foreach ($d in $drop) { [void] $entries.Remove($d) }
}

# ---- Save ----
if ($changed) {
    $data['entries'] = $entries
    $data['updated'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    $json = ($data | ConvertTo-Json -Depth 20) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($catalogPath, $json + "`n", [Text.UTF8Encoding]::new($false))
}

# ---- Summary ----
Write-Host ''
Write-Host "Catalog: $catalogPath"
Write-Host ("Entries: {0} · merged {1} · duplicates skipped {2} · refused {3}" -f $entries.Count, $summary.Merged, $summary.Duplicates, $summary.Refused)
Write-Host ("Links: {0} answer 200 · {1} dead · {2} behind a bot check" -f $summary.Ok, $summary.Dead, $summary.Blocked)
if ($FillDetails) { Write-Host ("Details filled: {0} · dropped (no DD files): {1} · downloads failed: {2}" -f $summary.Filled, $summary.Dropped, $summary.DownloadFailed) }
foreach ($d in $dead) { Write-Host "  DEAD: $d" }
Write-Host ($(if ($changed) { "Saved; 'updated' is now $($data['updated'])." } else { 'No changes; the file was not touched.' }))
if ($dead.Count -gt 0) { exit 2 }
