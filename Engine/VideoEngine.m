#define GL_SILENCE_DEPRECATION
#import "VideoEngine.h"
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl3.h>
#import <OpenGL/CGLIOSurface.h>
#import <IOSurface/IOSurface.h>
#import <dlfcn.h>
#import <mpv/client.h>
#import <mpv/render_gl.h>

static void *resolveGL(void *context, const char *name) { return dlsym(RTLD_DEFAULT, name); }
static void frameAvailable(void *context) {
    dispatch_source_merge_data((__bridge dispatch_source_t)context, 1);
}
static id nodeValue(const mpv_node *n) {
    switch (n->format) {
        case MPV_FORMAT_STRING: return @(n->u.string ?: "");
        case MPV_FORMAT_INT64: return @(n->u.int64);
        case MPV_FORMAT_DOUBLE: return @(n->u.double_);
        case MPV_FORMAT_FLAG: return @(n->u.flag != 0);
        case MPV_FORMAT_NODE_ARRAY: {
            NSMutableArray *a = [NSMutableArray array];
            for (int i = 0; i < n->u.list->num; ++i) [a addObject:nodeValue(&n->u.list->values[i])];
            return a;
        }
        case MPV_FORMAT_NODE_MAP: {
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            for (int i = 0; i < n->u.list->num; ++i)
                d[@(n->u.list->keys[i])] = nodeValue(&n->u.list->values[i]);
            return d;
        }
        default: return NSNull.null;
    }
}

static NSData *contentLightLevels(NSDictionary *video, NSInteger multiplier) {
    double peak = [video[@"max-cll"] doubleValue], average = [video[@"max-fall"] doubleValue];
    if (!(peak > 0 && peak <= 10000 && average >= 0 && average <= peak)) return nil;
    uint16_t levels[] = {CFSwapInt16HostToBig((uint16_t)lround(fmin(10000, peak * multiplier))),
                         CFSwapInt16HostToBig((uint16_t)lround(fmin(10000, average * multiplier)))};
    return [NSData dataWithBytes:levels length:sizeof(levels)];
}

static void setLayerRange(AVSampleBufferDisplayLayer *layer, BOOL hdr) {
    if (!layer) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
    if (@available(macOS 26, *)) {
        layer.preferredDynamicRange = hdr ? CADynamicRangeHigh : CADynamicRangeStandard;
    } else
#endif
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 140000
    if (@available(macOS 14, *)) {
        layer.wantsExtendedDynamicRangeContent = hdr;
    }
#endif
    [CATransaction commit];
}

@implementation VideoEngine {
    mpv_handle *_mpv;
    mpv_render_context *_render;
    CGLContextObj _gl;
    GLuint _fbo, _texture;
    dispatch_queue_t _queue;
    dispatch_source_t _frames;
    AVSampleBufferDisplayLayer *_pictureInPictureLayer;
    CVPixelBufferPoolRef _pool;
    CMVideoFormatDescriptionRef _format;
    NSData *_lightLevels;
    CMTimebaseRef _clock;
    int _width, _height;
    BOOL _outputHDR, _canPresent; // Render queue.
    int _targetHDR; // mpv target on the player thread. -1 means a partial option change needs a retry.
    NSInteger _requestedBrightness, _appliedBrightness;
    BOOL _brightnessUsesPQ;
    BOOL _lastDisplayHDR, _needsOutput, _awaitingFirstFrame;
    int64_t _entry;
    uint64_t _seekSerial, _pendingSeekReply;
    BOOL _loaded;
    BOOL _buffering;
    int64_t _droppedFrames, _decoderDrops;
    NSString *_requestedPath;
}

+ (instancetype)makeWithError:(NSError **)error { return [[self alloc] initWithError:error]; }

