#ifndef KZSSH_BCRYPT_H
#define KZSSH_BCRYPT_H
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <inttypes.h>

/// OpenSSH bcrypt_pbkdf（用于解密带密码的 OpenSSH 私钥）。成功返回 0。
int kzssh_bcrypt_pbkdf(const unsigned char *pass, size_t passlen, const uint8_t *salt, size_t saltlen,
                       uint8_t *key, size_t keylen, unsigned int rounds);

/// SHA-512 由 Swift 提供（swift-crypto），启动时设置一次。
extern void (*kzssh_crypto_hash_sha512)(unsigned char *out, const unsigned char *in, unsigned long long inlen);
void kzssh_set_crypto_hash_sha512(void (*hash_fun)(unsigned char *out, const unsigned char *in, unsigned long long inlen));
#endif
