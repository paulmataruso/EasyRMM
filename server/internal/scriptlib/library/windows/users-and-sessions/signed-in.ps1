<#
.SYNOPSIS
Shows who is signed in to the computer: each session's user, state, idle time and since when.

.DESCRIPTION
EasyRMM built-in script win.users.signed-in. Read-only.
The sessions are asked of Windows' session manager directly (the Remote Desktop Services API in wtsapi32.dll), which
every edition of Windows has and which answers the same in every language. The quser command is not used: Windows
Home does not have it, and its output is in the computer's language.
Exit code 0: the sessions were listed, also when nobody is signed in. Exit code 1: Windows could not be asked.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Write-Table {
    param($Rows)
    ($Rows | Format-Table -AutoSize | Out-String -Width 250).Trim("`r", "`n") -split "\r?\n" | ForEach-Object { $_.TrimEnd() }
}

# Windows file times (100 nanoseconds since 1601, UTC); 0 means "not known".
function ConvertFrom-FileTime {
    param([long]$Value)
    if ($Value -le 0) { return $null }
    [datetime]::FromFileTimeUtc($Value).ToLocalTime()
}

function Format-Span {
    param([timespan]$Span)
    if ($Span.TotalMinutes -lt 1) { return 'under a minute' }
    if ($Span.TotalHours -lt 1) { return '{0} min' -f [int][math]::Floor($Span.TotalMinutes) }
    if ($Span.TotalDays -lt 1) { return '{0} h {1} min' -f $Span.Hours, $Span.Minutes }
    '{0} d {1} h' -f $Span.Days, $Span.Hours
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
        public string Station;
        public string User;
        public string Domain;
        public string Client;
        public long LogonTime;
        public long LastInputTime;
        public long DisconnectTime;
        public long CurrentTime;
        // 1: locked, 0: not locked, -1: Windows does not say.
        public int Locked;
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

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct WTSINFO
        {
            public int State;
            public int SessionId;
            public int IncomingBytes;
            public int OutgoingBytes;
            public int IncomingFrames;
            public int OutgoingFrames;
            public int IncomingCompressedBytes;
            public int OutgoingCompressedBytes;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
            public string WinStationName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 17)]
            public string Domain;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 21)]
            public string UserName;
            public long ConnectTime;
            public long DisconnectTime;
            public long LastInputTime;
            public long LogonTime;
            public long CurrentTime;
        }

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSEnumerateSessionsW(IntPtr server, int reserved, int version, out IntPtr sessions, out int count);

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSQuerySessionInformationW(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);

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
                    s.Station = Marshal.PtrToStringUni(entry.WinStationName);
                    if (s.Station == null) { s.Station = ""; }
                    // WTSUserName (5), WTSDomainName (7), WTSClientName (10): asked one by one, since the names in
                    // WTSINFO are cut at 20 and 16 characters.
                    s.User = QueryText(entry.SessionId, 5);
                    s.Domain = QueryText(entry.SessionId, 7);
                    s.Client = QueryText(entry.SessionId, 10);
                    s.Locked = -1;
                    IntPtr buffer;
                    int bytes;
                    // WTSSessionInfo (24): the times.
                    if (WTSQuerySessionInformationW(IntPtr.Zero, entry.SessionId, 24, out buffer, out bytes))
                    {
                        try
                        {
                            if (bytes >= Marshal.SizeOf(typeof(WTSINFO)))
                            {
                                WTSINFO info = (WTSINFO)Marshal.PtrToStructure(buffer, typeof(WTSINFO));
                                s.LogonTime = info.LogonTime;
                                s.LastInputTime = info.LastInputTime;
                                s.DisconnectTime = info.DisconnectTime;
                                s.CurrentTime = info.CurrentTime;
                            }
                        }
                        finally { WTSFreeMemory(buffer); }
                    }
                    // WTSSessionInfoEx (25): level 1 at offset 0, then, 8 bytes in, the session's number, its state
                    // and its flags: 0 locked, 1 not locked.
                    if (WTSQuerySessionInformationW(IntPtr.Zero, entry.SessionId, 25, out buffer, out bytes))
                    {
                        try
                        {
                            if (bytes >= 20 && Marshal.ReadInt32(buffer, 0) == 1 && Marshal.ReadInt32(buffer, 8) == entry.SessionId)
                            {
                                int flags = Marshal.ReadInt32(buffer, 16);
                                if (flags == 0) { s.Locked = 1; }
                                if (flags == 1) { s.Locked = 0; }
                            }
                        }
                        finally { WTSFreeMemory(buffer); }
                    }
                    found.Add(s);
                }
            }
            finally { WTSFreeMemory(sessions); }
            return found.ToArray();
        }
    }
}
'@