- (instancetype)initWithError:(NSError **)error {
    if (!(self = [super init])) return nil;
    _targetHDR = -1;
    _requestedBrightness = _appliedBrightness = 1;
    _displayLayer = [AVSampleBufferDisplayLayer layer];
    _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    _displayLayer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    _displayLayer.opaque = YES;
    CMTimebaseCreateWithSourceClock(NULL, CMClockGetHostTimeClock(), &_clock);
    _displayLayer.controlTimebase = _clock;
    _queue = dispatch_queue_create("JulPlayer.video", DISPATCH_QUEUE_SERIAL);
    _mpv = mpv_create();
    int status = MPV_ERROR_NOMEM;
    if (_mpv) {
        NSDictionary *opts = @{@"vo":@"libmpv", @"hwdec":@"videotoolbox-copy", @"config":@"no",
            @"tone-mapping":@"bt.2390",
            @"idle":@"yes", @"keep-open":@"yes", @"pause":@"yes", @"osc":@"no",
            @"terminal":@"no", @"load-scripts":@"no", @"sub-auto":@"no", @"audio-file-auto":@"no",
            @"sub-font":@"Apple SD Gothic Neo", @"sub-font-size":@"36", @"sub-bold":@"yes",
            @"sub-ass-style-overrides":@"Bold=1", @"sub-margin-y":@"66",
            @"osd-level":@"0", @"input-default-bindings":@"no"};
        for (NSString *key in opts) mpv_set_option_string(_mpv,key.UTF8String,[opts[key] UTF8String]);
        status = mpv_initialize(_mpv);
        if (status >= 0) {
            __block int result;
            dispatch_sync(_queue, ^{ result = [self prepareRenderer]; });
            status = result;
        }
    }
    if (status < 0) {
        if (error) *error = [NSError errorWithDomain:@"JulPlayer" code:status userInfo:@{
            NSLocalizedDescriptionKey: [NSString stringWithFormat:@"영상 출력 초기화 실패 (%s)",mpv_error_string(status)]}];
        [self shutdown];
        return nil;
    }
    _frames = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, _queue);
    __weak VideoEngine *weakSelf = self;
    dispatch_source_set_event_handler(_frames, ^{ @autoreleasepool { [weakSelf renderFrame:NO]; } });
    dispatch_resume(_frames);
    mpv_render_context_set_update_callback(_render, frameAvailable, (__bridge void *)_frames);
    mpv_observe_property(_mpv, 1, "track-list", MPV_FORMAT_NONE);
    mpv_observe_property(_mpv, 2, "sid", MPV_FORMAT_NONE);
    mpv_observe_property(_mpv, 3, "aid", MPV_FORMAT_NONE);
    mpv_observe_property(_mpv, 4, "video-out-params/gamma", MPV_FORMAT_NONE);
    mpv_observe_property(_mpv, 5, "paused-for-cache", MPV_FORMAT_FLAG);
    mpv_observe_property(_mpv, 6, "frame-drop-count", MPV_FORMAT_INT64);
    mpv_observe_property(_mpv, 7, "decoder-frame-drop-count", MPV_FORMAT_INT64);
    return self;
}

- (int)prepareRenderer {
    CGLPixelFormatAttribute attrs[] = {kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, kCGLPFAOpenGLProfile,
        (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core, (CGLPixelFormatAttribute)0};
    CGLPixelFormatObj fmt = NULL;
    GLint count = 0;
    if (CGLChoosePixelFormat(attrs,&fmt,&count) != kCGLNoError || !fmt) return MPV_ERROR_UNSUPPORTED;
    CGLError result = CGLCreateContext(fmt, NULL, &_gl);
    CGLReleasePixelFormat(fmt);
    if (result != kCGLNoError) return MPV_ERROR_UNSUPPORTED;
    CGLSetCurrentContext(_gl);
    mpv_opengl_init_params glParams = {.get_proc_address = resolveGL};
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_API_TYPE, (void *)MPV_RENDER_API_TYPE_OPENGL},
        {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &glParams}, {0}
    };
    int rc = mpv_render_context_create(&_render, _mpv, params);
    if (rc >= 0) {
        glGenFramebuffers(1, &_fbo);
        glGenTextures(1, &_texture);
    }
    CGLSetCurrentContext(NULL);
    return rc;
}

