// The system-player build uses AVFoundation. Keep the Swift bridge linkable
// without importing mpv headers, loading libraries or constructing an engine.
#include "CMPV.h"

int seat_mpv_available(void) { return 0; }
seat_mpv *seat_mpv_create(int *error) {
    if (error) *error = -1;
    return NULL;
}
int seat_mpv_initialize(seat_mpv *engine) { return -1; }
int seat_mpv_option(seat_mpv *engine, const char *name, const char *value) { return -1; }
int seat_mpv_command(seat_mpv *engine, const char *a, const char *b, const char *c, const char *d) { return -1; }
int seat_mpv_set_double(seat_mpv *engine, const char *name, double value) { return -1; }
int seat_mpv_set_flag(seat_mpv *engine, const char *name, int value) { return -1; }
int seat_mpv_double(seat_mpv *engine, const char *name, double *value) { return -1; }
int seat_mpv_flag(seat_mpv *engine, const char *name, int *value) { return -1; }
int seat_mpv_request_statistics(seat_mpv *engine) { return 0; }
seat_mpv_statistics seat_mpv_last_statistics(seat_mpv *engine) { return (seat_mpv_statistics){0}; }
void seat_mpv_set_cache_limits(seat_mpv *engine, int64_t bytes, int64_t back_bytes, double seconds) {}
char *seat_mpv_string(seat_mpv *engine, const char *name) { return NULL; }
void seat_mpv_free_string(char *value) {}
void seat_mpv_set_audio_level(seat_mpv *engine, double gain, int muted) {}
seat_mpv_event seat_mpv_poll(seat_mpv *engine) { return (seat_mpv_event){0}; }
int seat_mpv_chapter_count(seat_mpv *engine) { return 0; }
int seat_mpv_chapter_at(seat_mpv *engine, int index, seat_mpv_chapter *chapter) { return 0; }
int seat_mpv_track_count(seat_mpv *engine) { return 0; }
int seat_mpv_track_at(seat_mpv *engine, int index, seat_mpv_track *track) { return 0; }
uint64_t seat_mpv_track_command(seat_mpv *engine, const char *a, const char *b, const char *c, const char *d) { return 0; }
int seat_mpv_track_command_result(seat_mpv *engine, uint64_t identifier, int *error) { return 0; }
void seat_mpv_abort_track_command(seat_mpv *engine, uint64_t identifier) {}
void seat_mpv_abort_track_commands(seat_mpv *engine) {}
int seat_mpv_pending_track_commands(seat_mpv *engine) { return 0; }
int seat_mpv_render_create(seat_mpv *engine) { return -1; }
void seat_mpv_render_set_callback(seat_mpv *engine, seat_mpv_callback callback, void *context, seat_mpv_callback release_context) {
    if (release_context) release_context(context);
}
uint64_t seat_mpv_rendered_frame_count(seat_mpv *engine) { return 0; }
int seat_mpv_render_update(seat_mpv *engine) { return 0; }
int seat_mpv_render(seat_mpv *engine, int framebuffer, int width, int height, int flip) { return -1; }
void seat_mpv_render_destroy(seat_mpv *engine) {}
void seat_mpv_destroy(seat_mpv *engine) {}
int seat_mpv_preview_create(seat_mpv *engine, seat_mpv_preview_stream stream) { return -1; }
int seat_mpv_preview_render(seat_mpv *engine, void *pixels, size_t bytes) { return -1; }
