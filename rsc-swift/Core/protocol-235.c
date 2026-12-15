#include "protocol-235.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "chat-message.h"
#include "client-opcodes.h"
#include "packet-handler.h"
#include "protocol-235-cipher.h"
#include "server-opcodes.h"
#include "ui/social-tab.h"
#include "ui/worldlist.h"
#include "utility.h"

/* server -> client packets that 203 doesn't have */
#define SERVER_235_PRIVATE_MESSAGE_SENT 87
#define SERVER_235_ON_TUTORIAL 111
#define SERVER_235_LOGOUT 165
#define SERVER_235_UNUSED_28_BYTES 189
#define SERVER_235_APPEARANCE_KEEPALIVE 213
#define SERVER_235_OPEN_RECOVERY 224
#define SERVER_235_OPEN_DETAILS 232
#define SERVER_235_IGNORE_NAME_CHANGE 237

/* a friend on another world: 203 sends world 1 as 10 */
#define FRIEND_OTHER_WORLD 10

#define NAME_BUFFER 32
#define TEXT_MAX (RSC_STRING_MAX + 1)

int protocol_235_by_default(const char *host, int port) {
#ifdef DEBUG
    /* for testing the fallback: RSC_TEST_235_DEFAULT=host:port is treated
     * as RSC Preservation */
    const char *test = getenv("RSC_TEST_235_DEFAULT");

    if (test != NULL) {
        char test_host[64] = {0};
        int test_port = 0;

        if (sscanf(test, "%63[^:]:%d", test_host, &test_port) == 2 &&
            strcmp(host, test_host) == 0 && port == test_port) {
            return 1;
        }
    }
#endif

#ifdef PROTOCOL_235_BY_DEFAULT
    /* RSC Preservation. the other worlds on the same host have items the
     * 235 layouts can't carry, and other servers may not speak it */
    return strcmp(host, "game.openrsc.com") == 0 &&
           (port == 43596 || port == 43496);
#else
    (void)host;
    (void)port;
    return 0;
#endif
}

/* worlds where 235 was the client's choice but logging in with it failed,
 * so 203 is used until the app is restarted */
#define FELL_BACK_MAX 16

static struct {
    char host[64];
    int port;
} fell_back[FELL_BACK_MAX];

static int fell_back_count;

static int has_fallen_back(const char *host, int port) {
    for (int i = 0; i < fell_back_count; i++) {
        if (fell_back[i].port == port && strcmp(fell_back[i].host, host) == 0) {
            return 1;
        }
    }

    return 0;
}

void protocol_235_fall_back(const char *host, int port) {
    if (has_fallen_back(host, port) || fell_back_count >= FELL_BACK_MAX) {
        return;
    }

    snprintf(fell_back[fell_back_count].host, sizeof(fell_back[0].host), "%s",
             host);
    fell_back[fell_back_count].port = port;
    fell_back_count++;
}

int protocol_235_automatic(const char *host, int port) {
    return protocol_235_by_default(host, port) && !has_fallen_back(host, port)
               ? 235
               : 203;
}

int mudclient_protocol_235_setting(mudclient *mud) {
    return worldlist_protocol_at(mud->server, mud->port);
}

int mudclient_wants_protocol_235(mudclient *mud) {
    if (mudclient_is_retro(mud)) {
        return 0;
    }

    int setting = mudclient_protocol_235_setting(mud);

    if (setting != 0) {
        return setting == 235;
    }

    return protocol_235_automatic(mud->server, mud->port) == 235;
}

/* the names the server has given, by their encoding */
#define KNOWN_NAMES_MAX 512

static struct {
    int64_t encoded;
    char name[USERNAME_LENGTH + 1];
} known_names[KNOWN_NAMES_MAX];

static int known_names_count;
static int known_names_next;

void protocol_235_reset(void) {
    known_names_count = 0;
    known_names_next = 0;
}

static void remember_name(const char *name) {
    if (name[0] == '\0' || strlen(name) > USERNAME_LENGTH) {
        return;
    }

    char copy[USERNAME_LENGTH + 1];
    strcpy(copy, name);
    int64_t encoded = encode_username(copy);

    for (int i = 0; i < known_names_count; i++) {
        if (known_names[i].encoded == encoded) {
            strcpy(known_names[i].name, name);
            return;
        }
    }

    /* when full, the oldest goes */
    int i = known_names_next;
    known_names_next = (known_names_next + 1) % KNOWN_NAMES_MAX;

    if (known_names_count < KNOWN_NAMES_MAX) {
        known_names_count++;
    }

    known_names[i].encoded = encoded;
    strcpy(known_names[i].name, name);
}

