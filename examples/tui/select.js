// UTF-8, one item per line. Return the original item, never the display string.
let input = "", items = [], index = 0;
stdin.onData(s => input += s);
stdin.onEnd(() => {
    items = input.split(/\r\n?|\n/).filter(Boolean);
    if (!items.length) return exit(1);
    draw();
});
function draw() {
    const {cols, rows} = tty.size();
    const start = Math.max(0, index - rows + 1);
    const lines = items.slice(start, start + rows).map((item, i) => {
        let text = "", used = 0;
        for (const c of item.replace(/[\x00-\x1f\x7f-\x9f]/g, "?")) {
            used += tty.width(c);
            if (used > cols) break;
            text += c;
        }
        return start + i === index ? "\x1b[7m" + text + "\x1b[0m" : text;
    });
    tty.write("\x1b[?25l\x1b[2J\x1b[H" + lines.join("\r\n"));
}
tty.onResize(draw);
tty.onKey(key => {
    if (key === "Escape") return exit(130);
    if (!items.length) return;
    if (key === "Up") index = Math.max(0, index - 1);
    if (key === "Down") index = Math.min(items.length - 1, index + 1);
    if (key === "Enter") {
        stdout.write(items[index] + "\n");
        return exit(0);
    }
    draw();
});
