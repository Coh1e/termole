#include <termole/termole.h>

#include "common/win.h"
#include "session/session.h"


#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>
#include <string>
#include <string_view>

namespace {

thread_local std::string last_error;

void clear_error()
{
    last_error.clear();
}

termole_status fail(termole_status status, std::string message)
{
    last_error = std::move(message);
    return status;
}

template <class Function>
termole_status guard(Function&& function)
{
    clear_error();
    try {
        return function();
    } catch (const std::bad_alloc&) {
        return fail(TERMOLE_STATUS_OUT_OF_MEMORY, "out of memory");
    } catch (const std::exception& exception) {
        return fail(TERMOLE_STATUS_SYSTEM_ERROR, exception.what());
    } catch (...) {
        return fail(TERMOLE_STATUS_SYSTEM_ERROR, "unknown exception");
    }
}

termole_status copy_string(const std::string& text, char** out_text, size_t* out_size)
{
    char* buffer = static_cast<char*>(std::malloc(text.size() + 1));
    if (!buffer) return fail(TERMOLE_STATUS_OUT_OF_MEMORY, "out of memory");
    if (!text.empty()) std::memcpy(buffer, text.data(), text.size());
    buffer[text.size()] = '\0';
    *out_text = buffer;
    if (out_size) *out_size = text.size();
    return TERMOLE_STATUS_OK;
}

} // namespace

struct termole_session {
    std::shared_ptr<termole::NativeSession> implementation;
};



extern "C" {

uint32_t TERMOLE_CALL termole_abi_version(void)
{
    return TERMOLE_ABI_VERSION;
}

const char* TERMOLE_CALL termole_last_error(void)
{
    return last_error.c_str();
}

void TERMOLE_CALL termole_free(void* memory)
{
    std::free(memory);
}

termole_status TERMOLE_CALL termole_session_create(const termole_session_options* options,
                                                   termole_session** out_session)
{
    return guard([&]() -> termole_status {
        if (!out_session) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_session is null");
        *out_session = nullptr;
        if (!options) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "options is null");
        if (options->size < sizeof(termole_session_options))
            return fail(TERMOLE_STATUS_ABI_MISMATCH, "termole_session_options is too small");
        if (options->abi_version != TERMOLE_ABI_VERSION)
            return fail(TERMOLE_STATUS_ABI_MISMATCH, "ABI version mismatch");

        termole::SessionOptions internal;
        internal.tui = options->tui;
        if (options->program) internal.program = options->program;
        if (options->argument_count != 0) {
            if (!options->arguments) {
                return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "arguments array is null");
            }
            internal.arguments.reserve(options->argument_count);
            for (uint32_t index = 0; index < options->argument_count; ++index) {
                if (!options->arguments[index]) {
                    return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "argument entry is null");
                }
                internal.arguments.emplace_back(options->arguments[index]);
            }
        }
        if (options->working_directory) internal.working_directory = options->working_directory;
        if (options->stdin_path) internal.stdin_path = options->stdin_path;
        if (options->stdout_path) internal.stdout_path = options->stdout_path;
        if (internal.stdin_path.empty() != internal.stdout_path.empty()) {
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT,
                        "stdin_path and stdout_path must both be set or both be empty");
        }
        internal.stdin_handle = options->stdin_handle;
        internal.stdout_handle = options->stdout_handle;
        internal.stderr_handle = options->stderr_handle;
        if (internal.stderr_handle && !internal.stdin_handle)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "stderr requires pipe mode");
        if ((internal.stdin_handle == nullptr) != (internal.stdout_handle == nullptr) ||
            internal.stdin_handle == INVALID_HANDLE_VALUE ||
            internal.stdout_handle == INVALID_HANDLE_VALUE) {
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT,
                        "stdin_handle and stdout_handle must both be valid or both be null");
        }
        if (internal.stdin_handle && !internal.stdin_path.empty()) {
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT,
                        "stdin_path/stdout_path and stdin_handle/stdout_handle are exclusive");
        }
        if (options->environment_count != 0) {
            if (!options->environment) {
                return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "environment array is null");
            }
            internal.environment.reserve(options->environment_count);
            for (uint32_t index = 0; index < options->environment_count; ++index) {
                if (!options->environment[index]) {
                    return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "environment entry is null");
                }
                internal.environment.emplace_back(options->environment[index]);
            }
        }
        internal.columns = options->columns;
        internal.rows = options->rows;

        auto created = termole::NativeSession::create(internal);
        if (!created) return fail(created.error().status, created.error().message);

        try {
            auto* wrapper = new termole_session{ std::move(*created) };
            *out_session = wrapper;
            return TERMOLE_STATUS_OK;
        } catch (const std::bad_alloc&) {
            return fail(TERMOLE_STATUS_OUT_OF_MEMORY, "out of memory");
        }
    });
}

