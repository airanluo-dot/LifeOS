#include <sqlite3.h>
#ifdef __linux__
#include <openssl/sha.h>
static inline void life_sha256(const void *data, size_t count, unsigned char *out) {
    SHA256((const unsigned char *)data, count, out);
}
#endif
#include "backup.h"
