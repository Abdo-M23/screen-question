#requires -Version 5.1
<#
Run in Windows PowerShell on an unlocked Windows 10 desktop.
Ctrl+Alt+F9 sends a screenshot of the active monitor to Google Lens.
Ctrl+Alt+F10 exits while waiting for a hotkey. Dismiss any popup first.
The first run downloads Mozilla geckodriver via PowerShell from public GitHub.
Hotkey and monitor capture adapted from Abdo-M23/screen-question.
#>
[CmdletBinding()]
param(
    [ValidateSet('F2','F3','F4','F5','F6','F7','F8','F9','F11')]
    [string] $CaptureKey = 'F9',
    [string] $FirefoxPath,
    [ValidateRange(10,240)] [int] $ResultTimeoutSeconds = 60
)

$ErrorActionPreference = 'Stop'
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
        public static extern bool SetForegroundWindow(IntPtr handle);

        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr handle, out uint processId);

        public static bool ForegroundBelongsTo(uint expected) {
            uint owner;
            GetWindowThreadProcessId(GetForegroundWindow(), out owner);
            return expected != 0 && expected == owner;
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


function Save-ActiveMonitorImage {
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
            $bitmap.Save($imagePath, [System.Drawing.Imaging.ImageFormat]::Png)
        } finally {
            $bitmap.Dispose()
        }
    } finally {
        [void] [ScreenQuestion.HotkeyNative]::SetThreadDpiAwarenessContext($previousDpi)
    }
}


function Find-Firefox {
    $paths = if ($FirefoxPath) { $FirefoxPath } else {
        foreach ($root in @('HKCU:', 'HKLM:')) {
            $key = Get-Item "$root\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\firefox.exe" -ErrorAction SilentlyContinue
            if ($key) { $key.GetValue('') }
        }
        foreach ($folder in @($env:ProgramFiles, [Environment]::GetEnvironmentVariable('ProgramFiles(x86)'), $env:LOCALAPPDATA)) {
            if ($folder) { Join-Path $folder 'Mozilla Firefox\firefox.exe' }
        }
    }
    foreach ($path in $paths) {
        if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) { return (Get-Item -LiteralPath $path).FullName }
    }
    throw 'Firefox was not found. Use -FirefoxPath with the full path to firefox.exe.'
}

function Get-Driver {
    $tag = 'v0.37.1'
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64' -or $env:PROCESSOR_ARCHITEW6432 -eq 'ARM64') {
        'win-aarch64'
    } elseif ([Environment]::Is64BitOperatingSystem) { 'win64' } else { 'win32' }
    $cache = Join-Path $env:LOCALAPPDATA "ScreenQuestionLens\$tag\$arch"
    $exe = Join-Path $cache 'geckodriver.exe'
    if (Test-Path -LiteralPath $exe -PathType Leaf) { return $exe }
    [void][IO.Directory]::CreateDirectory($cache)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $name = "geckodriver-$tag-$arch.zip"
    Write-Host "Downloading $name from mozilla/geckodriver on GitHub..."
    $release = Invoke-RestMethod "https://api.github.com/repos/mozilla/geckodriver/releases/tags/$tag" -TimeoutSec 45
    $asset = $release.assets | Where-Object name -eq $name | Select-Object -First 1
    if (!$asset -or $asset.digest -notmatch '^sha256:([0-9a-fA-F]{64})$') {
        throw "GitHub did not return $name with a SHA-256 digest."
    }
    $zip = Join-Path $runDirectory $name
    Invoke-WebRequest -UseBasicParsing "https://github.com/mozilla/geckodriver/releases/download/$tag/$name" -OutFile $zip -TimeoutSec 120
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne $asset.digest.Substring(7)) { throw 'Driver download failed its SHA-256 check.' }
    Expand-Archive -LiteralPath $zip -DestinationPath $runDirectory
    $pending = Join-Path $cache ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::Copy((Join-Path $runDirectory 'geckodriver.exe'), $pending)
        try { [IO.File]::Move($pending, $exe) } catch [IO.IOException] { if (!(Test-Path -LiteralPath $exe)) { throw } }
    } finally { [IO.File]::Delete($pending) }
    return $exe
}

