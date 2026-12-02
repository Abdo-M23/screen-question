#requires -Version 5.1
<#
Run in Windows PowerShell on an unlocked Windows 10 desktop.
Open the Google 'search image' results yourself in a private Firefox window.
Ctrl+Alt+F9 copies the active monitor to the clipboard. Switch to the prepared page
within five seconds. Keep Firefox focused until the Lens upload starts.
Ctrl+Alt+F10 exits while waiting for a hotkey. Dismiss any popup first.
Requires Windows PowerShell 5.1 in STA mode. Uses Windows UI Automation.
Hotkey and monitor capture adapted from Abdo-M23/screen-question.
#>
[CmdletBinding()]
param(
    [ValidateSet('F2','F3','F4','F5','F6','F7','F8','F9','F11')]
    [string] $CaptureKey = 'F9',
    [ValidateRange(10,240)] [int] $ResultTimeoutSeconds = 60
)

$ErrorActionPreference = 'Stop'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Start this script with powershell.exe -STA -File.' }
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
if (-not ('ScreenQuestion.HotkeyNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.ComponentModel;

namespace ScreenQuestion {
    public static class HotkeyNative {
        private const uint CtrlAltNoRepeat = 0x4003;
        private const uint HotKeyMessage = 0x0312;
        private const uint RemoveMessage = 1;
        private const uint TopmostForeground = 0x00050000;

        public const int CaptureId = 1;
        public const int StopId = 2;

        [StructLayout(LayoutKind.Sequential)]
        private struct Message {
            public IntPtr Window;
            public uint Kind;
            public UIntPtr WParam;
            public IntPtr LParam;
            public uint Time;
            public int X;
            public int Y;
            public uint Reserved;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);

        [DllImport("user32.dll")]
        private static extern bool UnregisterHotKey(IntPtr window, int id);

        [DllImport("user32.dll", ExactSpelling = true)]
        private static extern bool PeekMessageW(out Message message, IntPtr window,
                                                uint first, uint last, uint remove);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint id);

        [DllImport("user32.dll")]
        public static extern uint GetClipboardSequenceNumber();

        public static uint WindowProcess(IntPtr handle) {
            uint id;
            GetWindowThreadProcessId(handle, out id);
            return id;
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern int MessageBox(IntPtr owner, string text, string title, uint flags);

        public static void Register(int id, uint key, string shortcut) {
            if (!RegisterHotKey(IntPtr.Zero, id, CtrlAltNoRepeat, key)) {
                int error = Marshal.GetLastWin32Error();
                throw new Win32Exception(error, "Could not register " + shortcut + ". " +
                                                new Win32Exception(error).Message);
            }
        }

        public static void Release(int id) {
            UnregisterHotKey(IntPtr.Zero, id);
        }

        public static int TakeHotkey() {
            // HWND(-1) limits the lookup to messages posted to this thread.
            Message message;
            if (PeekMessageW(out message, new IntPtr(-1), HotKeyMessage, HotKeyMessage, RemoveMessage)) {
                return (int)message.WParam.ToUInt64();
            }
            return 0;
        }

        public static void ShowResult(string text, string title, bool warning) {
            uint icon = warning ? 0x30u : 0x40u;
            if (MessageBox(IntPtr.Zero, text, title, TopmostForeground | icon) == 0) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }
    }
}
'@
}


function Copy-ActiveMonitorImage {
    # WinForms reads physical monitor coordinates when the thread is DPI aware.
    $previousDpi = [ScreenQuestion.HotkeyNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
    if ($previousDpi -eq [IntPtr]::Zero) {
        throw 'Windows could not initialize capture in physical pixels.'
    }

    try {
        $foreground = [ScreenQuestion.HotkeyNative]::GetForegroundWindow()
        $bounds = [System.Windows.Forms.Screen]::FromHandle($foreground).Bounds
        $bitmap = [System.Drawing.Bitmap]::new(
            $bounds.Width, $bounds.Height, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb
        )
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
            try {
                $graphics.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size)
            } catch {
                throw "Windows could not capture the monitor. Run the listener in an unlocked desktop session. $($_.Exception.Message)"
            } finally {
                $graphics.Dispose()
            }
            [Windows.Forms.Clipboard]::SetImage($bitmap)
        } finally {
            $bitmap.Dispose()
        }
    } finally {
        [void] [ScreenQuestion.HotkeyNative]::SetThreadDpiAwarenessContext($previousDpi)
    }
}



