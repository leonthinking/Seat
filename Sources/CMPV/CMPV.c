#include "CMPV.h"
#include <mpv/client.h>
#include <mpv/render_gl.h>
#if __has_include(<mpv/stream_cb.h>)
#include <mpv/stream_cb.h>
#else
// The pinned libmpv 0.41 SDK exports the stream API but packages only
// client.h and the render headers. cancel_fn is present since API 1.106.
typedef struct {
    void *cookie;
    int64_t (*read_fn)(void *, char *, uint64_t);
    int64_t (*seek_fn)(void *, int64_t);
    int64_t (*size_fn)(void *);
    void (*close_fn)(void *);
    void (*cancel_fn)(void *);
} mpv_stream_cb_info;
extern int mpv_stream_cb_add_ro(mpv_handle *, const char *, void *,
                                int (*)(void *, char *, mpv_stream_cb_info *));
#endif
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
int seat_mpv_available(void) { return 1; }
typedef struct { const char *name; mpv_format format; int valid; double number; int flag; char *string; } cached_property;
#define PROPERTY_COUNT 28
#define AUDIO_LEVEL_REPLY UINT64_MAX
#define CACHE_LIMIT_REPLY (UINT64_MAX - 1)
#define STATISTICS_REPLY 1003
#define RENDERER_MUTE_PROPERTY_ID 23
#define TRACK_PROPERTY_ID 1001
#define CHAPTER_PROPERTY_ID 1002
#define SUBTITLE_REPLY (UINT64_MAX - 2)
#define TRACK_COMMAND_SLOTS 64
typedef struct { uint64_t id; int done, error; } track_command_result;
enum level_action { LEVEL_IDLE, LEVEL_GAIN, LEVEL_RENDERER_MUTE };
typedef struct {
    int enabled, muted, renderer_mute, renderer_unavailable;
    uint64_t output_generation, sent_generation;
    double gain, applied_gain, sent_value;
    enum level_action pending;
} audio_level;

