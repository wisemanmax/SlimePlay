// SlimePlay's C helpers around moonlight-common-c: the pieces every Moonlight client has to supply itself
// (client identity, pairing crypto, the HTTP(S) control requests) plus small shims for callbacks Swift
// can't implement directly (variadic logging, Opus multistream decoding).
// License: AGPL-3.0 (SlimePlay).
#pragma once

#include <stddef.h>
#include <stdint.h>

#include "Limelight.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Frees memory returned by these helpers.
void slime_free(void *pointer);

// MARK: - Client identity and pairing crypto (OpenSSL)

/// Creates the client's identity: an RSA-2048 key and a self-signed X.509 certificate, both PEM.
/// The host remembers this certificate when pairing and uses it to recognise the client afterwards.
/// Returns 0 on success; free both strings with slime_free.
int slime_generate_identity(char **cert_pem, char **key_pem);

int slime_random(uint8_t *out, size_t length);
int slime_sha256(const uint8_t *data, size_t length, uint8_t out[32]);

/// AES-128-ECB without padding (length must be a multiple of 16), as the pairing handshake uses it.
int slime_aes128_ecb(const uint8_t key[16], const uint8_t *in, size_t length, uint8_t *out, int encrypt);

/// 1 if the PEM certificate is signed by its own key, as every GameStream host's is. Pairing checks this: the
/// handshake's proof covers only the certificate's signature bytes, so without it a certificate could be swapped
/// for one with another key and the same signature.
int slime_cert_is_self_signed(const char *cert_pem);

/// The raw signature bytes of a PEM certificate (part of the pairing challenge hashes).
int slime_cert_signature(const char *cert_pem, uint8_t **signature, size_t *signature_length);

/// RSA-SHA256 signature of `data` with a PEM private key.
int slime_sign_sha256(const char *key_pem, const uint8_t *data, size_t length, uint8_t **signature, size_t *signature_length);

/// 1 if `signature` is a valid RSA-SHA256 signature of `data` by the PEM certificate's key, else 0.
int slime_verify_sha256(const char *cert_pem, const uint8_t *data, size_t length, const uint8_t *signature, size_t signature_length);

// MARK: - HTTP(S) to the host

typedef struct {
	int status;
	char *body;
	size_t body_length;
	/// The server's TLS certificate (PEM) on HTTPS requests, else NULL.
	char *peer_cert_pem;
} SlimeHttpResponse;

/// A blocking HTTP/1.1 GET. With `use_tls`, presents the client certificate and, when `pinned_server_cert_pem`
/// is given, refuses any server certificate other than that one (hosts use self-signed certificates).
/// Returns 0 on success (any HTTP status), or -1 with a message in `error`. Free with slime_http_response_free.
int slime_http_get(const char *host, int port, const char *path_and_query, int use_tls,
                   const char *client_cert_pem, const char *client_key_pem, const char *pinned_server_cert_pem,
                   int timeout_ms, SlimeHttpResponse *response, char *error, size_t error_length);
void slime_http_response_free(SlimeHttpResponse *response);

// MARK: - moonlight-common-c glue

typedef void (*SlimeLogFunction)(const char *message);
/// Where moonlight-common-c's log messages go (formatted; the library's callback is variadic).
void slime_ml_set_log(SlimeLogFunction function);
/// Assign to CONNECTION_LISTENER_CALLBACKS.logMessage (from C; Swift can't reference variadic functions).
void slime_ml_log(const char *format, ...);
/// Sets callbacks->logMessage to slime_ml_log.
void slime_ml_install_log(PCONNECTION_LISTENER_CALLBACKS callbacks);

/// What the running stream encrypts, as agreed with the host: 1 control and input, 2 video, 4 audio (added up).
int slime_ml_encryption(void);

typedef void (*SlimeAudioFormatFunction)(int channels, int sample_rate, void *user);
typedef void (*SlimePcmFunction)(const int16_t *pcm, int frames, void *user);
/// Fills `callbacks` with an Opus multistream decoder that hands interleaved 16-bit PCM to `pcm`
/// (on the network thread). `format` is called once the stream's format is known.
void slime_ml_audio_callbacks(PAUDIO_RENDERER_CALLBACKS callbacks, SlimeAudioFormatFunction format,
                              SlimePcmFunction pcm, void *user);

#ifdef __cplusplus
}
#endif
