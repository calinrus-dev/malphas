#ifndef MALPHAS_PAL_AI_JSON_H
#define MALPHAS_PAL_AI_JSON_H

/* Internal string- and depth-aware JSON helpers included only by pal/pal_ai_tools.c. */

uint32_t pal_ai_json_append_str(char* dst, uint32_t cap, uint32_t pos, const char* s) {
    if (!dst || !s || pos >= cap) return pos;
    while (*s && pos + 1u < cap) dst[pos++] = *s++;
    dst[pos] = '\0';
    return pos;
}

/* First byte in [p, end) that ends a run copied verbatim: a quote, a backslash or a control byte. */
static const char* json_plain_end(const char* p, const char* end) {
    const uint64_t ones = 0x0101010101010101ULL;
    while (end - p >= 8) {
        uint64_t x;
        memcpy(&x, p, sizeof(x));
        const uint64_t quote = x ^ (ones * '"');
        const uint64_t slash = x ^ (ones * '\\');
        const uint64_t stop = ((x - ones * 32u) & ~x) | ((quote - ones) & ~quote) | ((slash - ones) & ~slash);
        if (stop & (ones * 0x80u)) break;
        p += 8;
    }
    while (p < end && (unsigned char)*p >= 32u && *p != '"' && *p != '\\') ++p;
    return p;
}

uint32_t pal_ai_json_append_escaped(
    char* dst, uint32_t cap, uint32_t pos, const char* src, uint32_t len
) {
    if (!dst || !src || pos >= cap) return pos;
    const char* const end = src + len;
    while (src < end && pos + 2u < cap) {
        const size_t room = (size_t)(cap - 2u - pos);
        const size_t run = (size_t)(json_plain_end(src, (size_t)(end - src) < room ? end : src + room) - src);
        memcpy(dst + pos, src, run);
        pos += (uint32_t)run;
        src += run;
        if (src == end || pos + 2u >= cap) break;
        const unsigned char c = (unsigned char)*src++;
        if (c == '"' || c == '\\') { dst[pos++] = '\\'; dst[pos++] = (char)c; }
        else if (c == '\n')        { dst[pos++] = '\\'; dst[pos++] = 'n'; }
        else if (c == '\r')        { dst[pos++] = '\\'; dst[pos++] = 'r'; }
        else if (c == '\t')        { dst[pos++] = '\\'; dst[pos++] = 't'; }
    }
    dst[pos] = '\0';
    return pos;
}

static const char* json_skip_ws(const char* p) {
    while (p && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) ++p;
    return p;
}

/* Walks JSON objects tracking quotes & escapes. Returns the value of key at depth 1, or with allow_nested the first
   deeper one when depth 1 has none. */
static const char* json_scan_key(const char* json, const char* key, int allow_nested) {
    if (!json || !key || !key[0]) return NULL;
    const size_t klen = strlen(key);
    const char* p = json;
    const char* nested = NULL;
    int depth = 0;
    while (*p) {
        if (*p == '"') {
            const char* ks = ++p;
            for (; *p != '"'; ++p) {
                if (*p == '\\' && p[1]) ++p;
                else if (*p == '\0') return nested;
            }
            const size_t slen = (size_t)(p - ks);
            ++p;
            if (slen == klen && memcmp(ks, key, klen) == 0) {
                const char* after = json_skip_ws(p);
                if (*after == ':' && depth == 1) return json_skip_ws(after + 1);
                if (*after == ':' && depth > 1 && allow_nested && !nested) nested = json_skip_ws(after + 1);
            }
            continue;
        }
        if (*p == '{' || *p == '[') ++depth;
        else if ((*p == '}' || *p == ']') && depth > 0) --depth;
        ++p;
    }
    return nested;
}

