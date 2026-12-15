!macro NSIS_HOOK_PREINSTALL
  nsExec::ExecToLog 'sc stop RemoteDeskService'
  Sleep 800
  nsExec::ExecToLog 'taskkill /F /IM RemoteDesk.exe'
  nsExec::ExecToLog 'taskkill /F /IM remote-client.exe'
  Sleep 400
!macroend

!macro NSIS_HOOK_POSTINSTALL
  ; Automatically restart the service if it was previously installed
  nsExec::ExecToLog 'sc start RemoteDeskService'
!macroend

!macro NSIS_HOOK_PREUNINSTALL
  nsExec::ExecToLog 'sc stop RemoteDeskService'
  Sleep 600
  nsExec::ExecToLog 'sc delete RemoteDeskService'
  nsExec::ExecToLog 'taskkill /F /IM RemoteDesk.exe'
  nsExec::ExecToLog 'taskkill /F /IM remote-client.exe'
  Sleep 400
!macroend
