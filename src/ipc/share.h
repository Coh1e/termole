#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef _WIN32
typedef wchar_t share_char;
#else
typedef char share_char;
#endif

typedef struct {
    uint32_t pid;
    uint64_t instance;
    bool pipe_io;
} share_identity;

#ifdef __cplusplus
extern "C" {
#endif
bool share_prepare(bool enabled, bool pipe_io);
bool share_listen(void);
void share_stop(void);
int share_cli(int argc, share_char **argv);

bool metadata_start(share_identity identity);
bool metadata_query(uint32_t pid, share_identity *identity);
void metadata_stop(void);
#ifdef __cplusplus
}
#endif
