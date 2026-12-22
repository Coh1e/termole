// Exercise interactive shell parsing, not a .cmd/.ps1 script, an extra
// pipeline stage or a parent that explicitly redirects the tested stdout.
termole.on("ready", () => {
    const send = line => termole.send(line + "\r");
    const steps = [];
    function expect(line, marker) {
        steps.push({line, marker});
    }
    expect("echo 77| .\\termole.exe --pipe -e findstr.exe /x 77", "77");
    expect("echo CMD=%errorlevel%", "CMD=0");
    expect("where.exe fzf.exe >nul 2>&1 && echo HAS-FZF || echo NO-FZF", /^(HAS|NO)-FZF$/);

    function powershell(exe) {
        // Include the executable name so PowerShell 7 cannot pass by matching
        // a result still visible from Windows PowerShell.
        function capture(name, input, command, expected) {
            const key = exe + "-" + name + "=";
            expect('$LASTEXITCODE=123; $r=' + input + ' | .\\termole.exe --pipe ' + command +
                '; "' + key + '[$r]/$LASTEXITCODE"', key + expected);
        }
        expect(exe + " -NoLogo -NoProfile -NoExit -Command \"function prompt { 'READY-' + '" + exe + ">' }; if (Get-Command Set-PSReadLineOption -ErrorAction Ignore) { Set-PSReadLineOption -HistorySaveStyle SaveNothing }\"", "READY-" + exe + ">");
        capture("GOT", "1..1000", "-e findstr.exe /x 777", "[777]/0");
        capture("EMPTY", "1..10", "-e findstr.exe /x 999", "[]/1");
        if (fzf) capture("FZF", "1..1000", "-W 60x15 -e fzf.exe --layout=reverse --query=777 --bind=load:accept", "[777]/0");
        expect("exit 39", null);
        expect("echo " + exe + "-BACK=%errorlevel%", exe + "-BACK=39");
    }
    let fzf = false;
    // The window's ready event can precede CMD enabling line input.
    let current = {marker: />$/};
    let deadline = Date.now() + 12000;
    function next() {
        current = steps.shift();
        if (!current) return send("exit 42");
        deadline = Date.now() + 12000;
        const step = current;
        setTimeout(() => {
            send(step.line);
            if (step.marker === null) next();
        }, 500);
    }
    const timer = setInterval(() => {
        if (!current || current.marker === null) return;
        const rows = termole.text("visible").split("\n").map(s => s.trim());
        // ConPTY may mark the prompt's last physical row as soft-wrapped.
        // Only accept joined result suffixes that cannot occur in the input.
        const marker = current.marker;
        const hit = rows.find(s => typeof marker === "string"
            ? s === marker || (marker.includes(".exe-") && s.endsWith(marker))
            : marker.test(s));
        if (!hit) {
            if (Date.now() < deadline) return;
            clearInterval(timer);
            termole.closeSession(termole.sessions().find(s => s.current).id);
            throw Error("missing " + current.marker + ": " + rows.filter(Boolean).join(" / ").slice(-135));
        }
        if (hit.endsWith("-FZF")) {
            fzf = hit === "HAS-FZF";
            if (fzf) expect("(for /L %i in (1,1,100) do @echo %i) | .\\termole.exe --pipe -e fzf.exe --query=88 --bind=load:accept", "88");
            powershell("powershell.exe");
            expect("where.exe pwsh.exe >nul 2>&1 && echo HAS-PWSH || echo NO-PWSH", /^(HAS|NO)-PWSH$/);
        } else if (hit === "HAS-PWSH") powershell("pwsh.exe");
        next();
    }, 50);
});