- (BOOL)attachBuffer:(CVPixelBufferRef)buffer hdr:(BOOL)hdr {
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(buffer);
    if (!surface) return NO;
    glBindTexture(GL_TEXTURE_RECTANGLE, _texture);
    CGLError error = CGLTexImageIOSurface2D(_gl, GL_TEXTURE_RECTANGLE, hdr ? GL_RGB10_A2 : GL_RGBA8,
        (GLsizei)CVPixelBufferGetWidth(buffer), (GLsizei)CVPixelBufferGetHeight(buffer), GL_BGRA,
        hdr ? GL_UNSIGNED_INT_2_10_10_10_REV : GL_UNSIGNED_INT_8_8_8_8_REV, surface, 0);
    if (error != kCGLNoError) return NO;
    glBindFramebuffer(GL_FRAMEBUFFER, _fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, _texture, 0);
    return glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
}

- (BOOL)prepareOutputWidth:(int)w height:(int)h hdr:(BOOL)hdr lightLevels:(NSData *)levels {
    if (_pool && _width == w && _height == h && _outputHDR == hdr &&
        (_lightLevels == levels || [_lightLevels isEqual:levels])) return YES;
    NSMutableDictionary *tags = [@{
        (id)kCVImageBufferColorPrimariesKey: hdr ? (id)kCVImageBufferColorPrimaries_ITU_R_2020 : (id)kCVImageBufferColorPrimaries_ITU_R_709_2,
        (id)kCVImageBufferTransferFunctionKey: hdr ? (id)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : (id)kCVImageBufferTransferFunction_sRGB
    } mutableCopy];
    tags[(id)kCVImageBufferCGColorSpaceKey] = CFBridgingRelease(CGColorSpaceCreateWithName(hdr ? kCGColorSpaceITUR_2100_PQ : kCGColorSpaceSRGB));
    tags[(id)kCVImageBufferContentLightLevelInfoKey] = levels;
    NSDictionary *props = @{
        (id)kCVPixelBufferWidthKey:@(w), (id)kCVPixelBufferHeightKey:@(h),
        (id)kCVPixelBufferPixelFormatTypeKey:@(hdr ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA),
        (id)kCVBufferPropagatedAttachmentsKey:tags,
        (id)kCVPixelBufferIOSurfacePropertiesKey:@{}, (id)kCVPixelBufferOpenGLCompatibilityKey:@YES};
    CVPixelBufferPoolRef pool = NULL;
    if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)props, &pool) != kCVReturnSuccess) return NO;
    if (hdr) {
        // Check the driver's 10-bit framebuffer support before switching mpv to PQ.
        CVPixelBufferRef probe = NULL;
        CGLSetCurrentContext(_gl);
        BOOL usable = CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &probe) == kCVReturnSuccess &&
                      [self attachBuffer:probe hdr:YES];
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glBindTexture(GL_TEXTURE_RECTANGLE, 0);
        CGLSetCurrentContext(NULL);
        if (probe) CVPixelBufferRelease(probe);
        if (!usable) { CFRelease(pool); return NO; }
    }
    if (_pool) CFRelease(_pool);
    _pool = pool;
    _width = w; _height = h; _outputHDR = hdr; _lightLevels = levels;
    if (_format) { CFRelease(_format); _format = NULL; }
    return YES;
}

- (BOOL)applyBrightness:(NSInteger)multiplier hdr:(BOOL)hdr {
    if (_appliedBrightness == multiplier && (multiplier == 1 || _brightnessUsesPQ == hdr)) return YES;
    NSURL *shader = nil;
    if (multiplier != 1) {
        NSString *name = [NSString stringWithFormat:@"Brightness-%@-%ld", hdr ? @"pq" : @"srgb", (long)multiplier];
        shader = [NSBundle.mainBundle URLForResource:name withExtension:@"glsl"];
        if (!shader) return NO;
    }
    mpv_node path = {.format = MPV_FORMAT_STRING, .u.string = (char *)shader.fileSystemRepresentation};
    mpv_node_list files = {.num = shader ? 1 : 0, .values = &path};
    mpv_node shaders = {.format = MPV_FORMAT_NODE_ARRAY, .u.list = &files};
    if (mpv_set_property(_mpv, "glsl-shaders", MPV_FORMAT_NODE, &shaders) < 0) return NO;
    _appliedBrightness = multiplier;
    _brightnessUsesPQ = hdr;
    return YES;
}