void protocol_235_name(int64_t encoded_username, char *name) {
    for (int i = 0; i < known_names_count; i++) {
        if (known_names[i].encoded == encoded_username) {
            strcpy(name, known_names[i].name);
            return;
        }
    }

    char decoded[USERNAME_LENGTH + 1] = {0};
    decode_username(encoded_username, decoded);
    strcpy(name, decoded);
}

static int64_t encode_name(const char *name) {
    char copy[NAME_BUFFER];
    strncpy(copy, name, sizeof(copy) - 1);
    copy[sizeof(copy) - 1] = '\0';
    return encode_username(copy);
}

/* reading a packet */

typedef struct {
    const int8_t *data;
    int size;
    int offset;
    int bad;
} Reader;

static int rd_byte(Reader *r) {
    if (r->offset >= r->size) {
        r->bad = 1;
        return 0;
    }

    return r->data[r->offset++] & 0xff;
}

static int rd_short(Reader *r) {
    int high = rd_byte(r);
    return (high << 8) | rd_byte(r);
}

static int rd_int(Reader *r) {
    int high = rd_short(r);
    return (int)(((uint32_t)high << 16) | (uint32_t)rd_short(r));
}

/* a short, or an int with its top bit set when it won't fit in one */
static int rd_amount(Reader *r) {
    if (r->offset >= r->size) {
        r->bad = 1;
        return 0;
    }

    if (r->data[r->offset] & 0x80) {
        return rd_int(r) & 0x7fffffff;
    }

    return rd_short(r);
}

/* text between two zero bytes */
static void rd_text(Reader *r, char *text, int text_max) {
    int written = 0;

    if (rd_byte(r) != 0) {
        r->bad = 1;
    }

    while (r->offset < r->size) {
        int c = r->data[r->offset++] & 0xff;

        if (c == 0) {
            text[written] = '\0';
            return;
        }

        if (written < text_max - 1) {
            text[written++] = c >= 32 && c < 127 ? c : '?';
        }
    }

    text[written] = '\0';
    r->bad = 1;
}

static void rd_rsc_string(Reader *r, char *text, int text_max) {
    if (rsc_string_decode(r->data, &r->offset, r->size, text, text_max) < 0) {
        r->bad = 1;
    }
}

static int rd_remaining(Reader *r) {
    return r->offset < r->size ? r->size - r->offset : 0;
}

/* writing one */

typedef struct {
    int8_t *data;
    int length;
    int max;
} OutBuffer;

static void out_byte(OutBuffer *out, int i) {
    if (out->length < out->max) {
        out->data[out->length++] = i & 0xff;
    }
}

static void out_short(OutBuffer *out, int i) {
    out_byte(out, i >> 8);
    out_byte(out, i);
}

static void out_int(OutBuffer *out, int i) {
    out_short(out, i >> 16);
    out_short(out, i);
}

static void out_long(OutBuffer *out, int64_t i) {
    out_int(out, (int)(i >> 32));
    out_int(out, (int)i);
}

static void out_bytes(OutBuffer *out, const void *src, int length) {
    for (int i = 0; i < length; i++) {
        out_byte(out, ((const uint8_t *)src)[i]);
    }
}

static void out_copy(OutBuffer *out, Reader *r, int length) {
    for (int i = 0; i < length; i++) {
        out_byte(out, rd_byte(r));
    }
}

/* 203's amounts: a byte, or an int with its top bit set */
static void out_stack(OutBuffer *out, int amount) {
    if (amount >= 0 && amount < 128) {
        out_byte(out, amount);
    } else {
        out_int(out, (int)((uint32_t)amount | 0x80000000u));
    }
}

/* 203's packed chat text */
static void out_chat(OutBuffer *out, const char *text) {
    char message[CHAT_MESSAGE_MAX_LENGTH + 1];
    strncpy(message, text, CHAT_MESSAGE_MAX_LENGTH);
    message[CHAT_MESSAGE_MAX_LENGTH] = '\0';

    int length = chat_message_encode(message);
    out_byte(out, length);
    out_bytes(out, chat_message_encoded, length);
}

