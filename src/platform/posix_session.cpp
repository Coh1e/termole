#include "platform/posix_session.h"

#include <utility>

namespace termole::platform {

std::unique_ptr<PosixSession> PosixSession::create(const PosixSessionOptions& options,
                                                    std::string& error)
{
    std::unique_ptr<PosixSession> session(new PosixSession());
    session->pty_ = Pty::spawn(
        PtyOptions{ options.arguments, options.working_directory, options.columns, options.rows, options.pipe_io, options.pipe_error },
        error);
    if (!session->pty_) return nullptr;
    if (termole_vt_create(options.columns, options.rows, &session->vt_) != TERMOLE_CORE_OK) {
        error = "could not create the terminal core";
        session->stop();
        return nullptr;
    }
    session->reader_ = std::thread([raw = session.get()] { raw->read_loop(); });
    return session;
}

PosixSession::~PosixSession()
{
    stop();
    if (vt_) {
        termole_vt_free(vt_);
        vt_ = nullptr;
    }
}

void PosixSession::read_loop()
{
    char buffer[4096];
    for (;;) {
        const ssize_t read = pty_ ? pty_->read(buffer, sizeof(buffer)) : 0;
        if (read <= 0) break;
        std::lock_guard lock(mutex_);
        if (vt_) (void)termole_vt_feed(vt_, buffer, static_cast<size_t>(read));
        ++revision_;
    }
    const int code = pty_ ? pty_->wait() : -1;
    std::lock_guard lock(mutex_);
    exit_code_ = code;
    stopped_ = true;
}

bool PosixSession::write(std::string_view bytes, std::string& error)
{
    if (bytes.empty()) return true;
    if (!pty_) { error = "PTY is closed"; return false; }
    const ssize_t written = pty_->write(bytes.data(), bytes.size());
    if (written < 0 || static_cast<size_t>(written) != bytes.size()) {
        error = "PTY write failed";
        return false;
    }
    return true;
}

bool PosixSession::resize(unsigned short columns, unsigned short rows, std::string& error)
{
    if (!columns || !rows || columns > 1000 || rows > 1000) {
        error = "terminal rows and columns must be between 1 and 1000";
        return false;
    }
    if (!pty_) { error = "PTY is closed"; return false; }
    if (!pty_->resize(columns, rows, error)) return false;
    std::lock_guard lock(mutex_);
    if (termole_vt_resize(vt_, columns, rows) != TERMOLE_CORE_OK) {
        error = "could not resize the terminal core";
        return false;
    }
    ++revision_;
    return true;
}

std::optional<PosixFrame> PosixSession::frame_after(uint64_t revision) const
{
    std::lock_guard lock(mutex_);
    if (revision_ == revision) return std::nullopt;
    const termole_frame* frame = nullptr;
    if (termole_vt_frame(vt_, &frame) != TERMOLE_CORE_OK || !frame) return std::nullopt;
    const size_t count = static_cast<size_t>(frame->columns) * frame->rows;
    return PosixFrame{ revision_, frame->columns, frame->rows,
                      frame->cursor_column, frame->cursor_row, frame->cursor_visible != 0,
                      { frame->cells, frame->cells + count } };
}

bool PosixSession::running() const
{
    std::lock_guard lock(mutex_);
    return !stopped_;
}

termole_modes PosixSession::modes() const
{
    std::lock_guard lock(mutex_);
    termole_modes result{};
    (void)termole_vt_modes(vt_, &result);
    return result;
}

std::string PosixSession::text() const
{
    std::lock_guard lock(mutex_);
    if (!vt_) return {};
    size_t needed = 0;
    if (termole_vt_text(vt_, nullptr, 0, &needed) != TERMOLE_CORE_OUT_OF_SPACE) return {};
    std::string buffer(needed + 1, '\0');
    size_t written = 0;
    if (termole_vt_text(vt_, buffer.data(), buffer.size(), &written) != TERMOLE_CORE_OK)
        return {};
    buffer.resize(written);
    return buffer;
}

int PosixSession::wait()
{
    if (reader_.joinable()) reader_.join();
    std::lock_guard lock(mutex_);
    return exit_code_;
}

void PosixSession::stop()
{
    if (pty_) pty_->close();
    if (reader_.joinable()) reader_.join();
}

} // namespace termole::platform