function Invoke-Driver($method, $path, $payload = $null, $seconds = 45) {
    $client = New-Object Net.WebClient
    $client.Proxy = $null
    $client.Encoding = [Text.Encoding]::UTF8
    try {
        $uri = "$driverUrl$path"
        if ($method -eq 'GET') { $task = $client.DownloadStringTaskAsync([uri]$uri) }
        else {
            $client.Headers['Content-Type'] = 'application/json; charset=utf-8'
            $json = if ($null -ne $payload) { ConvertTo-Json -InputObject $payload -Depth 12 -Compress } else { '' }
            $task = $client.UploadStringTaskAsync([uri]$uri, [string]$method, [string]$json)
        }
        if (!$task.Wait([TimeSpan]::FromSeconds($seconds))) {
            $client.CancelAsync()
            throw "Firefox timed out during $method $path."
        }
        $reply = ConvertFrom-Json -InputObject $task.GetAwaiter().GetResult()
        return $reply.value
    } catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [Net.WebException] -and $cause.Response) {
            $reader = New-Object IO.StreamReader($cause.Response.GetResponseStream())
            try { $detail = ($reader.ReadToEnd() | ConvertFrom-Json).value.message }
            finally { $reader.Dispose() }
            if ($detail) { throw $detail }
        }
        throw
    } finally { $client.Dispose() }
}

function Start-PrivateSearch {
    $prefs = @{ 'browser.privatebrowsing.autostart' = $true; 'intl.accept_languages' = 'en-US,en' }
    $options = @{ binary = $firefox; args = @('-private'); prefs = $prefs }
    $caps = @{ browserName = 'firefox'; pageLoadStrategy = 'eager'; 'moz:firefoxOptions' = $options }
    $session = Invoke-Driver POST '/session' @{ capabilities = @{ alwaysMatch = $caps } } 90
    $script:sessionPath = '/session/' + $session.sessionId
    $script:browserProcessId = [uint32]$session.capabilities.'moz:processID'
    $null = Invoke-Driver POST "$sessionPath/timeouts" @{ pageLoad = 30000; script = 10000 }
}

function Open-ImageSearch {
    Write-Host 'Firefox Private Browsing opened. Waiting 5 seconds before using the address bar.'
    Start-Sleep -Seconds 5
    $browser = Get-Process -Id $browserProcessId
    try {
        if (![ScreenQuestion.HotkeyNative]::ForegroundBelongsTo($browserProcessId)) {
            [void][ScreenQuestion.HotkeyNative]::SetForegroundWindow($browser.MainWindowHandle)
            Write-Host 'Bring the new private Firefox window to the foreground if it is behind another window.'
        }
        $focusWait = [Diagnostics.Stopwatch]::StartNew()
        while (![ScreenQuestion.HotkeyNative]::ForegroundBelongsTo($browserProcessId)) {
            if ($focusWait.Elapsed.TotalSeconds -ge 20) { throw 'Firefox did not get keyboard focus. Bring its private window forward and try again.' }
            Start-Sleep -Milliseconds 250
        }
        Send-FirefoxKeys '^l'
        Start-Sleep -Milliseconds 250
        Send-FirefoxKeys 'image search'
        Start-Sleep -Seconds 3
        Send-FirefoxKeys '{ENTER}'
        Write-Host 'Submitted image search. Waiting 3 seconds for results.'
        Start-Sleep -Seconds 3
    } finally { $browser.Dispose() }
}

function Send-FirefoxKeys([string]$keys) {
    if (![ScreenQuestion.HotkeyNative]::ForegroundBelongsTo($browserProcessId)) {
        throw 'Keyboard focus moved away from the private Firefox window during the address-bar search.'
    }
    [Windows.Forms.SendKeys]::SendWait($keys)
}

function Close-PrivateSearch {
    if ($sessionPath) {
        try { $null = Invoke-Driver DELETE $sessionPath $null 12 } catch { Write-Verbose $_.Exception.Message }
        $script:sessionPath = $null
    }
}

