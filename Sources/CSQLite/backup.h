#pragma once
#include <stddef.h>
#include <stdint.h>

// PBKDF2 uses platform libraries. AES-GCM uses CryptoKit on the Mac.
// Linux interoperability tests exercise the same record format with OpenSSL.
#ifdef __APPLE__
#include <CommonCrypto/CommonCryptoError.h>
#include <CommonCrypto/CommonKeyDerivation.h>
static inline int life_derive(const uint8_t *password, size_t count,
                              const uint8_t *salt, uint8_t *key) {
    return CCKeyDerivationPBKDF(kCCPBKDF2, (const char *)password, count, salt, 32,
                               kCCPRFHmacAlgSHA256, 600000, key, 32) == kCCSuccess;
}
#else
#include <openssl/evp.h>
static inline int life_derive(const uint8_t *password, size_t count,
                              const uint8_t *salt, uint8_t *key) {
    return PKCS5_PBKDF2_HMAC((const char *)password, (int)count, salt, 32, 600000, EVP_sha256(), 32, key);
}
static inline int life_gcm(int sealing, const uint8_t *key, const uint8_t *nonce,
                           const uint8_t *input, int size, uint8_t *output, uint8_t *tag) {
    int count = 0, final = 0;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) return 0;
    int ok = EVP_CipherInit_ex(ctx, EVP_aes_256_gcm(), NULL, key, nonce, sealing) == 1 &&
        EVP_CipherUpdate(ctx, output, &count, input, size) == 1 &&
        (sealing || EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, tag) == 1) &&
        EVP_CipherFinal_ex(ctx, output + count, &final) == 1 && count + final == size &&
        (!sealing || EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, tag) == 1);
    EVP_CIPHER_CTX_free(ctx);
    return ok;
}
#endif