static void out_text(OutBuffer *out, const char *text) {
    out_byte(out, 0);
    out_bytes(out, text, (int)strlen(text));
    out_byte(out, 0);
}

static void out_rsc_string(OutBuffer *out, const char *text) {
    uint8_t encoded[RSC_STRING_MAX * 3 + 2];
    int length = rsc_string_encode(text, encoded, sizeof(encoded));
    out_bytes(out, encoded, length);
}

/* the item, as the inventory handler takes it, for whether it stacks */
static int item_stacks(int id_equip) {
    int id = id_equip & 32767;

    if (id >= game_data.item_count) {
        id = IRON_MACE_ID;
    }

    return game_data.items[id].stackable == 0;
}

/* message types (the server's MessageType) */
enum {
    TYPE_GAME = 0,
    TYPE_PRIVATE_RECEIVE = 1,
    TYPE_PRIVATE_SEND = 2,
    TYPE_QUEST = 3,
    TYPE_CHAT = 4,
    TYPE_FRIEND_STATUS = 5,
    TYPE_TRADE = 6,
    TYPE_INVENTORY = 7,
    TYPE_GLOBAL_CHAT = 8,
    TYPE_CLAN_CHAT = 9
};

static const char *type_colour(int type) {
    switch (type) {
    case TYPE_PRIVATE_RECEIVE:
    case TYPE_PRIVATE_SEND:
    case TYPE_FRIEND_STATUS:
        return "@cya@";
    case TYPE_CHAT:
    case TYPE_GLOBAL_CHAT:
    case TYPE_CLAN_CHAT:
        return "@yel@";
    default:
        return "@whi@";
    }
}

/* 131: a type, flags for a sender and a colour, and the text; 203 sends
 * the text alone, and the 235 client puts the sender and colour in as the
 * server's own formatMessage does */
static void server_message(mudclient *mud, Reader *r) {
    int type = rd_byte(r);
    int info = rd_byte(r);

    char message[TEXT_MAX];
    rd_text(r, message, sizeof(message));

    char sender[NAME_BUFFER] = {0};
    char colour[NAME_BUFFER] = {0};

    if (info & 1) {
        rd_text(r, sender, sizeof(sender));
        char again[NAME_BUFFER];
        rd_text(r, again, sizeof(again));
    }

    if (info & 2) {
        rd_text(r, colour, sizeof(colour));
    }

    if (r->bad) {
        return;
    }

    const char *c = colour[0] != '\0' ? colour : type_colour(type);
    char formatted[TEXT_MAX + NAME_BUFFER * 3 + 64];

    if (sender[0] == '\0' && type != TYPE_TRADE) {
        /* as 203 has it, unless a colour was given */
        snprintf(formatted, sizeof(formatted), "%s%s",
                 colour[0] != '\0' ? colour : "", message);
    } else {
        switch (type) {
        case TYPE_PRIVATE_RECEIVE:
            snprintf(formatted, sizeof(formatted), "%s%s%s tells you: %s", c,
                     sender, c, message);
            break;
        case TYPE_PRIVATE_SEND:
            snprintf(formatted, sizeof(formatted), "%sYou tell %s%s: %s", c,
                     sender, c, message);
            break;
        case TYPE_TRADE:
            snprintf(formatted, sizeof(formatted),
                     "%s%s%s wishes to trade with you.", c, sender, c);
            break;
        case TYPE_FRIEND_STATUS:
        case TYPE_GLOBAL_CHAT:
        case TYPE_CLAN_CHAT:
            snprintf(formatted, sizeof(formatted), "%s%s", c, message);
            break;
        default:
            snprintf(formatted, sizeof(formatted), "%s%s: %s%s", c, sender, c,
                     message);
            break;
        }
    }

    char routed[sizeof(formatted) + 8];

    switch (type) {
    case TYPE_QUEST:
        snprintf(routed, sizeof(routed), "@que@%s", formatted);
        mudclient_show_server_message(mud, routed);
        break;
    case TYPE_PRIVATE_RECEIVE:
    case TYPE_PRIVATE_SEND:
    case TYPE_FRIEND_STATUS:
        snprintf(routed, sizeof(routed), "@pri@%s", formatted);
        mudclient_show_server_message(mud, routed);
        break;
    case TYPE_CHAT:
    case TYPE_GLOBAL_CHAT:
    case TYPE_CLAN_CHAT:
        mudclient_show_message(mud, formatted, MESSAGE_TYPE_CHAT);
        break;
    default:
        mudclient_show_server_message(mud, formatted);
        break;
    }
}

