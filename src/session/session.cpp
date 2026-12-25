#include "session/session.h"
#include "core/utf8.h"

#include <algorithm>
#include <array>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace termole {
namespace {

Cell cell_from_c(const termole_cell& in)
{
    Cell out;
    out.character = in.codepoint_count > 0 ? static_cast<char32_t>(in.codepoints[0]) : U' ';
    out.width = in.width;
    out.continuation = in.continuation != 0;
    for (uint8_t index = 1; index < in.codepoint_count; ++index)
        out.combining.push_back(static_cast<char32_t>(in.codepoints[index]));
    out.foreground = in.foreground_is_default ? kColorDefault : in.foreground;
    out.background = in.background_is_default ? kColorDefault : in.background;
    out.attributes = in.attributes;
    return out;
}

std::string line_text_from(const Cell* cells, size_t count)
{
    std::string line;
    for (size_t index = 0; index < count; ++index) {
        const Cell& cell = cells[index];
        if (cell.continuation) continue;
        append_utf8(line, cell.character == 0 ? U' ' : cell.character);
        for (const char32_t combining : cell.combining) append_utf8(line, combining);
    }
    while (!line.empty() && line.back() == ' ') line.pop_back();
    return line;
}

std::wstring utf8_to_wide_local(std::string_view text)
{
    if (text.empty()) return {};
    const int length = ::MultiByteToWideChar(CP_UTF8, 0, text.data(),
                                             static_cast<int>(text.size()), nullptr, 0);
    if (length <= 0) return {};
    std::wstring result(static_cast<size_t>(length), L'\0');
    ::MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                          result.data(), length);
    return result;
}

} // namespace

void NativeSession::on_write_pty(void* userdata, const void* data, size_t size)
{
    auto* session = static_cast<NativeSession*>(userdata);
    if (session && data && size) {
        (void)session->write_raw(std::string_view(static_cast<const char*>(data), size));
    }
}

void NativeSession::on_bell(void* userdata)
{
    auto* session = static_cast<NativeSession*>(userdata);
    if (session) session->push_event(TERMOLE_EVENT_BELL);
}

void NativeSession::on_title_changed(void* userdata)
{
    auto* session = static_cast<NativeSession*>(userdata);
    if (!session) return;
    char buffer[512];
    size_t length = 0;
    if (termole_vt_title(session->vt_, buffer, sizeof(buffer), &length) == TERMOLE_CORE_OK) {
        session->push_event(TERMOLE_EVENT_TITLE_CHANGED, 0, std::string(buffer, length));
    }
}

NativeSession::NativeSession(uint16_t columns, uint16_t rows)
{
    if (termole_vt_create(columns, rows, &vt_) != TERMOLE_CORE_OK) {
        vt_ = nullptr;
        return;
    }
    const termole_vt_callbacks callbacks{ this, &NativeSession::on_write_pty,
                                          &NativeSession::on_bell,
                                          &NativeSession::on_title_changed };
    (void)termole_vt_set_callbacks(vt_, &callbacks);
}

NativeSession::~NativeSession()
{
    try {
        (void)terminate();
    } catch (...) {
        // A destructor reached through the C ABI must never throw.
    }
    tui_close(tui_);
    termole_vt_free(vt_);
    vt_ = nullptr;
}

