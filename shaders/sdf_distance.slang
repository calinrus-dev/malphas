// sdf_clipmap stores four little-endian lanes quantized to [-127, 127] per word.
// Also compiled in the host regression test for every encoder output.
float sdf_decode_snorm8(uint32_t word, uint32_t lane) {
    uint32_t bits = (word >> (lane * 8u)) & 0xFFu;
    int sample_value = bits >= 128u ? (int)bits - 256 : (int)bits;
    return (float)sample_value * (1.0f / 127.0f);
}