$descendants = [Windows.Automation.TreeScope]::Descendants
$uia = [Windows.Automation.AutomationElement]
$valueProperty = [Windows.Automation.ValuePattern]::ValueProperty
$documentType = [Windows.Automation.ControlType]::Document
$documentCondition = [Windows.Automation.PropertyCondition]::new($uia::ControlTypeProperty, $documentType)
$addressCondition = [Windows.Automation.PropertyCondition]::new($uia::AutomationIdProperty, 'urlbar-input')
$editCondition = [Windows.Automation.PropertyCondition]::new($uia::ControlTypeProperty, [Windows.Automation.ControlType]::Edit)

function Find-NamedControl($parent, [string[]]$names) {
    foreach ($name in $names) {
        $matchName = [Windows.Automation.PropertyCondition]::new($uia::NameProperty, $name, [Windows.Automation.PropertyConditionFlags]::IgnoreCase)
        $elements = $parent.FindAll($descendants, $matchName)
        foreach ($element in $elements) {
            if (!$element.Current.IsOffscreen -and $element.Current.IsEnabled) { return $element }
        }
    }
}

function Get-FirefoxPage($root) {
    $address = $root.FindFirst($descendants, $addressCondition)
    if (!$address) {
        $address = $root.FindAll($descendants, $editCondition) | Where-Object {
            $_.Current.Name -match '^Address and Search Bar$|^Search with .+ or enter address$|^Search or enter address$' -and !$_.Current.IsOffscreen
        } | Select-Object -First 1
    }
    $value = if ($address) { [string]$address.GetCurrentPropertyValue($valueProperty) }
    $doc = $root.FindAll($descendants, $documentCondition) | Where-Object { !$_.Current.IsOffscreen } | Select-Object -First 1
    if (!$value -and $doc) { $value = [string]$doc.GetCurrentPropertyValue($valueProperty) }
    if (!$value -or !$doc) { return }
    if ($value -notmatch '^[a-z]+://') { $value = 'https://' + $value }
    $url = $null
    if (![uri]::TryCreate($value,[UriKind]::Absolute,[ref]$url) -or $url.Scheme -ne 'https') { return }
    [pscustomobject]@{ Url = $url; Document = $doc }
}

function Get-GoogleStage([uri]$url) {
    if ($url.DnsSafeHost -notin 'google.com','www.google.com','lens.google.com','consent.google.com','sorry.google.com','ipv4.google.com','ipv6.google.com') { return 'Other' }
    if ($url.AbsolutePath -match '^/sorry(?:/|$)' -or $url.DnsSafeHost -match '^(consent|sorry)\.') { return 'Manual' }
    if ($url.DnsSafeHost -eq 'lens.google.com' -or $url.Query -match '[?&](lns_[^=&]+|vsrid|gsessionid)=|[?&]source=lns(?:\.|&|$)|[?&]udm=(24|26)(&|$)') { return 'Lens' }
    if ($url.AbsolutePath -eq '/search' -and $url.Query -match '[?&]q=search(?:\+|%20)image(?:&|$)') { return 'Start' }
    return 'Other'
}

function Wait-ForFirefox {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lastHandle = [IntPtr]::Zero
    $sawFirefox = $false
    $isFirefox = $false
    while ($timer.Elapsed.TotalSeconds -lt 5) {
        $handle = [ScreenQuestion.HotkeyNative]::GetForegroundWindow()
        if ($handle -ne [IntPtr]::Zero -and $handle -ne $lastHandle) {
            $lastHandle = $handle
            $proc = Get-Process -Id ([ScreenQuestion.HotkeyNative]::WindowProcess($handle)) -ErrorAction SilentlyContinue
            $isFirefox = $proc -and $proc.ProcessName -eq 'firefox'
        }
        if ($handle -ne [IntPtr]::Zero -and $isFirefox) {
            $sawFirefox = $true
            $root = $uia::FromHandle($handle)
            $page = Get-FirefoxPage $root
            if ($page -and (Get-GoogleStage $page.Url) -eq 'Start' -and [ScreenQuestion.HotkeyNative]::GetForegroundWindow() -eq $handle) {
                return [pscustomobject]@{ Handle = $handle; Root = $root; Page = $page }
            }
        }
        Start-Sleep -Milliseconds 100
    }
    if ($sawFirefox) { throw 'Firefox was focused, but Windows could not identify the prepared Google search image page. Check the selected tab.' }
    throw 'The five-second switch window expired. Return to the question and try the hotkey again.'
}

