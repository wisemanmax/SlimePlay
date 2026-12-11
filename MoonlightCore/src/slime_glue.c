// Shims for moonlight-common-c callbacks that Swift can't implement directly:
// the variadic log callback, and Opus multistream decoding for audio (done here so Swift only sees PCM).
#include "slime_moonlight.h"

#include <opus/opus_multistream.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

static SlimeLogFunction log_function;

void slime_ml_set_log(SlimeLogFunction function) {
	log_function = function;
}

void slime_ml_log(const char *format, ...) {
	if (!log_function) return;
	char message[1024];
	va_list args;
	va_start(args, format);
	vsnprintf(message, sizeof(message), format, args);
	va_end(args);
	log_function(message);
}

void slime_ml_install_log(PCONNECTION_LISTENER_CALLBACKS callbacks) {
	callbacks->logMessage = slime_ml_log;
}

// moonlight-common-c runs one stream at a time and its audio callbacks carry no context,
// so the decoder state is global, like in the official clients.
static OpusMSDecoder *decoder;
static int16_t *pcm_buffer;
static int channel_count;
/// Samples per channel in one packet (5 ms = 240 unless the host picked another duration)
static int samples_per_packet;
static SlimeAudioFormatFunction format_function;
static SlimePcmFunction pcm_function;
static void *pcm_user;

/// 120 ms at 48 kHz: the longest Opus frame
#define MAX_FRAME_SAMPLES 5760

static int audio_init(int audio_configuration, const POPUS_MULTISTREAM_CONFIGURATION config, void *context, int flags) {
	int error = 0;
	decoder = opus_multistream_decoder_create(config->sampleRate, config->channelCount, config->streams,
	                                          config->coupledStreams, config->mapping, &error);
	if (!decoder || error != OPUS_OK) return -1;
	channel_count = config->channelCount;
	samples_per_packet = config->samplesPerFrame > 0 && config->samplesPerFrame <= MAX_FRAME_SAMPLES ? config->samplesPerFrame : 240;
	pcm_buffer = malloc(sizeof(int16_t) * (size_t)channel_count * MAX_FRAME_SAMPLES);
	if (!pcm_buffer) return -1;
	if (format_function) format_function(config->channelCount, config->sampleRate, pcm_user);
	return 0;
}

static void audio_cleanup(void) {
	if (decoder) opus_multistream_decoder_destroy(decoder);
	decoder = NULL;
	free(pcm_buffer);
	pcm_buffer = NULL;
}

static void audio_decode(char *data, int length) {
	if (!decoder || !pcm_buffer) return;
	// data == NULL stands for one lost packet: Opus fills in exactly the frame size it is given, so that has
	// to be one packet's worth. (Asking for the buffer's whole 120 ms would add 120 ms of made-up sound per
	// lost 5 ms packet, pushing audio behind the picture until the player cuts it back out.)
	int capacity = data ? MAX_FRAME_SAMPLES : samples_per_packet;
	int frames = opus_multistream_decode(decoder, (const unsigned char *)data, data ? length : 0, pcm_buffer, capacity, 0);
	if (frames > 0 && pcm_function) pcm_function(pcm_buffer, frames, pcm_user);
}

void slime_ml_audio_callbacks(PAUDIO_RENDERER_CALLBACKS callbacks, SlimeAudioFormatFunction format,
                              SlimePcmFunction pcm, void *user) {
	LiInitializeAudioCallbacks(callbacks);
	format_function = format;
	pcm_function = pcm;
	pcm_user = user;
	callbacks->init = audio_init;
	callbacks->cleanup = audio_cleanup;
	callbacks->decodeAndPlaySample = audio_decode;
	// Decode on the receive thread (no extra queue) and accept any packet duration the host picks
	callbacks->capabilities = CAPABILITY_DIRECT_SUBMIT | CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;
}

// moonlight-common-c keeps what was agreed with the host to itself (Limelight-internal.h)
extern uint32_t EncryptionFeaturesEnabled;

int slime_ml_encryption(void) {
	return (int)EncryptionFeaturesEnabled;
}