struct seat_mpv {
    audio_level level;
    mpv_handle *handle;
    mpv_render_context *render;
    void *render_callback_context;
    seat_mpv_callback release_render_callback;
    _Atomic uint64_t rendered_frames;
    int frame_pending;
    uint64_t command_sequence, stop_command;
    int audio_pts_pending, renderer_mute_read_pending;
    cached_property properties[PROPERTY_COUNT];
    seat_mpv_track *tracks;
    int track_count;
    seat_mpv_chapter *chapters;
    int chapter_count;
    track_command_result track_commands[TRACK_COMMAND_SLOTS];
    seat_mpv_preview_stream preview;
    seat_mpv_statistics statistics;
    int statistics_pending, cache_writes_pending;
    int subtitle_pending, subtitle_dirty;
};
static cached_property *find_property(seat_mpv *e, const char *name) {
    for (int i=0;i<PROPERTY_COUNT;i++) if(e->properties[i].name && strcmp(e->properties[i].name,name)==0) return &e->properties[i];
    return NULL;
}
seat_mpv *seat_mpv_create(int *error) {
    seat_mpv *e = calloc(1, sizeof(*e));
    if (!e) { *error = MPV_ERROR_NOMEM; return NULL; }
    atomic_init(&e->rendered_frames, 0);
    e->handle = mpv_create();
    if (!e->handle) { free(e); *error = MPV_ERROR_NOMEM; return NULL; }
    e->level.applied_gain = 100;
    *error = 0; return e;
}
int seat_mpv_initialize(seat_mpv *e) {
    int result=mpv_initialize(e->handle);
    if(result<0) return result;
    const char *names[PROPERTY_COUNT]={"time-pos","duration","pause","paused-for-cache","seeking","eof-reached","video-params/w","video-params/h","video-format","audio-codec-name","hwdec-current","audio-out-params/samplerate","audio-out-params/channel-count","audio-pts","volume","idle-active","current-ao","aid","sid","sub-text","speed","audio-pitch-correction","ao-mute",
                                      "video-out-params/aspect","video-out-params/rotate","seekable","partially-seekable","video-dec-params/hw-pixelformat"};
    mpv_format formats[PROPERTY_COUNT]={MPV_FORMAT_DOUBLE,MPV_FORMAT_DOUBLE,MPV_FORMAT_FLAG,MPV_FORMAT_FLAG,MPV_FORMAT_FLAG,MPV_FORMAT_FLAG,MPV_FORMAT_DOUBLE,MPV_FORMAT_DOUBLE,MPV_FORMAT_STRING,MPV_FORMAT_STRING,MPV_FORMAT_STRING,MPV_FORMAT_DOUBLE,MPV_FORMAT_DOUBLE,MPV_FORMAT_DOUBLE,MPV_FORMAT_DOUBLE,MPV_FORMAT_FLAG,MPV_FORMAT_STRING,MPV_FORMAT_STRING,MPV_FORMAT_STRING,MPV_FORMAT_STRING,MPV_FORMAT_DOUBLE,MPV_FORMAT_FLAG,MPV_FORMAT_FLAG,
                                        MPV_FORMAT_DOUBLE,MPV_FORMAT_DOUBLE,MPV_FORMAT_FLAG,MPV_FORMAT_FLAG,MPV_FORMAT_STRING};
    for(int i=0;i<PROPERTY_COUNT;i++) {
        e->properties[i].name=names[i]; e->properties[i].format=formats[i];
        result=mpv_observe_property(e->handle,(uint64_t)i+1,names[i],formats[i]);
        if(result<0) return result;
    }
    result = mpv_observe_property(e->handle, CHAPTER_PROPERTY_ID, "chapter-list", MPV_FORMAT_NODE);
    if (result < 0) return result;
    return mpv_observe_property(e->handle,TRACK_PROPERTY_ID,"track-list",MPV_FORMAT_NODE);
}
// AVFoundation queues already-scaled PCM ahead of playback. Its ao-mute
// controls this engine’s AVSampleBufferAudioRenderer after that queue. Other
// output drivers retain their software-volume behavior and device settings.
static void reconcile_audio_level(seat_mpv *e) {
    audio_level *l = &e->level;
    if (!l->enabled || l->pending != LEVEL_IDLE) return;
    cached_property *output = find_property(e, "current-ao");
    int native = !l->renderer_unavailable && output->valid && output->string &&
                 strcmp(output->string, "avfoundation") == 0;
    double gain = l->muted && !native ? 0 : l->gain;
    int mute = l->muted;
    int result;
    if (native && l->renderer_mute != mute && (mute || gain == l->applied_gain)) {
        // Close the renderer before feeding audible PCM. Restore the requested
        // gain before opening it. Only one operation is in flight since libmpv
        // may otherwise reorder asynchronous property writes.
        l->pending = LEVEL_RENDERER_MUTE;
        l->sent_value = mute;
        l->sent_generation = l->output_generation;
        result = mpv_set_property_async(e->handle, AUDIO_LEVEL_REPLY, "ao-mute", MPV_FORMAT_FLAG, &mute);
    } else if (gain != l->applied_gain) {
        l->pending = LEVEL_GAIN;
        l->sent_value = gain;
        result = mpv_set_property_async(e->handle, AUDIO_LEVEL_REPLY, "volume", MPV_FORMAT_DOUBLE, &gain);
    } else {
        return;
    }
    if (result < 0) {
        enum level_action failed = l->pending;
        l->pending = LEVEL_IDLE;
        if (failed == LEVEL_RENDERER_MUTE) {
            l->renderer_unavailable = 1;
            reconcile_audio_level(e);
        }
    }
}
void seat_mpv_set_audio_level(seat_mpv *e, double gain, int muted) {
    e->level.enabled = 1;
    // Legacy callers express mute as zero. Retain their last audible gain so
    // their buffered samples are immediately available when they unmute.
    if (gain > 0 || !muted) e->level.gain = gain;
    e->level.muted = muted;
    reconcile_audio_level(e);
}
static void audio_output_changed(seat_mpv *e) {
    e->level.output_generation++;
    e->level.renderer_unavailable = 0;
    // Reapply mute when a track or output creates a new sample renderer.
    e->level.renderer_mute = -1;
    reconcile_audio_level(e);
}