function Invoke-PageScript([string]$source) {
    Invoke-Driver POST "$sessionPath/execute/sync" @{ script = $source; args = @() }
}

# Shared by both polling stages. Verification and consent are completed by the operator.
$pageGuard = @'
const googleHost = host => /^(?:(?:www|images|lens|consent|sorry|ipv4|ipv6)\.)?google\.(?:com|[a-z]{2}|(?:co|com)\.[a-z]{2})$/i.test(host);
const onGoogle = googleHost(location.hostname);
const page = location.hostname + location.pathname;
if (/^about:(neterror|certerror|blocked)/.test(document.documentURI))
  return {error:'Firefox reported a network or certificate error on ' + page};
if (onGoogle) {
  if (location.hostname.startsWith('consent.') || [...document.querySelectorAll('form[action*="consent.google"]')].some(e => e.getClientRects().length))
    return {manual:'Google consent'};
  if (/^\/sorry(?:\/|$)/.test(location.pathname) || location.hostname.startsWith('sorry.') ||
      document.querySelector('#captcha-form,iframe[src*="recaptcha/api2/bframe"]') ||
      /our systems have detected unusual traffic/i.test((document.body?.innerText || '').slice(0,1500)))
    return {manual:'Google verification'};
}
'@

function Get-PageState([string]$action, [Diagnostics.Stopwatch]$timer) {
    $state = Invoke-PageScript ($pageGuard + [Environment]::NewLine + $action)
    if ($state.manual) {
        $timer.Stop()
        try {
            Write-Host ("{0} is open. Complete it in Firefox. The search will resume automatically." -f $state.manual)
            $manualWait = [Diagnostics.Stopwatch]::StartNew()
            do {
                Start-Sleep -Seconds 1
                if ($manualWait.Elapsed.TotalMinutes -ge 5) { throw 'The manual Google prompt is still open after 5 minutes.' }
                $state = Invoke-PageScript ($pageGuard + [Environment]::NewLine + $action)
            } while ($state.manual)
        } finally { $timer.Start() }
    }
    if ($state.error) { throw $state.error }
    return $state
}

function Send-Image {
    $locate = @'
const visible = e => e.getClientRects().length && getComputedStyle(e).visibility !== 'hidden';
const info = {page};
if (!/^https?:$/.test(location.protocol) || document.readyState === 'loading') return info;
const imagesHome = u => u.protocol === 'https:' && googleHost(u.hostname) &&
  (u.pathname === '/imghp' || (u.hostname.startsWith('images.') && u.pathname === '/'));
const here = new URL(location.href);
if (followImagesLink && !imagesHome(here) && !location.hostname.startsWith('lens.') && !window.__screenLensOpened) {
  for (const a of document.querySelectorAll('a[href]')) {
    if (!visible(a)) continue;
    let dest = new URL(a.href,location.href);
    if (googleHost(dest.hostname) && dest.pathname === '/url') {
      try { dest = new URL(dest.searchParams.get('q') || dest.searchParams.get('url')); } catch { continue; }
    }
    if (imagesHome(dest)) return {...info,imagesUrl:dest.href};
  }
}
if (!onGoogle) return info;
const file = [...document.querySelectorAll('input[type=file]')].find(e => !e.disabled && (!e.accept || /image|\.png/i.test(e.accept)));
if (file) return {...info,file};
const camera = [...document.querySelectorAll('[aria-label],[title],button,[role=button]')]
  .find(e => visible(e) && /search by image|search with (?:google )?lens|\u0627\u0644\u0628\u062d\u062b (?:\u062d\u0633\u0628 \u0627\u0644\u0635\u0648\u0631\u0629|\u0628\u0627\u0644\u0635\u0648\u0631|\u0628\u0627\u0633\u062a\u062e\u062f\u0627\u0645 \u0635\u0648\u0631\u0629)/i.test(
    [e.getAttribute('aria-label'),e.getAttribute('title'),e.childElementCount < 2 ? e.textContent : ''].join(' ')));
if (camera && !window.__screenLensOpened) {
  window.__screenLensOpened = true;
  (camera.closest('button,[role=button]') || camera).click();
  return {...info,opened:true};
}
return info;
'@
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $openedImages = $false
    $lastPage = ''
    while ($watch.Elapsed.TotalSeconds -lt 45) {
        $linkFlag = if ($openedImages) { 'false' } else { 'true' }
        $item = Get-PageState ("const followImagesLink = $linkFlag;" + [Environment]::NewLine + $locate) $watch
        $lastPage = $item.page
        if ($item.file) {
            $id = $item.file.'element-6066-11e4-a52e-4f735466cecf'
            if (!$id) { throw 'Firefox could not identify the image upload control.' }
            Write-Host 'Uploading the screenshot and waiting 3 seconds for the Lens results.'
            $null = Invoke-Driver POST "$sessionPath/element/$id/value" @{ text = $imagePath }
            Start-Sleep -Seconds 3
            return
        }
        if ($item.opened) { $openedImages = $true; Start-Sleep -Seconds 3; continue }
        if (!$openedImages -and ($item.imagesUrl -or ($lastPage -and $watch.Elapsed.TotalSeconds -ge 12))) {
            $destination = if ($item.imagesUrl) { $item.imagesUrl } else { 'https://images.google.com/' }
            $openedImages = $true
            Write-Host 'Opening Google Images. Waiting 3 seconds for the camera or upload control.'
            $null = Invoke-Driver POST "$sessionPath/url" @{ url = $destination }
            Start-Sleep -Seconds 3
            continue
        }
        Start-Sleep -Milliseconds 600
    }
    throw "Firefox reached '$lastPage', but the Google Images upload control was unavailable. Inspect the private window for the page shown."
}

