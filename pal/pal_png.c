/* PNG decoder with its own inflate. Checksums are not verified: a flipped bit can change colors, never a bound. */
#include "pal_image.h"

#include <stdlib.h>
#include <string.h>

#define PNG_DAMAGED "damaged PNG"

/* ---- Inflate (RFC 1951) ---- */

#define INFLATE_FAST_BITS 10u
#define INFLATE_MAX_BITS  15u
#define INFLATE_INVALID   0xFFFFu

typedef struct InflateCodes {
    uint16_t fast[1u << INFLATE_FAST_BITS]; /* length << 12 | symbol by the next bits, 0 for a longer or unused code */
    uint16_t count[INFLATE_MAX_BITS + 1u];  /* codes of each length */
    uint16_t symbols[288];                  /* in the order of their codes */
} InflateCodes;

typedef struct Inflate {
    const uint8_t* in;
    const uint8_t* end;
    uint64_t       bits;
    uint32_t       count; /* valid bits. Wraps past 64 once more bits were taken than the input holds. */
    uint8_t*       out;
    size_t         size;
    size_t         pos;
    InflateCodes   literals;
    InflateCodes   distances;
} Inflate;

/* Leaves at least 56 bits, or all that remain. The fast path assumes a little-endian host. */
static inline void inflate_refill(Inflate* s) {
    if (s->end - s->in >= 8) {
        uint64_t word;
        memcpy(&word, s->in, sizeof(word));
        s->bits |= word << s->count;
        s->in += (63u - s->count) >> 3u;
        s->count |= 56u;
        return;
    }
    for (; s->count <= 56u && s->in < s->end; s->count += 8u) s->bits |= (uint64_t)*s->in++ << s->count;
}

static inline uint32_t inflate_take(Inflate* s, uint32_t count) {
    const uint32_t value = (uint32_t)(s->bits & ((1u << count) - 1u));
    s->bits >>= count;
    s->count -= count;
    return value;
}

/* Returns 0 if the lengths ask for more codes than there are. */
static int inflate_build(InflateCodes* c, const uint8_t* lengths, uint32_t symbol_count) {
    uint32_t next_code[INFLATE_MAX_BITS + 1u], next_symbol[INFLATE_MAX_BITS + 1u];
    uint32_t code = 0u, symbols = 0u;
    memset(c, 0, sizeof(*c));
    for (uint32_t i = 0u; i < symbol_count; ++i) ++c->count[lengths[i]];
    c->count[0] = 0u;
    for (uint32_t bits = 1u; bits <= INFLATE_MAX_BITS; ++bits) {
        code <<= 1u;
        next_code[bits]   = code;
        next_symbol[bits] = symbols;
        code    += c->count[bits];
        symbols += c->count[bits];
        if (code > 1u << bits) return 0;
    }
    for (uint32_t i = 0u; i < symbol_count; ++i) {
        const uint32_t bits = lengths[i];
        if (bits == 0u) continue;
        c->symbols[next_symbol[bits]++] = (uint16_t)i;
        const uint32_t value = next_code[bits]++;
        uint32_t at = 0u;
        if (bits > INFLATE_FAST_BITS) continue;
        for (uint32_t b = 0u; b < bits; ++b) at |= (value >> b & 1u) << (bits - 1u - b);
        for (; at < 1u << INFLATE_FAST_BITS; at += 1u << bits) c->fast[at] = (uint16_t)(bits << 12u | i);
    }
    return 1;
}

static inline uint32_t inflate_symbol(Inflate* s, const InflateCodes* c) {
    const uint32_t entry = c->fast[s->bits & ((1u << INFLATE_FAST_BITS) - 1u)];
    if (entry) {
        (void)inflate_take(s, entry >> 12u);
        return entry & 0xFFFu;
    }
    uint32_t code = 0u, first = 0u, index = 0u;
    for (uint32_t bits = 1u; bits <= INFLATE_MAX_BITS; ++bits) {
        const uint32_t count = c->count[bits];
        code |= (uint32_t)(s->bits >> (bits - 1u)) & 1u;
        if (code < first + count) {
            (void)inflate_take(s, bits);
            return c->symbols[index + code - first];
        }
        index += count;
        first = (first + count) << 1u;
        code <<= 1u;
    }
    return INFLATE_INVALID;
}

static int inflate_fixed_codes(Inflate* s) {
    uint8_t lengths[288];
    memset(lengths, 8, 144u);
    memset(lengths + 144, 9, 112u);
    memset(lengths + 256, 7, 24u);
    memset(lengths + 280, 8, 8u);
    (void)inflate_build(&s->literals, lengths, 288u);
    memset(lengths, 5, 30u);
    return inflate_build(&s->distances, lengths, 30u);
}