int seat_mpv_option(seat_mpv *e, const char *n, const char *v) { return mpv_set_option_string(e->handle, n, v); }
int seat_mpv_command(seat_mpv *e, const char *a, const char *b, const char *c, const char *d) {
    const char *args[] = {a,b,c,d,NULL};
    uint64_t identifier=++e->command_sequence;
    if(strcmp(a,"stop")==0) e->stop_command=identifier;
    return mpv_command_async(e->handle,identifier,args);
}
int seat_mpv_set_double(seat_mpv *e, const char *n, double v) {
    int r=mpv_set_property_async(e->handle,0,n,MPV_FORMAT_DOUBLE,&v);
    cached_property *p=find_property(e,n); if(r>=0 && p) { p->number=v; p->valid=1; }
    return r;
}
int seat_mpv_set_flag(seat_mpv *e, const char *n, int v) {
    int r=mpv_set_property_async(e->handle,0,n,MPV_FORMAT_FLAG,&v);
    cached_property *p=find_property(e,n); if(r>=0 && p) { p->flag=v; p->valid=1; }
    return r;
}
int seat_mpv_double(seat_mpv *e, const char *n, double *v) {
    cached_property *p=find_property(e,n);
    // audio-pts is not continuously observable on all mpv builds. Keep one
    // asynchronous read in flight so rendering never waits on the playback core.
    if(strcmp(n,"audio-pts")==0 && !e->audio_pts_pending) {
        if(mpv_get_property_async(e->handle,14,n,MPV_FORMAT_DOUBLE)>=0) e->audio_pts_pending=1;
    }
    if(!p || !p->valid) return MPV_ERROR_PROPERTY_UNAVAILABLE;
    *v=p->number; return 0;
}
int seat_mpv_flag(seat_mpv *e, const char *n, int *v) {
    cached_property *p = find_property(e, n);
    // Not all output drivers notify ao-mute observers. A requested diagnostic
    // read refreshes the cache asynchronously without blocking video rendering.
    if (strcmp(n, "ao-mute") == 0 && !e->renderer_mute_read_pending) {
        if (mpv_get_property_async(e->handle, RENDERER_MUTE_PROPERTY_ID, n, MPV_FORMAT_FLAG) >= 0)
            e->renderer_mute_read_pending = 1;
    }
    if (!p || !p->valid) return MPV_ERROR_PROPERTY_UNAVAILABLE;
    *v = p->flag;
    return 0;
}
char *seat_mpv_string(seat_mpv *e, const char *n) { cached_property *p=find_property(e,n); return p && p->valid && p->string ? strdup(p->string) : NULL; }
void seat_mpv_free_string(char *v) { free(v); }
static mpv_node *map_value(mpv_node *map, const char *key) {
    if(!map || map->format!=MPV_FORMAT_NODE_MAP) return NULL;
    for(int i=0;i<map->u.list->num;i++) if(strcmp(map->u.list->keys[i],key)==0) return &map->u.list->values[i];
    return NULL;
}
static char *map_string(mpv_node *map, const char *key) {
    mpv_node *n=map_value(map,key); return n && n->format==MPV_FORMAT_STRING ? strndup(n->u.string,4096) : NULL;
}
static int64_t map_int(mpv_node *map, const char *key) {
    mpv_node *n=map_value(map,key); return n && n->format==MPV_FORMAT_INT64 ? n->u.int64 : 0;
}
static int map_flag(mpv_node *map, const char *key) {
    mpv_node *n=map_value(map,key); return n && n->format==MPV_FORMAT_FLAG ? n->u.flag : 0;
}

// Never call mpv_get_property synchronously from the render loop. Request only
// one batch at a time and consume the event-owned node before the next poll.
static const struct { const char *name; size_t offset; } statistic_fields[] = {
    {"file-size", offsetof(seat_mpv_statistics, file_bytes)},
    {"video-bitrate", offsetof(seat_mpv_statistics, video_bps)},
    {"audio-bitrate", offsetof(seat_mpv_statistics, audio_bps)},
    {"decoder-frame-drop-count", offsetof(seat_mpv_statistics, decoder_drops)},
    {"frame-drop-count", offsetof(seat_mpv_statistics, output_drops)},
    {"demuxer-max-bytes", offsetof(seat_mpv_statistics, max_bytes)},
    {"demuxer-max-back-bytes", offsetof(seat_mpv_statistics, max_back_bytes)},
    {"cache-secs", offsetof(seat_mpv_statistics, max_seconds)},
};
#define STATISTIC_COUNT (sizeof(statistic_fields) / sizeof(statistic_fields[0]))

