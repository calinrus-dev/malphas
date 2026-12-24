/* The Linux lifecycle fixture has no Android log service: it keeps the last message and shows it. */
#include <stdio.h>
#define ANDROID_LOG_ERROR 3
#define ANDROID_LOG_WARN 2
#define ANDROID_LOG_INFO 1
static char android_log_last[1200];
#define __android_log_print(priority, tag, ...) \
    ((void)(priority), (void)snprintf(android_log_last, sizeof(android_log_last), __VA_ARGS__), \
     (void)dprintf(2, "%s: %s\n", tag, android_log_last))
