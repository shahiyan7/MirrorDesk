#ifndef PLAYFAIR_H
#define PLAYFAIR_H

void playfair_decrypt(unsigned char* message3, unsigned char* cipherText, unsigned char* keyOut);

/// Answers the first /fp-setup message (16 bytes). Returns 0 on success.
int fairplay_setup_reply(const unsigned char request[16], unsigned char reply[142]);
/// Answers the second /fp-setup message (164 bytes), which must be kept for key decryption.
int fairplay_handshake_reply(const unsigned char request[164], unsigned char reply[32]);
/// Recovers the 16-byte stream key from SETUP's `ekey` using the second /fp-setup message.
void fairplay_decrypt_key(const unsigned char handshake[164], const unsigned char ekey[72], unsigned char key[16]);

#endif
