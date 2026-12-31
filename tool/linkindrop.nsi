Unicode true
!include "MUI2.nsh"
!include "FileFunc.nsh"

Name "LinkInDrop"
OutFile "${OUTPUT_FILE}"
InstallDir "$LOCALAPPDATA\Programs\LinkInDrop"
RequestExecutionLevel user
!define MUI_ICON "..\assets\icons\tray.ico"
!define MUI_UNICON "..\assets\icons\tray.ico"
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

Var InstallerLock
Var Stage
Var Problem
Var PreviousRun
Var RestartPrevious

Function .onInit
  StrCpy $INSTDIR "$LOCALAPPDATA\Programs\LinkInDrop"
  SetRegView 64
  System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\LinkInDropInstaller") p .s ?e'
  Pop $0
  Pop $InstallerLock
  ${If} $InstallerLock == 0
  ${OrIf} $0 == 183
    MessageBox MB_OK|MB_ICONSTOP "LinkInDrop setup is already running."
    SetErrorLevel 1
    Abort
  ${EndIf}

  ${GetParameters} $0
  ClearErrors
  ${GetOptions} $0 "/UPDATEPID=" $1
  ${IfNot} ${Errors}
    System::Call 'kernel32::OpenProcess(i 0x100000, i 0, i r1) p .r2 ?e'
    Pop $4
    ${If} $2 == 0
      ${If} $4 != 87
        MessageBox MB_OK|MB_ICONSTOP "Setup could not wait for LinkInDrop. Close it and run setup again."
        SetErrorLevel 1
        Abort
      ${EndIf}
    ${Else}
      System::Call 'kernel32::WaitForSingleObject(p r2, i 120000) i .r3'
      System::Call 'kernel32::CloseHandle(p r2)'
      ${If} $3 != 0
        MessageBox MB_OK|MB_ICONSTOP "LinkInDrop is still running. Close it and run setup again."
        SetErrorLevel 1
        Abort
      ${EndIf}
    ${EndIf}
    StrCpy $RestartPrevious 1
  ${EndIf}

  FindWindow $0 "FLUTTER_RUNNER_WIN32_WINDOW" "LinkInDrop"
  ${If} $0 != 0
    MessageBox MB_OK|MB_ICONSTOP "LinkInDrop is still running. Choose Quit in the system tray and run setup again."
    SetErrorLevel 1
    Abort
  ${EndIf}
FunctionEnd