Result<std::shared_ptr<NativeSession>> NativeSession::create(const SessionOptions& options)
{
    if (options.columns != 0 &&
        (options.columns < kMinColumns || options.columns > kMaxColumns)) {
        return std::unexpected(make_error(TERMOLE_STATUS_INVALID_ARGUMENT,
                                          "columns must be between 1 and 1000"));
    }
    if (options.rows != 0 && (options.rows < kMinRows || options.rows > kMaxRows)) {
        return std::unexpected(
            make_error(TERMOLE_STATUS_INVALID_ARGUMENT, "rows must be between 1 and 1000"));
    }

    const uint16_t columns = options.columns == 0 ? 80 : options.columns;
    const uint16_t rows = options.rows == 0 ? 24 : options.rows;

    auto session = std::shared_ptr<NativeSession>(new NativeSession(columns, rows));
    session->data_event_.reset(::CreateEventW(nullptr, FALSE, FALSE, nullptr));
    if (!session->data_event_) {
        return std::unexpected(win::system_error("CreateEventW", ::GetLastError()));
    }
    if (!session->vt_) return std::unexpected(make_error(TERMOLE_STATUS_OUT_OF_MEMORY, "VT creation failed"));
    if (options.tui) {
        termole_vt_set_callbacks(session->vt_, nullptr);
        session->tui_ = tui_open(options.tui, session->vt_, columns, rows);
        if (!session->tui_) return std::unexpected(make_error(TERMOLE_STATUS_SYSTEM_ERROR, "TUI load failed"));
        return session;
    }
    auto pty = platform::WindowsPty::spawn_native(options);
    if (!pty) return std::unexpected(std::move(pty.error()));
    session->pty_ = std::move(*pty);

    // The reader holds a raw pointer, not a shared_ptr: the NativeSession's
    // destructor joins this thread, and a shared_ptr cycle here would keep the
    // session (and its process tree) alive forever after termole_session_destroy.
    session->reader_ = std::thread([pointer = session.get()] { pointer->read_loop(); });
    session->exit_thread_ = std::thread([pointer = session.get()] { pointer->exit_loop(); });
    return session;
}

void NativeSession::pump_tui()
{
    if (!tui_ || !running()) return;
    int code = 0;
    if (!tui_poll(tui_, &code)) {
        exit_code_.store(code);
        running_.store(false);
        push_event(TERMOLE_EVENT_EXITED, code);
    }
    revision_ = tui_revision(tui_);
}

void NativeSession::read_loop()
{
    std::array<char, 8192> buffer{};
    for (;;) {
        const auto read = pty_->read_output(buffer.data(), buffer.size());
        if (!read) {
            push_event(TERMOLE_EVENT_ERROR, 0, read.error().message);
            break;
        }
        if (*read == 0) break;
        {
            std::lock_guard lock(mutex_);
            if (vt_) (void)termole_vt_feed(vt_, buffer.data(), *read);
            ++revision_;
        }
        if (data_event_) ::SetEvent(data_event_.get());
    }

    const int32_t process_exit_code = pty_->wait_for_exit();
    exit_code_.store(process_exit_code, std::memory_order_release);
    running_.store(false, std::memory_order_release);
    push_event(TERMOLE_EVENT_EXITED, static_cast<int32_t>(process_exit_code));
    if (data_event_) ::SetEvent(data_event_.get());
}

void NativeSession::exit_loop()
{
    (void)pty_->wait_for_exit();
    // Closing the pseudoconsole lets the reader drain the final bytes before
    // the session reports completion.
    pty_->close_console();
}

void NativeSession::push_event(termole_event_type type, int32_t exit_code, std::string text)
{
    constexpr size_t kMaxEventQueue = 256;
    std::lock_guard lock(event_mutex_);

    if (type == TERMOLE_EVENT_TITLE_CHANGED && !events_.empty() &&
        events_.back().type == TERMOLE_EVENT_TITLE_CHANGED) {
        events_.back().text = std::move(text);
    } else {
        if (events_.size() >= kMaxEventQueue) {
            const auto disposable = std::find_if(
                events_.begin(), events_.end(), [](const EventRecord& event) {
                    return event.type != TERMOLE_EVENT_EXITED && event.type != TERMOLE_EVENT_ERROR;
                });
            if (disposable != events_.end()) events_.erase(disposable);
            else events_.pop_front();
        }
        events_.push_back(EventRecord{ type, exit_code, std::move(text) });
    }
    if (data_event_) ::SetEvent(data_event_.get());
}

bool NativeSession::poll_event(EventRecord& out)
{
    std::lock_guard lock(event_mutex_);
    if (events_.empty()) return false;
    out = std::move(events_.front());
    events_.pop_front();
    return true;
}

