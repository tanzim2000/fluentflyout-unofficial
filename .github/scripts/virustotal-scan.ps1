# ==============================================================================
# VirusTotal scan
# ==============================================================================
# Scans both .msix files with VirusTotal and reports the results to the workflow.
# Used by the main publication pipeline and by the manual Chocolatey push.
#
# This script never stops a release by itself. If the API key is missing or
# VirusTotal is unavailable, it reports scanned=false and exits normally. The
# workflow that called it decides what to do with the result.
#
# OUTPUTS (written to GITHUB_OUTPUT)
#   scanned     true only when BOTH files have a finished report
#   detections  how many engines flagged either file (malicious + suspicious)
#   notes       ready-to-publish Markdown with the results and report links
#
# REQUIRES
#   VT_API_KEY  environment variable holding a VirusTotal API key
# ==============================================================================

param(
	# Folder that contains the .msix files
	[Parameter(Mandatory)] [string] $Folder,
	# Release tag, for example v2.18.1
	[Parameter(Mandatory)] [string] $Tag,
	# How long to wait for each file's scan to finish
	[int] $MaxWaitMinutes = 15,
	# The free API allows 4 requests a minute, so wait 16 seconds between them
	[int] $SecondsBetweenRequests = 16,
	# Only changed when testing this script against a fake server
	[string] $ApiBase = 'https://www.virustotal.com/api/v3'
)

$ErrorActionPreference = 'Stop'
# The progress bar makes large uploads slower and fills the log
$ProgressPreference = 'SilentlyContinue'

# Sends the results back to the workflow. "notes" has several lines, so it uses
# GitHub's name<<MARKER ... MARKER format instead of the usual name=value.
function Write-Result([bool] $Scanned, [int] $Detections, [string] $Notes) {
	$lines = @(
		"scanned=$($Scanned.ToString().ToLower())"
		"detections=$Detections"
		'notes<<END_OF_VT_NOTES'
		$Notes
		'END_OF_VT_NOTES'
	)
	if ($env:GITHUB_OUTPUT) { $lines | Out-File $env:GITHUB_OUTPUT -Append -Encoding utf8 }
	if ($env:GITHUB_STEP_SUMMARY) { "### VirusTotal`n`n$Notes" | Out-File $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8 }
	Write-Host $Notes
}

# Every API call goes through here, so the rate limit is always respected
function Invoke-VT([string] $Uri) {
	Start-Sleep -Seconds $SecondsBetweenRequests
	Invoke-RestMethod -Uri $Uri -Headers @{ 'x-apikey' = $env:VT_API_KEY } -TimeoutSec 60
}

# Uploads with curl, the tool VirusTotal's own examples use. The API key is piped
# in (that's what "@-" reads) so it never appears in the command itself.
function Send-VTFile([string] $Uri, [string] $Path) {
	Start-Sleep -Seconds $SecondsBetweenRequests
	$reply = "x-apikey: $env:VT_API_KEY" | curl --silent --show-error --fail --max-time 600 --header '@-' --form "file=@$Path" $Uri
	if ($LASTEXITCODE -ne 0) { throw "Uploading failed (curl exit code $LASTEXITCODE)." }
	$reply | ConvertFrom-Json
}

# Turns VirusTotal's statistics into "flagged" and "total" numbers. Engines that
# timed out or don't support the file type gave no verdict, so they don't count.
function Get-Score($Stats) {
	$flagged = [int]$Stats.malicious + [int]$Stats.suspicious
	[pscustomobject]@{
		Flagged = $flagged
		Total   = $flagged + [int]$Stats.undetected + [int]$Stats.harmless
	}
}

function Get-FileScore([string] $Path, [string] $Hash) {
	# 1. Reuse an existing report if VirusTotal already knows this exact file
	try {
		$known = Invoke-VT "$ApiBase/files/$Hash"
		$score = Get-Score $known.data.attributes.last_analysis_stats
		if ($score.Total -gt 0) {
			Write-Host 'Already on VirusTotal, reusing its report.'
			return $score
		}
	} catch {
		# 404 simply means "never seen this file". Anything else is a real error.
		if ([int]$_.Exception.Response.StatusCode -ne 404) { throw }
	}

	# 2. Files over 32 MB need a special one-time upload address
	Write-Host 'Uploading...'
	$uploadUrl = (Invoke-VT "$ApiBase/files/upload_url").data
	$upload = Send-VTFile $uploadUrl $Path

	# 3. Keep asking until the scan has finished
	$deadline = (Get-Date).AddMinutes($MaxWaitMinutes)
	while ((Get-Date) -lt $deadline) {
		try {
			$analysis = (Invoke-VT "$ApiBase/analyses/$($upload.data.id)").data.attributes
		} catch {
			# One failed status check shouldn't throw away the whole scan
			Write-Host "Status check failed, trying again: $($_.Exception.Message)"
			continue
		}
		Write-Host "Scan status: $($analysis.status)"
		if ($analysis.status -eq 'completed') {
			$score = Get-Score $analysis.stats
			if ($score.Total -eq 0) { throw 'The scan finished without any verdicts.' }
			return $score
		}
	}
	throw "The scan did not finish within $MaxWaitMinutes minutes."
}

# Set before the try block so a detection in the first file is still reported if
# scanning the second one fails
$detections = 0

try {
	if (-not $env:VT_API_KEY) { throw 'The VT_API_KEY secret is not set.' }

	$notes = @('**VirusTotal scans of the app files this package downloads:**', '')

	foreach ($arch in 'x64', 'ARM64') {
		$path = Join-Path $Folder "FluentFlyout_${Tag}_$arch.msix"
		$hash = (Get-FileHash $path -Algorithm SHA256).Hash.ToLower()
		Write-Host "=== $arch ($hash) ==="

		$score = Get-FileScore $path $hash
		$detections += $score.Flagged
		$notes += "- **${arch}:** [$($score.Flagged) of $($score.Total) engines flagged it](https://www.virustotal.com/gui/file/$hash)"
	}

	$notes += ''
	$notes += 'Each report link contains the SHA256 of the file, which matches the checksum in `chocolateyinstall.ps1` and `SHA256SUMS.txt`.'
	Write-Result $true $detections ($notes -join "`n")
} catch {
	Write-Host "::warning title=VirusTotal scan incomplete::$($_.Exception.Message)"
	Write-Result $false $detections 'The automatic VirusTotal scan did not complete for this build.'
}
