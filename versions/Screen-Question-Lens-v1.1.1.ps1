#requires -Version 5.1
<#
Run in Windows PowerShell on an unlocked Windows 10 desktop.
Open the Google 'search image' results yourself in a private Firefox window.
Ctrl+Alt+F9 copies the active monitor to the clipboard. Switch to the prepared page
within five seconds. Keep Firefox focused until the result popup appears.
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

$script:LensVersion = '1.1.1'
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

function ConvertTo-FirefoxUrl([string]$value) {
    $value = $value.Trim()
    if (!$value) { return }
    # Firefox sometimes exposes the search words in the address bar instead of a URL.
    if ($value -notmatch '^[a-z][a-z0-9+.-]*://') {
        if ($value -notmatch '^[a-z0-9-]+(?:\.[a-z0-9-]+)+(?::\d+)?(?:[/#?]|$)') { return }
        $value = 'https://' + $value
    }
    $url = $null
    if ([Uri]::TryCreate($value,[UriKind]::Absolute,[ref]$url) -and $url.Scheme -eq 'https' -and !$url.UserInfo) { return $url }
}

function Get-FirefoxPage($root) {
    $doc = $root.FindAll($descendants, $documentCondition) | Where-Object { !$_.Current.IsOffscreen } | Select-Object -First 1
    if (!$doc) { $script:pageStatus = 'Windows could not read the active tab document.'; return }
    $address = $root.FindFirst($descendants, $addressCondition)
    if (!$address -or $address.Current.IsOffscreen) {
        $address = $root.FindAll($descendants, $editCondition) | Where-Object {
            $_.Current.Name -match '^Address and Search Bar$|^Search with .+ or enter address$|^Search or enter address$' -and !$_.Current.IsOffscreen
        } | Select-Object -First 1
    }
    $docUrl = ConvertTo-FirefoxUrl ([string]$doc.GetCurrentPropertyValue($valueProperty))
    $addressUrl = if ($address) { ConvertTo-FirefoxUrl ([string]$address.GetCurrentPropertyValue($valueProperty)) }
    $url = $addressUrl
    if (!$url -or ($docUrl -and $url.AbsolutePath -eq '/' -and !$url.Query -and $url.Host -eq $docUrl.Host)) { $url = $docUrl }
    if (!$url) { $script:pageStatus = 'Firefox exposed the tab, but neither the address bar nor the document supplied a readable HTTPS URL.'; return }
    $script:pageStatus = "Firefox reported $($url.Host)$($url.AbsolutePath)."
    [pscustomobject]@{ Url = $url; Document = $doc }
}

function Get-GoogleStage([uri]$url) {
    if ($url.DnsSafeHost -notin 'google.com','www.google.com','lens.google.com','consent.google.com','sorry.google.com','ipv4.google.com','ipv6.google.com') { return 'Other' }
    if ($url.AbsolutePath -match '^/sorry(?:/|$)' -or $url.DnsSafeHost -match '^(consent|sorry)\.') { return 'Manual' }
    if ($url.DnsSafeHost -eq 'lens.google.com' -or $url.Query -match '[?&](lns_[^=&]+|vsrid|gsessionid)=|[?&]source=lns(?:\.|&|$)|[?&]udm=(24|26)(&|$)') { return 'Lens' }
    if ($url.AbsolutePath.TrimEnd('/') -eq '/search' -and $url.Query -match '(?:[?&])q=([^&]*)') {
        $query = [Net.WebUtility]::UrlDecode($Matches[1]).Trim()
        if ($query -match '^(?:search\s+image|image\s+search)$') { return 'Start' }
    }
    return 'Other'
}

function Wait-ForFirefox {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $lastHandle = [IntPtr]::Zero
    $script:pageStatus = 'The tab information was still loading.'
    $sawFirefox = $false
    $tabDeadline = 5
    $isFirefox = $false
    while ($timer.Elapsed.TotalSeconds -lt $tabDeadline) {
        $handle = [ScreenQuestion.HotkeyNative]::GetForegroundWindow()
        if ($handle -ne [IntPtr]::Zero -and $handle -ne $lastHandle) {
            $lastHandle = $handle
            $proc = Get-Process -Id ([ScreenQuestion.HotkeyNative]::WindowProcess($handle)) -ErrorAction SilentlyContinue
            $isFirefox = $proc -and $proc.ProcessName -eq 'firefox'
        }
        if ($handle -ne [IntPtr]::Zero -and $isFirefox) {
            if (!$sawFirefox) { $tabDeadline = [Math]::Max(5.0, $timer.Elapsed.TotalSeconds + 6.0) }
            $sawFirefox = $true
            $root = $uia::FromHandle($handle)
            try { $page = Get-FirefoxPage $root } catch [Windows.Automation.ElementNotAvailableException] {
                $page = $null
                $script:pageStatus = 'Firefox was switching tabs or refreshing the tab information.'
            }
            $stage = if ($page) { Get-GoogleStage $page.Url }
            if ($stage -eq 'Lens') { $script:pageStatus = 'The tab is still showing Lens results. Go back to the search image page before capturing the next question.' }
            elseif ($stage -eq 'Manual') { $script:pageStatus = 'The selected tab is showing a Google consent or verification page.' }
            elseif ($stage -eq 'Other') { $script:pageStatus += ' The expected search query was not recognized.' }
            if ($stage -eq 'Start' -and [ScreenQuestion.HotkeyNative]::GetForegroundWindow() -eq $handle) {
                return [pscustomobject]@{ Handle = $handle; Root = $root; Page = $page }
            }
        }
        Start-Sleep -Milliseconds 100
    }
    if ($sawFirefox) { throw "Firefox was focused. $script:pageStatus" }
    throw 'The five-second switch window expired. Return to the question and try the hotkey again.'
}