try {
    Add-Type -TypeDefinition $source -Language CSharp
    $all = @([EasyRmmLibrary.SessionManager]::List())
} catch {
    Write-Output ('Result: the sessions could not be read from Windows: {0}' -f $_.Exception.Message)
    exit 1
}

# A session that has a user is a sign-in. The others are Windows' own: the services' session, the sign-in screen and
# the Remote Desktop listener.
$states = @('active', 'connected', 'connecting', 'shadowing', 'disconnected', 'idle', 'listening', 'resetting', 'down', 'starting')
$rows = @($all | Where-Object { $_.User -ne '' } | Sort-Object -Property Id | ForEach-Object {
    $now = ConvertFrom-FileTime $_.CurrentTime
    if ($null -eq $now) { $now = Get-Date }
    $state = 'unknown'
    if ($_.State -ge 0 -and $_.State -lt $states.Count) { $state = $states[$_.State] }
    # Idle since the last key or mouse movement; a disconnected session without one, since it was disconnected.
    $since = ConvertFrom-FileTime $_.LastInputTime
    if ($null -eq $since -and $state -eq 'disconnected') { $since = ConvertFrom-FileTime $_.DisconnectTime }
    $idle = 'not known'
    if ($null -ne $since -and $since -le $now) { $idle = Format-Span ($now - $since) }
    $logon = ConvertFrom-FileTime $_.LogonTime
    $locked = 'not known'
    if ($_.Locked -eq 1) { $locked = 'yes' }
    if ($_.Locked -eq 0) { $locked = 'no' }
    # A Remote Desktop session names the computer it comes from; a disconnected session comes from nowhere just now.
    $from = 'this computer'
    if ($_.Client -ne '') { $from = $_.Client } elseif ($state -eq 'disconnected') { $from = '-' }
    [pscustomobject]@{
        User           = if ($_.Domain -ne '') { $_.Domain + '\' + $_.User } else { $_.User }
        Session        = $_.Id
        'Session name' = if ($_.Station -ne '') { $_.Station } else { '-' }
        State          = $state
        Locked         = $locked
        Idle           = $idle
        'Signed in'    = if ($null -ne $logon) { $logon.ToString('yyyy-MM-dd HH:mm') } else { 'not known' }
        From           = $from
    }
})

Write-Output '== Signed-in users =='
if ($rows.Count -eq 0) {
    Write-Output 'Nobody is signed in.'
    Write-Output ''
    Write-Output 'Result: nobody is signed in.'
    exit 0
}
Write-Table $rows
Write-Output ''
Write-Output 'Active: a screen is attached, at this computer (Console) or over Remote Desktop (RDP-Tcp); the user may be away, see Locked and Idle.'
Write-Output 'Disconnected: the user''s programs still run, but no screen is attached. From: the computer a Remote Desktop session comes from.'
Write-Output ''

$active = @($rows | Where-Object { $_.State -eq 'active' }).Count
$disconnected = @($rows | Where-Object { $_.State -eq 'disconnected' }).Count
if ($rows.Count -le 6) {
    $who = ($rows | ForEach-Object { '{0} ({1})' -f $_.User, $_.State }) -join ', '
    Write-Output ('Result: signed in: {0}.' -f $who)
} else {
    Write-Output ('Result: {0} sessions are signed in: {1} active, {2} disconnected.' -f $rows.Count, $active, $disconnected)
}
exit 0
