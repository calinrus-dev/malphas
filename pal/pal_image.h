#ifndef MALPHAS_PAL_IMAGE_H
#define MALPHAS_PAL_IMAGE_H

/*
 * PNG and JPEG decoders for the images that a .glb embeds. Input bytes are untrusted: an image either decodes
 * completely or is rejected with a reason. Color profiles and gamma are ignored, as glTF asks.
 * PNG: every color type and bit depth, and Adam7. A 16-bit sample keeps its high byte.
 * JPEG: 8-bit baseline, extended sequential and progressive with Huffman codes, in gray, YCbCr or RGB. CMYK, 12-bit,
 * lossless and arithmetic-coded files are rejected.
 */
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PAL_IMAGE_MAX_DIM   8192u
#define PAL_IMAGE_TOO_LARGE "over 8192 px"

typedef struct PalImage {
    uint8_t* rgba; /* 8 bits per channel, top row first. free() it. */
    uint32_t width;
    uint32_t height;
} PalImage;

/* Both return NULL, or the reason and a zeroed *out. */
const char* pal_png_decode(const uint8_t* data, size_t size, PalImage* out);
const char* pal_jpeg_decode(const uint8_t* data, size_t size, PalImage* out);

/* Pixels that the header promises, or 0 without a valid one. Decoding takes about ten bytes of memory for each. */
uint32_t pal_png_pixels(const uint8_t* data, size_t size);
uint32_t pal_jpeg_pixels(const uint8_t* data, size_t size);

#ifdef __cplusplus
}
#endif

#endif /* MALPHAS_PAL_IMAGE_H */