function Read-Overview {
    $extract = @'
const visible = e => e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden';
const text = e => (e.innerText || '').trim();
const overview = /^AI Overview$/i;
if (!onGoogle) return null;
const marker = [...document.querySelectorAll('h1,h2,h3,[role=heading],span,div')]
  .find(e => e.childElementCount <= 1 && visible(e) && overview.test(text(e)));
if (!marker) {
  if (!window.__screenLensAll && /\/(search|v3\/results)/.test(location.pathname)) {
    const tabs = [...document.querySelectorAll('[role=tab],nav a,[role=navigation] a,a[href*="udm="]')];
    const all = tabs.find(e => visible(e) && /^All$/i.test(text(e)));
    if (all && all.getAttribute('aria-selected') !== 'true' && !all.matches('[aria-current=page]')) {
      window.__screenLensAll = true;
      if (all.getAttribute('role') === 'tab' || (all.href && all.href !== location.href)) all.click();
    }
  }
  return null;
}
const chrome = /^(?:AI Overview|AI-generated overview|Show (?:more|less)|Listen|Share|Copy|Feedback|Learn more|Sources?|Generating(?: an AI Overview)?[.\u2026]*|Thinking[.\u2026]*)$/i;
for (let box = marker.parentElement; box && !box.matches('main,body,#search,#rso,[role=main]'); box = box.parentElement) {
  if (box.querySelector('a h3,h3 a,[role=navigation],nav')) break;
  if (box.querySelector('[aria-busy=true]')) return null;
  const lines = text(box).split(/\n+/).map(s => s.trim());
  const start = lines.findIndex(s => overview.test(s));
  if (start < 0) continue;
  const content = [];
  for (const line of lines.slice(start + 1)) {
    if (/^(?:Visual matches|People also ask|Search results|Related searches|AI Mode|Explore more|Dive deeper in AI Mode|AI (?:responses|overviews) may include mistakes)\b/i.test(line)) break;
    if (line && !chrome.test(line) && !/^(?:\+?\d+|[.\u2026]+)$/.test(line)) content.push(line);
  }
  if (!content.length) continue;
  const more = [...box.querySelectorAll('button,[role=button]')].find(e => visible(e) && /^Show more$/i.test((e.getAttribute('aria-label') || text(e)).trim()));
  if (more && !window.__screenLensExpanded) { window.__screenLensExpanded = true; more.click(); return null; }
  return {answer:content.join('\n')};
}
return null;
'@
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $last = ''
    $since = 0
    while ($watch.Elapsed.TotalSeconds -lt $ResultTimeoutSeconds) {
        $result = Get-PageState $extract $watch
        if ($result.answer -and $result.answer -ceq $last) {
            if ($watch.Elapsed.TotalMilliseconds - $since -ge 2500) { return $last }
        } else {
            $last = $result.answer
            $since = $watch.Elapsed.TotalMilliseconds
        }
        Start-Sleep -Milliseconds 500
    }
    throw 'No readable AI Overview appeared before the timeout. The private results window is open for inspection.'
}

