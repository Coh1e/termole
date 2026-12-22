# Run with pwsh -STA on an unlocked desktop with Clink on PATH.
param([Parameter(Mandatory)][string]$Exe, [switch]$Scripted, [string]$Capture)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class PasteUI {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr w, uint cmd);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr w, int index);
    [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr w);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr w, uint msg, int a, int b);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(long pt);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint x,uint y,uint data,UIntPtr extra);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr w,IntPtr z,int x,int y,int cx,int cy,uint flags);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr GetProp(IntPtr w, string name);
    [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr w, [Out] int[] r);
}
"@
function Wait-ForCondition($test, $label) {
    $limit = [DateTime]::UtcNow.AddSeconds(8)
    do {
        if ($proc.HasExited) { throw "$name exited ($($proc.ExitCode))" }
        if (& $test) { return }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $limit)
    throw "$name timed out waiting for $label"
}
function Send-TestKeys($keys) {
    $focus = [PasteUI]::GetForegroundWindow()
    if ($focus -ne $hwnd -and [PasteUI]::GetWindow($focus,4) -ne $hwnd) { throw "$name lost focus" }
    if ([PasteUI]::GetClipboardSequenceNumber() -ne $seq) { throw 'Clipboard changed' }
    [Windows.Forms.SendKeys]::SendWait($keys)
}
function Get-PastePrompt {
    if ($useDialog) {
        $fg = [PasteUI]::GetForegroundWindow()
        return $fg -ne 0 -and [PasteUI]::GetWindow($fg,4) -eq $hwnd -and ![PasteUI]::IsWindowEnabled($hwnd)
    }
    [PasteUI]::GetProp($hwnd, 'Termole.Confirmation').ToInt64() -eq 4
}
function Get-PreviewPixels {
    $r = [int[]]::new(4)
    if (![PasteUI]::GetWindowRect($hwnd,$r)) { throw 'Window unavailable' }
    $left = ($r[0]+$r[2])/2-200
    $top = ($r[1]+$r[3])/2-60
    if ($useDialog) {
        $left = $r[0]+50
        $top = $r[1]+80
    }
    $bmp = [Drawing.Bitmap]::new(400,160)
    $gfx = [Drawing.Graphics]::FromImage($bmp)
    try {
        $gfx.CopyFromScreen($left,$top,0,0,$bmp.Size)
        for ($y=0; $y -lt 160; $y+=3) {
            for ($x=0; $x -lt 400; $x+=4) { $bmp.GetPixel($x,$y).ToArgb() }
        }
    } finally { $gfx.Dispose(); $bmp.Dispose() }
}
function Test-PasteShell($name, $command) {
    $useDialog = $Scripted -and $name -notin 'Fallback','Invalid'
    $state = [IO.Directory]::CreateDirectory((Join-Path $dir $name)).FullName
    $ready = Join-Path $state 'ready'
    $first = Join-Path $state 'first'
    $second = Join-Path $state 'second'
    Copy-Item (Join-Path $dir 'probe.js') $state
    $info = [Diagnostics.ProcessStartInfo]::new($app)
    $info.UseShellExecute = $false
    $info.WorkingDirectory = $state
    $info.Environment['XDG_CONFIG_HOME'] = $dir
    $info.Environment['PROMPT'] = 'PasteReady$G'
    if ($name -eq 'Clink') {
        # A prompt filter proves the DLL loaded into the interactive CMD.
        $info.Environment['PROMPT'] = '$G'
        [IO.File]::WriteAllText((Join-Path $state 'paste.lua'), @"
local filter = clink.promptfilter(1)
function filter:filter(prompt)
    return 'PasteReady>', false
end
"@)
    }
    $theme = if ($name -eq 'PowerShell') { 'light' } else { 'dark' }
    if ($Scripted) {
        $entry = 'paste.js'
        if ($name -eq 'Fallback') { $entry = 'missing.js' }
        if ($name -eq 'Invalid') {
            $entry = 'invalid.js'
            [IO.File]::WriteAllText("$state/invalid.js",'function broken(')
        }
        if ($name -eq 'Isolation') {
            $entry = 'isolation.js'
            [IO.File]::WriteAllText("$state/isolation.js",@"
let data = "";
stdin.onData(s => data += s);
stdin.onEnd(() => {
    const r = JSON.parse(data);
    if (typeof termole !== "undefined" || typeof setTimeout !== "function" ||
        r.type !== "paste" || r.lines !== 2 || r.preview !== "echo PasteFirst 中文 ★\necho PasteSecond" ||
        r.bytes !== 43) throw Error("invalid payload");
    tty.write("Checking original snapshot\r\n".repeat(9));
});
tty.onKey(key => {
    stdout.write("echo REPLACED");
    if (key === "Enter") exit(1);
    if (key === "Tab") exit(0);
});
"@)
        }
        if ($name -eq 'Error') {
            $entry = 'throw.js'
            [IO.File]::WriteAllText("$state/throw.js",'tty.onKey(() => { exit(0); throw Error("intentional failure"); });')
        }
        Copy-Item "$PSScriptRoot/../examples/tui/paste.js" $state
        [IO.File]::WriteAllText("$state/test.toml","[tui]`npaste='$entry'")
        $info.ArgumentList.Add('-c')
        $info.ArgumentList.Add("$state/test.toml")
    }
    $size = if ($name -eq 'Small') { '26x9' } else { '80x20' }
    foreach ($arg in (@('-W',$size,'-o',"initial-color-theme=$theme",'--script','probe.js','-e') + $command)) { $info.ArgumentList.Add($arg) }
    $proc = [Diagnostics.Process]::Start($info)
    try {
        Wait-ForCondition { $proc.Refresh(); $proc.MainWindowHandle -ne 0 -and [IO.File]::Exists($ready) } 'shell prompt'
        $hwnd = $proc.MainWindowHandle
        # Startup focus can still be in transition when the first prompt arrives.
        if ([PasteUI]::GetForegroundWindow() -ne $hwnd) {
            [void][PasteUI]::SetForegroundWindow($hwnd)
            Start-Sleep -Milliseconds 200
            if ([PasteUI]::GetForegroundWindow() -ne $hwnd) {
                # Only click an unobstructed point in this test's own empty client area.
                $r = [int[]]::new(4)
                $old = [Windows.Forms.Cursor]::Position
                if (![PasteUI]::GetWindowRect($hwnd,$r)) { throw 'Window unavailable' }
                $pt = [Drawing.Point]::new(($r[0]+$r[2])/2,$r[3]-60)
                try {
                    [void][PasteUI]::SetWindowPos($hwnd,[IntPtr](-1),0,0,0,0,3)
                    Start-Sleep -Milliseconds 100
                    if ([PasteUI]::WindowFromPoint(([long]$pt.Y -shl 32) + $pt.X) -ne $hwnd) { throw 'Test window obstructed' }
                    [Windows.Forms.Cursor]::Position = $pt
                    Start-Sleep -Milliseconds 80
                    if ([Windows.Forms.Cursor]::Position -ne $pt -or [PasteUI]::WindowFromPoint(([long]$pt.Y -shl 32) + $pt.X) -ne $hwnd) { throw 'Pointer moved' }
                    [PasteUI]::mouse_event(6,0,0,0,[UIntPtr]::Zero)
                } finally {
                    [void][PasteUI]::SetWindowPos($hwnd,[IntPtr](-2),0,0,0,0,3)
                    [Windows.Forms.Cursor]::Position = $old
                }
            }
        }
        Wait-ForCondition { [PasteUI]::GetForegroundWindow() -eq $hwnd } 'foreground'
        Start-Sleep -Milliseconds 300
        $before = Get-PreviewPixels
        Send-TestKeys '^+v'
        Wait-ForCondition { Get-PastePrompt } 'paste preview'
        Start-Sleep -Milliseconds 180
        if ($useDialog) {
            $popup = [PasteUI]::GetForegroundWindow()
            $style = [PasteUI]::GetWindowLong($popup,-16)
            $ex = [PasteUI]::GetWindowLong($popup,-20)
            if (($style -band 0xc40000) -or ($ex -band 8) -or !($ex -band 128)) { throw 'Unexpected popup style' }
            if ($name -eq 'ParentClose') {
                [void][PasteUI]::PostMessage($hwnd,16,0,0)
                if (!$proc.WaitForExit(5000)) { throw 'Parent close blocked' }
                "$name passed"
                return
            }
            if ($name -in 'Error','Close') {
                if ($name -eq 'Error') { Send-TestKeys '{ENTER}' }
                else { [void][PasteUI]::PostMessage($popup,16,0,0) }
                Wait-ForCondition { [PasteUI]::GetForegroundWindow() -eq $hwnd } 'owner focus'
                Start-Sleep -Milliseconds 300
                if ([IO.File]::Exists($first) -or [PasteUI]::GetProp($hwnd,'Termole.Confirmation') -ne 0) { throw "$name leaked or reprompted" }
                "$name passed"
                return
            }
            if ($Capture -and $name -in 'CMD','Paging','Small') {
                $r = [int[]]::new(4)
                if (![PasteUI]::GetWindowRect($popup,$r)) { throw 'popup size' }
                $bmp = [Drawing.Bitmap]::new(($r[2]-$r[0]),($r[3]-$r[1]))
                $g = [Drawing.Graphics]::FromImage($bmp)
                try {
                    $g.CopyFromScreen($r[0],$r[1],0,0,$bmp.Size)
                    $bmp.Save((Join-Path $Capture "$name-tui.png"),[Drawing.Imaging.ImageFormat]::Png)
                } finally { $g.Dispose(); $bmp.Dispose() }
            }
        }
        $after = Get-PreviewPixels
        $changed = 0
        for ($i=0; $i -lt $before.Count; $i++) { if ($before[$i] -ne $after[$i]) { $changed++ } }
        if ($changed -lt 100) { throw "$name invisible preview ($changed samples)" }
        if ($name -in 'Paging','Long') {
            Send-TestKeys '{PGDN}'
            Start-Sleep -Milliseconds 180
            $page = Get-PreviewPixels
            $diff = 0
            for ($i=0; $i -lt $page.Count; $i++) { if ($page[$i] -ne $after[$i]) { $diff++ } }
            if ($diff -lt 10) { throw 'Page Down did not change the preview' }
            Send-TestKeys '{PGUP}{ESC}'
            Wait-ForCondition { !(Get-PastePrompt) } 'Esc'
            Start-Sleep -Milliseconds 300
            if ([IO.File]::Exists($first)) { throw 'Esc leaked clipboard text' }
            "$name passed, $diff changed samples after Page Down"
            return
        }
        Send-TestKeys '{ENTER}'
        Wait-ForCondition { !(Get-PastePrompt) } 'default No'
        Start-Sleep -Milliseconds 300
        if ([IO.File]::Exists($first) -or [IO.File]::Exists($second)) { throw "$name leaked rejected text" }
        Wait-ForCondition { [PasteUI]::GetForegroundWindow() -eq $hwnd } 'focus restoration'
        Send-TestKeys '^+v'
        Wait-ForCondition { Get-PastePrompt } 'second preview'
        if ($name -eq 'Isolation') { Send-TestKeys '{TAB}' } else { Send-TestKeys '{TAB}{ENTER}' }
        Wait-ForCondition { !(Get-PastePrompt) -and [IO.File]::Exists($first) -and [IO.File]::Exists($second) } 'accepted text'
        "$name passed, $changed changed samples"
    } finally {
        if (!$proc.HasExited) { $proc.Kill($true); $proc.WaitForExit() }
        $proc.Dispose()
    }
}
$app = (Resolve-Path $Exe).Path
$null = Get-Command clink
$dir = [IO.Directory]::CreateTempSubdirectory('termole-paste-').FullName
$seq = $null
try {
    Copy-Item -LiteralPath $app -Destination (Join-Path $dir 'termole.exe')
    $app = Join-Path $dir 'termole.exe'
    [IO.File]::WriteAllText((Join-Path $dir 'probe.js'), @"
termole.on("ready", () => {
    const markers = {ready: "PasteReady>", first: "PasteFirst", second: "PasteSecond"};
    setInterval(() => {
        const text = termole.text("visible");
        for (const key of Object.keys(markers)) {
            if (!text.includes(markers[key])) continue;
            termole.writeFile("./" + key, "ok");
            delete markers[key];
        }
    }, 50);
});
"@)
    $initial = [PasteUI]::GetClipboardSequenceNumber()
    $original = [Windows.Forms.Clipboard]::GetDataObject()
    $saved = [Windows.Forms.DataObject]::new()
    if ($original) {
        foreach ($format in $original.GetFormats($false)) {
            $value = $original.GetData($format,$false)
            if ($format -eq "Bitmap" -and !$value) { $value = [Windows.Forms.Clipboard]::GetImage() }
            if ($null -eq $value) { throw "Cannot preserve $format" }
            $saved.SetData($format,$false,$value)
        }
    }
    if ([PasteUI]::GetClipboardSequenceNumber() -ne $initial) { throw 'Clipboard changed during backup' }
    [Windows.Forms.Clipboard]::SetText("echo PasteFirst 中文 ★`r`necho PasteSecond")
    $seq = [PasteUI]::GetClipboardSequenceNumber()
    Test-PasteShell CMD @('cmd.exe','/d')
    Test-PasteShell Clink @('cmd.exe','/d','/k','clink inject --quiet --profile . --scripts .')
    Test-PasteShell PowerShell @('powershell.exe','-NoLogo','-NoProfile','-NoExit','-Command',"function prompt { 'PasteReady>' }")
    if ($Scripted) {
        Test-PasteShell Pwsh @('pwsh.exe','-NoLogo','-NoProfile','-NoExit','-Command',"function prompt { 'PasteReady>' }")
        foreach ($case in 'Small','ParentClose','Close','Error','Fallback','Invalid','Isolation') { Test-PasteShell $case @('cmd.exe','/d') }
    }
    Test-PasteShell Bracketed @('cmd.exe','/d','/k','prompt $e[?2004hPasteReady$G')
    if ([PasteUI]::GetClipboardSequenceNumber() -ne $seq) { throw 'Clipboard changed' }
    if ($Scripted) {
        [Windows.Forms.Clipboard]::SetText("echo PasteFirst " + ("1234567890中文" * 180) + "`r`necho done")
        $seq = [PasteUI]::GetClipboardSequenceNumber()
        Test-PasteShell Long @('cmd.exe','/d')
        if ([PasteUI]::GetClipboardSequenceNumber() -ne $seq) { throw 'Clipboard changed' }
    }
    cmd.exe /d /c '(for /L %i in (1,1,200) do @echo echo PasteFirst-Line-%i) | clip'
    $seq = [PasteUI]::GetClipboardSequenceNumber()
    if ($LASTEXITCODE -or ![Windows.Forms.Clipboard]::GetText().Contains('PasteFirst-Line-200')) { throw 'clip failed' }
    Test-PasteShell Paging @('cmd.exe','/d')
} finally {
    if ($seq -and [PasteUI]::GetClipboardSequenceNumber() -eq $seq) {
        if ($original) { [Windows.Forms.Clipboard]::SetDataObject($saved,$true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
    [IO.Directory]::Delete($dir,$true)
}