static int inflate_dynamic_codes(Inflate* s) {
    static const uint8_t order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};
    uint8_t lengths[320] = {0u};
    inflate_refill(s);
    const uint32_t literal_count = inflate_take(s, 5u) + 257u;
    const uint32_t total         = literal_count + inflate_take(s, 5u) + 1u;
    const uint32_t code_count    = inflate_take(s, 4u) + 4u;
    for (uint32_t i = 0u; i < code_count; ++i) {
        inflate_refill(s);
        lengths[order[i]] = (uint8_t)inflate_take(s, 3u);
    }
    if (!inflate_build(&s->literals, lengths, 19u)) return 0;
    for (uint32_t i = 0u; i < total;) {
        inflate_refill(s);
        const uint32_t symbol = inflate_symbol(s, &s->literals);
        uint32_t repeat = 1u;
        uint8_t  value  = (uint8_t)symbol;
        if (symbol == INFLATE_INVALID) return 0;
        if (symbol >= 16u) {
            if (symbol == 16u && i == 0u) return 0;
            value  = symbol == 16u ? lengths[i - 1u] : 0u;
            repeat = symbol == 16u ? 3u + inflate_take(s, 2u) : symbol == 17u ? 3u + inflate_take(s, 3u) : 11u + inflate_take(s, 7u);
        }
        if (s->count > 64u || repeat > total - i) return 0;
        memset(lengths + i, value, repeat);
        i += repeat;
    }
    return inflate_build(&s->literals, lengths, literal_count)
        && inflate_build(&s->distances, lengths + literal_count, total - literal_count);
}

/* Returns 0 on damaged data, and stops early once the output is full. */
static int inflate_block(Inflate* s) {
    static const uint16_t length_base[29] = {
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258
    };
    static const uint8_t length_bits[29] = {
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0
    };
    static const uint16_t distance_base[30] = {
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
        1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577
    };
    static const uint8_t distance_bits[30] = {
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13
    };
    while (s->pos < s->size) {
        inflate_refill(s); /* the longest match takes 48 bits */
        uint32_t symbol = inflate_symbol(s, &s->literals);
        if (symbol < 256u) {
            if (s->count > 64u) return 0;
            s->out[s->pos++] = (uint8_t)symbol;
            continue;
        }
        if (symbol == 256u) return s->count <= 64u;
        if (symbol > 285u) return 0;
        size_t length = length_base[symbol - 257u] + inflate_take(s, length_bits[symbol - 257u]);
        symbol = inflate_symbol(s, &s->distances);
        if (symbol > 29u) return 0;
        const size_t distance = distance_base[symbol] + inflate_take(s, distance_bits[symbol]);
        if (s->count > 64u || distance > s->pos) return 0;
        if (length > s->size - s->pos) length = s->size - s->pos;
        uint8_t* to = s->out + s->pos;
        s->pos += length;
        for (; length > 0u; --length, ++to) *to = *(to - distance); /* the ranges can overlap */
    }
    return 1;
}

static int inflate_stored(Inflate* s) {
    s->in   -= s->count >> 3u; /* whole bytes that the bit buffer read ahead */
    s->bits  = 0u;
    s->count = 0u;
    if (s->end - s->in < 4) return 0;
    const size_t length = (size_t)s->in[0] | (size_t)s->in[1] << 8u;
    if (((size_t)s->in[2] | (size_t)s->in[3] << 8u) != (length ^ 0xFFFFu)) return 0;
    s->in += 4;
    if (length > (size_t)(s->end - s->in)) return 0;
    const size_t copied = length < s->size - s->pos ? length : s->size - s->pos;
    memcpy(s->out + s->pos, s->in, copied);
    s->pos += copied;
    s->in  += length;
    return 1;
}

/* Fills out from a zlib stream. Data past the end of out is ignored. */
static int inflate_zlib(const uint8_t* in, size_t in_size, uint8_t* out, size_t size) {
    Inflate s;
    if (in_size < 2u || (in[0] & 15u) != 8u || (in[1] & 32u) || ((uint32_t)in[0] << 8u | in[1]) % 31u != 0u) return 0;
    memset(&s, 0, sizeof(s));
    s.in   = in + 2;
    s.end  = in + in_size;
    s.out  = out;
    s.size = size;
    for (uint32_t last = 0u; s.pos < s.size;) {
        if (last) return 0;
        inflate_refill(&s);
        last = inflate_take(&s, 1u);
        const uint32_t type = inflate_take(&s, 2u);
        if (s.count > 64u || type == 3u) return 0;
        if (type == 0u ? !inflate_stored(&s)
                       : !(type == 1u ? inflate_fixed_codes(&s) : inflate_dynamic_codes(&s)) || !inflate_block(&s)) return 0;
    }
    return 1;
}

/* ---- PNG ---- */

