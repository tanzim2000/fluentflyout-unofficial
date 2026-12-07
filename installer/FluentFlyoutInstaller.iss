; Built with Inno Setup (https://jrsoftware.org/isinfo.php) - free and
; open-source, commonly used for exactly this kind of installer.
;
; Flow:
;   1. Ask Windows for admin rights (PrivilegesRequired=admin below)
;   2. Check whether this machine is x64 or ARM64
;   3. Ask GitHub's API for this repo's latest release to find the current
;      version, then download the matching .msix - using Inno's own
;      built-in CreateDownloadPage, which handles the progress bar,
;      retries, and error reporting natively. This is the same pattern
;      used in Inno's own official example script (CodeDownloadFiles.iss).
;   4. Check the downloaded .msix is signed by this project's certificate,
;      then install the cert into Trusted People (see note below on why
;      not Trusted Root) - shown in a visible PowerShell window. This is
;      the ONLY step that runs with admin rights.
;   5. Trigger the .msix install (also visible) AS THE SIGNED-IN USER, then
;      resolve its Start Menu entry so a "Launch FluentFlyout" checkbox can
;      appear on the Finish page
;   6. Clean up the downloaded files
;
; WHY STEP 5 RUNS AS THE SIGNED-IN USER, NOT AS ADMIN:
; Add-AppxPackage installs an app only for the Windows account that runs it.
; When a standard (non-admin) user runs this installer, the UAC prompt asks
; for an administrator's password, and everything elevated then runs as
; THAT administrator account. If the install ran elevated, FluentFlyout
; would land in the administrator's account and the person who actually
; ran the installer would never see it. Installing an already-trusted,
; signed .msix doesn't need admin rights at all, so step 5 uses Inno's
; ExecAsOriginalUser to run as whoever started the installer. On the common
; setup (one person whose own account is an admin) both are the same
; account, so nothing changes for them.
;
; WHY THE CERTIFICATE IS BUILT INTO THIS INSTALLER, NOT DOWNLOADED:
; The signing certificate gets trusted machine-wide, so it is the one file
; that must not come from the same place as everything else. If it were
; downloaded from the GitHub Release next to the .msix and SHA256SUMS.txt,
; anyone able to replace release files could swap all three for their own,
; and every check would still pass - the hashes would match their files,
; and their .msix would be validly signed by their certificate. Instead,
; signing.cer is copied from this repository into the installer when it is
; compiled ([Files] below), and the downloaded .msix must be signed by
; exactly that certificate or nothing gets installed or trusted.
;
; This installer never goes out of date and never needs rebuilding when a
; new FluentFlyout version comes out - it asks GitHub for the current
; release version at install time, every time. The one exception: if the
; signing certificate is ever replaced, installers built before that will
; refuse the new releases (by design), and users need a freshly built one.

[Setup]
AppName=FluentFlyout (Unofficial Build) Installer
AppVersion=1.0
PrivilegesRequired=admin
CreateAppDir=no
DisableDirPage=yes
DisableProgramGroupPage=yes
DisableReadyPage=yes
OutputDir=Output
OutputBaseFilename=FluentFlyout_Installer
Compression=lzma
SolidCompression=yes

[Files]
; This project's signing certificate, packed inside the installer at compile
; time (see the note at the top). The path is relative to this .iss file, so
; it points at signing.cer in the repository root. dontcopy means Setup never
; installs it anywhere by itself - the [Code] section extracts it on demand
; with ExtractTemporaryFile.
Source: "..\signing.cer"; Flags: dontcopy

[Run]
; This is what makes the "Launch FluentFlyout" checkbox appear on the
; Finish page. CanLaunchApp / GetAppLaunchID are defined below in [Code] -
; the checkbox only shows up if we actually managed to resolve the app's
; Start Menu entry after installing it.
;
; runasoriginaluser: start the app as the signed-in user, not as the admin
; account from the UAC prompt. The app was installed for the signed-in
; user (see the note at the top), and it should never run elevated.
Filename: "{sys}\explorer.exe"; Parameters: "shell:appsFolder\{code:GetAppLaunchID}"; Description: "Launch FluentFlyout"; Flags: postinstall nowait skipifsilent runasoriginaluser; Check: CanLaunchApp

[Code]
var
	DownloadPage: TDownloadWizardPage;
	AppLaunchID: String;

function GetAppLaunchID(Param: String): String;
begin
	Result := AppLaunchID;
end;

function CanLaunchApp(): Boolean;
begin
	Result := AppLaunchID <> '';
end;

// Looks up TargetFilename's expected hash from SHA256SUMS.txt content
// (format: "<hash>  <filename>" per line, same as sign-packages produces).
// Returns '' if not found - callers treat that as "skip verification"
// rather than failing the whole install over it.
function ParseHashForFile(const SumsContent, TargetFilename: String): String;
var
	Lines, Parts: TArrayOfString;
	I: Integer;
begin
	Result := '';
	Lines := StringSplit(SumsContent, [#13#10, #10], stExcludeEmpty);
	for I := 0 to GetArrayLength(Lines) - 1 do
	begin
		if Pos(TargetFilename, Lines[I]) > 0 then
		begin
			Parts := StringSplit(Trim(Lines[I]), [' '], stExcludeEmpty);
			if GetArrayLength(Parts) > 0 then
			begin
				Result := Parts[0];
				Exit;
			end;
		end;
	end;
end;

procedure InitializeWizard();
begin
	DownloadPage := CreateDownloadPage('Downloading FluentFlyout',
		'Please wait while the required files are downloaded.', nil);
end;

// Pulls a single string value out of a JSON response, e.g. Key='tag_name'
// returns v2.13.1 from ..."tag_name": "v2.13.1"... Deliberately minimal -
// we need exactly one field, so a full JSON parser would be overkill.
// Tolerates whitespace around the colon, since GitHub's API returns
// pretty-printed JSON.
function ExtractJsonString(const Json, Key: String): String;
var
	P, Q: Integer;
begin
	Result := '';
	P := Pos('"' + Key + '"', Json);
	if P = 0 then
		Exit;
	P := P + Length(Key) + 2;
	// Skip forward to the colon that follows the key
	while (P <= Length(Json)) and (Json[P] <> ':') do
		P := P + 1;
	P := P + 1;
	// Then to the opening quote of the value
	while (P <= Length(Json)) and (Json[P] <> '"') do
		P := P + 1;
	P := P + 1;
	Q := P;
	while (Q <= Length(Json)) and (Json[Q] <> '"') do
		Q := Q + 1;
	Result := Copy(Json, P, Q - P);
end;

// Writes a PowerShell script to ScriptDir, runs it, and returns the
// script's exit code (-1 if PowerShell couldn't be started at all).
// ShowCmd controls window visibility (SW_HIDE or SW_SHOW).
//
// AsOriginalUser = False: runs with this installer's admin rights.
// AsOriginalUser = True:  runs as the user who started the installer,
//                         without admin rights (see the note at the top).
//
// IMPORTANT - why the full path to PowerShell: this installer is a 32-bit
// program, and Windows quietly sends 32-bit programs that ask for
// "powershell.exe" to the 32-bit copy of PowerShell (in SysWOW64). A
// 32-bit PowerShell cannot read the file path of a 64-bit program like
// FluentFlyout, so its .Path comes back empty. That made the "stop the
// running app" step below silently match nothing, so an app that was
// running stayed running during the install. {sysnative} points at the
// real 64-bit System32 folder, so this always starts 64-bit PowerShell.
// Windows 11 (which FluentFlyout needs) is always 64-bit, but the IsWin64
// check keeps this safe anyway.
function RunScript(const ScriptContent, ScriptDir, ScriptName: String; ShowCmd: Integer; AsOriginalUser: Boolean): Integer;
var
	ScriptPath, PowerShellPath, Params: String;
	ResultCode: Integer;
	Started: Boolean;
begin
	ScriptPath := ScriptDir + '\' + ScriptName;
	SaveStringToFile(ScriptPath, ScriptContent, False);
	if IsWin64 then
		PowerShellPath := ExpandConstant('{sysnative}\WindowsPowerShell\v1.0\powershell.exe')
	else
		PowerShellPath := 'powershell.exe';
	Params := '-NoProfile -ExecutionPolicy Bypass -File "' + ScriptPath + '"';
	if AsOriginalUser then
	begin
		Log('Running ' + ScriptName + ' as the original (signed-in) user with ' + PowerShellPath);
		Started := ExecAsOriginalUser(PowerShellPath, Params, '', ShowCmd, ewWaitUntilTerminated, ResultCode);
	end
	else
	begin
		Log('Running ' + ScriptName + ' with admin rights with ' + PowerShellPath);
		Started := Exec(PowerShellPath, Params, '', ShowCmd, ewWaitUntilTerminated, ResultCode);
	end;
	if not Started then
		ResultCode := -1;
	Log(ScriptName + ' finished with exit code ' + IntToStr(ResultCode));
	Result := ResultCode;
end;

// Copies a text file written by one of the PowerShell scripts into Inno's
// own log (the file you get with /LOG=...), one line at a time. This is
// what lets the automated tests see what the scripts actually did.
procedure CopyFileToSetupLog(const FilePath: String);
var
	Lines: TArrayOfString;
	I: Integer;
begin
	if LoadStringsFromFile(FilePath, Lines) then
		for I := 0 to GetArrayLength(Lines) - 1 do
			Log('[install.ps1] ' + Lines[I]);
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
	Arch, TempDir, WorkDir, Version: String;
	VersionAnsi, AppIdAnsi, SumsAnsi: AnsiString;
	MsixUrl, SumsUrl, SumsContent: String;
	MsixHash: String;
	TrustScript, InstallScript: String;
	AppIdPath, VersionPath, SumsPath, ScriptLogPath: String;
	ResultCode: Integer;
begin
	if CurStep = ssPostInstall then
	begin
		// Step 2: check the system
		if IsArm64() then
			Arch := 'ARM64'
		else
			Arch := 'x64';

		// {tmp} is Inno's private temp folder. It lives inside the ADMIN
		// account's profile, which a different (standard) user cannot read,
		// so it's only used for files the elevated steps need.
		TempDir := ExpandConstant('{tmp}');
		VersionPath := TempDir + '\latest-release.json';

		// Step 3a: find the current version by asking GitHub directly for
		// this repo's latest release. /releases/latest deliberately
		// EXCLUDES prereleases - a prerelease here means the installer
		// itself failed smoke testing for that build, so end users should
		// land on the last known-good stable release instead.
		try
			DownloadTemporaryFile('https://api.github.com/repos/tanzim2000/fluentflyout-unofficial/releases/latest',
				'latest-release.json', '', nil);
		except
			MsgBox('Could not check the current FluentFlyout version. Check your internet connection and try again.' + #13#10 +
				GetExceptionMessage, mbCriticalError, MB_OK);
			Exit;
		end;
		if not LoadStringFromFile(VersionPath, VersionAnsi) then
		begin
			MsgBox('Could not read the version information downloaded from GitHub.', mbCriticalError, MB_OK);
			Exit;
		end;
		Version := Trim(ExtractJsonString(String(VersionAnsi), 'tag_name'));
		if Version = '' then
		begin
			MsgBox('Could not determine the latest FluentFlyout version from GitHub''s response.', mbCriticalError, MB_OK);
			Exit;
		end;

		MsixUrl := 'https://github.com/tanzim2000/fluentflyout-unofficial/releases/download/' + Version + '/FluentFlyout_' + Version + '_' + Arch + '.msix';

		// Step 3b: look up the .msix's expected hash from the published
		// checksum manifest, so a download that got corrupted on the way
		// is caught. Non-fatal if this fails - we proceed without it rather
		// than blocking the install over a missing manifest. This check is
		// about corruption only; whether the file is genuinely ours is
		// decided in step 4 against the built-in certificate.
		SumsPath := TempDir + '\SHA256SUMS.txt';
		MsixHash := '';
		SumsUrl := 'https://github.com/tanzim2000/fluentflyout-unofficial/releases/download/' + Version + '/SHA256SUMS.txt';
		try
			DownloadTemporaryFile(SumsUrl, 'SHA256SUMS.txt', '', nil);
			if LoadStringFromFile(SumsPath, SumsAnsi) then
			begin
				SumsContent := String(SumsAnsi);
				MsixHash := ParseHashForFile(SumsContent, 'FluentFlyout_' + Version + '_' + Arch + '.msix');
			end;
		except
			// Leave the hash as '' - DownloadPage.Add treats that as
			// "skip verification for this file".
		end;

		// Step 3c: download the matching .msix, with Inno's own native
		// download progress page. The certificate is NOT downloaded - it is
		// built into this installer (see the note at the top).
		DownloadPage.Clear;
		DownloadPage.Add(MsixUrl, 'app.msix', MsixHash);
		DownloadPage.Show;
		try
			try
				DownloadPage.Download;
			except
				if DownloadPage.AbortedByUser then
					MsgBox('Download cancelled.', mbInformation, MB_OK)
				else
					MsgBox('Download failed: ' + GetExceptionMessage, mbCriticalError, MB_OK);
				Exit;
			end;
		finally
			DownloadPage.Hide;
		end;

		// Step 4a: unpack the built-in certificate into {tmp}.
		ExtractTemporaryFile('signing.cer');

		// Step 4b: check the .msix is signed by exactly that certificate,
		// and only then trust the certificate.
		//
		// How: an .msix is a zip file, and its signature lives inside it
		// as AppxSignature.p7x - a standard signature blob (PKCS#7) with a
		// 4-byte "PKCX" header in front. The script reads that file
		// straight out of the zip, skips the header, decodes it with .NET's
		// SignedCms class, checks the signature blob is intact, and compares
		// the signer's thumbprint (a certificate's unique fingerprint) with
		// the built-in certificate's. This is used instead of
		// Get-AuthenticodeSignature, which isn't reliable on .msix files in
		// Windows PowerShell 5.1.
		//
		// Whether the signature actually covers the package's contents is
		// checked by Windows itself when Add-AppxPackage runs in step 5;
		// this step adds the missing part - that the signer is US.
		//
		// If anything doesn't match (or the signature can't be read at
		// all), the script exits with code 2 BEFORE touching the
		// certificate store, and the installer stops.
		//
		// Trusted People, not Trusted Root: confirmed by testing that
		// self-signed leaf certs (which is what this project's signing cert
		// is) are only honored by Windows' AppX validator from Trusted
		// People, even when the same cert sitting in Trusted Root gets
		// rejected. Needs admin rights (it changes a machine-wide store),
		// so it runs elevated from Inno's private temp folder.
		TrustScript :=
			'$ErrorActionPreference = ''Stop''' + #13#10 +
			'$cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 ''' + TempDir + '\signing.cer''' + #13#10 +
			'$signer = $null' + #13#10 +
			'try {' + #13#10 +
			'  Add-Type -AssemblyName System.IO.Compression.FileSystem' + #13#10 +
			'  Add-Type -AssemblyName System.Security' + #13#10 +
			'  $zip = [System.IO.Compression.ZipFile]::OpenRead(''' + TempDir + '\app.msix'')' + #13#10 +
			'  try {' + #13#10 +
			'    $entry = $zip.GetEntry(''AppxSignature.p7x'')' + #13#10 +
			'    $stream = $entry.Open()' + #13#10 +
			'    $buffer = New-Object System.IO.MemoryStream' + #13#10 +
			'    $stream.CopyTo($buffer)' + #13#10 +
			'    $stream.Dispose()' + #13#10 +
			'  } finally { $zip.Dispose() }' + #13#10 +
			'  $bytes = $buffer.ToArray()' + #13#10 +
			'  $pkcs7 = New-Object byte[] ($bytes.Length - 4)' + #13#10 +
			'  [Array]::Copy($bytes, 4, $pkcs7, 0, $pkcs7.Length)' + #13#10 +
			'  $cms = New-Object System.Security.Cryptography.Pkcs.SignedCms' + #13#10 +
			'  $cms.Decode($pkcs7)' + #13#10 +
			'  $cms.CheckSignature($true)' + #13#10 +
			'  $signer = $cms.SignerInfos[0].Certificate' + #13#10 +
			'} catch {' + #13#10 +
			'  Write-Host (''Could not read the package signature: '' + $_.Exception.Message)' + #13#10 +
			'}' + #13#10 +
			'if (-not $signer -or $signer.Thumbprint -ne $cert.Thumbprint) {' + #13#10 +
			'  Write-Host ''The downloaded package is NOT signed by this project''''s certificate. Refusing to install it.''' + #13#10 +
			'  exit 2' + #13#10 +
			'}' + #13#10 +
			'Write-Host (''Package signer matches the built-in certificate: '' + $cert.Thumbprint)' + #13#10 +
			'Import-Certificate -FilePath ''' + TempDir + '\signing.cer'' -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null' + #13#10 +
			'exit 0';
		ResultCode := RunScript(TrustScript, TempDir, 'trust.ps1', SW_SHOW, False);
		if ResultCode = 2 then
		begin
			// SuppressibleMsgBox (unlike MsgBox) doesn't block a silent
			// /VERYSILENT run, so automated tests fail fast here instead of
			// waiting on an invisible dialog.
			SuppressibleMsgBox('The downloaded FluentFlyout package is not signed by this project''s certificate, so it was not installed and nothing was trusted.' + #13#10#13#10 +
				'The download may have been tampered with. Please report this at https://github.com/tanzim2000/fluentflyout-unofficial/issues',
				mbCriticalError, MB_OK, IDOK);
			Exit;
		end;

		// Step 5 prep: a shared working folder the signed-in user can use.
		// The non-admin install step can't read Inno's {tmp} (it sits in
		// the admin account's profile), so the .msix and the install
		// script are copied to a fresh folder under ProgramData instead.
		// The folder name includes the current date and time, so every run
		// gets a brand-new folder rather than reusing anything left behind.
		WorkDir := ExpandConstant('{commonappdata}') + '\FluentFlyout-Installer-' + GetDateTimeString('yyyymmddhhnnsszzz', #0, #0);
		if not CreateDir(WorkDir) then
		begin
			MsgBox('Could not create the working folder ' + WorkDir + '.', mbCriticalError, MB_OK);
			Exit;
		end;
		// Grants the built-in Users group (S-1-5-32-545, written as a SID so
		// it works on non-English Windows too) permission to read and write
		// in that folder, so the install step can write its log and the
		// app ID file. Anything placed here still can't harm the system:
		// the install step runs without admin rights, and Windows refuses
		// any .msix that isn't signed by a trusted certificate.
		Exec(ExpandConstant('{sys}\icacls.exe'), '"' + WorkDir + '" /grant *S-1-5-32-545:(OI)(CI)M',
			'', SW_HIDE, ewWaitUntilTerminated, ResultCode);
		Log('icacls finished with exit code ' + IntToStr(ResultCode));
		if not FileCopy(TempDir + '\app.msix', WorkDir + '\app.msix', False) then
		begin
			MsgBox('Could not copy the downloaded package to ' + WorkDir + '.', mbCriticalError, MB_OK);
			DelTree(WorkDir, True, True, True);
			Exit;
		end;
		AppIdPath := WorkDir + '\appid.txt';
		ScriptLogPath := WorkDir + '\install-script-log.txt';

		// Step 5: install, then resolve the launch AppID so the "Launch
		// FluentFlyout" checkbox on the Finish page works. MSIX apps
		// don't have a fixed .exe path to launch directly, so we build
		// shell:appsFolder\<PackageFamilyName>!<AppId> from the installed
		// package's own manifest - not from Get-StartApps, since that
		// reads Windows' Start Menu index, which can lag behind
		// Add-AppxPackage actually finishing.
		//
		// Runs as the signed-in user, not as admin - see the note at the
		// top. That also means Get-AppxPackage below looks in the right
		// account.
		//
		// A running instance is stopped first: FluentFlyout runs
		// persistently in the tray, and re-running this installer to
		// upgrade over a live instance otherwise fails with HRESULT
		// 0x80073D02 ("resources it modifies are currently in use"),
		// since AppX cannot replace files still locked by the running
		// process.
		//
		// IMPORTANT - which processes get stopped: only processes that
		// run from inside the Windows app folder (...\WindowsApps\...).
		// Filtering by name alone ('*FluentFlyout*') is NOT safe,
		// because this installer's own processes are also named
		// FluentFlyout_Installer (the .exe, plus the temporary copy
		// Inno runs from, FluentFlyout_Installer.tmp). A name-only filter
		// made the installer kill itself halfway through installing
		// (exit code -1, no log lines after the download). Installed MSIX
		// apps always live under WindowsApps, and this installer never
		// does, so the path check can only ever match the real app.
		// (The path check only works in 64-bit PowerShell - see RunScript.)
		//
		// Each step writes a line to install-script-log.txt, which is then
		// copied into the setup log, so a failure here is no longer silent.
		InstallScript :=
			'$log = ''' + ScriptLogPath + '''' + #13#10 +
			'function Write-Log($msg) { Add-Content -LiteralPath $log -Value $msg }' + #13#10 +
			'Write-Log (''Running as: '' + [Environment]::UserDomainName + ''\'' + [Environment]::UserName)' + #13#10 +
			'Write-Log (''PowerShell is 64-bit: '' + [Environment]::Is64BitProcess)' + #13#10 +
			'$running = @(Get-Process -Name ''*FluentFlyout*'' -ErrorAction SilentlyContinue | Where-Object { $_.Path -like ''*\WindowsApps\*'' })' + #13#10 +
			'Write-Log (''Running app processes found: '' + $running.Count)' + #13#10 +
			'foreach ($p in $running) {' + #13#10 +
			'  try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; Write-Log (''Stopped '' + $p.ProcessName + '' (PID '' + $p.Id + '')'') }' + #13#10 +
			'  catch { Write-Log (''Could not stop '' + $p.ProcessName + '': '' + $_.Exception.Message) }' + #13#10 +
			'}' + #13#10 +
			'Start-Sleep -Seconds 2' + #13#10 +
			'try { Add-AppxPackage -Path ''' + WorkDir + '\app.msix'' -ErrorAction Stop; Write-Log ''Add-AppxPackage succeeded'' }' + #13#10 +
			'catch { Write-Log (''Add-AppxPackage FAILED: '' + $_.Exception.Message) }' + #13#10 +
			'$pkg = Get-AppxPackage | Where-Object { $_.Name -like ''*FluentFlyout*'' } | Select-Object -First 1' + #13#10 +
			'if ($pkg) {' + #13#10 +
			'  Write-Log (''Installed package: '' + $pkg.PackageFullName)' + #13#10 +
			'  $manifest = Get-AppxPackageManifest -Package $pkg.PackageFullName' + #13#10 +
			'  $appId = $manifest.Package.Applications.Application.Id' + #13#10 +
			'  if ($appId) { Set-Content -Path ''' + AppIdPath + ''' -Value ($pkg.PackageFamilyName + ''!'' + $appId) -NoNewline }' + #13#10 +
			'} else { Write-Log ''No FluentFlyout package found after install'' }';
		ResultCode := RunScript(InstallScript, WorkDir, 'install.ps1', SW_SHOW, True);
		CopyFileToSetupLog(ScriptLogPath);

		if LoadStringFromFile(AppIdPath, AppIdAnsi) then
			AppLaunchID := String(AppIdAnsi)
		else
			AppLaunchID := '';

		// Step 6: clean up. Inno automatically wipes {tmp} once Setup
		// finishes, so this removes the few files written there directly,
		// plus the whole ProgramData working folder, which Inno does NOT
		// clean up on its own.
		DeleteFile(VersionPath);
		DeleteFile(SumsPath);
		DelTree(WorkDir, True, True, True);
	end;
end;