function Assert-Focus($target) {
    if ([ScreenQuestion.HotkeyNative]::GetForegroundWindow() -ne $target.Handle) { throw 'Firefox lost focus before upload. The search was canceled.' }
}

function Open-LensCamera($target) {
    $camera = Find-NamedControl $target.Page.Document @('Search by image','Search with Google Lens')
    if (!$camera) { throw 'Windows could not find the Search by image camera button on this page.' }
    Assert-Focus $target
    if ($camera.Current.IsKeyboardFocusable) { $camera.SetFocus() }
    $invoke = $null
    if ($camera.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) {
        $invoke.Invoke()
    } else {
        $camera.SetFocus()
        Assert-Focus $target
        [Windows.Forms.SendKeys]::SendWait('{ENTER}')
    }
}

function Send-CapturedImage($target, $clipboardVersion) {
    Open-LensCamera $target
    $wait = [Diagnostics.Stopwatch]::StartNew()
    while ($wait.Elapsed.TotalSeconds -lt 12) {
        Assert-Focus $target
        $page = Get-FirefoxPage $target.Root
        if ($page -and (Get-GoogleStage $page.Url) -eq 'Manual') { throw 'Google requested verification before upload. Complete it in Firefox and try again from the question.' }
        if ($page -and (Get-GoogleStage $page.Url) -eq 'Start') {
            $hint = Find-NamedControl $page.Document @('Paste image link','Search any image with Google Lens','Drag an image here or upload a file','Drag an image here','Search any image with Lens')
            if (!$hint) {
                $dialog = $page.Document.FindFirst($descendants, $script:paneCondition)
                if ($dialog) { $hint = Find-NamedControl $dialog @('upload a file') }
            }
            if ($hint) {
                # The image goes only to the open Lens panel, while Firefox has focus.
                Assert-Focus $target
                if ([ScreenQuestion.HotkeyNative]::GetClipboardSequenceNumber() -ne $clipboardVersion) { throw 'The clipboard changed before upload. Capture the question again.' }
                [Windows.Forms.SendKeys]::SendWait('^v')
                Write-Host 'Pasted the screenshot into Lens. Waiting for the AI Overview.'
                return
            }
        }
        Start-Sleep -Milliseconds 250
    }
    throw 'The camera was activated, but Windows could not identify the Lens paste panel. The screenshot is still on your clipboard.'
}