- (BOOL)configureOutputWidth:(int)w height:(int)h hdr:(BOOL)hdr video:(NSDictionary *)video brightness:(NSInteger)multiplier {
    NSData *levels = hdr && [video[@"gamma"] isEqual:@"pq"] ? contentLightLevels(video, multiplier) : nil;
    __block BOOL prepared;
    dispatch_sync(_queue, ^{
        self->_canPresent = NO;
        prepared = [self prepareOutputWidth:w height:h hdr:hdr lightLevels:levels];
    });
    if (!prepared) return NO;
    if (_targetHDR != hdr) {
        // mpv client calls must run outside its render queue.
        int prim = mpv_set_property_string(_mpv, "target-prim", hdr ? "bt.2020" : "bt.709");
        int trc = mpv_set_property_string(_mpv, "target-trc", hdr ? "pq" : "srgb");
        // Preserve the full absolute PQ scale and let macOS fit it to the HDR display.
        int peak = mpv_set_property_string(_mpv, "target-peak", hdr ? "10000" : "auto");
        if (prim < 0 || trc < 0 || peak < 0) { _targetHDR = -1; return NO; }
        _targetHDR = hdr;
    }
    if (![self applyBrightness:multiplier hdr:hdr]) {
        // Recover the original image and its metadata if the selected shader is unavailable.
        return multiplier != 1 && [self configureOutputWidth:w height:h hdr:hdr video:video brightness:1];
    }
    dispatch_async(_queue, ^{
        setLayerRange(self->_displayLayer, hdr);
        setLayerRange(self->_pictureInPictureLayer, hdr);
        self->_canPresent = YES;
        [self renderFrame:YES];
    });
    return YES;
}

- (void)renderFrame:(BOOL)forced {
    if (!_render) return;
    CGLSetCurrentContext(_gl);
    uint64_t flags = mpv_render_context_update(_render);
    if (!_canPresent && (flags & MPV_RENDER_UPDATE_FRAME)) {
        // Let startup advance while the new file's color information is still pending.
        int skip = 1, block = 0;
        mpv_render_param params[] = {{MPV_RENDER_PARAM_SKIP_RENDERING,&skip},
            {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&block},{0}};
        mpv_render_context_render(_render,params);
    }
    if ((!forced && !(flags & MPV_RENDER_UPDATE_FRAME)) || !_canPresent) {
        CGLSetCurrentContext(NULL);
        return;
    }
    if (_displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) [_displayLayer flush];
    if (_pictureInPictureLayer.status == AVQueuedSampleBufferRenderingStatusFailed) [_pictureInPictureLayer flush];
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &buffer) != kCVReturnSuccess) {
        CGLSetCurrentContext(NULL);
        return;
    }
    if ([self attachBuffer:buffer hdr:_outputHDR]) {
        mpv_opengl_fbo target = {(int)_fbo,_width,_height,_outputHDR ? GL_RGB10_A2 : GL_RGBA8};
        int flip = 0, block = 0, depth = _outputHDR ? 10 : 8;
        mpv_render_param params[] = {{MPV_RENDER_PARAM_OPENGL_FBO,&target},{MPV_RENDER_PARAM_FLIP_Y,&flip},
            {MPV_RENDER_PARAM_DEPTH,&depth},{MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME,&block},{0}};
        if (mpv_render_context_render(_render,params) >= 0) {
            glFinish();
            if (!_format) CMVideoFormatDescriptionCreateForImageBuffer(NULL, buffer, &_format);
            CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimebaseGetTime(_clock), kCMTimeInvalid};
            CMSampleBufferRef sample = NULL;
            if (_format && CMSampleBufferCreateReadyWithImageBuffer(NULL,buffer,_format,&timing,&sample) == noErr) {
                CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample,true);
                CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments,0),
                                     kCMSampleAttachmentKey_DisplayImmediately,kCFBooleanTrue);
                [_displayLayer enqueueSampleBuffer:sample];
                [_pictureInPictureLayer enqueueSampleBuffer:sample];
                CFRelease(sample);
            }
        }
    }
    glBindFramebuffer(GL_FRAMEBUFFER,0);
    glBindTexture(GL_TEXTURE_RECTANGLE,0);
    CVPixelBufferRelease(buffer);
    CGLSetCurrentContext(NULL);
}

