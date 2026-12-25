let pressed = false;
tty.onMouse(m => {
    if (m.type === "down") pressed = m.x === 3 && m.y === 2;
    if (m.type === "up") exit(pressed ? 42 : 1);
});
