#ifndef _H_PROTOCOL_235_CIPHER
#define _H_PROTOCOL_235_CIPHER

/*
 * the text and login ciphers of the later (235) protocol.
 *
 * chat and private messages are sent as a character count followed by a
 * Huffman code over bytes, whose code lengths are fixed by the protocol; the
 * codes themselves are given out in byte order, each the first one free at
 * its length. the login block's second half is XTEA-encrypted with the
 * session's ISAAC keys.
 *
 * written for rsc-swift from the behaviour of Open-RSC's server (AGPL).
 */

#include <stdint.h>

/* the most characters taken from or put in one string */
#define RSC_STRING_MAX 512

/* text as a count (1 or 2 bytes) and its code. returns the bytes written to
 * out, or 0 if out_max is too small. characters outside printable ASCII
 * are sent as '?' */
int rsc_string_encode(const char *text, uint8_t *out, int out_max);

/* the string at data[*offset] (of size bytes) into text (text_max bytes
 * with its terminator); *offset moves past it. returns the characters read,
 * or -1 if the data ends first */
int rsc_string_decode(const int8_t *data, int *offset, int size, char *text,
                      int text_max);

/* XTEA (32 rounds) over the whole 8 byte blocks of data, as big-endian
 * pairs; a last partial block is left as it is */
void xtea_encrypt(uint8_t *data, int length, const uint32_t keys[4]);

#endif
