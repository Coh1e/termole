#include <termole/core.h>
#include "common/limits.h"
#include "core/terminal.h"
#include "core/utf8.h"
#include <algorithm>
#include <memory>

struct termole_vt {
    termole::Terminal screen;
    termole::Utf8Decoder decoder;
    termole_vt_callbacks hooks{};
    termole_frame frame{};
    std::vector<termole_cell> cells;
    int offset = 0;
    int first = -1, last = -1;

    termole_vt(uint16_t cols, uint16_t rows) : screen(cols, rows) {
        screen.set_response_handler([this](std::string_view s) {
            if (hooks.write_pty) hooks.write_pty(hooks.userdata, s.data(), s.size());
        });
        screen.set_title_handler([this](std::wstring_view) {
            if (hooks.title_changed) hooks.title_changed(hooks.userdata);
        });
        screen.set_bell_handler([this] {
            if (hooks.bell) hooks.bell(hooks.userdata);
        });
    }
};

template<class F> static termole_core_status checked(F fn) noexcept {
    try { fn(); return TERMOLE_CORE_OK; }
    catch (const std::bad_alloc&) { return TERMOLE_CORE_OUT_OF_MEMORY; }
    catch (...) { return TERMOLE_CORE_INVALID_STATE; }
}

static bool valid_size(uint16_t cols, uint16_t rows) {
    return cols && rows && cols <= termole::kMaxColumns && rows <= termole::kMaxRows;
}

termole_core_status termole_vt_create(uint16_t cols, uint16_t rows, termole_vt** out) {
    if (!out) return TERMOLE_CORE_INVALID_ARGUMENT;
    *out = nullptr;
    if (!valid_size(cols, rows)) return TERMOLE_CORE_INVALID_ARGUMENT;
    return checked([&] { *out = new termole_vt(cols, rows); });
}

void termole_vt_free(termole_vt* vt) { delete vt; }

termole_core_status termole_vt_feed(termole_vt* vt, const void* data, size_t size) {
    if (!vt || (!data && size)) return TERMOLE_CORE_INVALID_ARGUMENT;
    return checked([&] {
        vt->decoder.feed(static_cast<const char*>(data), size,
                         [&](char32_t cp) { vt->screen.input(cp); });
    });
}

termole_core_status termole_vt_resize(termole_vt* vt, uint16_t cols, uint16_t rows) {
    if (!vt || !valid_size(cols, rows)) return TERMOLE_CORE_INVALID_ARGUMENT;
    return checked([&] {
        vt->screen.resize(cols, rows);
        vt->offset = 0;
        vt->first = vt->last = -1;
    });
}

termole_core_status termole_vt_set_callbacks(termole_vt* vt, const termole_vt_callbacks* cb) {
    if (!vt) return TERMOLE_CORE_INVALID_ARGUMENT;
    vt->hooks = cb ? *cb : termole_vt_callbacks{};
    return TERMOLE_CORE_OK;
}

termole_core_status termole_vt_modes(termole_vt* vt, termole_modes* out) {
    if (!vt || !out) return TERMOLE_CORE_INVALID_ARGUMENT;
    auto& s = vt->screen;
    *out = {s.mouse_mode(), s.sgr_mouse(), s.bracketed_paste(), s.application_cursor(),
            s.alternate_screen()};
    return TERMOLE_CORE_OK;
}

static termole_cell convert(const termole::Cell& c) {
    termole_cell cell{};
    cell.width = c.width;
    cell.continuation = c.continuation;
    cell.attributes = c.attributes;
    cell.foreground_is_default = c.foreground == termole::kColorDefault;
    cell.background_is_default = c.background == termole::kColorDefault;
    cell.foreground = cell.foreground_is_default ? termole::kDefaultForeground : c.foreground;
    cell.background = cell.background_is_default ? termole::kDefaultBackground : c.background;
    if (!c.continuation && c.character) {
        cell.codepoints[cell.codepoint_count++] = c.character;
        for (auto cp : c.combining) {
            if (cell.codepoint_count == TERMOLE_CELL_MAX_CODEPOINTS) break;
            cell.codepoints[cell.codepoint_count++] = cp;
        }
    }
    return cell;
}

