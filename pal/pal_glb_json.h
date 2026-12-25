#ifndef MALPHAS_PAL_GLB_JSON_H
#define MALPHAS_PAL_GLB_JSON_H

/*
 * Strict RFC 8259 tokenizer and typed glTF property readers included only by pal/pal_glb.c. Tokens
 * are stored in document order, so the first child of a container is the token after it. An object
 * alternates key and value tokens.
 */
#include "pal_glb.h"

#include <float.h>
#include <math.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define GLB_JSON_MAX_DEPTH 64u

typedef enum GlbJsonType {
    GLB_JSON_NULL = 0,
    GLB_JSON_BOOL,
    GLB_JSON_NUMBER,
    GLB_JSON_STRING,
    GLB_JSON_ARRAY,
    GLB_JSON_OBJECT
} GlbJsonType;

typedef struct GlbJsonToken {
    GlbJsonType type;
    uint32_t    start; /* strings exclude the quotes */
    uint32_t    end;
    uint32_t    next;  /* first token after this value and its children */
    double      number; /* always finite. 0 or 1 for a boolean */
} GlbJsonToken;

typedef struct GlbJson {
    const char*   text;
    uint32_t      size;
    uint32_t      pos;
    uint32_t      count;
    GlbJsonToken* tokens;
    char*         err_buf;
    size_t        err_cap;
    uint64_t      allocated; /* limited to PAL_GLB_MAX_ALLOC_BYTES */
} GlbJson;

static int glb_fail(GlbJson* j, const char* format, ...) {
    va_list args;
    va_start(args, format);
    (void)vsnprintf(j->err_buf, j->err_cap, format, args);
    va_end(args);
    return 0;
}

static int glb_reserve(GlbJson* j, uint32_t count, size_t size) {
    const uint64_t bytes = (uint64_t)count * size;
    if (bytes > PAL_GLB_MAX_ALLOC_BYTES - j->allocated) {
        return glb_fail(j, "decoded data exceeds %u bytes", PAL_GLB_MAX_ALLOC_BYTES);
    }
    j->allocated += bytes;
    return 1;
}

static void* glb_alloc(GlbJson* j, uint32_t count, size_t size) {
    if (!glb_reserve(j, count, size)) return NULL;
    void* memory = calloc(count ? count : 1u, size);
    if (!memory) (void)glb_fail(j, "out of memory");
    return memory;
}

/* For memory that is written in full before it is read. */
static void* glb_alloc_uninitialized(GlbJson* j, uint32_t count, size_t size) {
    if (!glb_reserve(j, count, size)) return NULL;
    void* memory = malloc((count ? count : 1u) * size);
    if (!memory) (void)glb_fail(j, "out of memory");
    return memory;
}

static int glb_json_fail(GlbJson* j, const char* message) {
    return glb_fail(j, "invalid JSON at byte %u: %s", j->pos, message);
}

static int glb_json_hex4(const GlbJson* j, uint32_t* pos, uint32_t* out) {
    uint32_t value = 0u;
    if (j->size - *pos < 4u) return 0;
    for (uint32_t i = 0u; i < 4u; ++i) {
        const char ch = j->text[(*pos)++];
        uint32_t digit;
        if (ch >= '0' && ch <= '9')      digit = (uint32_t)(ch - '0');
        else if (ch >= 'a' && ch <= 'f') digit = (uint32_t)(ch - 'a') + 10u;
        else if (ch >= 'A' && ch <= 'F') digit = (uint32_t)(ch - 'A') + 10u;
        else return 0;
        value = (value << 4u) | digit;
    }
    *out = value;
    return 1;
}

static int glb_json_escape(const GlbJson* j, uint32_t* pos, uint32_t* out) {
    static const char names[]  = "\"\\/bfnrt";
    static const char values[] = "\"\\/\b\f\n\r\t";
    if (*pos == j->size) return 0;
    const char ch = j->text[(*pos)++];
    if (ch == 'u') {
        uint32_t low = 0u;
        if (!glb_json_hex4(j, pos, out)) return 0;
        if (*out < 0xD800u || *out > 0xDFFFu) return 1;
        if (*out > 0xDBFFu || j->size - *pos < 2u || j->text[*pos] != '\\' || j->text[*pos + 1u] != 'u') return 0;
        *pos += 2u;
        if (!glb_json_hex4(j, pos, &low) || low < 0xDC00u || low > 0xDFFFu) return 0;
        *out = 0x10000u + ((*out - 0xD800u) << 10u) + (low - 0xDC00u);
        return 1;
    }
    for (uint32_t i = 0u; i < 8u; ++i) {
        if (ch == names[i]) {
            *out = (uint32_t)(unsigned char)values[i];
            return 1;
        }
    }
    return 0;
}

