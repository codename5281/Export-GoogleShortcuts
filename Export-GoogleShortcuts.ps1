<#
Export-GoogleShortcuts.ps1 (v11 - Robustesse & Fuzzy Search)
- Gestion erreur 403 (Fichiers trop gros) -> Affiche un avertissement clair
- Gestion "Introuvable" -> Tente une recherche approximative si le nom exact échoue
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$RootPath,
  [Parameter(Mandatory = $true)]
  [string]$ClientId,
  [Parameter(Mandatory = $true)]
  [string]$ClientSecret,
  [string]$TokenCachePath = "$env:LOCALAPPDATA\gdrive-export\token.json",
  [switch]$Overwrite
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# --- UTILITAIRES ---

function Ensure-Folder([string]$dir) {
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
}

function New-RandomString([int]$len) {
  $bytes = New-Object byte[] $len
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  ([Convert]::ToBase64String($bytes)).TrimEnd('=').Replace('+','-').Replace('/','_').Substring(0, $len)
}

function Base64UrlSha256([string]$s) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $hash = $sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($s))
  ([Convert]::ToBase64String($hash)).TrimEnd('=').Replace('+','-').Replace('/','_')
}

# --- GESTION TOKEN (OAUTH) ---

function Read-TokenCache {
  if (Test-Path -LiteralPath $TokenCachePath) {
    try { return (Get-Content -LiteralPath $TokenCachePath -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
  }
  return $null
}

function Write-TokenCache($obj) {
  Ensure-Folder (Split-Path -Parent $TokenCachePath)
  ($obj | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $TokenCachePath -Encoding UTF8
}

function Get-AccessToken {
  $cache = Read-TokenCache
  if ($cache -and $cache.refresh_token) {
    try {
        $body = @{
          client_id = $ClientId; client_secret = $ClientSecret; refresh_token = $cache.refresh_token; grant_type = "refresh_token"
        }
        $resp = Invoke-RestMethod -Method Post -Uri "https://oauth2.googleapis.com/token" -Body $body
        $cache.access_token = $resp.access_token; $cache.expires_in = $resp.expires_in; $cache.obtained_at = (Get-Date).ToString("o")
        Write-TokenCache $cache
        return $resp.access_token
    } catch { Write-Warning "Token invalide, ré-auth..." }
  }

  $port = Get-Random -Minimum 49152 -Maximum 65535
  $redirectUri = "http://127.0.0.1:$port/"
  $state = New-RandomString 24
  $codeVerifier = New-RandomString 64
  $codeChallenge = Base64UrlSha256 $codeVerifier
  $scope = [uri]::EscapeDataString("https://www.googleapis.com/auth/drive.readonly")

  $authUrl = "https://accounts.google.com/o/oauth2/v2/auth?client_id=$([uri]::EscapeDataString($ClientId))&redirect_uri=$([uri]::EscapeDataString($redirectUri))&response_type=code&scope=$scope&access_type=offline&prompt=consent&state=$state&code_challenge=$codeChallenge&code_challenge_method=S256"

  $listener = New-Object System.Net.HttpListener
  $listener.Prefixes.Add($redirectUri)
  $listener.Start()
  Start-Process $authUrl | Out-Null
  Write-Host "Action requise : Autorise l'accès dans le navigateur." -ForegroundColor Yellow

  $context = $listener.GetContext()
  $qs = $context.Request.Url.Query.TrimStart('?')
  $pairs = @{}
  foreach ($kv in $qs -split '&') { if ($kv -match '=') { $k, $v = $kv.Split('=',2); $pairs[$k] = [uri]::UnescapeDataString($v) } }

  $buf = [System.Text.Encoding]::UTF8.GetBytes("<html><body><h3>OK</h3><p>Tu peux fermer.</p></body></html>")
  $context.Response.ContentLength64 = $buf.Length
  $context.Response.OutputStream.Write($buf, 0, $buf.Length)
  $context.Response.OutputStream.Close()
  $listener.Stop()

  if (-not $pairs.code) { throw "OAuth fail." }

  $token = Invoke-RestMethod -Method Post -Uri "https://oauth2.googleapis.com/token" -Body @{
    client_id = $ClientId; client_secret = $ClientSecret; code = $pairs.code; code_verifier = $codeVerifier; redirect_uri = $redirectUri; grant_type = "authorization_code"
  }
  Write-TokenCache ([pscustomobject]@{ refresh_token = $token.refresh_token; access_token = $token.access_token; expires_in = $token.expires_in; obtained_at = (Get-Date).ToString("o") })
  return $token.access_token
}

# --- FONCTIONS API GOOGLE ---

function Search-GoogleFileIdByName([string]$Name, [string]$SearchMime, [string]$Token) {
    $headers = @{ Authorization = "Bearer $Token" }
    
    # 1. Recherche EXACTE
    $safeName = $Name.Replace("'", "\'")
    $q = "name = '$safeName' and mimeType = '$SearchMime' and trashed = false"
    $url = "https://www.googleapis.com/drive/v3/files?q=$([uri]::EscapeDataString($q))&fields=files(id,name)"
    
    try {
        $resp = Invoke-RestMethod -Method Get -Uri $url -Headers $headers
        if ($resp.files.Count -ge 1) { return $resp.files[0].id }
    } catch {}

    # 2. Recherche FLOUE (Fuzzy)
    # On nettoie le nom des tirets et on prend un bout significatif si possible, ou on utilise 'contains'
    # Ici, on tente 'contains' sur le nom complet.
    $qFuzzy = "name contains '$safeName' and mimeType = '$SearchMime' and trashed = false"
    $urlFuzzy = "https://www.googleapis.com/drive/v3/files?q=$([uri]::EscapeDataString($qFuzzy))&fields=files(id,name)"
    
    try {
        $resp = Invoke-RestMethod -Method Get -Uri $urlFuzzy -Headers $headers
        if ($resp.files.Count -ge 1) { 
            Write-Host " (Trouvé via recherche floue) " -NoNewline -ForegroundColor Cyan
            return $resp.files[0].id 
        }
    } catch {}
    
    return $null
}

function Download-GoogleFile([string]$FileId, [string]$MimeType, [string]$DestPath, [string]$Token) {
    $url = "https://www.googleapis.com/drive/v3/files/$FileId/export?mimeType=$([uri]::EscapeDataString($MimeType))"
    
    try {
        Invoke-WebRequest -Uri $url `
            -Headers @{ Authorization = "Bearer $Token" } `
            -OutFile $DestPath `
            -ErrorAction Stop
    }
    catch {
        # Analyse de l'erreur
        $msg = $_.Exception.Message
        try {
            # On essaie de lire le corps de l'erreur JSON si dispo (StreamReader)
            $stream = $_.Exception.Response.GetResponseStream()
            $reader = New-Object System.IO.StreamReader($stream)
            $jsonErr = $reader.ReadToEnd() | ConvertFrom-Json
            if ($jsonErr.error.message -match "too large") {
                throw "TROP VOLUMINEUX (Google refuse de convertir ce fichier. Téléchargement manuel requis)."
            }
        } catch {}
        
        throw $_.Exception.Message
    }
}

# -------- MAIN SCRIPT --------

$rootFull = (Resolve-Path -LiteralPath $RootPath).Path
Write-Host "=== EXPORT DRIVE v11 (In-Place + Robustesse) ==="
Write-Host "Cible : $rootFull"

$extMap = @{
  ".gdoc"    = @{ exportMime = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"; searchMime = "application/vnd.google-apps.document"; outExt = ".docx"; suffix = "_from_gdocs" }
  ".gsheet"  = @{ exportMime = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"; searchMime = "application/vnd.google-apps.spreadsheet"; outExt = ".xlsx"; suffix = "_from_gsheets" }
  ".gslides" = @{ exportMime = "application/vnd.openxmlformats-officedocument.presentationml.presentation"; searchMime = "application/vnd.google-apps.presentation"; outExt = ".pptx"; suffix = "_from_gslides" }
}

$targets = @(
  Get-ChildItem -LiteralPath $RootPath -Recurse -File |
    Where-Object { $extMap.ContainsKey($_.Extension.ToLowerInvariant()) }
)

if ($targets.Count -eq 0) { Write-Host "Aucun fichier Google trouvé."; exit }


Write-Host "-> Trouvé $($targets.Count) fichiers."
try { $token = Get-AccessToken } catch { Write-Error "Erreur Token : $_"; exit }

foreach ($f in $targets) {
  $cfg = $extMap[$f.Extension.ToLowerInvariant()]
  $newName = $f.BaseName + $cfg.suffix + $cfg.outExt
  $outPath = Join-Path $f.DirectoryName $newName

  Write-Host "Traitement : $($f.Name)" -NoNewline

  if ((-not $Overwrite) -and (Test-Path -LiteralPath $outPath)) {
      Write-Host " -> SKIP (Existe déjà)" -ForegroundColor Gray
      continue
  }

  $id = Search-GoogleFileIdByName -Name $f.BaseName -SearchMime $cfg.searchMime -Token $token

  if (-not $id) {
      Write-Host " -> ECHEC (Introuvable - Vérifiez le nom exact)" -ForegroundColor Red
      continue
  }

  try {
      Download-GoogleFile -FileId $id -MimeType $cfg.exportMime -DestPath $outPath -Token $token
      Write-Host " -> OK" -ForegroundColor Green
  }
  catch {
      if ($_ -match "TROP VOLUMINEUX") {
          Write-Host " -> ECHEC (TROP GROS)" -ForegroundColor Magenta
          Write-Host "    [!] Ce fichier dépasse la limite de conversion de l'API Google."
          Write-Host "    [!] Action : Ouvrez-le dans le navigateur et faites Fichier > Télécharger."
      } else {
          Write-Host " -> ECHEC ($_)" -ForegroundColor Red
      }
      if (Test-Path $outPath) { Remove-Item $outPath -Force }
  }
}
Write-Host "`nTerminé."