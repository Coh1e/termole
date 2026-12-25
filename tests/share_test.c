#include "ipc/share.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#define TEXT_ARG(s) L##s
#else
#include <unistd.h>
#define TEXT_ARG(s) s
#endif

#define CHECK(test) do { if (!(test)) { fprintf(stderr, "failed: %s\n", #test); return 1; } } while (0)

int main(void)
{
#ifdef _WIN32
    uint32_t pid = GetCurrentProcessId();
#else
    uint32_t pid = getpid();
#endif
    share_char *info[] = {TEXT_ARG("info"), TEXT_ARG("--current")};
    share_char *input[] = {TEXT_ARG("input"), TEXT_ARG("--current")};
    share_identity found = {0};
    CHECK(share_prepare(false, false));
    CHECK(share_listen());
    CHECK(share_cli(2, info) != 0);
    CHECK(!metadata_query(pid, &found));
    CHECK(share_prepare(true, true));
    CHECK(share_listen());
    CHECK(atexit(share_stop) == 0);
    CHECK(share_cli(2, info) == 0);
    CHECK(share_cli(2, input) != 0);
    CHECK(metadata_query(pid, &found));
    CHECK(found.pid == pid && found.pipe_io && found.instance);
    char stale[48];
    snprintf(stale, sizeof(stale), "%u-0000000000000000-1", (unsigned)pid);
#ifdef _WIN32
    CHECK(!_putenv_s("TERMOLE_SESSION_ID", stale));
#else
    CHECK(!setenv("TERMOLE_SESSION_ID", stale, 1));
#endif
    CHECK(share_cli(2, info) != 0);
    share_stop();
    CHECK(!metadata_query(pid, &found));
    CHECK(share_prepare(false, false));
    CHECK(!getenv("TERMOLE_SESSION_ID"));
    return 0;
}
