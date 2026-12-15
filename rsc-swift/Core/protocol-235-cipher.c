#include "protocol-235-cipher.h"

#include <string.h>

/* the code length of each byte value */
static const uint8_t code_lengths[256] = {
    22, 22, 22, 22, 22, 22, 21, 22, 22, 20, 22, 22, 22, 21, 22, 22, /*   0 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /*  16 */
    3,  8,  22, 16, 22, 16, 17, 7,  13, 13, 13, 16, 7,  10, 6,  16, /*  32 */
    10, 11, 12, 12, 12, 12, 13, 13, 14, 14, 11, 14, 19, 15, 17, 8,  /*  48 */
    11, 9,  10, 10, 10, 10, 11, 10, 9,  7,  12, 11, 10, 10, 9,  10, /*  64 */
    10, 12, 10, 9,  8,  12, 12, 9,  14, 8,  12, 17, 16, 17, 22, 13, /*  80 */
    21, 4,  7,  6,  5,  3,  6,  6,  5,  4,  10, 7,  5,  6,  4,  4,  /*  96 */
    6,  10, 5,  4,  4,  5,  7,  6,  10, 6,  10, 22, 19, 22, 14, 22, /* 112 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 128 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 144 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 160 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 176 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 192 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 208 */
    22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, /* 224 */
    22, 22, 22, 22, 22, 22, 21, 22, 21, 22, 22, 22, 21, 22, 22, 22  /* 240 */
};

/* a binary tree of the codes: each node's two children (0 for none), and
 * the byte at a leaf (-1 elsewhere). node 0 is the root */
#define TREE_MAX (256 * 22 + 1)

static int tree_child[TREE_MAX][2];
static int16_t tree_byte[TREE_MAX];
static int tree_size;

/* each byte's code, its first bit highest */
static uint32_t codes[256];

static int built;

static int new_node(void) {
    int node = tree_size++;
    tree_child[node][0] = 0;
    tree_child[node][1] = 0;
    tree_byte[node] = -1;
    return node;
}

/* the first free code (all zeros past where the tree ends) of length bits
 * below node, which is at depth: into *code. returns 0 if there is none */
static int first_free(int node, int depth, int length, uint32_t *code) {
    if (tree_byte[node] >= 0) {
        return 0; /* a code ends here */
    }

    if (depth == length) {
        /* free only if no longer code passes through */
        return tree_child[node][0] == 0 && tree_child[node][1] == 0;
    }

    for (int bit = 0; bit < 2; bit++) {
        int child = tree_child[node][bit];

        if (child == 0) {
            /* nothing below: the code continues with this bit, then zeros */
            *code = (*code << 1 | bit) << (length - depth - 1);
            return 1;
        }

        uint32_t below = *code << 1 | bit;

        if (first_free(child, depth + 1, length, &below)) {
            *code = below;
            return 1;
        }
    }

    return 0;
}

static void build_codes(void) {
    tree_size = 0;
    new_node();

    for (int i = 0; i < 256; i++) {
        int length = code_lengths[i];
        uint32_t code = 0;

        first_free(0, 0, length, &code);
        codes[i] = code;

        int node = 0;

        for (int bit = length - 1; bit >= 0; bit--) {
            int b = (code >> bit) & 1;

            if (tree_child[node][b] == 0) {
                int child = new_node();
                tree_child[node][b] = child;
            }

            node = tree_child[node][b];
        }

        tree_byte[node] = i;
    }

    built = 1;
}

static int text_byte(char c) {
    unsigned char u = (unsigned char)c;
    return u >= 32 && u < 127 ? u : '?';
}

int rsc_string_encode(const char *text, uint8_t *out, int out_max) {
    if (!built) {
        build_codes();
    }

    int count = (int)strlen(text);

    if (count > RSC_STRING_MAX) {
        count = RSC_STRING_MAX;
    }

    int offset = 0;

    if (count < 128) {
        if (out_max < 1) {
            return 0;
        }

        out[offset++] = count;
    } else {
        if (out_max < 2) {
            return 0;
        }

        out[offset++] = (count + 32768) >> 8;
        out[offset++] = (count + 32768) & 0xff;
    }

    int bits = 0;

    for (int i = 0; i < count; i++) {
        int b = text_byte(text[i]);
        int length = code_lengths[b];

        for (int bit = length - 1; bit >= 0; bit--) {
            int byte_index = offset + bits / 8;

            if (byte_index >= out_max) {
                return 0;
            }

            if (bits % 8 == 0) {
                out[byte_index] = 0;
            }

            if ((codes[b] >> bit) & 1) {
                out[byte_index] |= 0x80 >> (bits % 8);
            }

            bits++;
        }
    }

    return offset + (bits + 7) / 8;
}

int rsc_string_decode(const int8_t *data, int *offset, int size, char *text,
                      int text_max) {
    if (!built) {
        build_codes();
    }

    int i = *offset;

    if (text_max > 0) {
        text[0] = '\0';
    }

    if (i >= size) {
        return -1;
    }

    int count = data[i] & 0xff;

    if (count < 128) {
        i++;
    } else {
        if (i + 2 > size) {
            return -1;
        }

        count = (((data[i] & 0xff) << 8) | (data[i + 1] & 0xff)) - 32768;
        i += 2;
    }

    int written = 0;
    int node = 0;
    int read = 0;

    while (read < count) {
        if (i >= size) {
            *offset = i;
            text[written < text_max ? written : text_max - 1] = '\0';
            return -1;
        }

        int byte = data[i++] & 0xff;

        for (int bit = 7; bit >= 0 && read < count; bit--) {
            node = tree_child[node][(byte >> bit) & 1];

            if (node == 0) {
                /* not a code: the data is wrong */
                *offset = size;
                text[written < text_max ? written : text_max - 1] = '\0';
                return -1;
            }

            if (tree_byte[node] >= 0) {
                int c = tree_byte[node];

                if (written < text_max - 1 && c != 0) {
                    text[written++] = text_byte((char)c);
                }

                read++;
                node = 0;
            }
        }
    }

    if (text_max > 0) {
        text[written] = '\0';
    }

    *offset = i;
    return read;
}

void xtea_encrypt(uint8_t *data, int length, const uint32_t keys[4]) {
    const uint32_t delta = 0x9e3779b9;

    for (int block = 0; block + 8 <= length; block += 8) {
        uint8_t *p = data + block;

        uint32_t v0 = (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 |
                      (uint32_t)p[2] << 8 | p[3];
        uint32_t v1 = (uint32_t)p[4] << 24 | (uint32_t)p[5] << 16 |
                      (uint32_t)p[6] << 8 | p[7];

        uint32_t sum = 0;

        for (int round = 0; round < 32; round++) {
            v0 += (((v1 << 4) ^ (v1 >> 5)) + v1) ^ (sum + keys[sum & 3]);
            sum += delta;
            v1 += (((v0 << 4) ^ (v0 >> 5)) + v0) ^ (sum + keys[(sum >> 11) & 3]);
        }

        p[0] = v0 >> 24;
        p[1] = v0 >> 16;
        p[2] = v0 >> 8;
        p[3] = v0;
        p[4] = v1 >> 24;
        p[5] = v1 >> 16;
        p[6] = v1 >> 8;
        p[7] = v1;
    }
}
