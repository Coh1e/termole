function draw() {
    const {cols, rows} = tty.size();
    tty.write("\x1b[2J\x1b[H\x1b[?25l\x1b[1;36mHello Termole! 你好\x1b[0m\r\n" +
              cols + " x " + rows + "    Esc to exit");
}
tty.onResize(draw);
tty.onKey(key => { if (key === "Escape") exit(0); });
draw();