void TERMOLE_CALL termole_session_destroy(termole_session* session)
{
    try {
        delete session;
    } catch (...) {
        // No C++ exception may cross the C ABI, including from a destructor.
    }
}

termole_status TERMOLE_CALL termole_session_terminate(termole_session* session)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        const auto result = session->implementation->terminate();
        if (!result) return fail(result.error().status, result.error().message);
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_resize(termole_session* session, uint16_t columns,
                                                   uint16_t rows)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        const auto result = session->implementation->resize(columns, rows);
        if (!result) return fail(result.error().status, result.error().message);
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_write(termole_session* session, const void* data,
                                                  size_t size)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (size != 0 && !data) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "data is null");
        std::string_view bytes;
        if (size != 0) bytes = std::string_view(static_cast<const char*>(data), size);
        const auto result = session->implementation->write(bytes);
        if (!result) return fail(result.error().status, result.error().message);
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_send_key(termole_session* session, termole_key key)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        const auto result = session->implementation->send_key(key);
        if (!result) return fail(result.error().status, result.error().message);
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_get_size(termole_session* session, uint16_t* out_columns,
                                                     uint16_t* out_rows)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_columns || !out_rows)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "size outputs are null");
        const auto [columns, rows] = session->implementation->size();
        *out_columns = columns;
        *out_rows = rows;
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_get_modes(termole_session* session,
                                                      termole_modes* out_modes)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_modes) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_modes is null");
        out_modes->mouse_tracking = session->implementation->mouse_mode();
        out_modes->mouse_sgr = session->implementation->sgr_mouse() ? 1 : 0;
        out_modes->bracketed_paste = session->implementation->bracketed_paste() ? 1 : 0;
        out_modes->application_cursor = session->implementation->application_cursor() ? 1 : 0;
        out_modes->alternate_screen = 0;
        return TERMOLE_STATUS_OK;
    });
}
termole_status TERMOLE_CALL termole_session_get_cursor(termole_session* session, uint16_t* out_column,
                                                       uint16_t* out_row, int* out_visible)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_column || !out_row || !out_visible)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "cursor outputs are null");
        const termole::Snapshot snapshot = session->implementation->snapshot(0);
        *out_column = snapshot.cursor_column;
        *out_row = snapshot.cursor_row;
        *out_visible = snapshot.cursor_visible ? 1 : 0;
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_get_scrollback_line_count(termole_session* session,
                                                                      size_t* out_count)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_count) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_count is null");
        *out_count = session->implementation->scrollback_line_count();
        return TERMOLE_STATUS_OK;
    });
}
termole_status TERMOLE_CALL termole_session_get_selection_text(
    termole_session* session, int32_t start_row, int32_t start_column, int32_t end_row,
    int32_t end_column, char** out_text, size_t* out_size)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_text || !out_size)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "selection outputs are null");
        return copy_string(
            session->implementation->selection_text(start_row, start_column, end_row, end_column),
            out_text, out_size);
    });
}
termole_status TERMOLE_CALL termole_session_snapshot(termole_session* session, int32_t scroll_offset,
                                                     termole_cell* out_cells, size_t capacity,
                                                     size_t* out_required)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_required)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_required is null");
        const termole::Snapshot snapshot = session->implementation->snapshot(scroll_offset);
        const size_t needed = snapshot.cells.size();
        *out_required = needed;
        if (!out_cells) return TERMOLE_STATUS_OK;
        if (capacity < needed) {
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT,
                        "snapshot buffer is too small; use out_required");
        }
        for (size_t index = 0; index < needed; ++index) {
            const termole::Cell& cell = snapshot.cells[index];
            termole_cell& out = out_cells[index];
            memset(&out, 0, sizeof(out));
            out.width = cell.width == 0 ? 1 : cell.width;
            out.continuation = cell.continuation ? 1 : 0;
            out.attributes = cell.attributes;
            if (!cell.continuation) {
                out.codepoints[0] = static_cast<uint32_t>(
                    cell.character == 0 ? U' ' : cell.character);
                out.codepoint_count = 1;
                for (const char32_t combining : cell.combining) {
                    if (out.codepoint_count >= TERMOLE_CELL_MAX_CODEPOINTS) break;
                    out.codepoints[out.codepoint_count++] = static_cast<uint32_t>(combining);
                }
            }
            if (cell.foreground == termole::kColorDefault) {
                out.foreground_is_default = 1;
            } else {
                out.foreground = cell.foreground & 0x00FFFFFFu;
            }
            if (cell.background == termole::kColorDefault) {
                out.background_is_default = 1;
            } else {
                out.background = cell.background & 0x00FFFFFFu;
            }
        }
        return TERMOLE_STATUS_OK;
    });
}
termole_status TERMOLE_CALL termole_session_is_running(termole_session* session, int* out_running)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_running) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_running is null");
        session->implementation->pump_tui();
        *out_running = session->implementation->running() ? 1 : 0;
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_get_exit_code(termole_session* session,
                                                          int32_t* out_exit_code)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_exit_code) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_exit_code is null");
        const auto code = session->implementation->exit_code();
        if (!code) return fail(code.error().status, code.error().message);
        *out_exit_code = *code;
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_get_scrollback_text(termole_session* session,
                                                                char** out_text, size_t* out_size)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_text) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_text is null");
        *out_text = nullptr;
        if (out_size) *out_size = 0;
        return copy_string(session->implementation->scrollback_text(), out_text, out_size);
    });
}