int seat_mpv_request_statistics(seat_mpv *e) {
    if (e->statistics_pending) return 0;
    e->statistics = (seat_mpv_statistics){
        .file_bytes = -1, .video_bps = -1, .audio_bps = -1, .decoder_drops = -1,
        .output_drops = -1, .max_bytes = -1, .max_back_bytes = -1, .max_seconds = -1,
        .forward_bytes = -1, .buffered_seconds = -1, .input_bytes_per_second = -1,
        .seekable_start = -1, .seekable_end = -1, .cache_end = -1,
    };
    for (size_t i = 0; i < STATISTIC_COUNT; i++) {
        if (mpv_get_property_async(e->handle, STATISTICS_REPLY + i, statistic_fields[i].name,
                                   MPV_FORMAT_DOUBLE) >= 0)
            e->statistics_pending++;
    }
    if (mpv_get_property_async(e->handle, STATISTICS_REPLY + STATISTIC_COUNT,
                               "demuxer-cache-state", MPV_FORMAT_NODE) >= 0)
        e->statistics_pending++;
    return e->statistics_pending > 0;
}

static void read_statistic(seat_mpv *e, size_t index, mpv_event_property *property) {
    if (!property || !property->data) return;
    seat_mpv_statistics *s = &e->statistics;
    if (index < STATISTIC_COUNT && property->format == MPV_FORMAT_DOUBLE) {
        memcpy((char *)s + statistic_fields[index].offset, property->data, sizeof(double));
    } else if (index == STATISTIC_COUNT && property->format == MPV_FORMAT_NODE) {
        mpv_node *node = property->data;
        if (node->format != MPV_FORMAT_NODE_MAP) return;
        mpv_node *duration = map_value(node, "cache-duration");
        if (duration && duration->format == MPV_FORMAT_DOUBLE) s->buffered_seconds = duration->u.double_;
        mpv_node *forward = map_value(node, "fw-bytes");
        if (forward && forward->format == MPV_FORMAT_INT64) s->forward_bytes = forward->u.int64;
        // The newest packets can be playable before the seek index advances.
        // Never bridge a hole between separate cached ranges.
        mpv_node *ranges = map_value(node, "seekable-ranges");
        mpv_node *edge = map_value(node, "cache-end");
        if (ranges && ranges->format == MPV_FORMAT_NODE_ARRAY && ranges->u.list->num == 1 &&
            edge && edge->format == MPV_FORMAT_DOUBLE) {
            mpv_node *range = &ranges->u.list->values[0];
            mpv_node *start = map_value(range, "start"), *end = map_value(range, "end");
            if (start && start->format == MPV_FORMAT_DOUBLE && end && end->format == MPV_FORMAT_DOUBLE) {
                s->seekable_start = start->u.double_;
                s->seekable_end = end->u.double_;
                s->cache_end = edge->u.double_;
            }
        }
        // mpv omits raw-input-rate when the rate is zero.
        s->input_bytes_per_second = map_int(node, "raw-input-rate");
        s->idle = map_flag(node, "idle");
        s->eof = map_flag(node, "eof");
    }
}

seat_mpv_statistics seat_mpv_last_statistics(seat_mpv *e) { return e->statistics; }

void seat_mpv_set_cache_limits(seat_mpv *e, int64_t bytes, int64_t back_bytes, double seconds) {
    // Serialize batches. The next sample reads back the effective options,
    // including after rapid preference changes or a rejected optional write.
    if (e->cache_writes_pending) return;
    if (mpv_set_property_async(e->handle, CACHE_LIMIT_REPLY, "demuxer-max-bytes",
                               MPV_FORMAT_INT64, &bytes) >= 0)
        e->cache_writes_pending++;
    if (mpv_set_property_async(e->handle, CACHE_LIMIT_REPLY, "demuxer-max-back-bytes",
                               MPV_FORMAT_INT64, &back_bytes) >= 0)
        e->cache_writes_pending++;
    if (mpv_set_property_async(e->handle, CACHE_LIMIT_REPLY, "cache-secs",
                               MPV_FORMAT_DOUBLE, &seconds) >= 0)
        e->cache_writes_pending++;
}

