<#
.SYNOPSIS
Shows a message box on the screen of every signed-in user, which closes by itself after a time.

.DESCRIPTION
EasyRMM built-in script win.users.send-message. Changes the computer: a message box with the text of -Message appears
in every session that has a screen attached, and closes after -Seconds or when the user clicks OK. Nothing on the
computer is changed, and the script does not wait for an answer.
The message is handed to Windows' session manager (wtsapi32.dll), which every edition of Windows has; msg.exe, which
Windows Home lacks, is not used.
Exit code 0: the message was shown, or nobody is signed in to see it.
Exit code 1: no message was given, it is too long, or Windows refused to show it.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Message = '',

    [ValidateRange(5, 3600)]
    [int]$Seconds = 60
)

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

$Message = $Message.Trim()
if ($Message -eq '') {
    Write-Output 'Result: no message was shown: give the text with -Message.'
    exit 1
}
if ($Message.Length -gt 255) {
    Write-Output ('Result: no message was shown: the text is {0} characters long, and 255 is the most.' -f $Message.Length)
    exit 1
}

$source = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace EasyRmmLibrary
{
    public class Session
    {
        public int Id;
        public int State;
        public string User;
        public string Domain;
    }

    public static class SessionManager
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct WTS_SESSION_INFO
        {
            public int SessionId;
            public IntPtr WinStationName;
            public int State;
        }

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr sessions, out int count);

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSQuerySessionInformationW(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);

        [DllImport("wtsapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool WTSSendMessageW(IntPtr server, int sessionId, string title, int titleBytes, string message, int messageBytes, int style, int timeoutSeconds, out int response, bool wait);

        [DllImport("wtsapi32.dll")]
        private static extern void WTSFreeMemory(IntPtr memory);

        private static string QueryText(int sessionId, int infoClass)
        {
            IntPtr buffer;
            int bytes;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, sessionId, infoClass, out buffer, out bytes))
            {
                return "";
            }
            try
            {
                string text = Marshal.PtrToStringUni(buffer);
                return text == null ? "" : text;
            }
            finally { WTSFreeMemory(buffer); }
        }

        public static Session[] List()
        {
            IntPtr sessions;
            int count;
            if (!WTSEnumerateSessionsW(IntPtr.Zero, 0, 1, out sessions, out count))
            {
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            }
            List<Session> found = new List<Session>();
            try
            {
                int size = Marshal.SizeOf(typeof(WTS_SESSION_INFO));
                for (int i = 0; i < count; i++)
                {
                    WTS_SESSION_INFO entry = (WTS_SESSION_INFO)Marshal.PtrToStructure(new IntPtr(sessions.ToInt64() + (long)i * size), typeof(WTS_SESSION_INFO));
                    Session s = new Session();
                    s.Id = entry.SessionId;
                    s.State = entry.State;
                    // WTSUserName (5) and WTSDomainName (7).
                    s.User = QueryText(entry.SessionId, 5);
                    s.Domain = QueryText(entry.SessionId, 7);
                    found.Add(s);
                }
            }
            finally { WTSFreeMemory(sessions); }
            return found.ToArray();
        }

        // Shows a message box with an OK button and the information sign (style 0x40) in the session, and returns at
        // once without waiting for the user: 0, or Windows' error number. The text is data all the way: it is never
        // part of a command line.
        public static int Show(int sessionId, string title, string message, int seconds)
        {
            int response;
            if (WTSSendMessageW(IntPtr.Zero, sessionId, title, title.Length * 2, message, message.Length * 2, 0x40, seconds, out response, false))
            {
                return 0;
            }
            return Marshal.GetLastWin32Error();
        }
    }
}
'@

try {
    Add-Type -TypeDefinition $source -Language CSharp
    $signedIn = @([EasyRmmLibrary.SessionManager]::List() | Where-Object { $_.User -ne '' } | Sort-Object -Property Id)
} catch {
    Write-Output ('Result: no message was shown: the sessions could not be read from Windows: {0}' -f $_.Exception.Message)
    exit 1
}
if ($signedIn.Count -eq 0) {
    Write-Output 'Result: no message was shown: nobody is signed in to see it.'
    exit 0
}

Write-Output ('Message: {0}' -f $Message)
Write-Output ('Shown for {0} seconds, or until the user clicks OK.' -f $Seconds)
Write-Output ''

$title = 'Message from your IT support'
$rows = @(foreach ($session in $signedIn) {
    $outcome = 'not shown: the session is disconnected, so it has no screen'
    # State 4 is a disconnected session. A message sent there would time out unseen.
    if ($session.State -ne 4) {
        $code = [EasyRmmLibrary.SessionManager]::Show($session.Id, $title, $Message, $Seconds)
        $outcome = if ($code -eq 0) { 'shown' } else { 'FAILED: Windows error {0}' -f $code }
    }
    [pscustomobject]@{
        User    = $session.Domain + '\' + $session.User
        Session = $session.Id
        Message = $outcome
    }
})
Write-Output '== Sessions =='
Write-Table $rows
Write-Output ''

$shown = @($rows | Where-Object { $_.Message -eq 'shown' })
$failed = @($rows | Where-Object { $_.Message -like 'FAILED*' })
$skipped = $rows.Count - $shown.Count - $failed.Count
$tail = ''
if ($skipped -eq 1) { $tail = ' 1 disconnected session has no screen and did not get it.' }
if ($skipped -gt 1) { $tail = ' {0} disconnected sessions have no screen and did not get it.' -f $skipped }
if ($failed.Count -gt 0) {
    Write-Output ('Result: the message was shown in {0} of {1} sessions; Windows refused for {2}.{3}' -f $shown.Count, ($shown.Count + $failed.Count), (($failed | ForEach-Object { $_.User }) -join ', '), $tail)
    exit 1
}
if ($shown.Count -eq 0) {
    Write-Output 'Result: no message was shown: every signed-in session is disconnected, so nobody is at a screen to see it.'
    exit 0
}
Write-Output ('Result: the message is on the screen of {0}.{1}' -f (($shown | ForEach-Object { $_.User }) -join ', '), $tail)
exit 0