- (void)setPictureInPictureDisplayLayer:(AVSampleBufferDisplayLayer *)layer {
    dispatch_async(_queue, ^{
        if (self->_pictureInPictureLayer == layer) return;
        [self->_pictureInPictureLayer flushAndRemoveImage];
        self->_pictureInPictureLayer = layer;
        setLayerRange(layer, self->_canPresent && self->_outputHDR);
        if (layer) [self renderFrame:YES];
    });
}

- (void)clearDisplayedImages {
    _canPresent = NO;
    [_displayLayer flushAndRemoveImage];
    [_pictureInPictureLayer flushAndRemoveImage];
    setLayerRange(_displayLayer, NO);
    setLayerRange(_pictureInPictureLayer, NO);
}

- (BOOL)load:(NSString *)path paused:(BOOL)paused {
    if (!_mpv) return NO;
    _loaded = NO;
    _buffering = NO;
    _droppedFrames = _decoderDrops = 0;
    _pendingSeekReply = 0;
    CMTimebaseSetRate(_clock,0);
    CMTimebaseSetTime(_clock,kCMTimeZero);
    _needsOutput = YES; _awaitingFirstFrame = YES;
    _requestedPath = [path copy];
    dispatch_sync(_queue, ^{ [self clearDisplayedImages]; });
    while (mpv_wait_event(_mpv,0)->event_id != MPV_EVENT_NONE) {}
    [self setPaused:paused];
    [self setNumber:0 forOption:@"sub-delay"];
    [self setNumber:0 forOption:@"audio-delay"];
    const char *cmd[] = {"loadfile",path.fileSystemRepresentation,"replace",NULL};
    int rc = mpv_command(_mpv,cmd);
    _entry = -1;
    mpv_get_property(_mpv,"playlist/0/id",MPV_FORMAT_INT64,&_entry);
    return rc >= 0;
}

