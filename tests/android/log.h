/* The Linux lifecycle fixture has no Android log service. */
#define ANDROID_LOG_ERROR 3
#define ANDROID_LOG_WARN 2
#define ANDROID_LOG_INFO 1
#define __android_log_print(priority, tag, format, ...) ((void)(priority))
