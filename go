# Download and start the Firefox Lens listener from Windows PowerShell.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $installDir = Join-Path $env:LOCALAPPDATA 'ScreenQuestionLens\bin'
    [void][IO.Directory]::CreateDirectory($installDir)

    function Set-ScreenQuestionPath([string[]] $Directories) {
        $userEnvironment = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
        try {
            $userPath = [string] $userEnvironment.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
            $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
            $savedEntries = [Environment]::ExpandEnvironmentVariables("$machinePath;$userPath") -split ';' |
                ForEach-Object { $_.Trim().Trim('"').TrimEnd('\') }
            $missing = $Directories | Where-Object { $savedEntries -notcontains $_.TrimEnd('\') }

            if ($missing) {
                # Preserve expandable entries such as %USERPROFILE%\bin as written.
                $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
                if ($userEnvironment.GetValueNames() -contains 'Path') {
                    $kind = $userEnvironment.GetValueKind('Path')
                }
                $newPath = (@($userPath.TrimEnd(';')) + @($missing) | Where-Object { $_ }) -join ';'
                $userEnvironment.SetValue('Path', $newPath, $kind)
            }
        } finally {
            $userEnvironment.Dispose()
        }

        foreach ($dir in $Directories) {
            $sessionEntries = $env:Path -split ';' | ForEach-Object { $_.Trim().Trim('"').TrimEnd('\') }
            if ($sessionEntries -notcontains $dir.TrimEnd('\')) {
                $env:Path = "$dir;$env:Path"
            }
        }

        if ($missing) {
            # Refresh the environment inherited by new windows opened from Explorer.
            if (-not ('ScreenQuestion.SetupEnvironment' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace ScreenQuestion {
    public static class SetupEnvironment {
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr SendMessageTimeout(IntPtr window, uint message,
            UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);

        public static void Refresh() {
            UIntPtr result;
            SendMessageTimeout(new IntPtr(0xffff), 0x001a, UIntPtr.Zero, "Environment", 2, 1000, out result);
        }
    }
}
'@
            }
            [ScreenQuestion.SetupEnvironment]::Refresh()
        }
    }

    $listener = Join-Path $installDir 'Screen-Question-Lens.ps1'
    $launcher = Join-Path $installDir 'lens.cmd'
    $pending = Join-Path $installDir ([guid]::NewGuid().ToString('N') + '.ps1')
    $uri = 'https://raw.githubusercontent.com/Abdo-M23/screen-question/main/Screen-Question-Lens.ps1'
    try {
        Invoke-WebRequest -UseBasicParsing $uri -OutFile $pending
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($pending, [ref]$tokens, [ref]$errors)
        if ($errors -or !$ast.ParamBlock) { throw 'GitHub did not return a valid Lens listener.' }
        Unblock-File -LiteralPath $pending
        if ([IO.File]::Exists($listener)) {
            [IO.File]::Replace($pending, $listener, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($pending, $listener)
        }
        $command = '"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -STA -ExecutionPolicy RemoteSigned -File "%~dp0Screen-Question-Lens.ps1" %*'
        [IO.File]::WriteAllLines($launcher, [string[]]@('@echo off', $command), [Text.Encoding]::ASCII)
        Set-ScreenQuestionPath @($installDir)
    } finally { [IO.File]::Delete($pending) }

    Write-Host 'Installed. Next time, type lens.'
    & $launcher
}