/* Reads one escaped or UTF-8 code point. Returns 0 on a control character or malformed sequence. */
static int glb_json_code_point(const GlbJson* j, uint32_t* pos, uint32_t* out) {
    static const uint32_t smallest[4] = {0u, 0x80u, 0x800u, 0x10000u};
    const uint32_t lead = (uint32_t)(unsigned char)j->text[(*pos)++];
    if (lead == (uint32_t)'\\') return glb_json_escape(j, pos, out);
    if (lead < 0x80u) {
        *out = lead;
        return lead >= 0x20u;
    }
    const uint32_t extra = lead >= 0xF0u ? 3u : lead >= 0xE0u ? 2u : 1u;
    if (lead < 0xC2u || lead > 0xF4u || j->size - *pos < extra) return 0;
    uint32_t value = lead & (0x3Fu >> extra);
    for (uint32_t i = 0u; i < extra; ++i) {
        const uint32_t next = (uint32_t)(unsigned char)j->text[(*pos)++];
        if ((next & 0xC0u) != 0x80u) return 0;
        value = (value << 6u) | (next & 0x3Fu);
    }
    *out = value;
    return value >= smallest[extra] && value <= 0x10FFFFu && (value < 0xD800u || value > 0xDFFFu);
}

/* Printable ASCII that neither ends a string nor starts an escape. */
static inline int glb_json_is_plain(char ch) {
    return ch >= ' ' && ch <= '~' && ch != '"' && ch != '\\';
}

static int glb_json_string(GlbJson* j, GlbJsonToken* token) {
    uint32_t code = 0u;
    uint32_t pos  = j->pos + 1u;
    token->type  = GLB_JSON_STRING;
    token->start = pos;
    for (;;) {
        while (pos < j->size && glb_json_is_plain(j->text[pos])) ++pos;
        j->pos = pos;
        if (pos == j->size) return glb_json_fail(j, "unterminated string");
        if (j->text[pos] == '"') break;
        const int valid = glb_json_code_point(j, &pos, &code);
        j->pos = pos;
        if (!valid) return glb_json_fail(j, "invalid string");
    }
    token->end = j->pos++;
    return 1;
}

static int glb_json_is_digit(const GlbJson* j) {
    return j->pos < j->size && j->text[j->pos] >= '0' && j->text[j->pos] <= '9';
}

/* strtod needs a terminator and follows the process locale. */
static int glb_json_number(GlbJson* j, GlbJsonToken* token) {
    static const double powers[23] = {
        1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
        1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
    };
    const int negative = j->text[j->pos] == '-';
    uint64_t  mantissa = 0u;
    int64_t   exponent = 0;
    if (negative) ++j->pos;
    if (!glb_json_is_digit(j)) return glb_json_fail(j, "invalid number");
    const int leading_zero = j->text[j->pos] == '0';
    for (uint32_t fraction = 0u; fraction < 2u; ++fraction) {
        const uint32_t first = j->pos;
        while (glb_json_is_digit(j)) {
            const uint64_t digit = (uint64_t)(j->text[j->pos++] - '0');
            if (mantissa <= (UINT64_MAX - 9u) / 10u) {
                mantissa = mantissa * 10u + digit;
                exponent -= (int64_t)fraction;
            } else {
                exponent += 1 - (int64_t)fraction;
            }
        }
        if (j->pos == first || (fraction == 0u && leading_zero && j->pos - first > 1u)) {
            return glb_json_fail(j, "invalid number");
        }
        if (fraction != 0u || j->pos == j->size || j->text[j->pos] != '.') break;
        ++j->pos;
    }
    if (j->pos < j->size && (j->text[j->pos] == 'e' || j->text[j->pos] == 'E')) {
        int64_t written = 0;
        int     minus   = 0;
        ++j->pos;
        if (j->pos < j->size && (j->text[j->pos] == '+' || j->text[j->pos] == '-')) minus = j->text[j->pos++] == '-';
        if (!glb_json_is_digit(j)) return glb_json_fail(j, "invalid number");
        while (glb_json_is_digit(j)) {
            const int64_t digit = (int64_t)(j->text[j->pos++] - '0');
            if (written < 1000000000) written = written * 10 + digit;
        }
        exponent += minus ? -written : written;
    }
    double value = (double)mantissa;
    while (exponent > 0 && value > 0.0 && value <= DBL_MAX) {
        const int64_t step = exponent < 22 ? exponent : 22;
        value *= powers[step];
        exponent -= step;
    }
    while (exponent < 0 && value > 0.0) {
        const int64_t step = exponent > -22 ? -exponent : 22;
        value /= powers[step];
        exponent += step;
    }
    if (value > DBL_MAX) return glb_json_fail(j, "number out of range");
    token->type   = GLB_JSON_NUMBER;
    token->number = negative ? -value : value;
    token->end    = j->pos;
    return 1;
}

