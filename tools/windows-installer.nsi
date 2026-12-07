Unicode true
!include "MUI2.nsh"
!include "x64.nsh"
!include "FileFunc.nsh"
!include "nsDialogs.nsh"
!define App "zero fish inner transfer"
!define Exe "zero_fish_inner_transfer.exe"
!define Key "Software\Microsoft\Windows\CurrentVersion\Uninstall\ZeroFishInnerTransfer"
!define RunKey "Software\Microsoft\Windows\CurrentVersion\Run"
!define DefaultData "$APPDATA\io.zeroinnerchat\zero_inner_chat"
Name "${App}"
OutFile "${Stage}\zero-fish-installer.exe"
VIProductVersion "${Numeric}"
VIAddVersionKey /LANG=1033 "ProductName" "${App}"
VIAddVersionKey /LANG=1033 "FileDescription" "${App} installer"
VIAddVersionKey /LANG=1033 "FileVersion" "${Version}"
VIAddVersionKey /LANG=1033 "LegalCopyright" "Copyright 2026 io.zeroinnerchat"
InstallDir "$LOCALAPPDATA\Programs\${App}"
InstallDirRegKey HKCU "${Key}" "InstallLocation"
RequestExecutionLevel user
!define MUI_ICON "..\windows\runner\resources\app_icon.ico"
!define MUI_UNICON "..\windows\runner\resources\app_icon.ico"
Var DataDir
Var PreviousDir
Var DesktopOption
Var MenuOption
Var StartupOption
Var DesktopCheck
Var MenuCheck
Var StartupCheck

!define MUI_PAGE_CUSTOMFUNCTION_LEAVE CheckInstallDir
!insertmacro MUI_PAGE_DIRECTORY
!define MUI_DIRECTORYPAGE_VARIABLE $DataDir
!define MUI_DIRECTORYPAGE_TEXT_TOP "默认位置沿用已有身份、配对、设置和接收位置。选择新的数据根目录后，配置和历史存入 profile，收到的文件默认存入 received。选择空目录会创建新身份；原数据保留在原处。"
!define MUI_PAGE_HEADER_TEXT "选择数据目录"
!define MUI_PAGE_HEADER_SUBTEXT "选择用于保存应用数据的位置。"
!define MUI_DIRECTORYPAGE_TEXT_DESTINATION "数据目录"
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE CheckPaths
!insertmacro MUI_PAGE_DIRECTORY
Page custom OptionsPage SaveOptions
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

Function OptionsPage
  !insertmacro MUI_HEADER_TEXT "快捷方式与启动" "选择打开程序的入口和登录后的启动方式。"
  nsDialogs::Create 1018
  Pop $0
  ${If} $0 == error
    Abort
  ${EndIf}
  ${NSD_CreateCheckbox} 0 6u 100% 14u "创建桌面快捷方式"
  Pop $DesktopCheck
  ${NSD_SetState} $DesktopCheck $DesktopOption
  ${NSD_CreateCheckbox} 0 30u 100% 14u "创建开始菜单快捷方式"
  Pop $MenuCheck
  ${NSD_SetState} $MenuCheck $MenuOption
  ${NSD_CreateCheckbox} 0 54u 100% 14u "登录 Windows 后自动在后台启动"
  Pop $StartupCheck
  ${NSD_SetState} $StartupCheck $StartupOption
  ${NSD_CreateLabel} 0 82u 100% 32u "关闭主窗口后仍可接收传输。在通知区域单击图标可打开窗口，右键选择「退出」可结束程序。"
  Pop $0
  nsDialogs::Show
FunctionEnd

Function SaveOptions
  ${NSD_GetState} $DesktopCheck $DesktopOption
  ${NSD_GetState} $MenuCheck $MenuOption
  ${NSD_GetState} $StartupCheck $StartupOption
FunctionEnd

Function CheckInstallDir
  System::Call 'kernel32::GetFullPathNameW(w "$INSTDIR", i ${NSIS_MAX_STRLEN}, w .r0, p 0) i.r1'
  ${If} $1 == 0
  ${OrIf} $1 >= ${NSIS_MAX_STRLEN}
    MessageBox MB_OK|MB_ICONSTOP "程序路径无效或太长。" /SD IDOK
    Abort
  ${EndIf}
  StrCpy $INSTDIR $0
  ${GetRoot} "$INSTDIR" $0
  ${If} $INSTDIR == "$0\"
  ${OrIf} $INSTDIR == "$0"
    MessageBox MB_OK|MB_ICONSTOP "请选择专用的程序文件夹。当前路径：$INSTDIR" /SD IDOK
    Abort
  ${EndIf}
  ${If} $PreviousDir != ""
  ${AndIf} $PreviousDir != $INSTDIR
    MessageBox MB_OK|MB_ICONSTOP "要移动已安装的程序，请先卸载旧版本。卸载会保留数据。" /SD IDOK
    Abort
  ${EndIf}
FunctionEnd

Function CheckPaths
  Call CheckInstallDir
  System::Call 'kernel32::GetFullPathNameW(w "$DataDir", i ${NSIS_MAX_STRLEN}, w .r0, p 0) i.r1'
  ${If} $1 == 0
  ${OrIf} $1 >= ${NSIS_MAX_STRLEN}
    MessageBox MB_OK|MB_ICONSTOP "数据路径无效或太长。" /SD IDOK
    Abort
  ${EndIf}
  StrCpy $DataDir $0
  System::Call 'shlwapi::PathIsPrefixW(w "$INSTDIR", w "$DataDir") i.r0'
  System::Call 'shlwapi::PathIsPrefixW(w "$DataDir", w "$INSTDIR") i.r1'
  ${If} $0 != 0
  ${OrIf} $1 != 0
    MessageBox MB_OK|MB_ICONSTOP "程序目录和数据目录需要分别选择，且不能互相包含。" /SD IDOK
    Abort
  ${EndIf}