static int is_global(const char *name) {
    return strcasecmp(name, "Global$") == 0;
}

/* 120: a private message to us */
static void private_message(mudclient *mud, Reader *r) {
    char name[NAME_BUFFER];
    char former_name[NAME_BUFFER];
    rd_text(r, name, sizeof(name));
    rd_text(r, former_name, sizeof(former_name));
    rd_byte(r);          /* the sender's crown */
    rd_byte(r);          /* unused */
    rd_short(r);         /* unused */
    rd_short(r);         /* their world */
    rd_byte(r);          /* the count of messages sent, in 3 bytes */
    rd_short(r);

    char message[TEXT_MAX];
    rd_rsc_string(r, message, sizeof(message));

    if (r->bad) {
        return;
    }

    char formatted[TEXT_MAX + NAME_BUFFER + 32];

    if (is_global(name)) {
        /* global chat: the server has put in the sender, in colour */
        snprintf(formatted, sizeof(formatted), "@pri@%s", message);
    } else {
        remember_name(name);
        snprintf(formatted, sizeof(formatted), "@pri@%s: tells you %s", name,
                 message);
    }

    mudclient_show_server_message(mud, formatted);
}

/* 87: the echo of a private message we sent, which 203 doesn't have: the
 * client used to show it as it was sent (ui/social-tab.c), and global chat
 * ("::g" with ::gp on) had nothing */
static void private_message_sent(mudclient *mud, Reader *r) {
    char name[NAME_BUFFER];
    rd_text(r, name, sizeof(name));

    char message[TEXT_MAX];
    rd_rsc_string(r, message, sizeof(message));

    if (r->bad) {
        return;
    }

    char formatted[TEXT_MAX + NAME_BUFFER + 32];
    snprintf(formatted, sizeof(formatted), "@pri@You tell %s: %s",
             is_global(name) ? "[everyone]" : name, message);
    mudclient_show_server_message(mud, formatted);
}

/* 149: a friend, by name, and whether they're online; the list itself
 * comes as one of these for each friend */
static void friend_update(mudclient *mud, Reader *r, OutBuffer *out) {
    char name[NAME_BUFFER];
    char former_name[NAME_BUFFER];
    rd_text(r, name, sizeof(name));
    rd_text(r, former_name, sizeof(former_name));
    int status = rd_byte(r);

    if (r->bad) {
        return;
    }

    remember_name(name);
    int64_t encoded = encode_name(name);

    /* a friend who changed their name keeps their place */
    if (former_name[0] != '\0') {
        int64_t former = encode_name(former_name);

        for (int i = 0; i < mud->friend_list_count; i++) {
            if (mud->friend_list[i] == former) {
                mud->friend_list[i] = encoded;
            }
        }
    }

    int world = 0;

    if (status & 4) {
        world = (status & 2) ? FRIEND_ONLINE : FRIEND_OTHER_WORLD;
    }

    out_byte(out, SERVER_FRIEND_STATUS_CHANGE);
    out_long(out, encoded);
    out_byte(out, world);
}

/* 109: the ignore list, each name and former name twice */
static void ignore_list(Reader *r, OutBuffer *out) {
    int count = rd_byte(r);

    out_byte(out, SERVER_IGNORE_LIST);
    out_byte(out, count);

    for (int i = 0; i < count; i++) {
        char name[NAME_BUFFER];
        char skip[NAME_BUFFER];
        rd_text(r, name, sizeof(name));
        rd_text(r, skip, sizeof(skip));
        rd_text(r, skip, sizeof(skip));
        rd_text(r, skip, sizeof(skip));

        remember_name(name);
        out_long(out, encode_name(name));
    }
}