static void clear_tracks(seat_mpv *e) {
    for(int i=0;i<e->track_count;i++) {
        free((void *)e->tracks[i].type); free((void *)e->tracks[i].title);
        free((void *)e->tracks[i].language); free((void *)e->tracks[i].codec);
    }
    free(e->tracks); e->tracks=NULL; e->track_count=0;
}
static void cache_tracks(seat_mpv *e, mpv_node *node) {
    clear_tracks(e);
    if(!node || node->format!=MPV_FORMAT_NODE_ARRAY) return;
    int count=node->u.list->num;
    if(count<1 || count>4096) return;
    e->tracks=calloc((size_t)count,sizeof(*e->tracks));
    if(!e->tracks) return;
    e->track_count=count;
    for(int i=0;i<count;i++) {
        mpv_node *n=&node->u.list->values[i]; seat_mpv_track *t=&e->tracks[i];
        t->id=map_int(n,"id"); t->type=map_string(n,"type"); t->title=map_string(n,"title");
        t->language=map_string(n,"lang"); t->codec=map_string(n,"codec");
        t->selected=map_flag(n,"selected"); t->is_default=map_flag(n,"default");
        t->forced=map_flag(n,"forced"); t->external=map_flag(n,"external");
        int64_t channels=map_int(n,"demux-channel-count"); t->channels=channels>0 && channels<=256 ? (int)channels : 0;
    }
}
static void clear_chapters(seat_mpv *e) {
    for (int i = 0; i < e->chapter_count; ++i) free((void *)e->chapters[i].title);
    free(e->chapters);
    e->chapters = NULL;
    e->chapter_count = 0;
}
static void cache_chapters(seat_mpv *e, mpv_node *node) {
    clear_chapters(e);
    if (!node || node->format != MPV_FORMAT_NODE_ARRAY) return;
    const int count = node->u.list->num;
    if (count <= 0 || count > 10000) return;
    e->chapters = calloc((size_t)count, sizeof(*e->chapters));
    if (!e->chapters) return;
    for (int i = 0; i < count; ++i) {
        mpv_node *item = &node->u.list->values[i];
        mpv_node *time = map_value(item, "time");
        if (!time || time->format != MPV_FORMAT_DOUBLE) continue;
        seat_mpv_chapter *chapter = &e->chapters[e->chapter_count++];
        chapter->start = time->u.double_;
        chapter->title = map_string(item, "title");
    }
}
int seat_mpv_chapter_count(seat_mpv *e) { return e->chapter_count; }
int seat_mpv_chapter_at(seat_mpv *e, int index, seat_mpv_chapter *chapter) {
    if (index < 0 || index >= e->chapter_count) return 0;
    *chapter = e->chapters[index];
    return 1;
}
int seat_mpv_track_count(seat_mpv *e) { return e->track_count; }
int seat_mpv_track_at(seat_mpv *e, int index, seat_mpv_track *track) {
    if(index<0 || index>=e->track_count) return 0;
    *track=e->tracks[index]; return 1;
}
uint64_t seat_mpv_track_command(seat_mpv *e, const char *a, const char *b, const char *c, const char *d) {
    uint64_t identifier=++e->command_sequence;
    track_command_result *slot=&e->track_commands[identifier%TRACK_COMMAND_SLOTS];
    *slot=(track_command_result){.id=identifier};
    const char *args[]={a,b,c,d,NULL};
    int result=mpv_command_async(e->handle,identifier,args);
    if(result<0) { slot->done=1; slot->error=result; }
    return identifier;
}
int seat_mpv_track_command_result(seat_mpv *e, uint64_t identifier, int *error) {
    track_command_result *slot=&e->track_commands[identifier%TRACK_COMMAND_SLOTS];
    if(slot->id!=identifier) { *error=MPV_ERROR_COMMAND; return 1; }
    *error=slot->error; return slot->done;
}
void seat_mpv_abort_track_command(seat_mpv *e, uint64_t identifier) {
    track_command_result *slot=&e->track_commands[identifier%TRACK_COMMAND_SLOTS];
    if(slot->id==identifier && !slot->done) mpv_abort_async_command(e->handle,identifier);
}
void seat_mpv_abort_track_commands(seat_mpv *e) {
    for(int i=0;i<TRACK_COMMAND_SLOTS;i++) {
        track_command_result *slot=&e->track_commands[i];
        if(slot->id && !slot->done) mpv_abort_async_command(e->handle,slot->id);
    }
}
int seat_mpv_pending_track_commands(seat_mpv *e) {
    int pending=0;
    for(int i=0;i<TRACK_COMMAND_SLOTS;i++) if(e->track_commands[i].id && !e->track_commands[i].done) pending++;
    return pending;
}
// sid and sub-text notifications can arrive in either order. Treat them as
// invalidations, then read both values in one command on mpv's playback core.
// Keep just one async read in flight and fold newer notifications into the next.
static void invalidate_subtitle(seat_mpv *e) {
    find_property(e, "sub-text")->valid = 0;
    e->subtitle_dirty = 1;
}