FunctionEnd

!macro CheckClosed
  FindWindow $0 "ZERO_INNER_CHAT_WINDOW"
  ${If} $0 != 0
    MessageBox MB_OK|MB_ICONSTOP "请先在通知区域右键选择「退出」，再运行安装或卸载程序。" /SD IDOK
    Abort
  ${EndIf}
!macroend

Section "程序文件" Core
  SectionIn RO
  Call CheckPaths
  !insertmacro CheckClosed
  ClearErrors
  CreateDirectory "$DataDir"
  GetTempFileName $0 "$DataDir"
  ${If} ${Errors}
    MessageBox MB_OK|MB_ICONSTOP "无法写入数据目录，请选择当前账号有权限的位置。" /SD IDOK
    Abort
  ${EndIf}
  Delete "$0"
  SetOutPath "$INSTDIR"
  ; Keep matching, versioned VC runtime binaries in place during upgrades.
  SetOverwrite ifdiff
  File "${Stage}\payload\msvcp140.dll"
  File "${Stage}\payload\vcruntime140.dll"
  File "${Stage}\payload\vcruntime140_1.dll"
  SetOverwrite on
  File /r /x msvcp140.dll /x vcruntime140.dll /x vcruntime140_1.dll "${Stage}\payload\*"
  ClearErrors
  ${If} $DataDir == "${DefaultData}"
    Delete "$INSTDIR\data-root.txt"
    IfFileExists "$INSTDIR\data-root.txt" pointerError pointerDone
  ${Else}
    FileOpen $0 "$INSTDIR\data-root.txt" w
    IfErrors pointerError
    FileWriteUTF16LE /BOM $0 "$DataDir"
    FileClose $0
    IfErrors pointerError pointerDone
  ${EndIf}
  pointerError:
    MessageBox MB_OK|MB_ICONSTOP "无法保存数据目录设置。" /SD IDOK
    Abort
  pointerDone:
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  WriteRegStr HKCU "${Key}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${Key}" "DataRoot" "$DataDir"
  WriteRegStr HKCU "${Key}" "DisplayName" "${App}"
  WriteRegStr HKCU "${Key}" "DisplayVersion" "${Version}"
  WriteRegStr HKCU "${Key}" "DisplayIcon" "$INSTDIR\${Exe}"
  WriteRegStr HKCU "${Key}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  ${If} $DesktopOption == ${BST_CHECKED}
    ClearErrors
    CreateShortcut "$DESKTOP\${App}.lnk" "$INSTDIR\${Exe}"
    IfErrors optionsError
  ${Else}
    Delete "$DESKTOP\${App}.lnk"
  ${EndIf}
  ${If} $MenuOption == ${BST_CHECKED}
    ClearErrors
    CreateShortcut "$SMPROGRAMS\${App}.lnk" "$INSTDIR\${Exe}"
    IfErrors optionsError
  ${Else}
    Delete "$SMPROGRAMS\${App}.lnk"
  ${EndIf}
  ${If} $StartupOption == ${BST_CHECKED}
    ClearErrors
    WriteRegStr HKCU "${RunKey}" "ZeroFishInnerTransfer" '"$INSTDIR\${Exe}" --background'
    IfErrors optionsError
  ${Else}
    DeleteRegValue HKCU "${RunKey}" "ZeroFishInnerTransfer"
  ${EndIf}
  Goto optionsDone
  optionsError:
    MessageBox MB_OK|MB_ICONSTOP "无法保存选定的快捷方式或登录启动项，请检查当前用户权限后重试。" /SD IDOK
    Abort
  optionsDone:
SectionEnd

Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "此程序需要 64 位 Windows。" /SD IDOK
    Abort
  ${EndIf}
  !insertmacro CheckClosed
  ReadRegStr $PreviousDir HKCU "${Key}" "DisplayIcon"
  ${If} $PreviousDir != ""
    ${GetParent} "$PreviousDir" $PreviousDir
  ${EndIf}
  StrCpy $DesktopOption ${BST_CHECKED}
  StrCpy $MenuOption ${BST_CHECKED}
  StrCpy $StartupOption ${BST_UNCHECKED}
  ReadRegStr $DataDir HKCU "${Key}" "DataRoot"
  ${If} $DataDir == ""
    StrCpy $DataDir "${DefaultData}"
  ${Else}
    ${IfNot} ${FileExists} "$DESKTOP\${App}.lnk"
      StrCpy $DesktopOption ${BST_UNCHECKED}
    ${EndIf}
    ${IfNot} ${FileExists} "$SMPROGRAMS\${App}.lnk"
      StrCpy $MenuOption ${BST_UNCHECKED}
    ${EndIf}
  ${EndIf}
  ReadRegStr $0 HKCU "${RunKey}" "ZeroFishInnerTransfer"
  ${If} $0 != ""
    StrCpy $StartupOption ${BST_CHECKED}
  ${EndIf}
FunctionEnd

Section "Uninstall"
  !insertmacro CheckClosed
  !include "${Stage}\remove.nsh"
  Delete "$DESKTOP\${App}.lnk"
  Delete "$SMPROGRAMS\${App}.lnk"
  DeleteRegValue HKCU "${RunKey}" "ZeroFishInnerTransfer"
  Delete "$INSTDIR\data-root.txt"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  DeleteRegKey HKCU "${Key}"
SectionEnd