#include "platform/posix_view.h"
#include <cstdio>

struct posix_view {
    std::unique_ptr<termole::platform::PosixSession> session;
    std::optional<termole::platform::PosixFrame> cache;
    termole_vt *vt = nullptr;
    tui_program *app = nullptr;
    uint64_t drawn = 0;
    int code = 0;
    ~posix_view() { tui_close(app); termole_vt_free(vt); }
};

posix_view *posix_open(char **args, int count, unsigned short cols, unsigned short rows,
                       bool pipe_io, bool pipe_error, const tui_options *tui)
try {
    auto view = std::make_unique<posix_view>();
    if (tui && tui->path) {
        if (termole_vt_create(cols, rows, &view->vt) != TERMOLE_CORE_OK) return nullptr;
        view->app = tui_open(tui, view->vt, cols, rows);
        if (!view->app) {
            std::fputs("termole: TUI load failed\n", stderr);
            return nullptr;
        }
        return view.release();
    }
    termole::platform::PosixSessionOptions opts;
    if (count) opts.arguments.assign(args, args + count);
    else {
        const char *shell = std::getenv("SHELL");
        opts.arguments = {shell && *shell ? shell : "/bin/sh"};
    }
    opts.columns = cols;
    opts.rows = rows;
    opts.pipe_io = pipe_io;
    opts.pipe_error = pipe_error;
    std::string error;
    view->session = termole::platform::PosixSession::create(opts, error);
    if (!view->session) {
        std::fprintf(stderr, "termole: %s\n", error.c_str());
        return nullptr;
    }
    return view.release();
} catch (...) { return nullptr; }

void posix_close(posix_view *v) { delete v; }
bool posix_running(posix_view *v) { return v->app ? tui_poll(v->app, &v->code) : v->session->running(); }
void posix_mouse(posix_view *v, const char *type, int x, int y) { tui_mouse(v->app, type, x, y); }
int posix_wait(posix_view *v) { return v->app ? v->code : v->session->wait(); }
termole_modes posix_modes(posix_view *v) { return v->app ? termole_modes{} : v->session->modes(); }

bool posix_send(posix_view *v, const char *data, size_t len)
try {
    std::string error;
    if (v->app) { tui_key(v->app, data, len); return true; }
    return v->session->write({data, len}, error);
} catch (...) { return false; }

bool posix_resize(posix_view *v, unsigned short cols, unsigned short rows)
try {
    std::string error;
    if (v->app) {
        if (termole_vt_resize(v->vt, cols, rows) != TERMOLE_CORE_OK) return false;
        tui_resize(v->app, cols, rows);
        return true;
    }
    return v->session->resize(cols, rows, error);
} catch (...) { return false; }

bool posix_refresh(posix_view *v, termole_frame *frame)
try {
    if (v->app) {
        auto revision = tui_revision(v->app);
        if (revision == v->drawn) return false;
        const termole_frame *current = nullptr;
        if (termole_vt_frame(v->vt, &current) != TERMOLE_CORE_OK) return false;
        *frame = *current;
        v->drawn = revision;
        return true;
    }
    auto next = v->session->frame_after(v->cache ? v->cache->revision : 0);
    if (!next) return false;
    v->cache = std::move(next);
    auto& f = *v->cache;
    *frame = {f.columns, f.rows, f.cells.data(), f.cursor_column, f.cursor_row,
              f.cursor_visible, 2, f.revision};
    return true;
} catch (...) { return false; }
