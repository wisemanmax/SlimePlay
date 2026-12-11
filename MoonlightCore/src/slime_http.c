// Minimal blocking HTTP/1.1 client for the host's control API (serverinfo, pair, applist, launch...).
// Plain HTTP on port 47989, HTTPS with a client certificate on 47984. The host's certificate is self-signed,
// so instead of chain validation it is pinned to the one received while pairing.
// Written over BSD sockets + OpenSSL so it behaves the same on iOS, tvOS and macOS, needs no keychain identity,
// and isn't subject to App Transport Security (which blocks plain HTTP to LAN addresses).
#include "slime_moonlight.h"

#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static void set_error(char *error, size_t error_length, const char *format, ...) {
	if (!error || error_length == 0) return;
	va_list args;
	va_start(args, format);
	vsnprintf(error, error_length, format, args);
	va_end(args);
}

static int connect_tcp(const char *host, int port, int timeout_ms, char *error, size_t error_length) {
	struct addrinfo hints;
	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	char port_string[8];
	snprintf(port_string, sizeof(port_string), "%d", port);
	struct addrinfo *addresses = NULL;
	int gai = getaddrinfo(host, port_string, &hints, &addresses);
	if (gai != 0) {
		set_error(error, error_length, "Couldn't resolve %s (%s)", host, gai_strerror(gai));
		return -1;
	}

	int fd = -1;
	int last_error = 0;
	for (struct addrinfo *a = addresses; a; a = a->ai_next) {
		fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
		if (fd < 0) continue;
		int one = 1;
		setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
		int flags = fcntl(fd, F_GETFL, 0);
		fcntl(fd, F_SETFL, flags | O_NONBLOCK);
		int rc = connect(fd, a->ai_addr, a->ai_addrlen);
		if (rc != 0 && errno == EINPROGRESS) {
			struct pollfd p = { .fd = fd, .events = POLLOUT };
			rc = poll(&p, 1, timeout_ms) == 1 ? 0 : -1;
			if (rc == 0) {
				int so_error = 0;
				socklen_t length = sizeof(so_error);
				getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_error, &length);
				if (so_error != 0) {
					rc = -1;
					errno = so_error;
				}
			} else {
				errno = ETIMEDOUT;
			}
		}
		if (rc == 0) {
			fcntl(fd, F_SETFL, flags);
			struct timeval tv = { .tv_sec = timeout_ms / 1000, .tv_usec = (timeout_ms % 1000) * 1000 };
			setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
			setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
			break;
		}
		last_error = errno;
		close(fd);
		fd = -1;
	}
	freeaddrinfo(addresses);
	if (fd < 0) set_error(error, error_length, "Couldn't connect to %s:%d (%s)", host, port, strerror(last_error));
	return fd;
}

static X509 *pem_to_cert(const char *pem) {
	BIO *bio = BIO_new_mem_buf(pem, -1);
	if (!bio) return NULL;
	X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
	BIO_free(bio);
	return cert;
}

static char *cert_to_pem(X509 *cert) {
	BIO *bio = BIO_new(BIO_s_mem());
	if (!bio) return NULL;
	char *out = NULL;
	if (PEM_write_bio_X509(bio, cert)) {
		char *data = NULL;
		long length = BIO_get_mem_data(bio, &data);
		if (length > 0 && (out = malloc((size_t)length + 1))) {
			memcpy(out, data, (size_t)length);
			out[length] = 0;
		}
	}
	BIO_free(bio);
	return out;
}

typedef struct {
	int fd;
	SSL *ssl;
} Connection;

static int conn_write(Connection *c, const char *data, size_t length) {
	size_t sent = 0;
	while (sent < length) {
		long n = c->ssl ? SSL_write(c->ssl, data + sent, (int)(length - sent)) : send(c->fd, data + sent, length - sent, 0);
		if (n <= 0) return -1;
		sent += (size_t)n;
	}
	return 0;
}

static long conn_read(Connection *c, char *buffer, size_t length) {
	if (c->ssl) {
		int n = SSL_read(c->ssl, buffer, (int)length);
		if (n > 0) return n;
		int err = SSL_get_error(c->ssl, n);
		return err == SSL_ERROR_ZERO_RETURN ? 0 : -1;
	}
	return recv(c->fd, buffer, length, 0);
}

/// Decodes a chunked body in place; returns the decoded length or -1.
/// The sizes come from the host, which before pairing is anyone on the network: every one is checked against
/// what was actually received before anything is moved.
static long dechunk(char *body, size_t length) {
	size_t in = 0, out = 0;
	while (in < length) {
		char *end = NULL;
		errno = 0;
		unsigned long size = strtoul(body + in, &end, 16);
		char *line_end = strstr(body + in, "\r\n");
		if (!isxdigit((unsigned char)body[in]) || !end || errno == ERANGE || !line_end) return -1;
		in = (size_t)(line_end - body) + 2;
		if (size == 0) break;
		if (in > length || size > length - in) return -1;
		memmove(body + out, body + in, size);
		out += size;
		in += size;
		// Each chunk ends with CRLF (the last may be cut short by a host that closes early)
		if (in + 2 <= length) {
			if (body[in] != '\r' || body[in + 1] != '\n') return -1;
			in += 2;
		} else {
			break;
		}
	}
	return (long)out;
}