Section
  StrCpy $Problem "Setup could not prepare the installation directory."
  ClearErrors
  CreateDirectory "$INSTDIR"
  IfErrors failed
  SetOutPath "$INSTDIR"
  IfErrors failed

  StrCpy $Problem "Setup could not recover the previous LinkInDrop installation."
  IfFileExists "$INSTDIR\previous\linkindrop-installed" 0 recovered
  IfFileExists "$INSTDIR\app\*.*" recovered
  ClearErrors
  Rename "$INSTDIR\previous" "$INSTDIR\app"
  IfErrors failed

  recovered:
  StrCpy $Problem "Setup could not unpack LinkInDrop."
  ClearErrors
  GetTempFileName $Stage "$INSTDIR"
  IfErrors failed
  Delete "$Stage"
  IfErrors failed
  SetOutPath "$Stage"
  IfErrors failed
  SetOverwrite try
  ClearErrors
  File /r "${BUNDLE_DIR}\*"
  IfErrors failed
  IfFileExists "$Stage\LinkInDrop.exe" 0 failed
  FileOpen $0 "$Stage\linkindrop-installed" w
  IfErrors failed
  FileClose $0
  ClearErrors
  WriteUninstaller "$Stage\Uninstall.exe"
  IfErrors failed
  SetOutPath "$INSTDIR"
  IfErrors failed

  StrCpy $Problem "Setup could not replace LinkInDrop. Close the app from the tray and run setup again."
  IfFileExists "$INSTDIR\app\*.*" 0 activate
  IfFileExists "$INSTDIR\app\linkindrop-installed" 0 failed
  IfFileExists "$INSTDIR\previous\*.*" 0 move_old
  IfFileExists "$INSTDIR\previous\linkindrop-installed" 0 failed
  ClearErrors
  RMDir /r "$INSTDIR\previous"
  IfErrors failed
  move_old:
  ClearErrors
  Rename "$INSTDIR\app" "$INSTDIR\previous"
  IfErrors failed

  activate:
  ClearErrors
  Rename "$Stage" "$INSTDIR\app"
  IfErrors rollback
  StrCpy $RestartPrevious 0
  SetOutPath "$INSTDIR\app"
  ReadRegStr $PreviousRun HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "LinkInDrop"
  ${If} $PreviousRun != ""
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "LinkInDrop" '"$INSTDIR\app\LinkInDrop.exe" --autostart'
  ${EndIf}
  ClearErrors
  Exec '"$INSTDIR\app\LinkInDrop.exe"'
  IfErrors start_failed
  CreateShortcut "$SMPROGRAMS\LinkInDrop.lnk" "$INSTDIR\app\LinkInDrop.exe"
  CreateShortcut "$DESKTOP\LinkInDrop.lnk" "$INSTDIR\app\LinkInDrop.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\LinkInDrop" "DisplayName" "LinkInDrop"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\LinkInDrop" "UninstallString" '"$INSTDIR\app\Uninstall.exe"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\LinkInDrop" "DisplayIcon" "$INSTDIR\app\LinkInDrop.exe"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\LinkInDrop" "DisplayVersion" "${VERSION}"
  Goto done

  start_failed:
  StrCpy $Problem "Setup could not start the new LinkInDrop."
  ${If} $PreviousRun != ""
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "LinkInDrop" "$PreviousRun"
  ${EndIf}
  SetOutPath "$INSTDIR"
  ClearErrors
  Rename "$INSTDIR\app" "$Stage"
  IfErrors failed
  rollback:
  IfFileExists "$INSTDIR\previous\linkindrop-installed" 0 failed
  ClearErrors
  Rename "$INSTDIR\previous" "$INSTDIR\app"
  IfErrors failed
  StrCpy $RestartPrevious 1

  failed:
  SetOutPath "$TEMP"
  ${If} $Stage != ""
    RMDir /r "$Stage"
    Delete "$Stage"
  ${EndIf}
  ${If} $RestartPrevious == 1
    FindWindow $0 "FLUTTER_RUNNER_WIN32_WINDOW" "LinkInDrop"
    ${If} $0 == 0
    ${AndIf} ${FileExists} "$INSTDIR\app\linkindrop-installed"
      SetOutPath "$INSTDIR\app"
      Exec '"$INSTDIR\app\LinkInDrop.exe"'
    ${EndIf}
  ${EndIf}
  MessageBox MB_OK|MB_ICONSTOP "$Problem"
  SetErrorLevel 1
  Abort

  done:
SectionEnd

Section "Uninstall"
  StrCpy $INSTDIR "$LOCALAPPDATA\Programs\LinkInDrop"
  SetRegView 64
  SetOutPath "$TEMP"
  FindWindow $0 "FLUTTER_RUNNER_WIN32_WINDOW" "LinkInDrop"
  StrCmp $0 0 0 uninstall_failed
  IfFileExists "$INSTDIR\app\linkindrop-installed" 0 uninstall_failed
  ClearErrors
  RMDir /r "$INSTDIR\app"
  IfErrors uninstall_failed
  IfFileExists "$INSTDIR\previous\linkindrop-installed" 0 uninstall_shortcuts
  RMDir /r "$INSTDIR\previous"
  uninstall_shortcuts:
  ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "LinkInDrop"
  ${If} $0 == "$INSTDIR\app\LinkInDrop.exe"
  ${OrIf} $0 == '"$INSTDIR\app\LinkInDrop.exe" --autostart'
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "LinkInDrop"
  ${EndIf}
  Delete "$SMPROGRAMS\LinkInDrop.lnk"
  Delete "$DESKTOP\LinkInDrop.lnk"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\LinkInDrop"
  RMDir "$INSTDIR"
  Goto uninstall_done
  uninstall_failed:
  MessageBox MB_OK|MB_ICONSTOP "Close LinkInDrop from the tray and run the uninstaller again."
  SetErrorLevel 1
  Abort
  uninstall_done:
SectionEnd
