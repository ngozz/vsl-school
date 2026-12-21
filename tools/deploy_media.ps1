# Uploads data/ to the media CDN: the Cloudflare Workers static-assets host
# `vsl-school-media` (CdnConfig.baseUrl in lib/config.dart).
#
# Run it after adding, removing or re-encoding media. It regenerates
# data/json/videos.json (sizes + SHA-256), then deploys data/ with wrangler;
# wrangler only uploads files whose content changed.
#
# One-time setup: Node.js, then `npx wrangler login` (or set
# CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID for this shell).
# Free plan limits: 25 MiB per file, 20,000 files per deploy.
#
#   .\tools\deploy_media.ps1                # manifest + deploy
#   .\tools\deploy_media.ps1 -SkipManifest  # deploy only
param([switch]$SkipManifest)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot\..

if (-not $SkipManifest) {
  & "$PSScriptRoot\generate_manifest.ps1"
}

npx wrangler deploy --name vsl-school-media --assets ./data --compatibility-date 2026-10-23
if ($LASTEXITCODE -ne 0) { throw "wrangler deploy failed (exit $LASTEXITCODE)" }

"Deployed. Commit data/ (including data/json/videos.json) so new builds ship the same manifest."
