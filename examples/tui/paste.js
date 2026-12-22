// JSON on stdin. The host keeps the original action and clipboard snapshot.
let input = "", request, lines = [], offset = 0, page = 0;
let yes = false, buttons, pressed;
const at = (x, y) => "\x1b[" + (y + 1) + ";" + (x + 1) + "H";
const safe = s => s.replace(/[\x00-\x09\x0b-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]/g, "\ufffd");

function wrap(s, width) {
    const rows = [];
    let line = "", used = 0;
    for (const c of safe(s)) {
        const cells = tty.width(c);
        if (c === "\n" || used + cells > width) {
            rows.push(line);
            line = "";
            used = 0;
            if (c === "\n") continue;
        }
        line += c;
        used += cells;
    }
    rows.push(line);
    return rows;
}
function layout() {
    if (!request) return;
    const {cols, rows} = tty.size();
    buttons = pressed = null;
    const width = Math.max(2, cols - 2);
    const title = wrap(request.title, width);
    page = rows - title.length - 2;
    if (cols < 14 || page < 1) {
        tty.write("\x1b[2J\x1b[H\x1b[?25lEsc");
        return;
    }
    lines = wrap(request.preview, width);
    buttons = {x: Math.floor((cols - 13) / 2), y: rows - 1, title};
    draw();
}
function draw() {
    if (!buttons) return;
    const {x, y, title} = buttons;
    offset = Math.max(0, Math.min(offset, lines.length - page));
    let s = "\x1b[?25l\x1b[2J\x1b[1;36m";
    title.forEach((line, i) => s += at(1,i) + line);
    s += "\x1b[0m";
    lines.slice(offset, offset + page).forEach((line, i) => s += at(1, title.length + i) + line);
    if (lines.length > page) {
        const hint = (offset + 1) + "-" + Math.min(offset + page,lines.length) + "/" + lines.length + "  PgUp/PgDn";
        s += at(1, y - 1) + hint.slice(0, tty.size().cols - 2);
    }
    for (const [i, label] of [" No  ", " Yes "].entries()) {
        s += at(x + i * 8, y) + (yes === !!i ? "\x1b[7m" : "") + label + "\x1b[0m";
    }
    tty.write(s);
}
function finish() {
    stdout.write(yes ? "yes\n" : "no\n");
    exit(yes ? 0 : 1);
}
stdin.onData(chunk => input += chunk);
stdin.onEnd(() => {
    request = JSON.parse(input);
    if (typeof request.title !== "string" || typeof request.preview !== "string") throw Error("Invalid request");
    layout();
});
tty.onResize(layout);
tty.onKey(key => {
    if (key === "Escape") return exit(130);
    if (!buttons) return;
    if (key === "Enter") return finish();
    if (key === "Tab") yes = !yes;
    if (key === "Left") yes = false;
    if (key === "Right") yes = true;
    if (key === "PageUp") offset -= page;
    if (key === "PageDown") offset += page;
    if (key === "Up") offset--;
    if (key === "Down") offset++;
    draw();
});
tty.onMouse(({type, x, y}) => {
    if (!buttons) return;
    if (type === "wheelUp" || type === "wheelDown") {
        offset += type === "wheelUp" ? -3 : 3;
        return draw();
    }
    const dx = x - buttons.x;
    const hit = y !== buttons.y ? null : dx >= 0 && dx < 5 ? false : dx >= 8 && dx < 13 ? true : null;
    if (type === "down") pressed = hit;
    if (type === "up") {
        if (hit !== null && pressed === hit) {
            yes = hit;
            return finish();
        }
        pressed = null;
    }
});