function Assert-Focus($target) {
    if ([ScreenQuestion.HotkeyNative]::GetForegroundWindow() -ne $target.Handle) { throw 'Firefox lost focus. Keep the Lens results window in front until the popup appears.' }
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

function Get-OverviewBody([string]$text, [switch]$RequireEnd) {
    $started = $false
    $ended = $false
    $body = [Collections.Generic.List[string]]::new()
    foreach ($rawLine in ($text -split '\r\n|\r|\n')) {
        $line = $rawLine.Trim()
        if ($line -eq 'AI Overview') { $started = $true; continue }
        if (!$started) { continue }
        if ($line -match '^(?:AI can make mistakes\b|AI (?:responses|overviews) may include mistakes\b)' -or
            $line -match '^(?:Visual matches|People also ask|Search results|Related searches|Exact matches|AI Mode|Explore more|Sources)$') {
            $ended = $true
            break
        }
        if ($line -match '^(?:Share|Copy|Feedback|Good response|Bad response)$') {
            if ($body.Count -gt 0) { $ended = $true; break }
            continue
        }
        if ($line -match '^(?:Show (?:more|less)|Listen|Learn more|Generate|Loading|Generating(?: an AI Overview)?|Thinking)[.\s\u2026]*$') { continue }
        if ($line -or ($body.Count -gt 0 -and $body[$body.Count-1])) { $body.Add($line) }
    }
    if ($RequireEnd -and !$ended) { return '' }
    return ($body -join [Environment]::NewLine).Trim()
}

function Get-OverviewProgress($doc) {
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
        # These fragments detect changes. Only Firefox's rendered copy goes in the popup.
        $leaves = $box.FindAll($descendants, $script:textCondition)
        $names = foreach ($leaf in $leaves) { $leaf.Current.Name }
        $answer = Get-OverviewBody ($names -join [Environment]::NewLine)
        if ($answer) { return $answer }
    }
    return ''
}

# Math drawn as embedded objects can still be read exactly from the visible card.
function Get-VisibleOverviewImage($target, $doc) {
    if ([ScreenQuestion.HotkeyNative]::GetForegroundWindow() -ne $target.Handle) { return }
    $dpi = [ScreenQuestion.HotkeyNative]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
    if ($dpi -eq [IntPtr]::Zero) { return }
    try {
        $heading = Find-NamedControl $doc @('AI Overview')
        $footer = Find-NamedControl $doc @('AI can make mistakes, so double-check responses','AI can make mistakes, so double-check responses.')
        if (!$heading -or !$footer) { return }
        $top = $heading.Current.BoundingRectangle
        $bottom = $footer.Current.BoundingRectangle
        $box = $heading
        $walker = [Windows.Automation.TreeWalker]::ControlViewWalker
        for ($level = 0; $level -lt 15; $level++) {
            $box = $walker.GetParent($box)
            if (!$box) { return }
            $rect = $box.Current.BoundingRectangle
            if ($rect.IsEmpty -or !$rect.Contains($bottom)) { continue }
            $left = [int][Math]::Floor([Math]::Min($top.Left,$bottom.Left))
            $y = [int][Math]::Ceiling($top.Bottom)
            $width = [int][Math]::Floor($rect.Right) - $left
            $height = [int][Math]::Floor($bottom.Top) - $y
            if ($width -lt 40 -or $height -lt 12) { return }
            $region = [Drawing.Rectangle]::new($left,$y,$width,$height)
            $screen = [Windows.Forms.Screen]::FromHandle($target.Handle).Bounds
            if (!$screen.Contains($region) -or !$doc.Current.BoundingRectangle.Contains([Windows.Rect]::new($left,$y,$width,$height))) { return }
            if ([ScreenQuestion.HotkeyNative]::GetForegroundWindow() -ne $target.Handle) { return }
            $bitmap = [Drawing.Bitmap]::new($width,$height)
            try {
                $g = [Drawing.Graphics]::FromImage($bitmap)
                try { $g.CopyFromScreen($region.Location,[Drawing.Point]::Empty,$region.Size) }
                finally { $g.Dispose() }
                return $bitmap
            } catch { $bitmap.Dispose(); throw }
        }
    } finally { [void][ScreenQuestion.HotkeyNative]::SetThreadDpiAwarenessContext($dpi) }
}