static void reset_subtitle_observer(seat_mpv *e) {
    invalidate_subtitle(e);
    // mpv coalesces identical values. Give a new track its own initial event
    // even if the first read precedes decoding and the cue matches the old one.
    cached_property *cue = find_property(e, "sub-text");
    uint64_t id = (uint64_t)(cue - e->properties) + 1;
    mpv_unobserve_property(e->handle, id);
    mpv_observe_property(e->handle, id, cue->name, cue->format);
}

static void refresh_subtitle(seat_mpv *e) {
    if (!e->subtitle_dirty || e->subtitle_pending) return;
    cached_property *sid = find_property(e, "sid");
    if (!sid->valid || !sid->string || !strcmp(sid->string, "no")) {
        e->subtitle_dirty = 0;
        return;
    }
    const char *args[] = {"expand-text", "${=sid:}\n${=sub-text:}", NULL};
    if (mpv_command_async(e->handle, SUBTITLE_REPLY, args) >= 0) {
        e->subtitle_pending = 1;
        e->subtitle_dirty = 0;
    }
}

static void accept_subtitle(seat_mpv *e, mpv_event *event) {
    e->subtitle_pending = 0;
    if (e->subtitle_dirty) return; // superseded, including A -> B -> A
    mpv_event_command *reply = event->data;
    if (event->error < 0 || !reply || reply->result.format != MPV_FORMAT_STRING) {
        invalidate_subtitle(e);
        return;
    }
    const char *pair = reply->result.u.string;
    const char *text = strchr(pair, '\n');
    cached_property *sid = find_property(e, "sid");
    if (!text || !sid->valid || !sid->string || strlen(sid->string) != (size_t)(text - pair)
        || strncmp(sid->string, pair, text - pair)) return;
    cached_property *cue = find_property(e, "sub-text");
    free(cue->string);
    cue->string = strdup(text + 1);
    cue->valid = cue->string != NULL;
}

