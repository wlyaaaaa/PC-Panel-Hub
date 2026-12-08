' Hidden launcher for the TURZX SideScreen scheduled task.
Dim fso, shell, here, toolsRoot, root, port, intervalMs, hybridRefresh, i, arg, command, exitCode

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

here = fso.GetParentFolderName(WScript.ScriptFullName)
toolsRoot = fso.GetParentFolderName(here)
root = fso.GetParentFolderName(toolsRoot)
port = ""
intervalMs = "3000"
hybridRefresh = False

i = 0
Do While i < WScript.Arguments.Count
    arg = LCase(WScript.Arguments(i))
    Select Case arg
        Case "-root"
            i = i + 1
            If i >= WScript.Arguments.Count Then WScript.Quit 2
            root = WScript.Arguments(i)
        Case "-port"
            i = i + 1
            If i >= WScript.Arguments.Count Then WScript.Quit 2
            port = WScript.Arguments(i)
        Case "-intervalms"
            i = i + 1
            If i >= WScript.Arguments.Count Then WScript.Quit 2
            intervalMs = WScript.Arguments(i)
        Case "-hybridrefresh"
            hybridRefresh = True
        Case "-nohybridrefresh"
            hybridRefresh = False
        Case Else
            WScript.Echo "Unsupported TURZX watchdog argument: " & WScript.Arguments(i)
            WScript.Quit 2
    End Select
    i = i + 1
Loop

' The logon trigger also fires for the computer MCP's AI background desktop, a
' loopback RDP session (client name = this computer) that is logged off after
' use. Skip it; the screen belongs to the owner's session.
If InAiChildSession() Then WScript.Quit 0

shell.CurrentDirectory = here
command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & here & "\StartSideScreenWatchdog.ps1"" -Root """ & root & """ -IntervalMs " & intervalMs
If Len(port) > 0 Then command = command & " -Port """ & port & """"
If hybridRefresh Then command = command & " -HybridRefresh -PollSeconds 1"
' Keep recovery in the existing task launcher: Task Scheduler may record a
' nonzero process exit as a completed action without applying RestartOnFailure.
' Run waits for the sole watchdog to exit before another one can be created.
' A normal exit (including a duplicate owner) remains final.
Do
    exitCode = shell.Run(command, 0, True)
    If exitCode = 0 Then Exit Do
    WScript.Sleep 30000
Loop
WScript.Quit 0

' The computer MCP's AI background desktop is a loopback RDP session whose client
' name is this computer. Windows runs logon tasks there too and logs it off after
' use, killing whatever started there. Find this script's own process by command
' line (WMI, no extra process) and check its session. Unsure means run.
Function InAiChildSession()
    Dim process, client, seen, i, line, match
    InAiChildSession = False
    seen = False
    On Error Resume Next
    For Each process In GetObject("winmgmts:\\.\root\cimv2").ExecQuery( _
            "SELECT SessionId, CommandLine FROM Win32_Process WHERE Name='wscript.exe' OR Name='cscript.exe'")
        line = LCase(process.CommandLine & "")
        match = InStr(line, LCase(WScript.ScriptFullName)) > 0
        For i = 0 To WScript.Arguments.Count - 1
            If InStr(line, LCase(WScript.Arguments(i))) = 0 Then match = False
        Next
        If match Then
            client = ""
            client = CreateObject("WScript.Shell").RegRead("HKCU\Volatile Environment\" & process.SessionId & "\CLIENTNAME")
            Err.Clear
            If process.SessionId = 0 Or LCase(client) <> LCase(CreateObject("WScript.Network").ComputerName) Then Exit Function
            seen = True
        End If
    Next
    InAiChildSession = seen
End Function
