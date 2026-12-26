// Remux live packets on the recorder worker. No decoder, display or audio
// session is opened. Keep FFmpeg's interrupt hook active during network I/O.
#include <libavformat/avformat.h>
#include <libavutil/time.h>
#include <fcntl.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>

extern bool opal_ios_record_cancelled(size_t slot);
typedef struct { size_t slot; int64_t deadline; } Window;

static int interrupted(void *opaque) {
    Window *w = opaque;
    return opal_ios_record_cancelled(w->slot) || av_gettime_relative() >= w->deadline;
}

// 0 = error, 1 = clean end, 2 = window ended, -1 = no output created.
int opal_ios_record(size_t slot, const char *url, const char *agent,
                    const char *referrer, const char *path, unsigned seconds) {
    Window window = {slot, av_gettime_relative() + (int64_t)seconds * AV_TIME_BASE};
    AVFormatContext *in = avformat_alloc_context(), *out = NULL;
    AVPacket *pkt = av_packet_alloc();
    AVDictionary *options = NULL;
    int result = -1, map[256]; bool wrote = false;
    if (!in || !pkt || !seconds) goto cleanup;
    in->interrupt_callback = (AVIOInterruptCB){interrupted, &window};
    av_dict_set(&options, "protocol_whitelist", "http,https,tcp,tls,udp,rtp,rtmp,crypto", 0);
    av_dict_set(&options, "rw_timeout", "15000000", 0);
    av_dict_set(&options, "reconnect", "1", 0);
    av_dict_set(&options, "reconnect_streamed", "1", 0);
    av_dict_set(&options, "reconnect_delay_max", "10", 0);
    if (*agent && !strpbrk(agent, "\r\n")) av_dict_set(&options, "user_agent", agent, 0);
    if (*referrer && !strpbrk(referrer, "\r\n")) av_dict_set(&options, "referer", referrer, 0);
    if (avformat_open_input(&in, url, NULL, &options) < 0 ||
        avformat_find_stream_info(in, NULL) < 0 ||
        avformat_alloc_output_context2(&out, NULL, "mpegts", path) < 0) goto cleanup;

    const unsigned count = in->nb_streams;
    if (count > 256) goto cleanup;
    for (unsigned i = 0; i < count; ++i) {
        map[i] = -1;
        const AVCodecParameters *params = in->streams[i]->codecpar;
        if (params->codec_type != AVMEDIA_TYPE_AUDIO && params->codec_type != AVMEDIA_TYPE_VIDEO) continue;
        AVStream *stream = avformat_new_stream(out, NULL);
        if (!stream || avcodec_parameters_copy(stream->codecpar, params) < 0) goto cleanup;
        stream->codecpar->codec_tag = 0;
        stream->time_base = in->streams[i]->time_base;
        map[i] = stream->index;
    }
    if (!out->nb_streams || interrupted(&window)) goto cleanup;
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    if (fd < 0) goto cleanup;
    close(fd);
    result = 0;
    if (avio_open(&out->pb, path, AVIO_FLAG_WRITE) < 0 || avformat_write_header(out, NULL) < 0) goto cleanup;
    int64_t first = AV_NOPTS_VALUE;
    while (true) {
        if (interrupted(&window)) { result = 2; break; }
        int rc = av_read_frame(in, pkt);
        if (rc < 0) {
            result = interrupted(&window) ? 2 : rc == AVERROR_EOF;
            break;
        }
        unsigned i = pkt->stream_index;
        if (i >= count || map[i] < 0) { av_packet_unref(pkt); continue; }
        AVRational tb = in->streams[i]->time_base;
        if (pkt->dts != AV_NOPTS_VALUE) {
            int64_t t = av_rescale_q(pkt->dts, tb, AV_TIME_BASE_Q);
            if (first == AV_NOPTS_VALUE) first = t;
            if (t >= first && (uint64_t)t - (uint64_t)first >= (uint64_t)seconds * AV_TIME_BASE) {
                result = 1;
                break;
            }
        }
        pkt->stream_index = map[i];
        av_packet_rescale_ts(pkt, tb, out->streams[map[i]]->time_base);
        pkt->pos = -1;
        if (av_interleaved_write_frame(out, pkt) < 0) break;
        wrote = true;
    }
    if (av_write_trailer(out) < 0 || !wrote) result = 0;
cleanup:
    av_dict_free(&options);
    av_packet_free(&pkt);
    avformat_close_input(&in);
    if (out) {
        if (out->pb && avio_closep(&out->pb) < 0) result = 0;
        avformat_free_context(out);
    }
    if (result == 0 && !wrote) { unlink(path); result = -1; }
    return result;
}
