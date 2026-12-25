#pragma once
#include "config.h"
#include <quickjs.h>

char *script_path(const config_char *path);
char *script_source(const char *name, size_t *length);
void script_enable_imports(JSRuntime *rt);
