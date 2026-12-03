; ============================================================================
; btScreen Windows 10/11 Standard Installer Script (Inno Setup 6)
; ============================================================================
; Features:
; - Custom installation directory picker (remembers previous path on upgrades)
; - Per-user default (%LocalAppData%\Programs\btScreen, zero UAC prompt) with
;   optional system-wide install (C:\Program Files\btScreen) via install dialog
; - Fixed executable name (`btScreen.exe`) with embedded icon & DPI manifest
; - Graceful auto-close & restart of running system-tray instance on upgrade
; - Optional desktop shortcut & launch-at-login (`--minimized`) startup task
; - Clean Windows Settings / Control Panel uninstall (removes startup entry)
; ============================================================================

#ifndef MyAppVersion
  #define MyAppVersion "1.4.0"
#endif

#ifndef MyNumericVersion
  #define MyNumericVersion "1.4.0.0"
#endif

#ifndef MyAppExeSource
  #define MyAppExeSource "..\target\release\btScreen-WinAgent.exe"
#endif

#ifndef MyOutputDir
  #define MyOutputDir "..\..\build\dist"
#endif

#define MyAppName "btScreen"
#define MyAppPublisher "btScreen"
#define MyAppURL "https://github.com/redPeak5421/btScreen"
#define MyAppExeName "btScreen.exe"

[Setup]
AppId={{8F5E3B4A-7C91-4B8E-A123-7B5C2E9D1401}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppVerName={#MyAppName} {#MyAppVersion}
AppPublisher={#MyAppPublisher}
AppPublisherURL={#MyAppURL}
AppSupportURL={#MyAppURL}/issues
AppUpdatesURL={#MyAppURL}/releases
VersionInfoVersion={#MyNumericVersion}
VersionInfoProductName={#MyAppName}
VersionInfoProductTextVersion={#MyAppVersion}
VersionInfoDescription=btScreen Windows Installer

; Allow per-user install without admin by default, or all-users install if chosen
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

; Always let the user pick / customize the installation directory
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableDirPage=no
UsePreviousAppDir=yes
DisableProgramGroupPage=yes
AllowNoIcons=yes

; Running instance detection & graceful auto-close for seamless upgrades
AppMutex=btScreen_WinAgent_SingleInstance
CloseApplications=force
CloseApplicationsFilter=*.exe
RestartApplications=yes

; Branding & Modern Wizard UI
SetupIconFile=..\assets\btScreen.ico
UninstallDisplayIcon={app}\{#MyAppExeName}
UninstallDisplayName={#MyAppName} {#MyAppVersion}
WizardStyle=modern
WizardSizePercent=110

; High-ratio compression & output path
Compression=lzma2/ultra64
SolidCompression=yes
OutputDir={#MyOutputDir}
OutputBaseFilename=btScreen-Setup-{#MyAppVersion}-windows-x64

[Languages]
#if FileExists(CompilerPath + "Languages\ChineseSimplified.isl")
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"
#endif
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式 (Create a desktop shortcut)"; GroupDescription: "附加选项 (Additional options):"; Flags: checkedonce
Name: "autostart"; Description: "开机自动启动并静默驻留系统托盘 (Start minimized in tray at Windows login)"; GroupDescription: "附加选项 (Additional options):"; Flags: unchecked

[Files]
Source: "{#MyAppExeSource}"; DestDir: "{app}"; DestName: "{#MyAppExeName}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "btScreen"; ValueData: """{app}\{#MyAppExeName}"" --minimized"; Flags: uninsdeletevalue; Tasks: autostart

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "立即启动 {#MyAppName} (Launch {#MyAppName})"; Flags: nowait postinstall skipifsilent

[Code]
procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    { Ensure any in-app enabled autostart registry value is also cleanly removed on uninstall }
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'btScreen');
  end;
end;