seat_mpv_event seat_mpv_poll(seat_mpv *e) {
    mpv_event *v = mpv_wait_event(e->handle,0);
    seat_mpv_event r = {0,0};
    switch(v->event_id) {
        case MPV_EVENT_NONE:
            refresh_subtitle(e);
            return r;
        case MPV_EVENT_GET_PROPERTY_REPLY:
        case MPV_EVENT_PROPERTY_CHANGE: {
            if (v->event_id == MPV_EVENT_GET_PROPERTY_REPLY && v->reply_userdata >= STATISTICS_REPLY &&
                v->reply_userdata <= STATISTICS_REPLY + STATISTIC_COUNT) {
                if (v->error >= 0) read_statistic(e, v->reply_userdata - STATISTICS_REPLY, v->data);
                r.kind = --e->statistics_pending == 0 ? 10 : 7;
                break;
            }
            if(v->event_id==MPV_EVENT_GET_PROPERTY_REPLY && v->reply_userdata==14) e->audio_pts_pending=0;
            if(v->event_id==MPV_EVENT_GET_PROPERTY_REPLY && v->reply_userdata==RENDERER_MUTE_PROPERTY_ID) e->renderer_mute_read_pending=0;
            // A failed async read in libmpv 0.41 can still contain a typed,
            // zero-filled result. During an output restart this is missing
            // audio timing, not a valid jump to the beginning of the movie.
            if (v->event_id == MPV_EVENT_GET_PROPERTY_REPLY && v->error < 0) {
                if (v->reply_userdata > 0 && v->reply_userdata <= PROPERTY_COUNT)
                    e->properties[v->reply_userdata - 1].valid = 0;
                r.kind = 7;
                break;
            }
            mpv_event_property *property=v->data;
            if(!property) { r.kind=7; break; }
            if (v->reply_userdata == CHAPTER_PROPERTY_ID) {
                cache_chapters(e, property->format == MPV_FORMAT_NODE ? property->data : NULL);
                r.kind = 9; break;
            }
            if(v->reply_userdata==TRACK_PROPERTY_ID) {
                cache_tracks(e,property->format==MPV_FORMAT_NODE ? property->data : NULL);
                r.kind=7; break;
            }
            if(v->reply_userdata>0 && v->reply_userdata<=PROPERTY_COUNT) {
                cached_property *p=&e->properties[v->reply_userdata-1];
                if (!strcmp(p->name, "sub-text")) {
                    e->subtitle_dirty = 1;
                    r.kind = 7; break;
                }
                if (!strcmp(p->name, "sid")) reset_subtitle_observer(e);
                p->valid=property->data && property->format==p->format;
                if(p->valid) {
                    if(p->format==MPV_FORMAT_DOUBLE) p->number=*(double *)property->data;
                    if(p->format==MPV_FORMAT_FLAG) p->flag=*(int *)property->data;
                    if(p->format==MPV_FORMAT_STRING) { free(p->string); p->string=strdup(*(char **)property->data); }
                }
            }
            if (property->name && strcmp(property->name, "current-ao") == 0)
                audio_output_changed(e);
            r.kind=7; break;
        }
        case MPV_EVENT_AUDIO_RECONFIG: audio_output_changed(e); r.kind=7; break;
        case MPV_EVENT_COMMAND_REPLY:
        case MPV_EVENT_SET_PROPERTY_REPLY: {
            if (v->reply_userdata == CACHE_LIMIT_REPLY) {
                e->cache_writes_pending--;
                r.kind = 7; break;
            }
            if (v->reply_userdata == SUBTITLE_REPLY) {
                accept_subtitle(e, v);
                r.kind = 7; break;
            }
            if (v->reply_userdata == AUDIO_LEVEL_REPLY) {
                audio_level *l = &e->level;
                enum level_action sent = l->pending;
                l->pending = LEVEL_IDLE;
                if (sent == LEVEL_RENDERER_MUTE && l->sent_generation == l->output_generation) {
                    if (v->error >= 0) l->renderer_mute = (int)l->sent_value;
                    else l->renderer_unavailable = 1;
                } else if (sent == LEVEL_GAIN) {
                    if (v->error < 0) { r.kind = 3; r.error = v->error; break; }
                    l->applied_gain = l->sent_value;
                }
                reconcile_audio_level(e);
                r.kind = 7; break;
            }
            track_command_result *slot=&e->track_commands[v->reply_userdata%TRACK_COMMAND_SLOTS];
            if(v->reply_userdata && slot->id==v->reply_userdata) { slot->done=1; slot->error=v->error; r.kind=7; break; }
            if(v->error<0) { r.kind=3; r.error=v->error; }
            else if(v->event_id==MPV_EVENT_COMMAND_REPLY && v->reply_userdata==e->stop_command) { r.kind=8; }
            else { r.kind=7; }
            break;
        }
        case MPV_EVENT_FILE_LOADED:
            reset_subtitle_observer(e);
            r.kind=1; break;
        case MPV_EVENT_END_FILE: {
            invalidate_subtitle(e);
            mpv_event_end_file *end = v->data;
            r.kind = end->reason == MPV_END_FILE_REASON_EOF ? 2 : end->reason == MPV_END_FILE_REASON_ERROR ? 3 : 4;
            r.error = end->error; break;
        }
        case MPV_EVENT_PLAYBACK_RESTART: r.kind=5; break;
        case MPV_EVENT_SHUTDOWN: r.kind=6; break;
        default: r.kind=7; break;
    }
    return r;
}
static void *get_proc(void *unused, const char *name) { return dlsym(RTLD_DEFAULT,name); }
int seat_mpv_render_create(seat_mpv *e) {
    if(e->render) return 0;
    mpv_opengl_init_params gl={.get_proc_address=get_proc};
    mpv_render_param args[] = {{MPV_RENDER_PARAM_API_TYPE,MPV_RENDER_API_TYPE_OPENGL},{MPV_RENDER_PARAM_OPENGL_INIT_PARAMS,&gl},{MPV_RENDER_PARAM_INVALID,NULL}};
    return mpv_render_context_create(&e->render,e->handle,args);
}
void seat_mpv_render_set_callback(seat_mpv *e, seat_mpv_callback callback, void *context, seat_mpv_callback release_context) {
    e->render_callback_context=context;
    e->release_render_callback=release_context;
    mpv_render_context_set_update_callback(e->render,callback,context);
}
// Read from the UI without waiting for the render thread or a display swap.
uint64_t seat_mpv_rendered_frame_count(seat_mpv *e) {
    return atomic_load_explicit(&e->rendered_frames, memory_order_relaxed);
}
int seat_mpv_render_update(seat_mpv *e) {
    if(e->render && (mpv_render_context_update(e->render)&MPV_RENDER_UPDATE_FRAME)) e->frame_pending=1;
    return e->frame_pending;
}
int seat_mpv_render(seat_mpv *e, int fbo, int width, int height, int flip) {
    if(!e->render) return MPV_ERROR_UNINITIALIZED;
    mpv_opengl_fbo target={.fbo=fbo,.w=width,.h=height,.internal_format=0};
    int block=0;
    mpv_render_param args[]={{MPV_RENDER_PARAM_OPENGL_FBO,&target},{MPV_RENDER_PARAM_FLIP_Y,&flip},{MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&block},{MPV_RENDER_PARAM_INVALID,NULL}};
    int result=mpv_render_context_render(e->render,args);
    if(result>=0 && e->frame_pending) {
        atomic_fetch_add_explicit(&e->rendered_frames, 1, memory_order_relaxed);
        e->frame_pending=0;
    }
    return result;
}
void seat_mpv_render_destroy(seat_mpv *e) {
    if(e && e->render) {
        mpv_render_context_set_update_callback(e->render,NULL,NULL);
        mpv_render_context_free(e->render);
        e->render=NULL;
        // All renderer activity has ended before the retained Swift callback
        // context is released. Queued main-queue deliveries hold only weak refs.
        if(e->release_render_callback) e->release_render_callback(e->render_callback_context);
        e->release_render_callback=NULL; e->render_callback_context=NULL;
    }
}
void seat_mpv_destroy(seat_mpv *e) { if(e) { seat_mpv_render_destroy(e); mpv_terminate_destroy(e->handle); clear_tracks(e); clear_chapters(e); for(int i=0;i<PROPERTY_COUNT;i++) free(e->properties[i].string); free(e); } }