/* 237: someone on the ignore list changed their name */
static void ignore_name_change(mudclient *mud, Reader *r) {
    char name[NAME_BUFFER];
    char former_name[NAME_BUFFER];
    char skip[NAME_BUFFER];
    rd_text(r, name, sizeof(name));
    rd_text(r, skip, sizeof(skip));
    rd_text(r, former_name, sizeof(former_name));
    rd_text(r, skip, sizeof(skip));
    int update_existing = rd_byte(r);

    if (r->bad) {
        return;
    }

    remember_name(name);
    int64_t encoded = encode_name(name);
    int64_t former = encode_name(former_name);

    if (update_existing) {
        for (int i = 0; i < mud->ignore_list_count; i++) {
            if (mud->ignore_list[i] == former) {
                mud->ignore_list[i] = encoded;
            }
        }
    } else if (mud->ignore_list_count < SOCIAL_LIST_MAX) {
        mud->ignore_list[mud->ignore_list_count++] = encoded;
    }
}

/* 53: the inventory, its amounts up to 32767 in a short */
static void inventory(Reader *r, OutBuffer *out) {
    int count = rd_byte(r);

    out_byte(out, SERVER_INVENTORY_ITEMS);
    out_byte(out, count);

    for (int i = 0; i < count && !r->bad; i++) {
        int id_equip = rd_short(r);
        out_short(out, id_equip);

        if (item_stacks(id_equip)) {
            out_stack(out, rd_amount(r));
        }
    }
}

/* 90: one inventory slot */
static void inventory_update(Reader *r, OutBuffer *out) {
    int slot = rd_byte(r);
    int id_equip = rd_short(r);

    out_byte(out, SERVER_INVENTORY_ITEM_UPDATE);
    out_byte(out, slot);
    out_short(out, id_equip);

    if (item_stacks(id_equip)) {
        out_stack(out, rd_remaining(r) > 0 ? rd_amount(r) : 1);
    }
}

/* 42: the bank */
static void bank_open(Reader *r, OutBuffer *out) {
    int count = rd_byte(r);
    int max = rd_byte(r);

    out_byte(out, SERVER_BANK_OPEN);
    out_byte(out, count);
    out_byte(out, max);

    for (int i = 0; i < count && !r->bad; i++) {
        out_short(out, rd_short(r));
        out_stack(out, rd_amount(r));
    }
}

/* 249: one bank slot */
static void bank_update(Reader *r, OutBuffer *out) {
    out_byte(out, SERVER_BANK_UPDATE);
    out_byte(out, rd_byte(r));
    out_short(out, rd_short(r));
    out_stack(out, rd_amount(r));
}

/* 101: a shop, with each item's usual stock in place of how far its stock
 * is from that */
static void shop_open(Reader *r, OutBuffer *out) {
    int count = rd_byte(r);

    out_byte(out, SERVER_SHOP_OPEN);
    out_byte(out, count);
    out_byte(out, rd_byte(r)); /* general store */
    out_byte(out, rd_byte(r)); /* sell price */
    out_byte(out, rd_byte(r)); /* buy price */
    rd_byte(r);                /* how much stock moves the price */

    for (int i = 0; i < count && !r->bad; i++) {
        int id = rd_short(r);
        int amount = rd_short(r);
        int base = rd_short(r);

        int difference = base - amount;

        if (difference < -127) {
            difference = -127;
        } else if (difference > 127) {
            difference = 127;
        }

        out_short(out, id);
        out_short(out, amount);
        out_byte(out, difference);
    }
}

/* text between zero bytes, which 203 sends bare */
static void bare_text(int opcode, Reader *r, OutBuffer *out) {
    char text[PACKET_BUFFER_LENGTH];
    rd_text(r, text, sizeof(text));

    out_byte(out, opcode);
    out_bytes(out, text, (int)strlen(text));
}

/* 245: the options of a menu */
static void option_list(Reader *r, OutBuffer *out) {
    int count = rd_byte(r);

    out_byte(out, SERVER_OPTION_LIST);
    out_byte(out, count);

    for (int i = 0; i < count && !r->bad; i++) {
        char text[256];
        rd_text(r, text, sizeof(text));

        int length = (int)strlen(text);
        out_byte(out, length);
        out_bytes(out, text, length);
    }
}

/* 20 and 172: the other player as a name rather than its encoding */
static void transaction_confirm(int opcode, Reader *r, OutBuffer *out) {
    char name[NAME_BUFFER];
    rd_text(r, name, sizeof(name));
    remember_name(name);

    out_byte(out, opcode);
    out_long(out, encode_name(name));
    out_copy(out, r, rd_remaining(r));
}

