let yes = false;
function draw() {
    tty.write("\x1b[2J\x1b[H\x1b[?25l  Continue?\r\n\r\n  " +
        (yes ? " No    \x1b[7m Yes \x1b[0m" : "\x1b[7m No \x1b[0m   Yes"));
}
tty.onResize(draw);
tty.onKey(key => {
    if (key === "Escape") return exit(130);
    if (key === "Enter") {
        stdout.write(yes ? "yes\n" : "no\n");
        return exit(yes ? 0 : 1);
    }
    if (key === "Tab") yes = !yes;
    if (key === "Left") yes = false;
    if (key === "Right") yes = true;
    draw();
});
draw();
