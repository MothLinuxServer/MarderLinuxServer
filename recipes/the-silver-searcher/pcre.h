#ifndef AG_PCRE_COMPAT_H
#define AG_PCRE_COMPAT_H
#define PCRE2_CODE_UNIT_WIDTH 8
#include <pcre2.h>
#include <stddef.h>
typedef pcre2_code pcre;
typedef pcre2_code pcre_extra;
#define PCRE_CASELESS 1
#define PCRE_MULTILINE 2
static inline pcre *pcre_compile(const char *pattern, int options, const char **error,
                                 int *offset, const unsigned char *tables) {
    int code;
    PCRE2_SIZE pos;
    static __thread char message[256];
    (void)tables;
    uint32_t flags = 0;
    if (options & PCRE_CASELESS) flags |= PCRE2_CASELESS;
    if (options & PCRE_MULTILINE) flags |= PCRE2_MULTILINE;
    pcre *result = pcre2_compile((PCRE2_SPTR)pattern, PCRE2_ZERO_TERMINATED,
                                 flags, &code, &pos, NULL);
    if (!result) {
        pcre2_get_error_message(code, (PCRE2_UCHAR *)message, sizeof(message));
        *error = message;
        *offset = (int)pos;
    }
    return result;
}
static inline pcre_extra *pcre_study(const pcre *code, int options, const char **error) {
    (void)code;
    (void)options;
    *error = "study unavailable";
    return NULL;
}
static inline int pcre_exec(const pcre *code, const pcre_extra *extra, const char *subject,
                            int length, int start, int options, int *vector, int count) {
    (void)extra;
    (void)options;
    pcre2_match_data *data = pcre2_match_data_create_from_pattern(code, NULL);
    if (!data) return PCRE2_ERROR_NOMEMORY;
    int rc = pcre2_match(code, (PCRE2_SPTR)subject, length, start, 0, data, NULL);
    if (rc >= 0 && vector && count >= 2) {
        PCRE2_SIZE *positions = pcre2_get_ovector_pointer(data);
        int pairs = rc < count / 3 ? rc : count / 3;
        if (pairs < 1) pairs = 1;
        for (int i = 0; i < pairs * 2; ++i) vector[i] = (int)positions[i];
    }
    pcre2_match_data_free(data);
    return rc;
}
static inline const char *pcre_version(void) {
    static char version[64];
    pcre2_config(PCRE2_CONFIG_VERSION, version);
    return version;
}
#define pcre_free pcre2_code_free
#endif
