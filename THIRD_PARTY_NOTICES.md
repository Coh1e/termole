# Third-party code and dependencies

The Linux application uses system Xlib, FreeType and Fontconfig. Windows uses system ConPTY and GDI. The executable includes tomlc17 and QuickJS. Run `termole --licenses` for the license texts. Historical entries below are retained for provenance.

## tomlc17

[tomlc17 R261116](https://github.com/cktan/tomlc17/tree/bfc5b9cd953daa07d095dc7e893954b2115ee8e0) by CK Tan parses TOML configuration. See its [MIT license](third_party/tomlc17/LICENSE).

## foot 1.28.0 terminfo entries

The historical terminfo entry is retained for reference only. Upstream: <https://codeberg.org/dnkl/foot/src/tag/1.28.0/foot.info>

MIT License

Copyright (c) 2019 Daniel Eklöf

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Microsoft Windows Console ConPTY (MIT)

The repository retains the x64 files from Microsoft's
[Microsoft.Windows.Console.ConPTY 1.25.261109001](https://api.nuget.org/v3-flatcontainer/microsoft.windows.console.conpty/1.25.261109001/microsoft.windows.console.conpty.1.25.261109001.nupkg).
The SHA-256 of the original package is
`3D77F535DF848E44225C2A8912AC844FECB23F3057732B639F3034B587496F09`.
The unmodified `conpty.dll` and
`OpenConsole.exe` are in `third_party/conpty/1.25.261109001/`.
The current executable uses the system implementation. See the [package license](third_party/conpty/1.25.261109001/LICENSE).

## fzf

Validation uses the user's installed, unmodified fzf 0.74.5. No fzf binary or
source is included in this repository. Its MIT-licensed source is inspected at
commit `c0a193e031f01fb50bf6f7be4381990a3753f7cf`.

## libghostty-vt

The [source pins](third_party/libghostty-vt/SOURCE.txt) and licenses document a former dependency. The current build neither downloads nor links this library.

## QuickJS

- Version: 2026-06-04, MIT.
- Source archive: [QuickJS upstream](https://bellard.org/quickjs/quickjs-2026-06-04.tar.xz).
- SHA-256: `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`.
- The original archive and license are retained in `third_party/quickjs/2026-06-04/`. CMake verifies the local archive and statically links the engine. A runtime is created only for explicitly requested scripts. In the build directory, CMake adds checks for embedded NUL bytes in static and dynamic module specifiers before passing them to the C loader.

## Not bundled

- MinGW-w64 runtime: linked statically; no runtime DLL is shipped.

## Termole application icon

The Digby icon in `src/termole.ico` comes from Coh1e/artwork,
tag `artwork-2026-11-13`, path `delivery/termole/icon-c.ico`.
The project code license does not grant rights to the artwork.
Third-party copying, modification, redistribution or commercial use
requires explicit permission from Coh1e. See `delivery/usage.md` in that repository.
