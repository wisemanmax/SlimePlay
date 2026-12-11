// Client identity and pairing crypto for the GameStream protocol (Sunshine / Apollo hosts).
// Follows the same steps as moonlight-qt's IdentityManager and NvPairingManager (GPL-3.0).
#include "slime_moonlight.h"

#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/x509.h>

#include <stdlib.h>
#include <string.h>

void slime_free(void *pointer) {
	free(pointer);
}

static char *bio_to_string(BIO *bio) {
	char *data = NULL;
	long length = BIO_get_mem_data(bio, &data);
	if (length <= 0) return NULL;
	char *out = malloc((size_t)length + 1);
	if (!out) return NULL;
	memcpy(out, data, (size_t)length);
	out[length] = 0;
	return out;
}

static X509 *pem_to_cert(const char *pem) {
	BIO *bio = BIO_new_mem_buf(pem, -1);
	if (!bio) return NULL;
	X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
	BIO_free(bio);
	return cert;
}

static EVP_PKEY *pem_to_key(const char *pem) {
	BIO *bio = BIO_new_mem_buf(pem, -1);
	if (!bio) return NULL;
	EVP_PKEY *key = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
	BIO_free(bio);
	return key;
}

int slime_generate_identity(char **cert_pem, char **key_pem) {
	*cert_pem = NULL;
	*key_pem = NULL;
	int result = -1;
	EVP_PKEY *key = EVP_RSA_gen(2048);
	X509 *cert = X509_new();
	BIO *cert_bio = BIO_new(BIO_s_mem());
	BIO *key_bio = BIO_new(BIO_s_mem());
	if (!key || !cert || !cert_bio || !key_bio) goto done;

	X509_set_version(cert, 2);
	ASN1_INTEGER_set(X509_get_serialNumber(cert), 0);
	X509_gmtime_adj(X509_getm_notBefore(cert), 0);
	X509_gmtime_adj(X509_getm_notAfter(cert), 60L * 60 * 24 * 365 * 20);
	X509_set_pubkey(cert, key);
	X509_NAME *name = X509_get_subject_name(cert);
	X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char *)"NVIDIA GameStream Client", -1, -1, 0);
	X509_set_issuer_name(cert, name);
	if (!X509_sign(cert, key, EVP_sha256())) goto done;

	if (!PEM_write_bio_X509(cert_bio, cert)) goto done;
	if (!PEM_write_bio_PrivateKey(key_bio, key, NULL, NULL, 0, NULL, NULL)) goto done;
	*cert_pem = bio_to_string(cert_bio);
	*key_pem = bio_to_string(key_bio);
	result = (*cert_pem && *key_pem) ? 0 : -1;

done:
	if (result != 0) {
		free(*cert_pem);
		free(*key_pem);
		*cert_pem = NULL;
		*key_pem = NULL;
	}
	BIO_free(cert_bio);
	BIO_free(key_bio);
	X509_free(cert);
	EVP_PKEY_free(key);
	return result;
}

int slime_random(uint8_t *out, size_t length) {
	return RAND_bytes(out, (int)length) == 1 ? 0 : -1;
}

int slime_sha256(const uint8_t *data, size_t length, uint8_t out[32]) {
	unsigned int out_length = 0;
	return EVP_Digest(data, length, out, &out_length, EVP_sha256(), NULL) == 1 && out_length == 32 ? 0 : -1;
}

int slime_aes128_ecb(const uint8_t key[16], const uint8_t *in, size_t length, uint8_t *out, int encrypt) {
	if (length % 16 != 0) return -1;
	EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
	if (!ctx) return -1;
	int ok = EVP_CipherInit_ex(ctx, EVP_aes_128_ecb(), NULL, key, NULL, encrypt ? 1 : 0) == 1;
	EVP_CIPHER_CTX_set_padding(ctx, 0);
	int written = 0, final_written = 0;
	ok = ok && EVP_CipherUpdate(ctx, out, &written, in, (int)length) == 1;
	ok = ok && EVP_CipherFinal_ex(ctx, out + written, &final_written) == 1;
	EVP_CIPHER_CTX_free(ctx);
	return ok && (size_t)(written + final_written) == length ? 0 : -1;
}

int slime_cert_is_self_signed(const char *cert_pem) {
	X509 *cert = pem_to_cert(cert_pem);
	if (!cert) return 0;
	EVP_PKEY *key = X509_get0_pubkey(cert);
	int ok = key && X509_verify(cert, key) == 1;
	X509_free(cert);
	ERR_clear_error();
	return ok ? 1 : 0;
}

int slime_cert_signature(const char *cert_pem, uint8_t **signature, size_t *signature_length) {
	*signature = NULL;
	*signature_length = 0;
	X509 *cert = pem_to_cert(cert_pem);
	if (!cert) return -1;
	const ASN1_BIT_STRING *sig = NULL;
	X509_get0_signature(&sig, NULL, cert);
	int result = -1;
	if (sig && ASN1_STRING_length(sig) > 0) {
		*signature_length = (size_t)ASN1_STRING_length(sig);
		*signature = malloc(*signature_length);
		if (*signature) {
			memcpy(*signature, ASN1_STRING_get0_data(sig), *signature_length);
			result = 0;
		}
	}
	X509_free(cert);
	return result;
}

int slime_sign_sha256(const char *key_pem, const uint8_t *data, size_t length, uint8_t **signature, size_t *signature_length) {
	*signature = NULL;
	*signature_length = 0;
	EVP_PKEY *key = pem_to_key(key_pem);
	EVP_MD_CTX *ctx = EVP_MD_CTX_new();
	int result = -1;
	size_t needed = 0;
	if (key && ctx
	    && EVP_DigestSignInit(ctx, NULL, EVP_sha256(), NULL, key) == 1
	    && EVP_DigestSignUpdate(ctx, data, length) == 1
	    && EVP_DigestSignFinal(ctx, NULL, &needed) == 1) {
		*signature = malloc(needed);
		if (*signature && EVP_DigestSignFinal(ctx, *signature, &needed) == 1) {
			*signature_length = needed;
			result = 0;
		}
	}
	if (result != 0) {
		free(*signature);
		*signature = NULL;
	}
	EVP_MD_CTX_free(ctx);
	EVP_PKEY_free(key);
	return result;
}

int slime_verify_sha256(const char *cert_pem, const uint8_t *data, size_t length, const uint8_t *signature, size_t signature_length) {
	X509 *cert = pem_to_cert(cert_pem);
	if (!cert) return 0;
	EVP_PKEY *key = X509_get_pubkey(cert);
	EVP_MD_CTX *ctx = EVP_MD_CTX_new();
	int ok = key && ctx
		&& EVP_DigestVerifyInit(ctx, NULL, EVP_sha256(), NULL, key) == 1
		&& EVP_DigestVerifyUpdate(ctx, data, length) == 1
		&& EVP_DigestVerifyFinal(ctx, signature, signature_length) == 1;
	EVP_MD_CTX_free(ctx);
	EVP_PKEY_free(key);
	X509_free(cert);
	return ok ? 1 : 0;
}
