param([Parameter(Mandatory)][string]$Exe, [string]$Capture)
$ErrorActionPreference = 'Stop'
$app = (Resolve-Path $Exe).Path
$examples = (Resolve-Path "$PSScriptRoot/../examples/tui").Path
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class TuiTest {
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr w, uint msg, int a, int b);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr w, int index);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr w, int x,int y,int width,int height,bool paint);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr w,[Out] int[] r);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@
$dir = [IO.Directory]::CreateTempSubdirectory('termole-tui-').FullName
function Invoke-TuiTest($program, $argv, $keys, $code, $expected, $label) {
    $si = [Diagnostics.ProcessStartInfo]::new($program)
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $program -ne $app
    $si.WorkingDirectory = $dir
    $si.Environment['XDG_CONFIG_HOME'] = $dir
    $si.RedirectStandardOutput = $true
    $si.RedirectStandardError = $true
    $si.RedirectStandardInput = $true
    $si.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $si.StandardOutputEncoding = [Text.Encoding]::UTF8
    foreach ($arg in $argv) { $si.ArgumentList.Add($arg) }
    $p = [Diagnostics.Process]::Start($si)
    try {
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        if ($label -eq 'select') { $p.StandardInput.WriteLine("one`n中文") }
        if ($label -eq 'stream') {
            $data = [Text.Encoding]::UTF8.GetBytes($expected)
            $p.StandardInput.BaseStream.Write($data,0,16384)
            Start-Sleep -Milliseconds 100
            $p.StandardInput.BaseStream.Write($data,16384,$data.Length-16384)
        }
        $p.StandardInput.Close()
        if ($keys.Count) {
            $limit = [DateTime]::UtcNow.AddSeconds(10)
            do {
                Start-Sleep -Milliseconds 80
                $child = if ($program -eq $app) { $p } else {
                    Get-Process termole -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -eq $title }
                }
                if ($child) { $child.Refresh() }
                if ($p.HasExited) { throw "$label exited $($p.ExitCode): $($err.Result)" }
                if ([DateTime]::UtcNow -gt $limit) { throw "$label launch failed" }
            } until ($child -and $child.MainWindowHandle -ne 0)
            $hwnd = $child.MainWindowHandle
            if ($label -eq 'hello') {
                $children = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($child.Id)"
                if ($children) { throw "unexpected child process $($children.Name)" }
                if (![TuiTest]::MoveWindow($hwnd,150,150,660,320,$true)) { throw 'resize failed' }
                Start-Sleep -Milliseconds 400
                if ($Capture -and [TuiTest]::GetForegroundWindow() -eq $hwnd) {
                    Add-Type -AssemblyName System.Drawing
                    $bmp = [Drawing.Bitmap]::new(600,210)
                    $g = [Drawing.Graphics]::FromImage($bmp)
                    try {
                        $g.CopyFromScreen(166,194,0,0,$bmp.Size)
                        $bmp.Save($Capture,[Drawing.Imaging.ImageFormat]::Png)
                    } finally { $g.Dispose(); $bmp.Dispose() }
                }
            } elseif ([TuiTest]::GetWindowLong($hwnd,-16) -band 0xc40000) { throw 'not borderless' }
            if ($label -eq 'external') {
                [void][TuiTest]::PostMessage($hwnd,16,0,0)
                $keys = @()
            }
            if ($label -eq 'mouse') {
                foreach ($msg in 513,514) {
                    if (![TuiTest]::PostMessage($hwnd,$msg,0,((30 -shl 16) + 30))) { throw 'mouse failed' }
                }
                $keys = @()
            }
            foreach ($k in $keys) {
                if (![TuiTest]::PostMessage($hwnd,256,$k,1)) { throw 'key failed' }
            }
        }
        if (!$p.WaitForExit(10000)) { throw "$label timeout" }
        $diagnostic = if ($label -eq 'stream') { "diagnostic" } else { "" }
        if ($p.ExitCode -ne $code -or $out.Result.Replace([string][char]13,"").Trim() -cne $expected -or $err.Result -cne $diagnostic) {
            throw "$label code=$($p.ExitCode) out=[$($out.Result)] err=[$($err.Result)]"
        }
        "$label passed"
    } finally {
        if (!$p.HasExited) { $p.Kill($true) }
        $p.Dispose()
    }
}
try {
    # Exercise the same standalone layout as the distributed executable.
    Copy-Item -LiteralPath $app -Destination "$dir/termole.exe"
    $app = Join-Path $dir 'termole.exe'
    $title = "TUI-$PID"
    Invoke-TuiTest $app @('--js',"$examples/hello.js") @(27) 0 '' hello
    $options = @('--pipe','--borderless','-T',$title,'-W','40x6','--js',"$examples/confirm.js")
    Invoke-TuiTest $app $options @(13) 1 'no' deny
    Invoke-TuiTest $app $options @(27) 130 '' cancel
    [IO.File]::WriteAllText("$dir/io.js", @"
if (args[0] !== "input" || !env.XDG_CONFIG_HOME || typeof termole !== "undefined") exit(2);
let result = "";
stdin.onData(s => result += s);
stdin.onEnd(() => {
    const id = setInterval(() => exit(8), 1000);
    clearInterval(id);
    setTimeout(() => {
        tty.write("display only");
        stderr.write("diagnostic");
        stdout.write(result);
        exit(37);
    }, 5);
});
"@)
    Invoke-TuiTest $app @('--pipe','--stderr','--js','io.js','--','input') @() 37 ('a'*16383 + '中文' + 'b'*40000) stream
    Invoke-TuiTest $app @('--pipe','--borderless','--js',"$examples/select.js") @(40,13) 0 '中文' select
    [IO.File]::WriteAllText("$dir/mouse.js", @"
let down = false;
tty.onMouse(m => {
    if (m.type === "down") down = m.x >= 0 && m.y >= 0;
    if (m.type === "up") exit(down ? 0 : 1);
});
"@)
    Invoke-TuiTest $app @('--borderless','--js','mouse.js') @(1) 0 '' mouse
    Invoke-TuiTest $app @('--borderless','-e','cmd.exe','/d','/k') @(0x73) 1 '' external
    # Concurrent hosted programs must keep separate globals and callbacks.
    $serverInfo = [Diagnostics.ProcessStartInfo]::new($app,'--server --print-pid ready.pid')
    $serverInfo.UseShellExecute = $false
    $serverInfo.WorkingDirectory = $dir
    $serverInfo.Environment['XDG_CONFIG_HOME'] = $dir
    $server = [Diagnostics.Process]::Start($serverInfo)
    $clients = @()
    try {
        $limit = [DateTime]::UtcNow.AddSeconds(8)
        while (!(Test-Path "$dir/ready.pid")) {
            if ($server.HasExited -or [DateTime]::UtcNow -gt $limit) { throw 'server startup failed' }
            Start-Sleep -Milliseconds 40
        }
        [IO.File]::WriteAllText("$dir/hosted.js",'globalThis.value=args[0]; setTimeout(()=>{stdout.write(value);exit(0)},400)')
        foreach ($item in 'first','second') {
            $client = [Diagnostics.ProcessStartInfo]::new($app,"--client $($server.Id) --pipe --js hosted.js -- $item")
            $client.WorkingDirectory = $dir
            $client.UseShellExecute = $false
            $client.RedirectStandardInput = $true
            $client.RedirectStandardOutput = $true
            $p = [Diagnostics.Process]::Start($client)
            $clients += $p
            $p.StandardInput.Close()
        }
        foreach ($p in $clients) {
            $token = if ($p -eq $clients[0]) { 'first' } else { 'second' }
            if (!$p.WaitForExit(8000) -or $p.ExitCode -ne 0 -or $p.StandardOutput.ReadToEnd() -cne $token) { throw 'hosted result mismatch' }
        }
        'Server passed'
    } finally {
        foreach ($p in ($clients + $server)) {
            if (!$p.HasExited) { $p.Kill(); $p.WaitForExit() }
            $p.Dispose()
        }
    }
    Copy-Item "$examples/confirm.js" $dir
    [IO.File]::WriteAllText("$dir/check.cmd", '@echo off' + [Environment]::NewLine +
        "termole.exe --pipe --borderless -T $title -W 40x6 --js confirm.js" + [Environment]::NewLine + 'echo STATUS=%errorlevel%')
    Invoke-TuiTest cmd.exe @('/d','/c','check.cmd') @(9,13) 0 ("yes" + [char]10 + "STATUS=0") CMD
    $ps = '$r = & "{0}" --pipe --borderless -T {1} -W 40x6 --js "{2}\confirm.js"; "RESULT=$r STATUS=$LASTEXITCODE"' -f $app,$title,$examples
    [IO.File]::WriteAllText("$dir/check.ps1",$ps)
    Invoke-TuiTest powershell.exe @('-NoProfile','-File','check.ps1') @(13) 0 'RESULT=no STATUS=1' PowerShell
} finally { [IO.Directory]::Delete($dir,$true) }
