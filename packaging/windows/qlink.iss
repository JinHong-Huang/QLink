#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
#ifndef SourceDir
  #define SourceDir "..\..\dist\staging-windows-amd64"
#endif
#ifndef OutputDir
  #define OutputDir "..\..\dist"
#endif

[Setup]
AppId={{8E9F4D2A-7B1C-4E3A-9D5F-2A8C6E4B1F90}
AppName=QLink
AppVersion={#AppVersion}
AppVerName=QLink {#AppVersion}
AppPublisher=QLink
DefaultDirName={autopf}\QLink
DefaultGroupName=QLink
DisableProgramGroupPage=yes
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir={#OutputDir}
OutputBaseFilename=qlink-desktop-{#AppVersion}-windows-amd64-setup
SetupIconFile=..\..\apps\flutter_ui\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\qlink_ui.exe
UninstallDisplayName=QLink
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\QLink"; Filename: "{app}\qlink_ui.exe"; WorkingDir: "{app}"; IconFilename: "{app}\qlink_ui.exe"
Name: "{group}\{cm:UninstallProgram,QLink}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\QLink"; Filename: "{app}\qlink_ui.exe"; WorkingDir: "{app}"; IconFilename: "{app}\qlink_ui.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\qlink_ui.exe"; Description: "{cm:LaunchProgram,QLink}"; Flags: nowait postinstall skipifsilent