/* 234: the players' updates. chat is a Huffman string (with the sender's
 * crown first in public chat), and an appearance names the player rather
 * than giving its encoding */
static void player_updates(Reader *r, OutBuffer *out) {
    int count = rd_short(r);

    out_byte(out, SERVER_REGION_PLAYER_UPDATE);
    out_short(out, count);

    for (int i = 0; i < count && !r->bad; i++) {
        int index = rd_short(r);
        int type = rd_byte(r);

        out_short(out, index);
        out_byte(out, type);

        switch (type) {
        case 0: /* bubble: the item */
            out_copy(out, r, 2);
            break;
        case 1:   /* chat */
        case 6: { /* quest chat */
            if (type == 1) {
                rd_byte(r); /* crown */
            }

            char message[TEXT_MAX];
            rd_rsc_string(r, message, sizeof(message));
            out_chat(out, message);
            break;
        }
        case 2: /* damage: amount, hits, max hits */
            out_copy(out, r, 3);
            break;
        case 3: /* projectile at an NPC or a player: sprite, target */
        case 4:
            out_copy(out, r, 4);
            break;
        case 5: { /* appearance */
            out_copy(out, r, 2); /* appearance id */

            char name[NAME_BUFFER];
            char again[NAME_BUFFER];
            rd_text(r, name, sizeof(name));
            rd_text(r, again, sizeof(again));
            remember_name(name);
            out_long(out, encode_name(name));

            int equipped = rd_byte(r);
            out_byte(out, equipped);
            out_copy(out, r, equipped);

            /* hair, top, bottom and skin colours, level, skull */
            out_copy(out, r, 6);
            break;
        }
        default:
            /* no telling how long it is, so nothing after can be read */
            mud_log("protocol 235: unknown player update %d\n", type);
            r->bad = 1;
            break;
        }
    }
}

/* 104: the NPCs' updates, chat as a Huffman string */
static void npc_updates(Reader *r, OutBuffer *out) {
    int count = rd_short(r);

    out_byte(out, SERVER_REGION_NPC_UPDATE);
    out_short(out, count);

    for (int i = 0; i < count && !r->bad; i++) {
        int index = rd_short(r);
        int type = rd_byte(r);

        out_short(out, index);
        out_byte(out, type);

        if (type == 1) {
            out_copy(out, r, 2); /* who they're talking to */

            char message[TEXT_MAX];
            rd_rsc_string(r, message, sizeof(message));
            out_chat(out, message);
        } else if (type == 2) {
            out_copy(out, r, 3);
        } else {
            mud_log("protocol 235: unknown NPC update %d\n", type);
            r->bad = 1;
        }
    }
}

void mudclient_protocol_235_packet(mudclient *mud, int opcode, int8_t *data,
                                   int size) {
    Reader r = {data, size, 1, 0};

    /* at most a little longer than the 235 packet: amounts grow from 2 to 4
     * bytes, names from text to 8 bytes, chat a little */
    int max = size * 3 + 64;
    int8_t *buffer = malloc(max);

    if (buffer == NULL) {
        return;
    }

    OutBuffer out = {buffer, 0, max};

    switch (opcode) {
    case SERVER_MESSAGE:
        server_message(mud, &r);
        break;
    case SERVER_FRIEND_MESSAGE:
        private_message(mud, &r);
        break;
    case SERVER_235_PRIVATE_MESSAGE_SENT:
        private_message_sent(mud, &r);
        break;
    case SERVER_FRIEND_STATUS_CHANGE:
        friend_update(mud, &r, &out);
        break;
    case SERVER_IGNORE_LIST:
        ignore_list(&r, &out);
        break;
    case SERVER_235_IGNORE_NAME_CHANGE:
        ignore_name_change(mud, &r);
        break;
    case SERVER_INVENTORY_ITEMS:
        inventory(&r, &out);
        break;
    case SERVER_INVENTORY_ITEM_UPDATE:
        inventory_update(&r, &out);
        break;
    case SERVER_BANK_OPEN:
        bank_open(&r, &out);
        break;
    case SERVER_BANK_UPDATE:
        bank_update(&r, &out);
        break;
    case SERVER_SHOP_OPEN:
        shop_open(&r, &out);
        break;
    case SERVER_SOUND:
    case SERVER_SERVER_MESSAGE:
    case SERVER_SERVER_MESSAGE_ONTOP:
        bare_text(opcode, &r, &out);
        break;
    case SERVER_OPTION_LIST:
        option_list(&r, &out);
        break;
    case SERVER_TRADE_CONFIRM_OPEN:
    case SERVER_DUEL_CONFIRM_OPEN:
        transaction_confirm(opcode, &r, &out);
        break;
    case SERVER_REGION_PLAYER_UPDATE:
        player_updates(&r, &out);
        break;
    case SERVER_REGION_NPC_UPDATE:
        npc_updates(&r, &out);
        break;
    case SERVER_235_ON_TUTORIAL:
    case SERVER_235_LOGOUT:
    case SERVER_235_UNUSED_28_BYTES:
    case SERVER_235_APPEARANCE_KEEPALIVE:
    case SERVER_235_OPEN_RECOVERY:
    case SERVER_235_OPEN_DETAILS:
        break;
    default:
        /* laid out as in 203 */
        free(buffer);
        mudclient_handle_packet(mud, opcode, data, size);
        return;
    }

    if (r.bad || out.length >= out.max) {
        /* half a packet would be read as something it isn't */
        mud_log("protocol 235: packet %d (%d bytes) didn't read right\n",
                opcode, size);
    } else if (out.length > 0) {
        mudclient_handle_packet(mud, out.data[0] & 0xff, out.data,
                                out.length);
    }

    free(buffer);
}