- (NSDictionary *)pollForHDRDisplay:(BOOL)supportsHDR brightness:(NSInteger)multiplier {
    if (!_mpv) return @{};
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    BOOL dirty = NO;
    if (_lastDisplayHDR != supportsHDR || _requestedBrightness != multiplier) _needsOutput = YES;
    _lastDisplayHDR = supportsHDR;
    _requestedBrightness = multiplier;
    mpv_event *event;
    while ((event = mpv_wait_event(_mpv,0))->event_id != MPV_EVENT_NONE) {
        switch (event->event_id) {
            case MPV_EVENT_FILE_LOADED: {
                char *path = mpv_get_property_string(_mpv,"path");
                NSString *actual = path ? [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)] : nil;
                BOOL matches = actual && [_requestedPath.precomposedStringWithCanonicalMapping isEqualToString:actual.precomposedStringWithCanonicalMapping];
                if (path) mpv_free(path);
                if (matches) {
                    _loaded = YES; out[@"loaded"] = @YES; dirty = YES; _needsOutput = YES;
                    int seekable = 0, partial = 0;
                    out[@"canPreview"] = @(mpv_get_property(_mpv, "seekable", MPV_FORMAT_FLAG, &seekable) >= 0 && seekable &&
                        mpv_get_property(_mpv, "partially-seekable", MPV_FORMAT_FLAG, &partial) >= 0 && !partial);
                }
                break;
            }
            case MPV_EVENT_END_FILE: {
                mpv_event_end_file *end = event->data;
                if (end->playlist_entry_id != _entry) break;
                if (end->reason == MPV_END_FILE_REASON_EOF) {
                    CMTimebaseSetRate(_clock,0);
                    _loaded = NO;
                    out[@"fileEnded"] = @YES;
                    out[@"playing"] = @NO;
                } else if (end->reason == MPV_END_FILE_REASON_ERROR) {
                    CMTimebaseSetRate(_clock,0);
                    _loaded = NO;
                    out[@"error"] = @(mpv_error_string(end->error));
                }
                break;
            }
            case MPV_EVENT_COMMAND_REPLY:
                if (event->reply_userdata == _pendingSeekReply) _pendingSeekReply = 0;
                break;
            case MPV_EVENT_VIDEO_RECONFIG: _needsOutput = YES; break;
            case MPV_EVENT_PLAYBACK_RESTART:
                // FILE_LOADED can still report the previous file's video-out-params.
                if (_loaded) _awaitingFirstFrame = NO;
                break;
            case MPV_EVENT_PROPERTY_CHANGE: {
                mpv_event_property *property = event->data;
                if (event->reply_userdata == 5) {
                    _buffering = property->format == MPV_FORMAT_FLAG && *(int *)property->data;
                } else if (event->reply_userdata == 6 || event->reply_userdata == 7) {
                    int64_t *previous = event->reply_userdata == 6 ? &_droppedFrames : &_decoderDrops;
                    int64_t count = property->format == MPV_FORMAT_INT64 ? *(int64_t *)property->data : 0;
                    if (count > *previous) out[@"frameDropped"] = @YES;
                    *previous = count;
                } else if (event->reply_userdata == 4) _needsOutput = YES;
                else dirty = YES;
                break;
            }
            default: break;
        }
    }
    if (!_loaded) return out;
    if (_needsOutput && !_awaitingFirstFrame) {
        int64_t w = 0, h = 0;
        mpv_get_property(_mpv,"dwidth",MPV_FORMAT_INT64,&w);
        mpv_get_property(_mpv,"dheight",MPV_FORMAT_INT64,&h);
        mpv_node params;
        if (w > 0 && h > 0 && mpv_get_property(_mpv,"video-out-params",MPV_FORMAT_NODE,&params) >= 0) {
            NSDictionary *video = nodeValue(&params);
            mpv_free_node_contents(&params);
            // mpv reports display dimensions before applying the output rotation.
            int64_t rotation = [video[@"rotate"] longLongValue];
            if (llabs(rotation % 180) == 90) {
                int64_t unrotatedWidth = w;
                w = h;
                h = unrotatedWidth;
            }
            out[@"displayWidth"] = @(w);
            out[@"displayHeight"] = @(h);
            double scale = fmin(1.0, 4096.0 / MAX(w,h));
            int width = MAX(2,(int)round(w*scale)), height = MAX(2,(int)round(h*scale));
            BOOL sourceHDR = [video[@"gamma"] isEqual:@"pq"] || [video[@"gamma"] isEqual:@"hlg"];
            out[@"sourceHDR"] = @(sourceHDR);
            // Tone-mapped HDR still uses the saved gain. SDR sources always clear it.
            NSInteger brightness = sourceHDR ? multiplier : 1;
            BOOL hdr = supportsHDR && sourceHDR;
            BOOL ready = [self configureOutputWidth:width height:height hdr:hdr video:video brightness:brightness];
            if (!ready && hdr) ready = [self configureOutputWidth:width height:height hdr:NO video:video brightness:brightness];
            if (ready && _appliedBrightness != brightness) out[@"brightnessUnavailable"] = @YES;
            _needsOutput = !ready;
        }
    }
    if (dirty) out[@"tracks"] = [self trackList];
    double time = 0, duration = 0;
    int paused = 1, eof = 0, seeking = 0;
    BOOL hasTime = mpv_get_property(_mpv,"time-pos",MPV_FORMAT_DOUBLE,&time) >= 0;
    mpv_get_property(_mpv,"seeking",MPV_FORMAT_FLAG,&seeking);
    BOOL timelineReady = hasTime && !_pendingSeekReply && !seeking && !_awaitingFirstFrame;
    if (_buffering) out[@"buffering"] = @YES;
    if (timelineReady) out[@"position"] = @(time);
    if (mpv_get_property(_mpv,"duration",MPV_FORMAT_DOUBLE,&duration) >= 0) out[@"duration"] = @(duration);
    mpv_get_property(_mpv,"pause",MPV_FORMAT_FLAG,&paused);
    if (mpv_get_property(_mpv,"eof-reached",MPV_FORMAT_FLAG,&eof) >= 0 && timelineReady) out[@"eof"] = @(eof != 0);
    out[@"playing"] = @(!paused && !eof);
    double rate = paused || eof ? 0 : 1;
    if (timelineReady) {
        if (fabs(CMTimeGetSeconds(CMTimebaseGetTime(_clock)) - time) > 0.20 || CMTimebaseGetRate(_clock) != rate) {
            CMTimebaseSetTime(_clock,CMTimeMakeWithSeconds(time,1000000));
            CMTimebaseSetRate(_clock,rate);
        }
        out[@"timelineReady"] = @YES;
    }
    return out;
}

