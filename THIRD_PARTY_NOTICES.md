# Third-party code and dependencies

The Zig build uses [tomlc17 R261116](https://github.com/cktan/tomlc17/tree/bfc5b9cd953daa07d095dc7e893954b2115ee8e0)
by CK Tan under the MIT license. The build installs the upstream license
at `licenses/tomlc17.txt`.

## foot 1.28.0 terminfo entries

Termole adapts terminal capability strings and names from foot 1.28.0
(foot.info and scripts/generate-builtin-terminfo.py) for XTGETTCAP.
The optional terminfo build uses third_party/foot/foot.info from the same
release with the upstream @default_terminfo@ placeholder set to foot.
Upstream: <https://codeberg.org/dnkl/foot/src/tag/1.28.0/foot.info>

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

The Zig build uses the x64 files from Microsoft's
[Microsoft.Windows.Console.ConPTY 1.25.261109001](https://api.nuget.org/v3-flatcontainer/microsoft.windows.console.conpty/1.25.261109001/microsoft.windows.console.conpty.1.25.261109001.nupkg).
The SHA-256 of the original package is
`3D77F535DF848E44225C2A8912AC844FECB23F3057732B639F3034B587496F09`.
The unmodified `conpty.dll` and
`OpenConsole.exe` are in `third_party/conpty/1.25.261109001/`.
The standalone executable embeds the DLL and console host, extracts them to the user cache at runtime and includes
the [upstream license](https://github.com/microsoft/terminal/blob/v1.25.3131.0/LICENSE)
in `termole.exe --licenses`.

## fzf

Validation uses the user's installed, unmodified fzf 0.74.5. No fzf binary or
source is included in this repository. Its MIT-licensed source is inspected at
commit `c0a193e031f01fb50bf6f7be4381990a3753f7cf`.

## libghostty-vt

Termole builds the native Zig module from [vt-1.0.1](https://github.com/ghostty-org/ghostty/tree/vt-1.0.1) (MIT).
See [source pins](third_party/libghostty-vt/SOURCE.txt) and the licenses in that directory for Ghostty, uucode, Unicode data, the UTF-8 decoder, Wuffs, Highway and simdutf. The single executable includes these notices in `--licenses`.

## QuickJS

- Version: 2026-06-04, MIT.
- Source archive: [QuickJS upstream](https://bellard.org/quickjs/quickjs-2026-06-04.tar.xz).
- SHA-256: `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`.
- The Zig executable links QuickJS and creates a runtime only for explicit
  scripts. The build adjusts the M4 opcode macro in the extracted quickjs.c
  to shift its high byte as an unsigned integer before converting back to int.
  It derives a private variant of JS_ExecutePendingJob that selects jobs by
  context and can release a cancelled job without invoking its callback.
  The build also checks static and dynamic module specifiers for embedded
  NUL bytes before passing them to QuickJS's C string loader interface.
  It adjusts JS_GetTypedArrayBuffer to return the current byte length
  for length-tracking views over resizable ArrayBuffers.
  It also builds the archive's libregexp.c with separate symbol
  names and Zig memory and timeout hooks for terminal hints. In this
  private copy, GNU ERE backreferences require participating groups and
  retain nested captures across repetitions. The script engine uses
  the original libregexp.c.
  The legacy SDK uses `TERMOLE_WITH_QUICKJS=ON`. The original
  archive and license are in `third_party/quickjs/2026-06-04/`.

## Not bundled

- MinGW-w64 runtime: linked statically; no runtime DLL is shipped.

## Termole application icon

The Digby icon in `src/termole.ico` comes from Coh1e/artwork,
tag `artwork-2026-11-13`, path `delivery/termole/icon-c.ico`.
The project code license does not grant rights to the artwork.
Third-party copying, modification, redistribution or commercial use
requires explicit permission from Coh1e. See `delivery/usage.md` in that repository.