typedef struct Png {
    uint32_t width;
    uint32_t height;
    uint32_t depth;
    uint32_t channels;
    uint32_t interlaced;
    uint32_t indexed;
    uint32_t has_key;
    uint32_t key[3]; /* the color that tRNS makes transparent */
    uint8_t  palette[256][4];
} Png;

typedef struct PngPass {
    uint8_t x, y, dx, dy;
} PngPass;

static uint32_t png_u32(const uint8_t* p) {
    return (uint32_t)p[0] << 24u | (uint32_t)p[1] << 16u | (uint32_t)p[2] << 8u | p[3];
}

static const char* png_header(const uint8_t* p, Png* png) {
    static const uint8_t channels[7] = {1, 0, 3, 1, 2, 0, 4};
    const uint32_t depth = p[8], color = p[9];
    png->width  = png_u32(p);
    png->height = png_u32(p + 4);
    if (color > 6u || channels[color] == 0u || depth == 0u || depth > 16u || (depth & (depth - 1u)) != 0u
        || (depth < 8u && color != 0u && color != 3u) || (depth == 16u && color == 3u)
        || p[10] != 0u || p[11] != 0u || p[12] > 1u || png->width == 0u || png->height == 0u) return PNG_DAMAGED;
    if (png->width > PAL_IMAGE_MAX_DIM || png->height > PAL_IMAGE_MAX_DIM) return PAL_IMAGE_TOO_LARGE;
    png->depth      = depth;
    png->channels   = channels[color];
    png->indexed    = color == 3u;
    png->interlaced = p[12];
    return NULL;
}

static void png_transparency(const uint8_t* p, uint32_t length, Png* png) {
    if (png->indexed) {
        for (uint32_t i = 0u; i < length && i < 256u; ++i) png->palette[i][3] = p[i];
    } else if (png->channels % 2u == 1u && length >= png->channels * 2u) {
        for (uint32_t i = 0u; i < png->channels; ++i) png->key[i] = (uint32_t)p[i * 2u] << 8u | p[i * 2u + 1u];
        png->has_key = 1u;
    }
}

/* Undoes the filter of a row in place. above is the row before it in the same pass, or zeros. */
static int png_unfilter(uint32_t filter, uint8_t* row, const uint8_t* above, size_t bytes, size_t step) {
    if (filter == 1u) {
        for (size_t i = step; i < bytes; ++i) row[i] = (uint8_t)(row[i] + row[i - step]);
    } else if (filter == 2u) {
        for (size_t i = 0u; i < bytes; ++i) row[i] = (uint8_t)(row[i] + above[i]);
    } else if (filter == 3u) {
        for (size_t i = 0u; i < bytes; ++i) row[i] = (uint8_t)(row[i] + ((i < step ? 0u : row[i - step]) + above[i]) / 2u);
    } else if (filter == 4u) {
        for (size_t i = 0u; i < bytes; ++i) {
            const int a = i < step ? 0 : row[i - step], b = above[i], c = i < step ? 0 : above[i - step];
            const int to_a = abs(b - c), to_b = abs(a - c), to_c = abs(a + b - 2 * c);
            row[i] = (uint8_t)(row[i] + (to_a <= to_b && to_a <= to_c ? a : to_b <= to_c ? b : c));
        }
    }
    return filter <= 4u;
}

static uint32_t png_sample(const uint8_t* row, size_t index, uint32_t depth) {
    if (depth == 8u) return row[index];
    if (depth == 16u) return (uint32_t)row[index * 2u] << 8u | row[index * 2u + 1u];
    const size_t bit = index * depth;
    return row[bit / 8u] >> (8u - depth - bit % 8u) & ((1u << depth) - 1u);
}

/* Writes a row as RGBA, one pixel every `step` bytes. */
static void png_expand(const Png* png, const uint8_t* row, uint32_t width, uint8_t* out, size_t step) {
    const uint32_t channels = png->channels, gray = channels < 3u;
    const uint32_t scale    = 255u / ((1u << png->depth) - 1u); /* 0 for 16 bits */
    if (png->depth == 8u && !gray && !png->has_key) {
        for (size_t x = 0u; x < width; ++x, out += step, row += channels) {
            memcpy(out, row, 3u);
            out[3] = channels == 4u ? row[3] : 255u;
        }
        return;
    }
    for (size_t x = 0u; x < width; ++x, out += step) {
        uint32_t v[4] = {0u};
        for (uint32_t c = 0u; c < channels; ++c) v[c] = png_sample(row, x * channels + c, png->depth);
        if (png->indexed) {
            memcpy(out, png->palette[v[0]], 4u);
            continue;
        }
        const int clear = png->has_key && v[0] == png->key[0] && (gray || (v[1] == png->key[1] && v[2] == png->key[2]));
        const uint32_t color[4] = {v[0], v[gray ? 0 : 1], v[gray ? 0 : 2], v[channels - 1u]};
        for (uint32_t c = 0u; c < 4u; ++c) out[c] = (uint8_t)(scale ? color[c] * scale : color[c] >> 8u);
        if (channels % 2u == 1u) out[3] = clear ? 0u : 255u;
    }
}