function Get-OverviewBody([string]$text) {
    $lines = @($text -split '[\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $started = $false
    $body = foreach ($line in $lines) {
        if ($line -eq 'AI Overview') { $started = $true; continue }
        if (!$started) { continue }
        if ($line -match '^(Visual matches|People also ask|Search results|Related searches|AI Mode|Explore more|Sources|AI (?:responses|overviews) may include mistakes)\b') { break }
        if ($line -match '^(Show (more|less)|Listen|Share|Copy|Feedback|Learn more|Generate|Loading|Generating(?: an AI Overview)?|Thinking|\+?\d+)[.\s\u2026]*$') { continue }
        $line
    }
    return ($body -join [Environment]::NewLine).Trim()
}

function Read-AccessibleOverview($doc) {
    $headingCondition = [Windows.Automation.PropertyCondition]::new($uia::NameProperty, 'AI Overview')
    $heading = $doc.FindFirst($descendants, $headingCondition)
    if (!$heading) { return '' }
    $walker = [Windows.Automation.TreeWalker]::ControlViewWalker
    $box = $heading
    for ($level = 0; $level -lt 12; $level++) {
        $box = $walker.GetParent($box)
        if (!$box -or $box.Current.ControlType -eq $documentType) { break }
        $pattern = $null
        if ($box.TryGetCurrentPattern([Windows.Automation.TextPattern]::Pattern,[ref]$pattern)) {
            $answer = Get-OverviewBody ($pattern.DocumentRange.GetText(12000))
            if ($answer) { return $answer }
        }
        # Firefox can expose the heading and paragraphs as separate text nodes.
        $leaves = $box.FindAll($descendants, $script:textCondition)
        $names = foreach ($leaf in $leaves) { $leaf.Current.Name }
        $answer = Get-OverviewBody ($names -join [Environment]::NewLine)
        if ($answer) { return $answer }
    }
    return ''
}

function Wait-ForOverview($target) {
    $wait = [Diagnostics.Stopwatch]::StartNew()
    $stable = [Diagnostics.Stopwatch]::StartNew()
    $last = ''
    $sawLens = $false
    $observedChallenge = $false
    while ($wait.Elapsed.TotalSeconds -lt $ResultTimeoutSeconds) {
        try {
            $page = Get-FirefoxPage $target.Root
            $stage = if ($page) { Get-GoogleStage $page.Url } else { 'Other' }
            if ($stage -eq 'Manual') {
                if (!$observedChallenge) {
                    Write-Host 'Google requests verification. Complete it in the open private window.'
                    $manual = [Diagnostics.Stopwatch]::StartNew()
                    $observedChallenge = $true
                    $wait.Stop()
                }
                if ($manual.Elapsed.TotalMinutes -gt 5) { throw 'Google verification is still open after five minutes.' }
            } else {
                if ($observedChallenge) { $wait.Start(); $observedChallenge = $false }
            }
            $answer = ''
            if ($stage -eq 'Lens') {
                $sawLens = $true
                $answer = Read-AccessibleOverview $page.Document
            }
            if ($answer -and $answer -ceq $last -and $stable.Elapsed.TotalSeconds -ge 2.5) { return $answer }
            if ($answer -cne $last) { $last = $answer; $stable.Restart() }
        } catch [Windows.Automation.ElementNotAvailableException] {
            $last = ''
            $stable.Restart()
        }
        Start-Sleep -Milliseconds 550
    }
    if (!$sawLens) { throw 'Windows did not identify a Lens results URL after paste. Check what Firefox displayed.' }
    throw 'The Lens results opened, but Windows could not read an AI Overview. The results are still open in Firefox.'
}

$textNode = [Windows.Automation.PropertyCondition]::new($uia::ControlTypeProperty,[Windows.Automation.ControlType]::Text)
$overviewName = [Windows.Automation.PropertyCondition]::new($uia::NameProperty,'AI Overview')
$textCondition = [Windows.Automation.OrCondition]::new($textNode, $overviewName)
$paneCondition = [Windows.Automation.PropertyCondition]::new($uia::ControlTypeProperty,[Windows.Automation.ControlType]::Window)
$captureRegistered = $false
$stopRegistered = $false
try {
    $key = [uint32]([Windows.Forms.Keys]$CaptureKey)
    [ScreenQuestion.HotkeyNative]::Register(1, $key, "Ctrl+Alt+$CaptureKey")
    $captureRegistered = $true
    [ScreenQuestion.HotkeyNative]::Register(2, 0x79, 'Ctrl+Alt+F10')
    $stopRegistered = $true
    Write-Host "Ready. Ctrl+Alt+$CaptureKey copies the question. Switch to the prepared private Firefox page within 5 seconds. Ctrl+Alt+F10 stops."
    $stop = $false
    while (!$stop) {
        $eventId = [ScreenQuestion.HotkeyNative]::TakeHotkey()
        if ($eventId -eq 2) { break }
        if ($eventId -ne 1) { Start-Sleep -Milliseconds 75; continue }
        try {
            Copy-ActiveMonitorImage
            $clipboardVersion = [ScreenQuestion.HotkeyNative]::GetClipboardSequenceNumber()
            [System.Media.SystemSounds]::Asterisk.Play()
            Write-Host 'Screenshot copied. Switch to Firefox now.'
            $target = Wait-ForFirefox
            Send-CapturedImage $target $clipboardVersion
            $answer = Wait-ForOverview $target
            [ScreenQuestion.HotkeyNative]::ShowResult($answer,'Google Lens - AI Overview',$false)
        } catch {
            $message = $_.Exception.Message
            Write-Warning $message
            [ScreenQuestion.HotkeyNative]::ShowResult($message,'Google Lens',$true)
        }
        while (($queued = [ScreenQuestion.HotkeyNative]::TakeHotkey()) -ne 0) {
            if ($queued -eq 2) { $stop = $true }
        }
    }
} finally {
    if ($stopRegistered) { [ScreenQuestion.HotkeyNative]::Release(2) }
    if ($captureRegistered) { [ScreenQuestion.HotkeyNative]::Release(1) }
}
