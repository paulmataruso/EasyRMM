<#
.SYNOPSIS
Signs a user out of the computer, or every user whose session is disconnected. Unsaved work in those sessions is lost.

.DESCRIPTION
EasyRMM built-in script win.users.sign-out-user. Changes the computer: the sessions of the user named with -UserName
are signed out, or with -Disconnected every disconnected session (with both: that user's disconnected sessions).
Their programs are closed without being asked to save. Nothing else is touched, and no restart is needed.
With -WhatIf it only says which sessions it would sign out.
Exit code 0: the sessions were signed out (or would be), or nobody matching is signed in.
Exit code 1: neither -UserName nor -Disconnected was given, the name is not usable, or a session is still there.
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$UserName = '',

    [switch]$Disconnected
)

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

$UserName = $UserName.Trim()
if ($UserName -eq '' -and -not $Disconnected) {
    Write-Output 'Result: nobody was signed out: name the user with -UserName, or give -Disconnected for every disconnected session.'
    exit 1
}
# The name is only ever compared with the names of the sessions; it is checked so that a slip is told apart from
# "not signed in".
if ($UserName -match '["/\[\]:;|=,+*?<>]' -or @($UserName.Split('\')).Count -gt 2 -or $UserName.StartsWith('\') -or $UserName.EndsWith('\')) {
    Write-Output ('Result: nobody was signed out: "{0}" is not a user name. Give it as name or as DOMAIN\name.' -f $UserName)
    exit 1
}

# The sessions are asked of Windows' session manager directly (wtsapi32.dll), which every edition of Windows has and
# which answers the same in every language; quser and logoff are not in every edition.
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
        public long LogonTime;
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

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSLogoffSession(IntPtr server, int sessionId, bool wait);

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
                    // WTSUserName (5) and WTSDomainName (7): asked one by one, since the names in WTSINFO are cut
                    // at 20 and 16 characters.
                    s.User = QueryText(entry.SessionId, 5);
                    s.Domain = QueryText(entry.SessionId, 7);
                    IntPtr buffer;
                    int bytes;
                    // WTSSessionInfo (24): the time of the sign-in.
                    if (WTSQuerySessionInformationW(IntPtr.Zero, entry.SessionId, 24, out buffer, out bytes))
                    {
                        try
                        {
                            if (bytes >= Marshal.SizeOf(typeof(WTSINFO)))
                            {
                                WTSINFO info = (WTSINFO)Marshal.PtrToStructure(buffer, typeof(WTSINFO));
                                s.LogonTime = info.LogonTime;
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

        // Asks Windows to sign the session out and returns at once: 0, or Windows' error number.
        public static int SignOut(int sessionId)
        {
            if (WTSLogoffSession(IntPtr.Zero, sessionId, false))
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
    Write-Output ('Result: nobody was signed out: the sessions could not be read from Windows: {0}' -f $_.Exception.Message)
    exit 1
}

# A session's state by its number, as Windows counts them. 4 is a disconnected session: the user's programs run, and
# no screen is attached.
function Get-StateName {
    param([int]$State)
    $names = @('active', 'connected', 'connecting', 'shadowing', 'disconnected', 'idle', 'listening', 'resetting', 'down', 'starting')
    if ($State -ge 0 -and $State -lt $names.Count) { return $names[$State] }
    'unknown'
}

$targets = $signedIn
$why = 'no session is disconnected'
if ($UserName -ne '') {
    $domain = ''
    $name = $UserName
    if ($UserName.Contains('\')) {
        $domain, $name = $UserName.Split('\')
        if ($domain -eq '.') { $domain = $env:COMPUTERNAME }
    }
    $targets = @($targets | Where-Object { $_.User -eq $name -and ($domain -eq '' -or $_.Domain -eq $domain) })
    $why = '{0} is not signed in' -f $UserName
    # A bare name must not sign out two different people who share it.
    $owners = @($targets | ForEach-Object { $_.Domain + '\' + $_.User } | Sort-Object -Unique)
    if ($owners.Count -gt 1) {
        Write-Output ('Result: nobody was signed out: more than one user called {0} is signed in ({1}). Say which, as DOMAIN\name.' -f $UserName, ($owners -join ', '))
        exit 1
    }
}
if ($Disconnected) {
    if ($UserName -ne '' -and $targets.Count -gt 0) { $why = '{0} has no disconnected session' -f $UserName }
    $targets = @($targets | Where-Object { $_.State -eq 4 })
}
$targets = @($targets)

if ($targets.Count -eq 0) {
    if ($signedIn.Count -eq 0) {
        Write-Output 'Result: nobody was signed out: nobody is signed in.'
    } else {
        $others = ($signedIn | ForEach-Object { '{0}\{1} ({2})' -f $_.Domain, $_.User, (Get-StateName $_.State) }) -join ', '
        Write-Output ('Result: nobody was signed out: {0}. Signed in: {1}.' -f $why, $others)
    }
    exit 0
}

Write-Output '== Sessions to sign out =='
Write-Table ($targets | ForEach-Object {
    $logon = ConvertFrom-FileTime $_.LogonTime
    [pscustomobject]@{
        User        = $_.Domain + '\' + $_.User
        Session     = $_.Id
        State       = Get-StateName $_.State
        'Signed in' = if ($null -ne $logon) { $logon.ToString('yyyy-MM-dd HH:mm') } else { 'not known' }
    }
})
Write-Output ''

$asked = @()
$failed = @()
foreach ($session in $targets) {
    $label = '{0}\{1} (session {2})' -f $session.Domain, $session.User, $session.Id
    if ($PSCmdlet.ShouldProcess($label, 'sign out, closing its programs without saving')) {
        $code = [EasyRmmLibrary.SessionManager]::SignOut($session.Id)
        if ($code -eq 0) {
            $asked += $session
        } else {
            $failed += $label
            Write-Output ('Windows refused to sign out {0}: error {1}.' -f $label, $code)
        }
    }
}

if ($asked.Count -eq 0 -and $failed.Count -eq 0) {
    Write-Output ('Result: nothing was changed (dry run): {0} would be signed out.' -f (($targets | ForEach-Object { '{0}\{1} (session {2})' -f $_.Domain, $_.User, $_.Id }) -join ', '))
    exit 0
}

# Signing out takes as long as the user's programs take to close. Wait until the sessions are gone, two minutes at most.
$deadline = (Get-Date).AddSeconds(120)
do {
    Start-Sleep -Seconds 2
    $now = @([EasyRmmLibrary.SessionManager]::List())
    $left = @($asked | Where-Object {
        $session = $_
        @($now | Where-Object { $_.Id -eq $session.Id -and $_.User -eq $session.User -and $_.Domain -eq $session.Domain }).Count -gt 0
    })
} while ($left.Count -gt 0 -and (Get-Date) -lt $deadline)

$done = @($asked | Where-Object { $left -notcontains $_ } | ForEach-Object { '{0}\{1} (session {2})' -f $_.Domain, $_.User, $_.Id })
foreach ($session in $left) {
    $failed += '{0}\{1} (session {2})' -f $session.Domain, $session.User, $session.Id
}
if ($failed.Count -gt 0) {
    $text = 'still signed in after two minutes, or refused: {0}' -f ($failed -join ', ')
    if ($done.Count -gt 0) { $text = 'signed out {0}; {1}' -f ($done -join ', '), $text }
    Write-Output ('Result: {0}.' -f $text)
    exit 1
}
Write-Output ('Result: signed out {0}.' -f ($done -join ', '))
exit 0