termole_status TERMOLE_CALL termole_session_poll_event(termole_session* session,
                                                       termole_event* out_event)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_event) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_event is null");
        if (out_event->size < sizeof(termole_event))
            return fail(TERMOLE_STATUS_ABI_MISMATCH, "termole_event is too small");

        termole::NativeSession::EventRecord event;
        if (!session->implementation->poll_event(event)) {
            out_event->type = TERMOLE_EVENT_NONE;
            out_event->exit_code = 0;
            out_event->text = nullptr;
            out_event->text_size = 0;
            return TERMOLE_STATUS_EMPTY;
        }

        out_event->type = event.type;
        out_event->exit_code = event.exit_code;
        out_event->text = nullptr;
        out_event->text_size = 0;
        if (!event.text.empty()) {
            char* buffer = static_cast<char*>(std::malloc(event.text.size() + 1));
            if (!buffer) return fail(TERMOLE_STATUS_OUT_OF_MEMORY, "out of memory");
            std::memcpy(buffer, event.text.data(), event.text.size());
            buffer[event.text.size()] = '\0';
            out_event->text = buffer;
            out_event->text_size = event.text.size();
        }
        return TERMOLE_STATUS_OK;
    });
}

termole_status TERMOLE_CALL termole_session_get_screen_text(termole_session* session, char** out_text,
                                                            size_t* out_size)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_text) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_text is null");
        *out_text = nullptr;
        if (out_size) *out_size = 0;
        return copy_string(session->implementation->screen_text(), out_text, out_size);
    });
}

termole_status TERMOLE_CALL termole_session_get_title(termole_session* session, char** out_text,
                                                      size_t* out_size)
{
    return guard([&]() -> termole_status {
        if (!session || !session->implementation)
            return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "session is null");
        if (!out_text) return fail(TERMOLE_STATUS_INVALID_ARGUMENT, "out_text is null");
        *out_text = nullptr;
        if (out_size) *out_size = 0;
        return copy_string(termole::win::wide_to_utf8(session->implementation->title()), out_text,
                           out_size);
    });
}

void termole_session_mouse(termole_session *session, const char *type, int x, int y)
{
    if (session && session->implementation) session->implementation->mouse(type, x, y);
}
} // extern "C"