static int32_t json_hex4(const char* p, uint32_t* out) {
    uint32_t v = 0u;
    for (int i = 0; i < 4; ++i) {
        const unsigned char c = (unsigned char)p[i];
        uint32_t d;
        if (c >= '0' && c <= '9')      d = (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (uint32_t)(c - 'a' + 10u);
        else if (c >= 'A' && c <= 'F') d = (uint32_t)(c - 'A' + 10u);
        else return 0;
        v = (v << 4u) | d;
    }
    *out = v;
    return 1;
}

static int32_t json_append_utf8(uint32_t cp, char* out, uint32_t* w, uint32_t cap) {
    if (cp == 0u || cp > 0x10FFFFu || (cp >= 0xD800u && cp <= 0xDFFFu)) return 0;
    uint32_t need = (cp < 0x80u) ? 1u : (cp < 0x800u) ? 2u : (cp < 0x10000u) ? 3u : 4u;
    if (need >= cap || *w >= cap - need) return 0;
    if (need == 1u) {
        out[(*w)++] = (char)cp;
    } else if (need == 2u) {
        out[(*w)++] = (char)(0xC0u | (cp >> 6u));
        out[(*w)++] = (char)(0x80u | (cp & 0x3Fu));
    } else if (need == 3u) {
        out[(*w)++] = (char)(0xE0u | (cp >> 12u));
        out[(*w)++] = (char)(0x80u | ((cp >> 6u) & 0x3Fu));
        out[(*w)++] = (char)(0x80u | (cp & 0x3Fu));
    } else {
        out[(*w)++] = (char)(0xF0u | (cp >> 18u));
        out[(*w)++] = (char)(0x80u | ((cp >> 12u) & 0x3Fu));
        out[(*w)++] = (char)(0x80u | ((cp >> 6u) & 0x3Fu));
        out[(*w)++] = (char)(0x80u | (cp & 0x3Fu));
    }
    return 1;
}

int32_t pal_ai_json_has_top_key(const char* json, const char* key) {
    return json_scan_key(json, key, 0) != NULL;
}

/* Returns 1 on complete unescaped match, 0 on missing/invalid/truncated string. */
int32_t pal_ai_json_find_str(const char* json, const char* key, char* out, uint32_t cap) {
    if (!out || cap == 0u) return 0;
    out[0] = '\0';
    const char* p = json_scan_key(json, key, 1);
    if (!p || *p != '"') return 0;
    ++p;
    const char* const end = p + strlen(p);
    uint32_t w = 0u;
    while (*p && *p != '"') {
        const size_t run = (size_t)(json_plain_end(p, end) - p);
        if (run >= (size_t)(cap - w)) { out[0] = '\0'; return 0; } /* reject silent truncation */
        memcpy(out + w, p, run);
        w += (uint32_t)run;
        p += run;
        char ch = *p;
        if (ch == '\0' || ch == '"') break;
        if (ch == '\\') {
            if (p[1] == '\0') { out[0] = '\0'; return 0; }
            ++p;
            ch = *p;
            if (ch == 'u') {
                uint32_t u1 = 0u;
                if (!json_hex4(p + 1, &u1)) { out[0] = '\0'; return 0; }
                p += 5;
                uint32_t cp = u1;
                if (u1 >= 0xD800u && u1 <= 0xDBFFu) {
                    uint32_t u2 = 0u;
                    if (p[0] != '\\' || p[1] != 'u' || !json_hex4(p + 2, &u2) || u2 < 0xDC00u || u2 > 0xDFFFu) {
                        out[0] = '\0'; return 0;
                    }
                    cp = 0x10000u + (((u1 - 0xD800u) << 10u) | (u2 - 0xDC00u));
                    p += 6;
                }
                if (!json_append_utf8(cp, out, &w, cap)) { out[0] = '\0'; return 0; }
                continue;
            }
            if (ch == 'n') ch = '\n';
            else if (ch == 'r') ch = '\r';
            else if (ch == 't') ch = '\t';
            else if (ch == 'b') ch = '\b';
            else if (ch == 'f') ch = '\f';
            else if (ch != '"' && ch != '\\' && ch != '/') { out[0] = '\0'; return 0; }
        }
        if (w + 1u >= cap) { out[0] = '\0'; return 0; }
        out[w++] = ch;
        ++p;
    }
    if (*p != '"') { out[0] = '\0'; return 0; }
    out[w] = '\0';
    return 1;
}

int32_t pal_ai_json_find_u32(const char* json, const char* key, uint32_t* out_val) {
    const char* p = json_scan_key(json, key, 1);
    if (!p || !isdigit((unsigned char)*p)) return 0;
    char* end = NULL;
    uint64_t v = (uint64_t)strtoull(p, &end, 10);
    if (end == p || v > 0xFFFFFFFFULL) return 0;
    if (out_val) *out_val = (uint32_t)v;
    return 1;
}

int32_t pal_ai_json_find_f32(const char* json, const char* key, float* out_val) {
    const char* p = json_scan_key(json, key, 1);
    if (!p || (!isdigit((unsigned char)*p) && *p != '-' && *p != '+')) return 0;
    char* end = NULL;
    double v = strtod(p, &end);
    if (end == p || v != v || (v - v) != 0.0) return 0;
    if (out_val) *out_val = (float)v;
    return 1;
}

#endif /* MALPHAS_PAL_AI_JSON_H */
