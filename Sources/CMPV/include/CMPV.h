#ifndef SEAT_MPV_H
#define SEAT_MPV_H

// Check the target even when SwiftPM or Xcode is invoked directly.
#if !defined(__APPLE__) || !defined(__arm64__)
#error "Seat requires an Apple Silicon (arm64) target."
#endif

#include <stdint.h>
#include <stddef.h>
typedef struct seat_mpv seat_mpv;
int seat_mpv_available(void);
typedef struct { int kind; int error; } seat_mpv_event;
typedef struct {
    int64_t id;
    const char *type, *title, *language, *codec;
    int selected, is_default, forced, external, channels;
} seat_mpv_track;
typedef struct { double start; const char *title; } seat_mpv_chapter;
int seat_mpv_chapter_count(seat_mpv *engine);
int seat_mpv_chapter_at(seat_mpv *engine, int index, seat_mpv_chapter *chapter);
int seat_mpv_track_count(seat_mpv *engine);
int seat_mpv_track_at(seat_mpv *engine, int index, seat_mpv_track *track);
uint64_t seat_mpv_track_command(seat_mpv *engine, const char *a, const char *b, const char *c, const char *d);
int seat_mpv_track_command_result(seat_mpv *engine, uint64_t identifier, int *error);
void seat_mpv_abort_track_command(seat_mpv *engine, uint64_t identifier);
void seat_mpv_abort_track_commands(seat_mpv *engine);
int seat_mpv_pending_track_commands(seat_mpv *engine);
seat_mpv *seat_mpv_create(int *error);
int seat_mpv_initialize(seat_mpv *engine);
int seat_mpv_option(seat_mpv *engine, const char *name, const char *value);
int seat_mpv_command(seat_mpv *engine, const char *a, const char *b, const char *c, const char *d);
void seat_mpv_set_audio_level(seat_mpv *engine, double gain, int muted);
int seat_mpv_set_double(seat_mpv *engine, const char *name, double value);
int seat_mpv_set_flag(seat_mpv *engine, const char *name, int value);
int seat_mpv_double(seat_mpv *engine, const char *name, double *value);
int seat_mpv_flag(seat_mpv *engine, const char *name, int *value);
// Sampling is opt-in for the main player. Missing measurements are negative.
typedef struct {
    double file_bytes, video_bps, audio_bps, decoder_drops, output_drops;
    double max_bytes, max_back_bytes, max_seconds, forward_bytes, buffered_seconds, input_bytes_per_second;
    double seekable_start, seekable_end, cache_end;
    int idle, eof;
} seat_mpv_statistics;
int seat_mpv_request_statistics(seat_mpv *engine);
seat_mpv_statistics seat_mpv_last_statistics(seat_mpv *engine);
void seat_mpv_set_cache_limits(seat_mpv *engine, int64_t bytes, int64_t back_bytes, double seconds);
char *seat_mpv_string(seat_mpv *engine, const char *name);
void seat_mpv_free_string(char *value);
seat_mpv_event seat_mpv_poll(seat_mpv *engine);
int seat_mpv_render_create(seat_mpv *engine);
typedef void (*seat_mpv_callback)(void *context);
void seat_mpv_render_set_callback(seat_mpv *engine, seat_mpv_callback callback, void *context, seat_mpv_callback release_context);
uint64_t seat_mpv_rendered_frame_count(seat_mpv *engine);
int seat_mpv_render_update(seat_mpv *engine);
int seat_mpv_render(seat_mpv *engine, int framebuffer, int width, int height, int flip);
void seat_mpv_render_destroy(seat_mpv *engine);
void seat_mpv_destroy(seat_mpv *engine);

// Preview input belongs to the caller until seat_mpv_destroy returns. The
// decoder receives only a fixed private URI, never the underlying capability.
typedef struct {
    void *context;
    int64_t (*read)(void *, char *, uint64_t);
    int64_t (*seek)(void *, int64_t);
    int64_t (*size)(void *);
    void (*cancel)(void *);
} seat_mpv_preview_stream;
#define SEAT_MPV_PREVIEW_WIDTH 288
#define SEAT_MPV_PREVIEW_HEIGHT 162
int seat_mpv_preview_create(seat_mpv *engine, seat_mpv_preview_stream stream);
int seat_mpv_preview_render(seat_mpv *engine, void *rgb0, size_t bytes);
#endif