termole_core_status termole_vt_frame(termole_vt* vt, const termole_frame** out) {
    if (!vt || !out) return TERMOLE_CORE_INVALID_ARGUMENT;
    *out = nullptr;
    return checked([&] {
        auto s = vt->screen.snapshot(vt->offset);
        vt->cells.resize(s.cells.size());
        for (int i = 0; i < static_cast<int>(s.cells.size()); ++i) {
            vt->cells[i] = convert(s.cells[i]);
            vt->cells[i].selected = i >= vt->first && i <= vt->last;
        }
        vt->frame = {s.columns, s.rows, vt->cells.data(), s.cursor_column,
                     s.cursor_row, s.cursor_visible, 2, vt->frame.serial + 1};
        *out = &vt->frame;
    });
}

termole_core_status termole_vt_scroll(termole_vt* vt, int32_t lines) {
    if (!vt) return TERMOLE_CORE_INVALID_ARGUMENT;
    vt->offset = static_cast<int>(std::clamp<int64_t>(
        int64_t(vt->offset) - lines, 0, vt->screen.scrollback_line_count()));
    return TERMOLE_CORE_OK;
}

termole_core_status termole_vt_history_rows(termole_vt* vt, uint32_t* out) {
    if (!vt || !out) return TERMOLE_CORE_INVALID_ARGUMENT;
    *out = static_cast<uint32_t>(vt->screen.scrollback_line_count());
    return TERMOLE_CORE_OK;
}

termole_core_status termole_vt_select(termole_vt* vt, int32_t r, int32_t c,
                                      int32_t end_r, int32_t end_c) {
    if (!vt) return TERMOLE_CORE_INVALID_ARGUMENT;
    int cols = vt->screen.columns(), rows = vt->screen.rows();
    if (r < 0 || r >= rows || end_r < 0 || end_r >= rows ||
        c < 0 || c >= cols || end_c < 0 || end_c >= cols)
        return TERMOLE_CORE_INVALID_ARGUMENT;
    vt->first = r * cols + c;
    vt->last = end_r * cols + end_c;
    if (vt->first > vt->last) std::swap(vt->first, vt->last);
    return TERMOLE_CORE_OK;
}

termole_core_status termole_vt_cell(termole_vt* vt, int32_t row, int32_t col, termole_cell* out) {
    if (!vt || !out || row < 0 || col < 0 || col >= vt->screen.columns())
        return TERMOLE_CORE_INVALID_ARGUMENT;
    int history = static_cast<int>(vt->screen.scrollback_line_count());
    if (row >= history + vt->screen.rows()) return TERMOLE_CORE_INVALID_ARGUMENT;
    *out = convert(vt->screen.document_cell(row, col));
    return TERMOLE_CORE_OK;
}

template<class F>
static termole_core_status copy_text(termole_vt* vt, char* buf, size_t cap, size_t* len, F format) {
    if (!vt) return TERMOLE_CORE_INVALID_ARGUMENT;
    std::string text;
    auto status = checked([&] { text = format(vt->screen); });
    if (status != TERMOLE_CORE_OK) return status;
    if (len) *len = text.size();
    if (!buf || cap <= text.size()) return TERMOLE_CORE_OUT_OF_SPACE;
    std::copy_n(text.c_str(), text.size() + 1, buf);
    return TERMOLE_CORE_OK;
}

termole_core_status termole_vt_text(termole_vt* vt, char* buf, size_t cap, size_t* len) {
    return copy_text(vt, buf, cap, len, [](auto& screen) { return screen.text(); });
}

termole_core_status termole_vt_title(termole_vt* vt, char* buf, size_t cap, size_t* len) {
    return copy_text(vt, buf, cap, len, [](auto& screen) {
        std::string text;
        const auto& title = screen.title();
        for (size_t i = 0; i < title.size(); ++i) {
            char32_t cp = title[i];
            if (cp >= 0xd800 && cp <= 0xdbff && i + 1 < title.size() &&
                title[i+1] >= 0xdc00 && title[i+1] <= 0xdfff)
                cp = 0x10000 + ((cp - 0xd800) << 10) + (title[++i] - 0xdc00);
            termole::append_utf8(text, cp);
        }
        return text;
    });
}