static long long now_ms(void) {
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (long long)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

/// Replies are small XML (the app list is the largest); a host that sends more than this is not a host.
#define MAX_REPLY_BYTES (8 * 1024 * 1024)

int slime_http_get(const char *host, int port, const char *path_and_query, int use_tls,
                   const char *client_cert_pem, const char *client_key_pem, const char *pinned_server_cert_pem,
                   int timeout_ms, SlimeHttpResponse *response, char *error, size_t error_length) {
	memset(response, 0, sizeof(*response));
	Connection c = { .fd = -1, .ssl = NULL };
	SSL_CTX *ctx = NULL;
	X509 *client_cert = NULL, *pinned = NULL, *peer = NULL;
	EVP_PKEY *client_key = NULL;
	char *raw = NULL;
	int result = -1;
	// The socket's own timeout is per read, so a host that drips a byte at a time could hold this forever
	long long deadline = now_ms() + timeout_ms + 15000;

	if (port < 1 || port > 65535) {
		set_error(error, error_length, "%s gave a port that can't be used", host);
		goto done;
	}
	// A secure request that doesn't say which certificate to expect would talk to anyone
	if (use_tls && (!pinned_server_cert_pem || !pinned_server_cert_pem[0])) {
		set_error(error, error_length, "This PC isn't paired yet");
		goto done;
	}

	c.fd = connect_tcp(host, port, timeout_ms, error, error_length);
	if (c.fd < 0) goto done;

	if (use_tls) {
		ctx = SSL_CTX_new(TLS_client_method());
		if (!ctx) {
			set_error(error, error_length, "TLS setup failed");
			goto done;
		}
		SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
		// Self-signed host certificate: verified by pinning below rather than by a CA chain
		SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
		if (client_cert_pem && client_key_pem) {
			client_cert = pem_to_cert(client_cert_pem);
			BIO *bio = BIO_new_mem_buf(client_key_pem, -1);
			if (bio) {
				client_key = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
				BIO_free(bio);
			}
			if (!client_cert || !client_key
			    || SSL_CTX_use_certificate(ctx, client_cert) != 1 || SSL_CTX_use_PrivateKey(ctx, client_key) != 1) {
				set_error(error, error_length, "This device's pairing certificate couldn't be loaded");
				goto done;
			}
		}
		c.ssl = SSL_new(ctx);
		if (!c.ssl || SSL_set_fd(c.ssl, c.fd) != 1) {
			set_error(error, error_length, "TLS setup failed");
			goto done;
		}
		if (SSL_connect(c.ssl) != 1) {
			unsigned long e = ERR_get_error();
			set_error(error, error_length, "Secure connection to %s failed (%s)", host, e ? ERR_reason_error_string(e) : "handshake");
			goto done;
		}
		peer = SSL_get1_peer_certificate(c.ssl);
		pinned = pem_to_cert(pinned_server_cert_pem);
		if (!peer || !pinned || X509_cmp(peer, pinned) != 0) {
			set_error(error, error_length, "The PC's certificate changed. Pair it again.");
			goto done;
		}
		if (peer) response->peer_cert_pem = cert_to_pem(peer);
	}

	char request[4096];
	int request_length = snprintf(request, sizeof(request),
		"GET %s HTTP/1.1\r\nHost: %s:%d\r\nUser-Agent: SlimePlay\r\nAccept: */*\r\nConnection: close\r\n\r\n",
		path_and_query, host, port);
	if (request_length <= 0 || (size_t)request_length >= sizeof(request) || conn_write(&c, request, (size_t)request_length) != 0) {
		set_error(error, error_length, "Couldn't send the request to %s", host);
		goto done;
	}

	size_t capacity = 16384, length = 0;
	raw = malloc(capacity + 1);
	if (!raw) goto done;
	for (;;) {
		if (length == capacity) {
			if (capacity >= MAX_REPLY_BYTES) {
				set_error(error, error_length, "The reply from %s was too large", host);
				goto done;
			}
			capacity *= 2;
			char *bigger = realloc(raw, capacity + 1);
			if (!bigger) goto done;
			raw = bigger;
		}
		long n = conn_read(&c, raw + length, capacity - length);
		if (n == 0) break;
		if (n < 0) {
			if (length == 0) {
				set_error(error, error_length, "No reply from %s (timed out)", host);
				goto done;
			}
			break;
		}
		length += (size_t)n;
		if (now_ms() > deadline) {
			set_error(error, error_length, "%s took too long to reply", host);
			goto done;
		}
	}
	raw[length] = 0;

	char *header_end = strstr(raw, "\r\n\r\n");
	if (!header_end || sscanf(raw, "HTTP/%*s %d", &response->status) != 1) {
		set_error(error, error_length, "Unexpected reply from %s", host);
		goto done;
	}
	*header_end = 0;
	char *body = header_end + 4;
	size_t body_length = length - (size_t)(body - raw);
	int chunked = 0;
	for (char *line = strstr(raw, "\r\n"); line; line = strstr(line + 2, "\r\n")) {
		if (strncasecmp(line + 2, "Transfer-Encoding:", 18) == 0 && strcasestr(line + 2, "chunked")) chunked = 1;
	}
	if (chunked) {
		long decoded = dechunk(body, body_length);
		if (decoded < 0) {
			set_error(error, error_length, "Malformed reply from %s", host);
			goto done;
		}
		body_length = (size_t)decoded;
	}
	response->body = malloc(body_length + 1);
	if (!response->body) goto done;
	memcpy(response->body, body, body_length);
	response->body[body_length] = 0;
	response->body_length = body_length;
	result = 0;

done:
	free(raw);
	if (c.ssl) {
		SSL_shutdown(c.ssl);
		SSL_free(c.ssl);
	}
	if (c.fd >= 0) close(c.fd);
	SSL_CTX_free(ctx);
	X509_free(client_cert);
	X509_free(pinned);
	X509_free(peer);
	EVP_PKEY_free(client_key);
	if (result != 0) slime_http_response_free(response);
	return result;
}

void slime_http_response_free(SlimeHttpResponse *response) {
	free(response->body);
	free(response->peer_cert_pem);
	response->body = NULL;
	response->peer_cert_pem = NULL;
	response->body_length = 0;
}
