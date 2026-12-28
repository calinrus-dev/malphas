/* Seeded random bytes for the parser tests. The nightly run changes the seed and the number of rounds. */
#ifndef MALPHAS_TESTS_MUTATION_H
#define MALPHAS_TESTS_MUTATION_H

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t random_state = 0x9E3779B9u;

static uint32_t random_below(uint32_t bound) {
    random_state ^= random_state << 13u;
    random_state ^= random_state >> 17u;
    random_state ^= random_state << 5u;
    return random_state % bound;
}

/* Reads MALPHAS_MUTATION_SEED and returns the factor of MALPHAS_MUTATION_SCALE for the number of rounds. */
static uint32_t mutation_scale(void) {
    const char* seed  = getenv("MALPHAS_MUTATION_SEED");
    const char* scale = getenv("MALPHAS_MUTATION_SCALE");
    if (seed) random_state = (uint32_t)strtoull(seed, NULL, 10) | 1u; /* xorshift never leaves zero */
    const uint32_t factor = scale ? (uint32_t)strtoul(scale, NULL, 10) : 1u;
    printf("mutation seed %u, scale %u\n", random_state, factor);
    return factor;
}

#endif