/* client -> server */

static int64_t payload_long(const int8_t *payload, int offset, int length) {
    if (offset + 8 > length) {
        return 0;
    }

    return (int64_t)get_unsigned_long((void *)payload, offset, length);
}

static int payload_short(const int8_t *payload, int offset, int length) {
    if (offset + 2 > length) {
        return 0;
    }

    return ((payload[offset] & 0xff) << 8) | (payload[offset + 1] & 0xff);
}

static void out_name(OutBuffer *out, int64_t encoded) {
    char name[USERNAME_LENGTH + 1];
    protocol_235_name(encoded, name);
    out_text(out, name);
}

/* 203 packed chat text as text */
static void payload_chat(const int8_t *payload, int offset, int length,
                         char *text, int text_max) {
    if (offset >= length) {
        text[0] = '\0';
        return;
    }

    char *decoded = chat_message_decode((int8_t *)payload, offset,
                                        length - offset);
    strncpy(text, decoded, text_max - 1);
    text[text_max - 1] = '\0';
}

int protocol_235_translate_client_packet(int opcode, const int8_t *payload,
                                         int length, int8_t *out_data,
                                         int out_max) {
    OutBuffer out = {out_data, 0, out_max};

    switch (opcode) {
    case CLIENT_CHAT: {
        char text[CHAT_MESSAGE_MAX_LENGTH + 1];
        payload_chat(payload, 0, length, text, sizeof(text));
        out_rsc_string(&out, text);
        break;
    }
    case CLIENT_COMMAND: {
        char text[PACKET_BUFFER_LENGTH];
        int n = length < (int)sizeof(text) - 1 ? length : (int)sizeof(text) - 1;
        memcpy(text, payload, n);
        text[n] = '\0';
        out_text(&out, text);
        break;
    }
    case CLIENT_FRIEND_ADD:
    case CLIENT_FRIEND_REMOVE:
    case CLIENT_IGNORE_ADD:
    case CLIENT_IGNORE_REMOVE:
        out_name(&out, payload_long(payload, 0, length));
        break;
    case CLIENT_PM: {
        out_name(&out, payload_long(payload, 0, length));

        char text[CHAT_MESSAGE_MAX_LENGTH + 1];
        payload_chat(payload, 8, length, text, sizeof(text));
        out_rsc_string(&out, text);
        break;
    }
    case CLIENT_BANK_WITHDRAW:
    case CLIENT_BANK_DEPOSIT:
        /* item, amount (now an int), the magic number */
        out_short(&out, payload_short(payload, 0, length));
        out_int(&out, payload_short(payload, 2, length));
        for (int i = 4; i < length; i++) {
            out_byte(&out, payload[i]);
        }
        break;
    case CLIENT_SHOP_BUY:
    case CLIENT_SHOP_SELL:
        /* item, the stock seen (which the server doesn't use) and how many,
         * in place of the price */
        out_short(&out, payload_short(payload, 0, length));
        out_short(&out, 0);
        out_short(&out, 1);
        break;
    case CLIENT_SLEEP_WORD: {
        /* the word, and the first time a zero byte, become a delay and the
         * word */
        char text[PACKET_BUFFER_LENGTH];
        int n = 0;

        while (n < length && n < (int)sizeof(text) - 1 && payload[n] != 0) {
            text[n] = payload[n];
            n++;
        }

        text[n] = '\0';
        out_byte(&out, 0);
        out_text(&out, text);
        break;
    }
    case CLIENT_GROUNDITEM_TAKE:
        /* x, y and the item, without the fourth short 203 sends */
        for (int i = 0; i < 6 && i < length; i++) {
            out_byte(&out, payload[i]);
        }
        break;
    case CLIENT_KNOWN_PLAYERS:
    case CLIENT_PACKET_EXCEPTION:
        /* 235 has no such thing: it sends every appearance */
        return -1;
    default:
        for (int i = 0; i < length; i++) {
            out_byte(&out, payload[i]);
        }
        break;
    }

    if (out.length >= out.max) {
        return -1;
    }

    return out.length;
}

