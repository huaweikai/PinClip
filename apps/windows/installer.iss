; PinClip Windows x64 Installer (Inno Setup 6)
#ifndef RepoRoot
  #define RepoRoot "..\.."
#endif
#ifndef AppVersion
  #define private _VerFile FileOpen(RepoRoot + "\VERSION")
  #define AppVersion Trim(FileRead(_VerFile))
  #expr FileClose(_VerFile)
#endif
#ifndef SourceDir
  #define SourceDir "dist\PinClip-" + AppVersion + "-windows-x64"
#endif
#ifndef OutputDir
  #define OutputDir "dist"
#endif

[Setup]
AppId={{7F4B6C3E-2B55-4B1D-8E5D-92A1E2F4C8B1}
AppName=PinClip
AppVersion={#AppVersion}
AppVerName=PinClip {#AppVersion}
AppPublisher=PinClip
DefaultDirName={autopf}\PinClip
DefaultGroupName=PinClip
DisableProgramGroupPage=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputDir={#OutputDir}
OutputBaseFilename=PinClip-{#AppVersion}-windows-x64-setup
SetupIconFile={#RepoRoot}\shared\icons\app\icon.ico
UninstallDisplayIcon={app}\PinClip.exe
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
CloseApplications=force
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked
Name: "autostart"; Description: "Launch PinClip automatically at Windows login"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\PinClip"; Filename: "{app}\PinClip.exe"
Name: "{autodesktop}\PinClip"; Filename: "{app}\PinClip.exe"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "PinClip"; ValueData: """{app}\PinClip.exe"""; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\PinClip.exe"; Description: "{cm:LaunchProgram,PinClip}"; Flags: nowait postinstall skipifsilent
