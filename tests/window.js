import {title} from "./modules/主题.js";
const duplicate = await import("./modules/../modules/主题.js");
if (duplicate.title !== title || globalThis.loadCount !== 1) throw Error("duplicate module");
termole.set("main.title", title);
termole.set("main.initial-window-size-chars", "93x27");
termole.set("colors.background", "123456");
