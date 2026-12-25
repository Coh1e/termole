const a = await import("./prefix.js"); const b = await import("./PREFIX.js"); if (a !== b) throw Error("module cache");
