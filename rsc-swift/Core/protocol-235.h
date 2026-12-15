#ifndef _H_PROTOCOL_235
#define _H_PROTOCOL_235

/*
 * the later (235) protocol, as RSCPlus speaks it, alongside the 203 one
 * that the rest of the client is written for.
 *
 * the two frame packets alike and number them alike; what differs is how
 * some of them are laid out: names as text rather than a number, chat as a
 * Huffman code (protocol-235-cipher.c), and larger amounts. so, as with the
 * 2001 protocol (retro-packets.c), incoming packets are rewritten into
 * their 203 form for mudclient_handle_packet, and outgoing ones are built in
 * their 203 form and rewritten just before they're sent. the few packets
 * 203 has nothing like (the echo of a private message sent) are handled
 * here.
 *
 * the server checks the length of every packet it gets, and one it takes
 * as wrong puts its opcode decoding out of step with the client's for good,
 * so packets that can't be sent right are dropped instead.
 *
 * written for rsc-swift from Open-RSC's Payload235Generator,
 * Payload235Parser, GameStateUpdater and LoginPacketHandler (AGPL).
 */

#include <stdint.h>

#include "mudclient.h"

#define PROTOCOL_235_VERSION 235

/* whether the world being logged in to is spoken to in 235 */
int mudclient_wants_protocol_235(mudclient *mud);

/* a 235 packet: opcode decoded, data[0] its place, size counting it */
void mudclient_protocol_235_packet(mudclient *mud, int opcode, int8_t *data,
                                   int size);

/* the 203 payload (no opcode) of an outgoing packet as its 235 one, into
 * out. returns the new length, or -1 if it should be dropped */
int protocol_235_translate_client_packet(int opcode, const int8_t *payload,
                                         int length, int8_t *out,
                                         int out_max);

/* whether the server would take a 235 packet with this opcode and payload
 * length */
int protocol_235_packet_valid(int opcode, int length);

/* the name to send for a player known by their encoded name: the one the
 * server last gave for them (keeping characters the encoding drops, as in
 * Global$), or else the decoded one */
void protocol_235_name(int64_t encoded_username, char *name);

/* forgets the names from the last session */
void protocol_235_reset(void);

#endif
