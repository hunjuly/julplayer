#include <mpv/client.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/resource.h>

// A private, read-only decoder. The app can terminate it even if a mounted file stops responding.
static bool wait_for_frame(mpv_handle *player) {
    int64_t deadline = mpv_get_time_us(player) + 4000000;
    while (mpv_get_time_us(player) < deadline) {
        mpv_event *event = mpv_wait_event(player, 0.10);
        if (event->event_id == MPV_EVENT_PLAYBACK_RESTART) return true;
        if (event->event_id == MPV_EVENT_END_FILE || event->event_id == MPV_EVENT_SHUTDOWN) return false;
    }
    return false;
}

static bool open_video(mpv_handle *player, const char *path) {
    const char *options[][2] = {
        {"config", "no"}, {"load-scripts", "no"}, {"terminal", "no"}, {"input-terminal", "no"},
        {"vo", "null"}, {"audio", "no"}, {"sub", "no"}, {"sub-auto", "no"}, {"audio-file-auto", "no"},
        {"pause", "yes"}, {"keep-open", "yes"}, {"idle", "yes"}, {"hwdec", "no"},
        {"vd-lavc-threads", "1"}, {"cache", "no"}, {"demuxer-readahead-secs", "0"},
        {"demuxer-max-bytes", "2MiB"}, {"demuxer-max-back-bytes", "0"},
        {"vf", "scale=w=320:h=180:force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1"}
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(options[0]); i++) {
        if (mpv_set_option_string(player, options[i][0], options[i][1]) < 0) return false;
    }
    if (mpv_initialize(player) < 0) return false;
    const char *load[] = {"loadfile", path, "replace", NULL};
    if (mpv_command(player, load) < 0 || !wait_for_frame(player)) return false;
    int seekable = 0, partial = 0;
    return mpv_get_property(player, "seekable", MPV_FORMAT_FLAG, &seekable) >= 0 && seekable &&
           mpv_get_property(player, "partially-seekable", MPV_FORMAT_FLAG, &partial) >= 0 && !partial;
}

static const mpv_node *field(const mpv_node *map, const char *key, mpv_format format) {
    if (map->format != MPV_FORMAT_NODE_MAP) return NULL;
    for (int i = 0; i < map->u.list->num; i++) {
        const mpv_node *value = &map->u.list->values[i];
        if (strcmp(map->u.list->keys[i], key) == 0 && value->format == format) return value;
    }
    return NULL;
}

static bool send_pixels(const mpv_node *image, double seconds, bool remote) {
    const mpv_node *w = field(image, "w", MPV_FORMAT_INT64);
    const mpv_node *h = field(image, "h", MPV_FORMAT_INT64);
    const mpv_node *stride = field(image, "stride", MPV_FORMAT_INT64);
    const mpv_node *data = field(image, "data", MPV_FORMAT_BYTE_ARRAY);
    if (!w || !h || !stride || !data || !data->u.ba) return false;
    int64_t width = w->u.int64, height = h->u.int64, pitch = stride->u.int64;
    if (width <= 0 || width > 512 || height <= 0 || height > 512 || pitch == INT64_MIN) return false;
    size_t row = (size_t)width * 4, step = (size_t)(pitch < 0 ? -pitch : pitch);
    if (row > step || step > data->u.ba->size / (size_t)height) return false;

    // Both ends run on this Mac. Each reply is a Double, three UInt32s, then tightly packed BGRX.
    uint32_t dimensions[] = {(uint32_t)width, (uint32_t)height, remote};
    if (fwrite(&seconds, sizeof(seconds), 1, stdout) != 1 ||
        fwrite(dimensions, sizeof(dimensions), 1, stdout) != 1) return false;
    const uint8_t *bytes = data->u.ba->data;
    for (int64_t y = 0; y < height; y++) {
        size_t offset = (size_t)(pitch < 0 ? height - 1 - y : y) * step;
        if (fwrite(bytes + offset, 1, row, stdout) != row) return false;
    }
    return fflush(stdout) == 0;
}

static bool frame_time(mpv_handle *player, double *seconds) {
    return (mpv_get_property(player, "video-pts", MPV_FORMAT_DOUBLE, seconds) >= 0 ||
            mpv_get_property(player, "time-pos", MPV_FORMAT_DOUBLE, seconds) >= 0) && isfinite(*seconds);
}

static bool seek_to(mpv_handle *player, double seconds, bool exact) {
    char target[48];
    snprintf(target, sizeof(target), "%.6f", seconds);
    const char *seek[] = {"seek", target, exact ? "absolute+exact" : "absolute+keyframes", NULL};
    return mpv_command(player, seek) >= 0 && wait_for_frame(player);
}

static bool send_frame(mpv_handle *player, double seconds, bool remote) {
    const char *capture[] = {"screenshot-raw", "video", "bgr0", NULL};
    mpv_node result;
    if (mpv_command_ret(player, capture, &result) < 0) return false;
    bool sent = send_pixels(&result, seconds, remote);
    mpv_free_node_contents(&result);
    return sent;
}

int main(int argc, char **argv) {
    if (argc != 2) return 1;
    setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG);
    mpv_handle *player = mpv_create();
    if (!player) return 1;
    bool ready = open_video(player, argv[1]);
    struct statfs volume;
    bool remote = ready && (statfs(argv[1], &volume) != 0 || !(volume.f_flags & MNT_LOCAL));
    bool first = true;
    char line[96];
    while (ready && fgets(line, sizeof(line), stdin)) {
        double seconds;
        int exact;
        if (sscanf(line, "%lf %d", &seconds, &exact) != 2 || !isfinite(seconds) || seconds < 0) break;
        // Opening the paused decoder already produced the 0% frame.
        if ((!first || seconds > 0) && !seek_to(player, seconds, exact)) break;
        first = false;
        double actual;
        if (!frame_time(player, &actual)) break;
        // An old file can have a single keyframe for an entire scene or even the entire movie.
        if (!exact && fabs(actual - seconds) > 2) {
            if (!seek_to(player, seconds, true) || !frame_time(player, &actual)) break;
        }
        if (fabs(actual - seconds) > 3 || !send_frame(player, actual, remote)) break;
    }
    mpv_terminate_destroy(player);
    return ready ? 0 : 1;
}