Result<int32_t> NativeSession::exit_code() const
{
    if (running()) {
        return std::unexpected(
            make_error(TERMOLE_STATUS_INVALID_STATE, "session is still running"));
    }
    return exit_code_.load(std::memory_order_acquire);
}

std::string NativeSession::scrollback_text() const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return {};
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return {};
    uint32_t history = 0;
    (void)termole_vt_history_rows(vt_, &history);
    std::string result;
    for (uint32_t row = 0; row < history; ++row) {
        if (row != 0) result.push_back('\n');
        std::vector<Cell> cells(static_cast<size_t>(frame->columns));
        for (int column = 0; column < frame->columns; ++column) {
            termole_cell cell;
            if (termole_vt_cell(vt_, static_cast<int>(row), column, &cell) == TERMOLE_CORE_OK)
                cells[static_cast<size_t>(column)] = cell_from_c(cell);
        }
        result += line_text_from(cells.data(), cells.size());
    }
    return result;
}

size_t NativeSession::scrollback_line_count() const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return 0;
    uint32_t history = 0;
    if (termole_vt_history_rows(vt_, &history) != TERMOLE_CORE_OK) return 0;
    return history;
}

Result<void> NativeSession::terminate()
{
    std::lock_guard terminate_lock(terminate_mutex_);
    if (stopping_.exchange(true)) return {};

    const bool was_running = running_.exchange(false, std::memory_order_acq_rel);
    if (!pty_) return {};
    auto terminated = pty_->terminate_process(was_running);
    pty_->close_input();
    // Keep the reader draining while the pseudoconsole closes.
    pty_->close_console();

    try {
        if (reader_.joinable()) reader_.join();
        if (exit_thread_.joinable()) exit_thread_.join();
    } catch (const std::exception& exception) {
        if (terminated)
            return std::unexpected(make_error(TERMOLE_STATUS_SYSTEM_ERROR, exception.what()));
    }

    return terminated;
}

Result<void> NativeSession::write(std::string_view bytes)
{
    return write_raw(bytes);
}

Result<void> NativeSession::write_raw(std::string_view bytes)
{
    if (bytes.empty()) return {};
    if (stopping_.load(std::memory_order_acquire)) {
        return std::unexpected(make_error(TERMOLE_STATUS_INVALID_STATE, "session input is closed"));
    }
    if (tui_) {
        tui_key(tui_, bytes.data(), bytes.size());
        return {};
    }
    return pty_->write_input(bytes);
}

Result<void> NativeSession::send_key(termole_key key)
{
    const bool application = application_cursor();
    const char* bytes = nullptr;
    switch (key) {
    case TERMOLE_KEY_ENTER:
        bytes = "\r";
        break;
    case TERMOLE_KEY_TAB:
        bytes = "\t";
        break;
    case TERMOLE_KEY_BACKSPACE:
        bytes = "\x7f";
        break;
    case TERMOLE_KEY_ESCAPE:
        bytes = "\x1b";
        break;
    case TERMOLE_KEY_ARROW_UP:
        bytes = application ? "\x1bOA" : "\x1b[A";
        break;
    case TERMOLE_KEY_ARROW_DOWN:
        bytes = application ? "\x1bOB" : "\x1b[B";
        break;
    case TERMOLE_KEY_ARROW_RIGHT:
        bytes = application ? "\x1bOC" : "\x1b[C";
        break;
    case TERMOLE_KEY_ARROW_LEFT:
        bytes = application ? "\x1bOD" : "\x1b[D";
        break;
    case TERMOLE_KEY_HOME:
        bytes = application ? "\x1bOH" : "\x1b[H";
        break;
    case TERMOLE_KEY_END:
        bytes = application ? "\x1bOF" : "\x1b[F";
        break;
    case TERMOLE_KEY_DELETE:
        bytes = "\x1b[3~";
        break;
    case TERMOLE_KEY_INSERT:
        bytes = "\x1b[2~";
        break;
    case TERMOLE_KEY_PAGE_UP:
        bytes = "\x1b[5~";
        break;
    case TERMOLE_KEY_PAGE_DOWN:
        bytes = "\x1b[6~";
        break;
    case TERMOLE_KEY_CTRL_C:
        bytes = "\x03";
        break;
    case TERMOLE_KEY_CTRL_D:
        bytes = "\x04";
        break;
    default:
        return std::unexpected(make_error(TERMOLE_STATUS_INVALID_ARGUMENT, "unknown key"));
    }

    return write_raw(bytes);
}