static void preview_close(void *context) { /* Owned by the preview session. */ }
static int preview_open(void *user, char *uri, mpv_stream_cb_info *info) {
    seat_mpv_preview_stream *s = user;
    if (strcmp(uri, "seatpreview://source") != 0) return MPV_ERROR_LOADING_FAILED;
    *info = (mpv_stream_cb_info){
        .cookie = s->context, .read_fn = s->read, .seek_fn = s->seek, .size_fn = s->size,
        .close_fn = preview_close, .cancel_fn = s->cancel
    };
    return 0;
}

int seat_mpv_preview_create(seat_mpv *e, seat_mpv_preview_stream stream) {
    if (!e || e->render || !stream.context || !stream.read || !stream.size ||
        !stream.seek || !stream.cancel) return MPV_ERROR_INVALID_PARAMETER;
    e->preview = stream;
    int result = mpv_stream_cb_add_ro(e->handle, "seatpreview", &e->preview, preview_open);
    if (result < 0) return result;
    mpv_render_param args[] = {
        {MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}, {MPV_RENDER_PARAM_INVALID, NULL}
    };
    return mpv_render_context_create(&e->render, e->handle, args);
}

int seat_mpv_preview_render(seat_mpv *e, void *pixels, size_t bytes) {
    int size[] = {SEAT_MPV_PREVIEW_WIDTH, SEAT_MPV_PREVIEW_HEIGHT}, block = 0;
    size_t stride = size[0] * 4;
    if (!e || !e->render || !e->preview.context || !pixels || (uintptr_t)pixels % 4 ||
        bytes < stride * size[1]) return MPV_ERROR_INVALID_PARAMETER;
    mpv_render_param args[] = {
        {MPV_RENDER_PARAM_SW_SIZE, size}, {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
        {MPV_RENDER_PARAM_SW_STRIDE, &stride}, {MPV_RENDER_PARAM_SW_POINTER, pixels},
        {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block}, {MPV_RENDER_PARAM_INVALID, NULL}
    };
    int result = mpv_render_context_render(e->render, args);
    if (result >= 0) e->frame_pending = 0;
    return result;
}
