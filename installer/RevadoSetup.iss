; Revado Setup: the Windows wizard around scripts\Install-Revado.ps1.
; Build: iscc /DAppVersion=1.2.3 installer\RevadoSetup.iss   (CI does this on a version tag)
; The wizard copies the scripts, reads the hardware, asks for the setup code and the optional parts,
; then runs Install-Revado.ps1 -Mode Apply in a visible window so the person sees each step.

#ifndef AppVersion
  #define AppVersion "0.0.0-dev"
#endif

[Setup]
AppId={{6C1B7F0E-4E7B-4C55-9B7A-2E5D0C1A9F31}
AppName=Revado Setup
AppVersion={#AppVersion}
AppPublisher=Revado
AppPublisherURL=https://www.revado.ai
AppSupportURL=https://www.revado.ai/downloads
DefaultDirName={commonpf}\Revado\Setup
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir=..\dist
OutputBaseFilename=RevadoSetup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
InfoBeforeFile=WHAT-THIS-INSTALLS.txt
UninstallDisplayName=Revado Setup (setup files only)
SetupLogging=yes

[Files]
Source: "..\scripts\Install-Revado.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\scripts\Detect-Hardware.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\scripts\watchdog.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\config\profiles.json"; DestDir: "{app}"; Flags: ignoreversion

[Tasks]
Name: "remote"; Description: "Remote access for Revado support (RustDesk, Tailscale, SSH)"
Name: "model"; Description: "Local AI model (sized to this computer)"
Name: "watchdog"; Description: "Watchdog: restart what stops, every 5 minutes"
Name: "autologon"; Description: "Sign this Windows account in automatically after a restart"

[Run]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; \
  Parameters: "-NoProfile -ExecutionPolicy Bypass -NoExit -File ""{app}\Install-Revado.ps1"" -Mode Apply -Only {code:StepList} {code:CodeArg}"; \
  StatusMsg: "Setting up this computer for Revado. A window shows each step; it can take a while if a model downloads."; \
  Flags: waituntilterminated

[Code]
var
  CodePage: TInputQueryWizardPage;
  HwPage: TOutputMsgWizardPage;
  HwText: String;

function ReadHardware(): String;
var
  Tmp, Json: AnsiString;
  Rc: Integer;
begin
  Result := 'Could not read the hardware. Setup will choose when it runs.';
  ExtractTemporaryFile('Detect-Hardware.ps1');
  ExtractTemporaryFile('profiles.json');
  Tmp := ExpandConstant('{tmp}\hardware.json');
  if Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
          '-NoProfile -ExecutionPolicy Bypass -Command "& ''' + ExpandConstant('{tmp}\Detect-Hardware.ps1') +
          ''' -ProfilesPath ''' + ExpandConstant('{tmp}\profiles.json') + ''' | Out-File -Encoding ascii ''' + Tmp + '''"',
          '', SW_HIDE, ewWaitUntilTerminated, Rc) and LoadStringFromFile(Tmp, Json) then
    Result := 'Hardware reading (Revado uses this to size the local model):' + #13#10#13#10 + String(Json);
end;

procedure InitializeWizard();
begin
  HwText := ReadHardware();
  HwPage := CreateOutputMsgPage(wpInfoBefore, 'This computer', 'What setup found',
    HwText + #13#10#13#10 + 'On the next pages: your setup code, then the optional parts.');
  CodePage := CreateInputQueryPage(HwPage.ID, 'Setup code',
    'Connect this computer to your Revado account',
    'Enter the setup code Revado gave you (it looks like yourpractice-7K3M-Q9TX-B2HD and works once). ' +
    'It connects this computer to your practice''s Revado and adds Revado''s access keys. ' +
    'Leave it empty to install everything now and connect later.');
  CodePage.Add('Setup code:', False);
end;

function StepList(Param: String): String;
begin
  Result := 'preflight,folders,shell-history,power,updates,chrome,python,antivirus';
  if WizardIsTaskSelected('remote') then Result := Result + ',tailscale,rustdesk,ssh,agekey';
  if WizardIsTaskSelected('model') then Result := Result + ',ollama';
  if WizardIsTaskSelected('watchdog') then Result := Result + ',watchdog';
  if WizardIsTaskSelected('autologon') then Result := Result + ',autologon';
end;

function CodeArg(Param: String): String;
var
  C: String;
  I: Integer;
begin
  Result := '';
  C := Trim(CodePage.Values[0]);
  // Keep letters, digits and dashes only; the value lands on a command line.
  for I := Length(C) downto 1 do
    if Pos(C[I], 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-') = 0 then Delete(C, I, 1);
  if C <> '' then Result := '-SetupCode ' + C;
end;