Result<void> NativeSession::resize(uint16_t columns, uint16_t rows)
{
    if (columns < kMinColumns || columns > kMaxColumns || rows < kMinRows || rows > kMaxRows) {
        return std::unexpected(make_error(TERMOLE_STATUS_INVALID_ARGUMENT,
                                          "columns and rows must be between 1 and 1000"));
    }

    std::lock_guard terminate_lock(terminate_mutex_);
    if (stopping_.load(std::memory_order_acquire)) {
        return std::unexpected(
            make_error(TERMOLE_STATUS_INVALID_STATE, "session is already terminated"));
    }

    {
        std::lock_guard lock(mutex_);
        if (vt_) (void)termole_vt_resize(vt_, columns, rows);
        ++revision_;
    }
    if (tui_) {
        tui_resize(tui_, columns, rows);
        return {};
    }
    auto resized = pty_->resize_console(columns, rows);
    if (!resized) return resized;
    if (data_event_) ::SetEvent(data_event_.get());
    return {};
}

bool NativeSession::attach_view() noexcept
{
    bool expected = false;
    return view_attached_.compare_exchange_strong(expected, true, std::memory_order_acq_rel);
}

void NativeSession::detach_view() noexcept
{
    view_attached_.store(false, std::memory_order_release);
}

Snapshot NativeSession::snapshot(int scroll_offset) const
{
    std::lock_guard lock(mutex_);
    Snapshot result;
    if (!vt_) return result;
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return result;
    uint32_t history = 0;
    (void)termole_vt_history_rows(vt_, &history);
    result.columns = frame->columns;
    result.rows = frame->rows;
    result.cells.assign(static_cast<size_t>(frame->columns) * frame->rows, Cell{});
    const int offset = std::clamp(scroll_offset, 0, static_cast<int>(history));
    for (int row = 0; row < frame->rows; ++row) {
        for (int column = 0; column < frame->columns; ++column) {
            const size_t index = static_cast<size_t>(row) * frame->columns + column;
            if (row >= offset) {
                result.cells[index] = cell_from_c(frame->cells[
                    static_cast<size_t>(row - offset) * frame->columns + column]);
                continue;
            }
            termole_cell cell;
            if (termole_vt_cell(vt_, static_cast<int>(history) - offset + row, column, &cell) ==
                TERMOLE_CORE_OK) {
                result.cells[index] = cell_from_c(cell);
            }
        }
    }
    result.cursor_column = frame->cursor_column;
    result.cursor_row = frame->cursor_row;
    result.cursor_visible = offset == 0 && frame->cursor_visible != 0;
    termole_modes modes{};
    result.first_document_row = static_cast<int>(history) - offset;
    result.live_alternate_screen = offset == 0 &&
        termole_vt_modes(vt_, &modes) == TERMOLE_CORE_OK && modes.alternate_screen;
    return result;
}

std::optional<SessionFrame> NativeSession::frame_after(uint64_t revision) const
{
    std::lock_guard lock(mutex_);
    if (!vt_ || revision_ == revision) return std::nullopt;
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return std::nullopt;
    const size_t count = static_cast<size_t>(frame->columns) * frame->rows;
    return SessionFrame{ revision_, frame->columns, frame->rows, frame->cursor_column,
                         frame->cursor_row, frame->cursor_visible != 0,
                         { frame->cells, frame->cells + count } };
}

termole_modes NativeSession::modes() const
{
    std::lock_guard lock(mutex_);
    termole_modes result{};
    if (vt_) (void)termole_vt_modes(vt_, &result);
    return result;
}