static const char* png_read_pixels(const Png* png, const uint8_t* stream, size_t stream_size, uint8_t* rgba) {
    static const PngPass whole[1] = {{0, 0, 1, 1}};
    static const PngPass adam7[7] = {{0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8}, {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}};
    const PngPass* const passes = png->interlaced ? adam7 : whole;
    const uint32_t pass_count   = png->interlaced ? 7u : 1u;
    const uint32_t pixel_bits   = png->channels * png->depth;
    const size_t   step         = pixel_bits < 8u ? 1u : pixel_bits / 8u;
    const size_t   full_row     = ((size_t)png->width * pixel_bits + 7u) / 8u;
    size_t rows[7] = {0u}, counts[7] = {0u}, total = 0u;
    for (uint32_t i = 0u; i < pass_count; ++i) {
        const size_t width = (png->width + passes[i].dx - 1u - passes[i].x) / passes[i].dx;
        counts[i] = width ? (png->height + passes[i].dy - 1u - passes[i].y) / passes[i].dy : 0u;
        rows[i]   = (width * pixel_bits + 7u) / 8u;
        total    += (rows[i] + 1u) * counts[i];
    }
    /* The row of zeros in front stands above the first row of every pass. */
    uint8_t* raw = (uint8_t*)malloc(full_row + total);
    if (!raw) return "out of memory";
    memset(raw, 0, full_row);
    int ok = inflate_zlib(stream, stream_size, raw + full_row, total);
    uint8_t* row = raw + full_row;
    for (uint32_t i = 0u; ok && i < pass_count; ++i) {
        const PngPass* p     = &passes[i];
        const uint8_t* above = raw;
        const uint32_t width = (png->width + p->dx - 1u - p->x) / p->dx;
        for (size_t y = 0u; ok && y < counts[i]; ++y, row += rows[i] + 1u) {
            ok = png_unfilter(row[0], row + 1, above, rows[i], step);
            above = row + 1;
            png_expand(png, above, width, rgba + ((p->y + y * p->dy) * png->width + p->x) * 4u, p->dx * 4u);
        }
    }
    free(raw);
    return ok ? NULL : PNG_DAMAGED;
}

uint32_t pal_png_pixels(const uint8_t* data, size_t size) {
    Png png;
    return size >= 29u && !png_header(data + 16, &png) ? png.width * png.height : 0u;
}

const char* pal_png_decode(const uint8_t* data, size_t size, PalImage* out) {
    Png png;
    size_t stream_size = 0u, pos = 8u;
    const char* problem = NULL;
    memset(out, 0, sizeof(*out));
    memset(&png, 0, sizeof(png));
    if (size < 8u || memcmp(data, "\x89PNG\r\n\x1a\n", 8u) != 0) return PNG_DAMAGED;
    uint8_t* stream = (uint8_t*)malloc(size); /* the image data can be split over any number of chunks */
    if (!stream) return "out of memory";
    while (!problem && size - pos >= 12u) {
        const uint32_t length = png_u32(data + pos);
        const uint8_t* type   = data + pos + 4u;
        const uint8_t* body   = data + pos + 8u;
        if (length > size - pos - 12u || (png.width == 0u) != (memcmp(type, "IHDR", 4u) == 0)) {
            problem = PNG_DAMAGED;
        } else if (png.width == 0u) {
            problem = length == 13u ? png_header(body, &png) : PNG_DAMAGED;
        } else if (memcmp(type, "PLTE", 4u) == 0) {
            for (uint32_t i = 0u; i < length / 3u && i < 256u; ++i) {
                memcpy(png.palette[i], body + (size_t)i * 3u, 3u);
                png.palette[i][3] = 255u;
            }
        } else if (memcmp(type, "tRNS", 4u) == 0) {
            png_transparency(body, length, &png);
        } else if (memcmp(type, "IDAT", 4u) == 0) {
            memcpy(stream + stream_size, body, length);
            stream_size += length;
        } else if (memcmp(type, "IEND", 4u) == 0) {
            break;
        }
        pos += 12u + (size_t)length;
    }
    if (!problem && png.width == 0u) problem = PNG_DAMAGED;
    if (!problem) {
        out->rgba = (uint8_t*)malloc((size_t)png.width * png.height * 4u);
        problem   = out->rgba ? png_read_pixels(&png, stream, stream_size, out->rgba) : "out of memory";
    }
    free(stream);
    if (problem) {
        free(out->rgba);
        memset(out, 0, sizeof(*out));
        return problem;
    }
    out->width  = png.width;
    out->height = png.height;
    return NULL;
}