static int glb_json_literal(GlbJson* j, GlbJsonToken* token, const char* word, GlbJsonType type, double number) {
    const uint32_t length = (uint32_t)strlen(word);
    if (j->size - j->pos < length || memcmp(j->text + j->pos, word, length) != 0) {
        return glb_json_fail(j, "unexpected character");
    }
    j->pos += length;
    token->type   = type;
    token->number = number;
    token->end    = j->pos;
    return 1;
}

static void glb_json_space(GlbJson* j) {
    while (j->pos < j->size) {
        const char ch = j->text[j->pos];
        if (ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r') return;
        ++j->pos;
    }
}

/* Consumes ch after optional whitespace. */
static int glb_json_accept(GlbJson* j, char ch) {
    glb_json_space(j);
    if (j->pos == j->size || j->text[j->pos] != ch) return 0;
    ++j->pos;
    return 1;
}

static int glb_json_value(GlbJson* j, uint32_t depth);

static int glb_json_members(GlbJson* j, uint32_t depth, char close) {
    if (depth == GLB_JSON_MAX_DEPTH) return glb_json_fail(j, "nesting exceeds 64 levels");
    ++j->pos;
    if (glb_json_accept(j, close)) return 1;
    do {
        if (close == '}') {
            glb_json_space(j);
            if (j->pos == j->size || j->text[j->pos] != '"') return glb_json_fail(j, "expected an object key");
            GlbJsonToken* key = &j->tokens[j->count++];
            if (!glb_json_string(j, key)) return 0;
            key->next = j->count;
            if (!glb_json_accept(j, ':')) return glb_json_fail(j, "expected ':'");
        }
        if (!glb_json_value(j, depth + 1u)) return 0;
    } while (glb_json_accept(j, ','));
    return glb_json_accept(j, close) ? 1 : glb_json_fail(j, "expected ',' or a closing bracket");
}

static int glb_json_value(GlbJson* j, uint32_t depth) {
    glb_json_space(j);
    if (j->pos == j->size) return glb_json_fail(j, "unexpected end");
    GlbJsonToken* token = &j->tokens[j->count++];
    const char    ch    = j->text[j->pos];
    int           ok;
    token->start = j->pos;
    if (ch == '{' || ch == '[') {
        token->type = ch == '{' ? GLB_JSON_OBJECT : GLB_JSON_ARRAY;
        ok = glb_json_members(j, depth, ch == '{' ? '}' : ']');
        token->end = j->pos;
    } else if (ch == '"') {
        ok = glb_json_string(j, token);
    } else if (ch == '-' || (ch >= '0' && ch <= '9')) {
        ok = glb_json_number(j, token);
    } else if (ch == 't') {
        ok = glb_json_literal(j, token, "true", GLB_JSON_BOOL, 1.0);
    } else if (ch == 'f') {
        ok = glb_json_literal(j, token, "false", GLB_JSON_BOOL, 0.0);
    } else {
        ok = glb_json_literal(j, token, "null", GLB_JSON_NULL, 0.0);
    }
    token->next = j->count;
    return ok;
}

/* Every token but the root follows one of these characters. */
static inline uint8_t glb_json_precedes_token(uint8_t ch) {
    return (uint8_t)((ch == '[') | (ch == '{') | (ch == ',') | (ch == ':'));
}

/* Fills a zeroed *j. The caller frees j->tokens after success and failure alike. */
static int glb_json_parse(GlbJson* j, const uint8_t* text, uint32_t size) {
    uint32_t capacity = 1u;
    uint32_t i        = 0u;
    for (; size - i >= 64u; i += 64u) { /* GCC -O2 vectorizes only a constant trip count over a plain pointer */
        const uint8_t* block = text + i;
        uint8_t        found = 0u;
        for (uint32_t k = 0u; k < 64u; ++k) found = (uint8_t)(found + glb_json_precedes_token(block[k]));
        capacity += found;
    }
    for (; i < size; ++i) capacity += glb_json_precedes_token(text[i]);
    j->text   = (const char*)text;
    j->size   = size;
    j->tokens = (GlbJsonToken*)glb_alloc_uninitialized(j, capacity, sizeof(GlbJsonToken));
    if (!j->tokens || !glb_json_value(j, 0u)) return 0;
    glb_json_space(j);
    return j->pos == j->size ? 1 : glb_json_fail(j, "trailing characters");
}

static int glb_json_equals(const GlbJson* j, uint32_t token, const char* text) {
    const GlbJsonToken* t = &j->tokens[token];
    const size_t length = strlen(text);
    return t->type == GLB_JSON_STRING && (size_t)(t->end - t->start) == length
        && memcmp(j->text + t->start, text, length) == 0;
}

/* Value token of key in an object, or 0 when absent. glTF gives a duplicated key its last value. */
static uint32_t glb_json_get(const GlbJson* j, uint32_t object, const char* key) {
    const size_t   length = strlen(key);
    const uint32_t end    = j->tokens[object].next;
    uint32_t       found  = 0u;
    for (uint32_t t = object + 1u; t < end; t = j->tokens[t + 1u].next) {
        const GlbJsonToken* name = &j->tokens[t];
        if ((size_t)(name->end - name->start) == length && j->text[name->start] == key[0]
            && memcmp(j->text + name->start, key, length) == 0) found = t + 1u;
    }
    return found;
}

/* Writes the NUL-terminated string, which never takes more than end - start + 1 bytes. */
static void glb_json_copy_string(const GlbJson* j, uint32_t token, char* out) {
    uint32_t pos  = j->tokens[token].start;
    uint32_t code = 0u;
    while (pos < j->tokens[token].end && glb_json_code_point(j, &pos, &code)) {
        if (code < 0x80u) {
            *out++ = (char)code;
        } else if (code < 0x800u) {
            *out++ = (char)(0xC0u | (code >> 6u));
            *out++ = (char)(0x80u | (code & 0x3Fu));
        } else if (code < 0x10000u) {
            *out++ = (char)(0xE0u | (code >> 12u));
            *out++ = (char)(0x80u | ((code >> 6u) & 0x3Fu));
            *out++ = (char)(0x80u | (code & 0x3Fu));
        } else {
            *out++ = (char)(0xF0u | (code >> 18u));
            *out++ = (char)(0x80u | ((code >> 12u) & 0x3Fu));
            *out++ = (char)(0x80u | ((code >> 6u) & 0x3Fu));
            *out++ = (char)(0x80u | (code & 0x3Fu));
        }
    }
    *out = '\0';
}

/* The property readers below keep the caller's default when the property is absent. */

static int glb_property(GlbJson* j, uint32_t object, const char* key, GlbJsonType type, uint32_t* token) {
    *token = glb_json_get(j, object, key);
    if (*token && j->tokens[*token].type != type) {
        return glb_fail(j, "'%s' has the wrong type at JSON byte %u", key, j->tokens[*token].start);
    }
    return 1;
}

/* Writes the array token, or 0 when absent, after checking the type of every element. */
static int glb_array(
    GlbJson* j, uint32_t object, const char* key, GlbJsonType element, uint32_t* token, uint32_t* count
) {
    const GlbJsonToken* tokens = j->tokens;
    *count = 0u;
    if (!glb_property(j, object, key, GLB_JSON_ARRAY, token)) return 0;
    if (*token == 0u) return 1;
    for (uint32_t t = *token + 1u; t < tokens[*token].next; t = tokens[t].next) {
        if (tokens[t].type != element) {
            return glb_fail(j, "'%s' has an invalid element at JSON byte %u", key, tokens[t].start);
        }
        ++*count;
    }
    return 1;
}

static int glb_integer(GlbJson* j, uint32_t token, const char* key, uint32_t* out) {
    const GlbJsonToken* t = &j->tokens[token];
    if (!(t->number >= 0.0 && t->number <= (double)UINT32_MAX) || floor(t->number) != t->number) {
        return glb_fail(j, "'%s' is not an unsigned 32-bit integer at JSON byte %u", key, t->start);
    }
    *out = (uint32_t)t->number;
    return 1;
}

static int glb_uint(GlbJson* j, uint32_t object, const char* key, uint32_t* out) {
    uint32_t token = 0u;
    if (!glb_property(j, object, key, GLB_JSON_NUMBER, &token)) return 0;
    return token ? glb_integer(j, token, key, out) : 1;
}

static int glb_reference(GlbJson* j, uint32_t token, const char* key, uint32_t count, int32_t* out) {
    uint32_t value = 0u;
    if (!glb_integer(j, token, key, &value)) return 0;
    if (value >= count) return glb_fail(j, "'%s' %u is out of range (%u available)", key, value, count);
    *out = (int32_t)value;
    return 1;
}

/* Writes -1 when absent. */
static int glb_index(GlbJson* j, uint32_t object, const char* key, uint32_t count, int32_t* out) {
    uint32_t token = 0u;
    *out = -1;
    if (!glb_property(j, object, key, GLB_JSON_NUMBER, &token)) return 0;
    return token ? glb_reference(j, token, key, count, out) : 1;
}

static int glb_flag(GlbJson* j, uint32_t object, const char* key, uint32_t* out) {
    uint32_t token = 0u;
    if (!glb_property(j, object, key, GLB_JSON_BOOL, &token)) return 0;
    if (token) *out = j->tokens[token].number != 0.0;
    return 1;
}

static int glb_float_token(GlbJson* j, uint32_t token, const char* key, float low, float high, float* out) {
    const GlbJsonToken* t = &j->tokens[token];
    if (!(t->number >= (double)low && t->number <= (double)high)) {
        return glb_fail(j, "'%s' is out of range at JSON byte %u", key, t->start);
    }
    *out = (float)t->number;
    return 1;
}

static int glb_float(GlbJson* j, uint32_t object, const char* key, float low, float high, float* out) {
    uint32_t token = 0u;
    if (!glb_property(j, object, key, GLB_JSON_NUMBER, &token)) return 0;
    return token ? glb_float_token(j, token, key, low, high, out) : 1;
}

static int glb_floats(
    GlbJson* j, uint32_t object, const char* key, uint32_t expected, float low, float high, float* out
) {
    uint32_t token = 0u;
    uint32_t count = 0u;
    if (!glb_array(j, object, key, GLB_JSON_NUMBER, &token, &count)) return 0;
    if (token == 0u) return 1;
    if (count != expected) return glb_fail(j, "'%s' has %u numbers instead of %u", key, count, expected);
    for (uint32_t i = 0u; i < count; ++i) {
        if (!glb_float_token(j, token + 1u + i, key, low, high, &out[i])) return 0;
    }
    return 1;
}

static int glb_name(GlbJson* j, uint32_t object, char** out) {
    uint32_t token = 0u;
    if (!glb_property(j, object, "name", GLB_JSON_STRING, &token)) return 0;
    if (token == 0u) return 1;
    *out = (char*)glb_alloc(j, j->tokens[token].end - j->tokens[token].start + 1u, 1u);
    if (!*out) return 0;
    glb_json_copy_string(j, token, *out);
    return 1;
}

/* Extension object of a glTF object, or 0. */
static int glb_extension(GlbJson* j, uint32_t object, const char* name, uint32_t* out) {
    uint32_t extensions = 0u;
    *out = 0u;
    if (!glb_property(j, object, "extensions", GLB_JSON_OBJECT, &extensions)) return 0;
    return extensions ? glb_property(j, extensions, name, GLB_JSON_OBJECT, out) : 1;
}

#endif /* MALPHAS_PAL_GLB_JSON_H */