$firefox = Find-Firefox
$runDirectory = Join-Path ([IO.Path]::GetTempPath()) ('screen-lens-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($runDirectory)
$imagePath = Join-Path $runDirectory 'question.png'
$sessionPath = $null
$driverProcess = $null
$captureRegistered = $false
$stopRegistered = $false
try {
    $driverExe = Get-Driver
    $socket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $socket.Start()
    try { $port = $socket.LocalEndpoint.Port } finally { $socket.Stop() }
    $driverUrl = "http://127.0.0.1:$port"
    $driverProcess = Start-Process -FilePath $driverExe -ArgumentList "--host 127.0.0.1 --port $port" -WindowStyle Hidden -PassThru
    $ready = $false
    for ($i = 0; $i -lt 40; $i++) {
        if ($driverProcess.HasExited) { throw 'geckodriver exited at startup. Restart the script to try a new local port.' }
        try { $ready = (Invoke-Driver GET '/status' $null 2).ready } catch { $ready = $false }
        if ($ready) { break }
        Start-Sleep -Milliseconds 200
    }
    if (!$ready) { throw 'PowerShell could not connect to the local Firefox driver.' }
    $key = [uint32]([Windows.Forms.Keys]$CaptureKey)
    [ScreenQuestion.HotkeyNative]::Register(1, $key, "Ctrl+Alt+$CaptureKey")
    $captureRegistered = $true
    [ScreenQuestion.HotkeyNative]::Register(2, 0x79, 'Ctrl+Alt+F10')
    $stopRegistered = $true
    Write-Host "Ready. Ctrl+Alt+$CaptureKey searches the active monitor. Ctrl+Alt+F10 stops."
    $stop = $false
    while (!$stop) {
        $eventId = [ScreenQuestion.HotkeyNative]::TakeHotkey()
        if ($eventId -eq 2) { break }
        if ($eventId -ne 1) { Start-Sleep -Milliseconds 90; continue }
        try {
            Save-ActiveMonitorImage
            if ($sessionPath) { Close-PrivateSearch }
            Start-PrivateSearch
            Open-ImageSearch
            Send-Image
            $answer = Read-Overview
            Close-PrivateSearch
            [IO.File]::Delete($imagePath)
            [ScreenQuestion.HotkeyNative]::ShowResult($answer, 'Google Lens - AI Overview', $false)
        } catch {
            [IO.File]::Delete($imagePath)
            $message = $_.Exception.Message
            Write-Warning $message
            [ScreenQuestion.HotkeyNative]::ShowResult($message, 'Google Lens', $true)
        } finally {
            [IO.File]::Delete($imagePath)
        }
        # Discard capture presses queued during a search and honor a queued stop.
        while (($queued = [ScreenQuestion.HotkeyNative]::TakeHotkey()) -ne 0) {
            if ($queued -eq 2) { $stop = $true }
        }
    }
} finally {
    if ($stopRegistered) { [ScreenQuestion.HotkeyNative]::Release(2) }
    if ($captureRegistered) { [ScreenQuestion.HotkeyNative]::Release(1) }
    Close-PrivateSearch
    if ($driverProcess) {
        if (!$driverProcess.HasExited) { $driverProcess.Kill() }
        $driverProcess.Dispose()
    }
    # The directory and filenames are private to this invocation.
    foreach ($file in [IO.Directory]::GetFiles($runDirectory)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($runDirectory)
}
