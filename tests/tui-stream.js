if (args[0] !== "input" || typeof env !== "object" || typeof termole !== "undefined") exit(2);
if (tty.width("A中") !== 3 || tty.size().cols < 1) exit(3);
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