function Show-OverviewImage($image, $target) {
    $form = [Windows.Forms.Form]::new()
    try {
        $form.Text = 'Google Lens - AI Overview'
        $form.TopMost = $true
        $form.StartPosition = 'CenterScreen'
        $form.AutoScroll = $true
        $area = [Windows.Forms.Screen]::FromHandle($target.Handle).WorkingArea
        $form.ClientSize = [Drawing.Size]::new([Math]::Min($image.Width,$area.Width-80),[Math]::Min($image.Height,$area.Height-100))
        $view = [Windows.Forms.PictureBox]::new()
        $view.SizeMode = 'AutoSize'
        $view.Image = $image
        $form.Controls.Add($view)
        [void]$form.ShowDialog()
    } finally { $form.Dispose() }
}

# Prefer Firefox's serialization. Child accessibility names can omit math and split inline styles.
function Copy-RenderedOverview($target, $page, [uint32]$clipboardVersion) {
    Assert-Focus $target
    if ([ScreenQuestion.HotkeyNative]::GetClipboardSequenceNumber() -ne $clipboardVersion) {
        throw 'The clipboard changed after upload. The Lens result is open in Firefox.'
    }
    $image = [Windows.Forms.Clipboard]::GetImage()
    if (!$image) { throw 'The captured screenshot is no longer on the clipboard.' }
    $copiedVersion = $null
    try {
        $current = Get-FirefoxPage $target.Root
        if (!$current -or $current.Url -ne $page.Url -or (Get-GoogleStage $current.Url) -ne 'Lens') {
            throw 'The active Lens result changed before the overview could be copied.'
        }
        if ($current.Document.Current.IsKeyboardFocusable) { $current.Document.SetFocus() }
        Assert-Focus $target
        [Windows.Forms.SendKeys]::SendWait('^a')
        Start-Sleep -Milliseconds 100
        Assert-Focus $target
        [Windows.Forms.SendKeys]::SendWait('^c')
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while ($wait.Elapsed.TotalSeconds -lt 3) {
            $version = [ScreenQuestion.HotkeyNative]::GetClipboardSequenceNumber()
            if ($version -ne $clipboardVersion) {
                try { $export = [Windows.Forms.Clipboard]::GetDataObject() }
                catch [System.Runtime.InteropServices.ExternalException] { Start-Sleep -Milliseconds 80; continue }
                if ($export -and $export.GetDataPresent([Windows.Forms.DataFormats]::UnicodeText)) {
                    $plain = [string]$export.GetData([Windows.Forms.DataFormats]::UnicodeText)
                    if ($plain -match '(?im)^\s*AI Overview\s*$') {
                        $copiedVersion = [ScreenQuestion.HotkeyNative]::GetClipboardSequenceNumber()
                        $answer = Get-OverviewBody $plain -RequireEnd
                        if ($answer -and !$answer.Contains([char]0xfffc) -and $answer -notmatch '(?i)\bis\s*[.!](?:\s|$)|\b(?:result|value) of\s+is\b') { return $answer }
                        throw 'Firefox copied the page, but the overview was incomplete or contained an unreadable embedded object. The result remains open.'
                    }
                }
            }
            Start-Sleep -Milliseconds 100
        }
        throw 'Firefox did not copy the Lens page with its AI Overview heading. Keep the result tab focused.'
    } finally {
        try {
            if ($null -ne $copiedVersion -and [ScreenQuestion.HotkeyNative]::GetClipboardSequenceNumber() -eq $copiedVersion) {
                [Windows.Forms.Clipboard]::SetImage($image)
            }
        } finally { $image.Dispose() }
    }
}

function Wait-ForOverview($target, $clipboardVersion) {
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
                $answer = Get-OverviewProgress $page.Document
            }
            if ($answer -and $answer -ceq $last -and $stable.Elapsed.TotalSeconds -ge 4) {
                $card = $null
                try {
                    try { $card = Get-VisibleOverviewImage $target $page.Document }
                    catch { Write-Verbose "Could not capture the visible overview: $_" }
                    try { return Copy-RenderedOverview $target $page $clipboardVersion }
                    catch {
                        if (!$card -or $_.Exception.Message -notmatch '^Firefox (copied the page|did not copy the Lens page)') { throw }
                        Write-Host 'Displaying the visible overview because the browser copy was incomplete.'
                        Show-OverviewImage $card $target
                        return
                    }
                } finally { if ($card) { $card.Dispose() } }
            }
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
    Write-Host "Ready v$script:LensVersion. Ctrl+Alt+$CaptureKey copies the question. Switch to the prepared private Firefox page within 5 seconds. Ctrl+Alt+F10 stops."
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
            $answer = Wait-ForOverview $target $clipboardVersion
            if ($answer) { [ScreenQuestion.HotkeyNative]::ShowResult($answer,'Google Lens - AI Overview',$false) }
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