- (NSArray<NSDictionary<NSString *, id> *> *)trackList {
    mpv_node tracks;
    if (!_mpv || !_loaded || mpv_get_property(_mpv,"track-list",MPV_FORMAT_NODE,&tracks) < 0) return nil;
    NSArray *rows = nodeValue(&tracks);
    mpv_free_node_contents(&tracks);
    return rows;
}

- (void)setPaused:(BOOL)paused {
    if (!_mpv) return;
    int flag = paused;
    mpv_set_property(_mpv,"pause",MPV_FORMAT_FLAG,&flag);
}
- (void)seek:(double)seconds {
    if (!_mpv) return;
    const char *args[] = {"seek",[@(seconds).stringValue UTF8String],"absolute+exact",NULL};
    uint64_t request = ++_seekSerial;
    if (mpv_command_async(_mpv,request,args) < 0) return;
    _pendingSeekReply = request;
    CMTimebaseSetRate(_clock,0);
    CMTimebaseSetTime(_clock,CMTimeMakeWithSeconds(seconds,1000000));
}
- (BOOL)setNumber:(double)value forOption:(NSString *)option {
    if (!_mpv) return NO;
    return mpv_set_property(_mpv,option.UTF8String,MPV_FORMAT_DOUBLE,&value) >= 0;
}
- (BOOL)selectTrack:(NSInteger)track property:(NSString *)property {
    if (!_mpv) return NO;
    NSString *value = track < 0 ? @"no" : @(track).stringValue;
    return mpv_set_property_string(_mpv,property.UTF8String,value.UTF8String) >= 0;
}
- (BOOL)addSubtitle:(NSString *)path {
    if (!_mpv) return NO;
    const char *args[] = {"sub-add",path.fileSystemRepresentation,"auto",NULL};
    return mpv_command(_mpv,args) >= 0;
}
- (void)stop {
    if (!_mpv) return;
    _loaded = NO; _requestedPath = nil;
    const char *cmd[] = {"stop",NULL}; mpv_command(_mpv,cmd);
    dispatch_async(_queue, ^{ [self clearDisplayedImages]; });
    CMTimebaseSetRate(_clock,0);
}
- (void)shutdown {
    if (_render) mpv_render_context_set_update_callback(_render,NULL,NULL);
    if (_frames) dispatch_source_cancel(_frames);
    if (_queue) dispatch_sync(_queue, ^{
        if (self->_gl) CGLSetCurrentContext(self->_gl);
        if (self->_render) { mpv_render_context_free(self->_render); self->_render = NULL; }
        if (self->_gl) {
            glDeleteFramebuffers(1,&self->_fbo); glDeleteTextures(1,&self->_texture);
            CGLSetCurrentContext(NULL); CGLReleaseContext(self->_gl); self->_gl = NULL;
        }
        if (self->_pool) { CFRelease(self->_pool); self->_pool = NULL; }
        if (self->_format) { CFRelease(self->_format); self->_format = NULL; }
    });
    if (_mpv) { mpv_terminate_destroy(_mpv); _mpv = NULL; }
    if (_clock) { CFRelease(_clock); _clock = NULL; }
}
@end