int protocol_235_packet_valid(int opcode, int length) {
    switch (opcode) {
    case 67:  /* heartbeat */
    case 31:  /* confirm logout */
    case 102: /* logout */
    case 176: /* duel first accept */
    case 197: /* duel decline */
    case 77:  /* duel second accept */
    case 166: /* shop close */
    case 55:  /* trade accept request */
    case 230: /* trade decline */
    case 104: /* trade accept */
    case 212: /* bank close */
    case 84:  /* skip tutorial */
    case 196: /* cancel recovery request */
        return length == 0;
    case 16:  /* walk to entity */
    case 187: /* walk */
        return length >= 4;
    case 29:  /* combat style */
    case 116: /* option */
    case 60:  /* prayer on */
    case 254: /* prayer off */
        return length == 1;
    case 59:  /* admin teleport */
    case 8:   /* duel settings */
    case 4:   /* cast on inventory item */
    case 91:  /* use with inventory item */
    case 50:  /* cast on NPC */
    case 135: /* use with NPC */
    case 229: /* cast on player */
    case 113: /* use with player */
    case 136: /* object command 1 */
    case 79:  /* object command 2 */
    case 64:  /* privacy settings */
        return length == 4;
    case 235: /* appearance */
        return length == 8;
    case 132: /* ignore add */
    case 195: /* friend add */
    case 167: /* friend remove */
    case 241: /* ignore remove */
        return length >= 3 && length <= 22;
    case 218: /* private message */
        return length >= 6;
    case 33: /* duel items */
    case 46: /* trade items */
        return length >= 1;
    case 14:  /* boundary command 1 */
    case 127: /* boundary command 2 */
        return length == 5;
    case 180: /* cast on boundary */
    case 161: /* use with boundary */
        return length == 7;
    case 153: /* NPC talk */
    case 202: /* NPC command */
    case 190: /* NPC attack */
    case 171: /* player attack */
    case 103: /* player duel */
    case 142: /* player trade */
    case 165: /* player follow */
    case 170: /* unequip */
    case 169: /* equip */
    case 90:  /* inventory command */
    case 246: /* drop */
    case 137: /* cast on self */
    case 111: /* game settings */
        return length == 2;
    case 249: /* cast on ground item */
    case 53:  /* use with ground item */
        return length == 8;
    case 247: /* take ground item */
    case 158: /* cast on ground */
    case 99:  /* cast on object */
    case 115: /* use with object */
    case 236: /* shop buy */
    case 221: /* shop sell */
        return length == 6;
    case 216: /* chat */
    case 38:  /* command */
        return length >= 2;
    case 206: /* report */
        return length >= 5 && length <= 24;
    case 22: /* bank withdraw */
    case 23: /* bank deposit */
        return length == 10;
    case 45: /* sleep word */
        return length >= 3;
    /* account management, which the server also takes from 235 */
    case 25: /* change password */
        return length > 0;
    case 208: /* set recovery */
        return length >= 15;
    case 253: /* set details */
        return length >= 8;
    default:
        return 0;
    }
}