std::string NativeSession::selection_text(int start_row, int start_column, int end_row,
                                          int end_column) const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return {};
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return {};
    uint32_t history = 0;
    (void)termole_vt_history_rows(vt_, &history);
    const int total_rows = static_cast<int>(history) + frame->rows;
    int first_row = std::clamp(start_row, 0, total_rows - 1);
    int first_column = std::clamp(start_column, 0, frame->columns - 1);
    int last_row = std::clamp(end_row, 0, total_rows - 1);
    int last_column = std::clamp(end_column, 0, frame->columns - 1);
    if (first_row > last_row || (first_row == last_row && first_column > last_column)) {
        std::swap(first_row, last_row);
        std::swap(first_column, last_column);
    }
    std::string result;
    for (int row = first_row; row <= last_row; ++row) {
        const int begin = row == first_row ? first_column : 0;
        const int end = row == last_row ? last_column : frame->columns - 1;
        for (int column = begin; column <= end; ++column) {
            termole_cell cell;
            if (termole_vt_cell(vt_, row, column, &cell) != TERMOLE_CORE_OK) {
                result.push_back(' ');
                continue;
            }
            if (cell.continuation) continue;
            const Cell converted = cell_from_c(cell);
            append_utf8(result, converted.character == 0 ? U' ' : converted.character);
            for (const char32_t combining : converted.combining) append_utf8(result, combining);
        }
        if (row != last_row) result.push_back('\n');
    }
    return result;
}

std::pair<uint16_t, uint16_t> NativeSession::size() const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return { 0, 0 };
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return { 0, 0 };
    return { frame->columns, frame->rows };
}

std::string NativeSession::screen_text() const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return {};
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return {};
    uint32_t history = 0;
    (void)termole_vt_history_rows(vt_, &history);
    std::vector<std::string> lines;
    int last_content = -1;
    for (int row = 0; row < frame->rows; ++row) {
        std::vector<Cell> cells(static_cast<size_t>(frame->columns));
        for (int column = 0; column < frame->columns; ++column) {
            termole_cell cell;
            if (termole_vt_cell(vt_, static_cast<int>(history) + row, column, &cell) == TERMOLE_CORE_OK)
                cells[static_cast<size_t>(column)] = cell_from_c(cell);
        }
        std::string line = line_text_from(cells.data(), cells.size());
        if (!line.empty()) last_content = row;
        lines.push_back(std::move(line));
    }
    std::string result;
    for (int row = 0; row <= last_content; ++row) {
        result += lines[static_cast<size_t>(row)];
        if (row != last_content) result.push_back('\n');
    }
    return result;
}

std::wstring NativeSession::title() const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return {};
    size_t needed = 0;
    if (termole_vt_title(vt_, nullptr, 0, &needed) != TERMOLE_CORE_OUT_OF_SPACE) return {};
    std::vector<char> buffer(needed + 1);
    if (termole_vt_title(vt_, buffer.data(), buffer.size(), &needed) != TERMOLE_CORE_OK) return {};
    return utf8_to_wide_local(std::string_view(buffer.data(), needed));
}

uint8_t NativeSession::mouse_mode() const
{
    std::lock_guard lock(mutex_);
    termole_modes modes;
    if (!vt_ || termole_vt_modes(vt_, &modes) != TERMOLE_CORE_OK) return 0;
    return modes.mouse_tracking;
}

bool NativeSession::sgr_mouse() const
{
    std::lock_guard lock(mutex_);
    termole_modes modes;
    if (!vt_ || termole_vt_modes(vt_, &modes) != TERMOLE_CORE_OK) return false;
    return modes.mouse_sgr != 0;
}

bool NativeSession::bracketed_paste() const
{
    std::lock_guard lock(mutex_);
    termole_modes modes;
    if (!vt_ || termole_vt_modes(vt_, &modes) != TERMOLE_CORE_OK) return false;
    return modes.bracketed_paste != 0;
}

bool NativeSession::application_cursor() const
{
    std::lock_guard lock(mutex_);
    termole_modes modes;
    if (!vt_ || termole_vt_modes(vt_, &modes) != TERMOLE_CORE_OK) return false;
    return modes.application_cursor != 0;
}

} // namespace termole
