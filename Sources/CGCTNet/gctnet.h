// gctnet: GCT's network layer (net/, Rust). Every machine-to-machine link:
// iroh QUIC with X25519MLKEM768 key exchange only, an ML-DSA-65 daemon
// identity on top of iroh's Ed25519, and a token gate. See net/src/lib.rs.
//
// Calls block the calling thread. Strings out are freed with gctnet_free.

#ifndef GCTNET_H
#define GCTNET_H

#include <stdint.h>

typedef struct GctNet GctNet;

enum GctNetMode {
    GCTNET_SERVE = 0,   // gctd: admits peers, hosts a relay, also dials
    GCTNET_CLIENT = 1,  // canvas, CLI: dials only
};

GctNet *gctnet_start(const char *dir, int mode, uint16_t port, uint16_t relay_port,
                     const char *relay_hosts, const char *relays, char **err);
void gctnet_stop(GctNet *net);

char *gctnet_ticket(const GctNet *net);
char *gctnet_relays(const GctNet *net);
int gctnet_ticket_valid(const char *ticket);
char *gctnet_ticket_id(const char *ticket);

void gctnet_set_token(const GctNet *net, const char *token);
void gctnet_add_relays(const GctNet *net, const char *relays);

int gctnet_accept(const GctNet *net, char **peer);
int gctnet_dial(const GctNet *net, const char *ticket, const char *token, char **err);
// *local_port: in, the port to listen on (0 = any); out, the one it got.
int gctnet_forward(const GctNet *net, const char *ticket, const char *token,
                   uint16_t remote_port, uint16_t *local_port, char **err);
void gctnet_unforward(const GctNet *net, uint16_t local_port);

// Browsers on TCP `port`: HTTPS + WebSocket, PQ-only TLS, token login.
// cert/key: PEM paths, both "" = self-signed. Returns the cert's SHA-256.
char *gctnet_web(const GctNet *net, uint16_t port, const char *cert, const char *key, char **err);

void gctnet_free(char *s);

#endif
