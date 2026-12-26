#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVKit/AVKit.h>

static uint64_t artworkSerial;
static UIImage *coverImage;
static MPMediaItemArtwork *lockArtwork;
static NSURLSessionDataTask *artworkTask;

extern UIWindow *opal_audio_window(void);
extern void opal_audio_wake(void);

static NSString *string(const char *bytes, size_t n) {
    return [[NSString alloc] initWithBytes:bytes length:n encoding:NSUTF8StringEncoding] ?: @"";
}

static NSString *clockText(double t) {
    NSInteger s = MAX(0, (NSInteger)t);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)s/60, (long)s%60];
}

@interface OpalAudioView : UIView <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic) uint64_t serial;
@property(nonatomic) double duration, seek;
@property(nonatomic) int action;
@property(nonatomic) NSInteger current, lastElapsed, lastRemaining;
@property(nonatomic,strong) UIView *lyricWindow;
@property(nonatomic) BOOL showingLyrics, paused, failed;
@property(nonatomic,strong) UIButton *shuffle, *repeat, *list;
@property(nonatomic,strong) AVRoutePickerView *route;
@property(nonatomic,strong) NSMutableArray<UIAction *> *items;
@property(nonatomic,strong) UIImageView *art, *backdrop;
@property(nonatomic,strong) CAGradientLayer *shade;
@property(nonatomic,strong) UILabel *title, *artist, *elapsed, *remaining, *status;
@property(nonatomic,strong) UIButton *back, *lyrics, *play, *previous, *next;
@property(nonatomic,strong) UISlider *slider;
@property(nonatomic,strong) UITableView *table;
@property(nonatomic,strong) NSMutableArray<NSString *> *lines;
@property(nonatomic,strong) NSMutableArray<NSNumber *> *times;
@end

@implementation OpalAudioView
- (UILabel *)label:(CGFloat)size weight:(UIFontWeight)weight alpha:(CGFloat)alpha {
    UILabel *v = [UILabel new];
    v.font = [UIFont systemFontOfSize:size weight:weight];
    v.textColor = [UIColor.whiteColor colorWithAlphaComponent:alpha];
    [self addSubview:v];
    return v;
}
- (UIButton *)button:(NSString *)icon name:(NSString *)name size:(CGFloat)size tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.tag = tag;
    b.accessibilityLabel = name;
    b.tintColor = UIColor.whiteColor;
    [b setPreferredSymbolConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightSemibold] forImageInState:UIControlStateNormal];
    [b setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    [b addTarget:self action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:b];
    return b;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = [UIColor colorWithRed:0.14 green:0.13 blue:0.27 alpha:1];
    self.clipsToBounds = YES;
    self.accessibilityViewIsModal = YES;
    _backdrop = [UIImageView new];
    _backdrop.contentMode = UIViewContentModeScaleAspectFill;
    [self addSubview:_backdrop];
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    blur.frame = self.bounds;
    blur.autoresizingMask = self.autoresizingMask;
    [self addSubview:blur];
    _shade = [CAGradientLayer layer];
    _shade.colors = @[(id)[UIColor.blackColor colorWithAlphaComponent:.12].CGColor, (id)[UIColor.blackColor colorWithAlphaComponent:.64].CGColor];
    [self.layer addSublayer:_shade];
    _art = [UIImageView new];
    _art.layer.cornerRadius = 18;
    _art.layer.cornerCurve = kCACornerCurveContinuous;
    _art.clipsToBounds = YES;
    _art.backgroundColor = [UIColor.whiteColor colorWithAlphaComponent:.09];
    _art.tintColor = [UIColor.whiteColor colorWithAlphaComponent:.6];
    [self addSubview:_art];
    _lines = [NSMutableArray array];
    _times = [NSMutableArray array];
    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.backgroundColor = UIColor.clearColor;
    _table.separatorStyle = UITableViewCellSeparatorStyleNone;
    _table.showsVerticalScrollIndicator = NO;
    _table.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _table.estimatedRowHeight = 70;
    _table.dataSource = self;
    _table.delegate = self;
    _table.hidden = YES;
    _lyricWindow = [UIView new];
    CAGradientLayer *fade = [CAGradientLayer layer];
    fade.colors = @[(id)UIColor.clearColor.CGColor,(id)UIColor.blackColor.CGColor,(id)UIColor.blackColor.CGColor,(id)UIColor.clearColor.CGColor];
    fade.locations = @[@0,@.09,@.91,@1];
    _lyricWindow.layer.mask = fade;
    [_lyricWindow addSubview:_table];
    _lyricWindow.hidden = YES;
    [self addSubview:_lyricWindow];
    _back = [self button:@"chevron.down" name:@"Minimize" size:21 tag:1];
    _lyrics = [self button:@"quote.bubble" name:@"Lyrics" size:22 tag:6];
    _title = [self label:24 weight:UIFontWeightBold alpha:1];
    _title.adjustsFontSizeToFitWidth = YES;
    _title.minimumScaleFactor = .77;
    _artist = [self label:17 weight:UIFontWeightMedium alpha:.74];
    _artist.adjustsFontSizeToFitWidth = YES;
    _artist.minimumScaleFactor = .84;
    _status = [self label:14 weight:UIFontWeightMedium alpha:.88];
    _status.textAlignment = NSTextAlignmentCenter;
    _status.numberOfLines = 2;
    _slider = [UISlider new];
    _slider.minimumTrackTintColor = UIColor.whiteColor;
    _slider.maximumTrackTintColor = [UIColor.whiteColor colorWithAlphaComponent:.24];
    _slider.accessibilityLabel = @"Playback position";
    [_slider setThumbImage:[UIImage systemImageNamed:@"circle.fill" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12]] forState:UIControlStateNormal];
    _slider.tintColor = UIColor.whiteColor;
    _slider.continuous = NO;
    [_slider addTarget:self action:@selector(scrub:) forControlEvents:UIControlEventValueChanged];
    [self addSubview:_slider];
    _elapsed = [self label:13 weight:UIFontWeightMedium alpha:.74];
    _remaining = [self label:13 weight:UIFontWeightMedium alpha:.74];
    _elapsed.font = _remaining.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    _remaining.textAlignment = NSTextAlignmentRight;
    _previous = [self button:@"backward.fill" name:@"Previous" size:27 tag:3];
    _next = [self button:@"forward.fill" name:@"Next" size:27 tag:4];
    _play = [self button:@"pause.fill" name:@"Pause" size:31 tag:2];
    _shuffle = [self button:@"shuffle" name:@"Shuffle" size:18 tag:8];
    _repeat = [self button:@"repeat" name:@"Repeat" size:18 tag:9];
    _list = [self button:@"list.bullet" name:@"Up Next" size:19 tag:12];
    _items = [NSMutableArray array];
    _list.showsMenuAsPrimaryAction = YES;
    __weak OpalAudioView *weak = self;
    _list.menu = [UIMenu menuWithTitle:@"Up Next" children:@[[UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion([weak.items copy] ?: @[]);
    }]]];
    _route = [AVRoutePickerView new];
    _route.tintColor = UIColor.whiteColor;
    _route.activeTintColor = UIColor.systemCyanColor;
    [self addSubview:_route];
    _play.backgroundColor = UIColor.whiteColor;
    _play.tintColor = [UIColor colorWithWhite:.09 alpha:1];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _backdrop.frame = _shade.frame = self.bounds;
    CGRect r = UIEdgeInsetsInsetRect(self.bounds, self.safeAreaInsets);
    BOOL wide = r.size.width > r.size.height;
    CGFloat pad = MIN(38, r.size.width * .075);
    CGFloat w = MIN(r.size.width - 2*pad, wide ? 850 : 470);
    CGFloat x = CGRectGetMidX(r)-w/2, y = r.origin.y;
    CGFloat h = r.size.height;
    CGFloat col = wide ? (w-32)/2 : w;
    CGFloat right = x+w-col;
    CGFloat top = wide ? y+MAX(0,(h-310)/2) : y+6;
    _back.frame = CGRectMake(right-10,top,44,44);
    _lyrics.frame = CGRectMake(x+w-34,top,44,44);
    _status.frame = CGRectMake(right+38,top,col-76,44);
    CGFloat tools = wide ? MIN(CGRectGetMaxY(r)-44,top+281) : CGRectGetMaxY(r)-50;
    CGFloat bottom = tools - (wide ? 5 : MIN(25,h*.032));
    NSArray<UIView *> *buttons = @[_shuffle,_route,_repeat,_list];
    for (NSUInteger i = 0; i < buttons.count; i++) buttons[i].frame = CGRectMake(right+col*(i+.5)/4-22,tools,44,44);
    if (_list.hidden) _route.center = CGPointMake(right+col/2,tools+22);
    CGFloat d = h < 330 ? 52 : 68;
    CGFloat mid = right+col/2;
    _play.frame = CGRectMake(mid-d/2,bottom-d,d,d);
    _play.layer.cornerRadius = d/2;
    CGFloat offset = MIN(105,col*.32);
    _previous.frame = CGRectMake(mid-offset-28,bottom-d/2-28,56,56);
    _next.frame = CGRectMake(mid+offset-28,bottom-d/2-28,56,56);
    CGFloat bar = bottom-d-(wide ? 49 : MIN(70,h*.09));
    _slider.frame = CGRectMake(right,bar-22,col,44);
    _elapsed.frame = CGRectMake(right,bar+9,col/2,19);
    _remaining.frame = CGRectMake(mid,bar+9,col/2,19);
    CGFloat label = bar-(wide ? 76 : MIN(92,h*.119));
    _title.frame = CGRectMake(right,label,col,34);
    _artist.frame = CGRectMake(right,label+34,col,25);
    CGFloat start = wide ? y+10 : top+52;
    CGFloat room = wide ? h-20 : label-start-12;
    CGFloat side = MAX(1,MIN(col,room));
    _art.frame = CGRectMake(x+(col-side)/2,start+(room-side)/2,side,side);
    CGRect bounds = CGRectMake(x,start,col,MAX(1,room));
    if (!CGRectEqualToRect(_lyricWindow.frame,bounds)) {
        _lyricWindow.frame = bounds;
        _lyricWindow.layer.mask.frame = _lyricWindow.bounds;
        _table.frame = _lyricWindow.bounds;
        _table.contentInset = UIEdgeInsetsMake(room*.10,0,room*.10,0);
        [_table layoutIfNeeded];
        [self follow:NO];
    }
}
- (void)tapped:(UIButton *)button {
    if (button == _lyrics) {
        _showingLyrics = !_showingLyrics;
        _art.hidden = _showingLyrics;
        _lyricWindow.hidden = _table.hidden = !_showingLyrics;
        [_lyrics setImage:[UIImage systemImageNamed:_showingLyrics ? @"quote.bubble.fill" : @"quote.bubble"] forState:UIControlStateNormal];
        [self follow:NO];
        return;
    }
    _action = (int)button.tag;
    opal_audio_wake();
}
- (void)scrub:(UISlider *)slider {
    _seek = slider.value * _duration;
    _action = 5;
    opal_audio_wake();
}
- (void)setCover:(UIImage *)image {
    _art.contentMode = image ? UIViewContentModeScaleAspectFill : UIViewContentModeCenter;
    _art.image = image ?: [UIImage systemImageNamed:@"music.note" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:64]];
    _backdrop.image = image;
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section { return _lines.count; }
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)index {
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"line"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"line"];
    cell.backgroundColor = UIColor.clearColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UIListContentConfiguration *c = UIListContentConfiguration.cellConfiguration;
    c.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(10,0,10,0);
    c.text = _lines[index.row];
    c.textProperties.numberOfLines = 0;
    c.textProperties.lineBreakMode = NSLineBreakByWordWrapping;
    c.textProperties.font = [UIFontMetrics.defaultMetrics scaledFontForFont:[UIFont systemFontOfSize:24 weight:UIFontWeightBold] maximumPointSize:34];
    c.textProperties.color = [UIColor.whiteColor colorWithAlphaComponent:index.row == _current ? 1 : .54];
    cell.contentConfiguration = c;
    return cell;
}
- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)index {
    _seek = _times[index.row].doubleValue;
    _action = 5;
    opal_audio_wake();
}
- (void)follow:(BOOL)animated {
    if (!_showingLyrics || !_lines.count || _table.tracking || _table.decelerating) return;
    [_table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:MAX(_current,0) inSection:0] atScrollPosition:UITableViewScrollPositionMiddle animated:animated && !UIAccessibilityIsReduceMotionEnabled()];
}
@end

static OpalAudioView *audio;
void opal_audio_hide(void) {

    [audio removeFromSuperview];
    audio = nil;
}
void opal_audio_open(uint64_t serial, const char *title, size_t tn, const char *artist, size_t an, const char *art, size_t cn, bool tracks, bool live) {
    UIView *root = opal_audio_window().rootViewController.view;
    if (!root) return;
    if (!audio) {
        audio = [[OpalAudioView alloc] initWithFrame:root.bounds];
        [root addSubview:audio];
    }
    audio.previous.hidden = audio.next.hidden = audio.slider.hidden = live;
    audio.serial = serial;
    audio.action = 0;
    audio.title.text = string(title,tn);
    audio.artist.text = string(artist,an);
    audio.current = -1;
    audio.lastElapsed = audio.lastRemaining = -1;
    [audio.lines removeAllObjects];
    [audio.times removeAllObjects];
    [audio.table reloadData];
    if (audio.showingLyrics) [audio tapped:audio.lyrics];
    audio.lyrics.hidden = YES;
    [audio setCover:artworkSerial == serial ? coverImage : nil];
    [audio.previous setImage:[UIImage systemImageNamed:tracks ? @"backward.fill" : @"gobackward.15"] forState:UIControlStateNormal];
    [audio.next setImage:[UIImage systemImageNamed:tracks ? @"forward.fill" : @"goforward.15"] forState:UIControlStateNormal];
    audio.previous.accessibilityLabel = tracks ? @"Previous track" : @"Back 15 seconds";
    audio.next.accessibilityLabel = tracks ? @"Next track" : @"Forward 15 seconds";
}
void opal_audio_line(const char *text, size_t n, uint32_t ms) {
    [audio.lines addObject:string(text,n)];
    [audio.times addObject:@(ms/1000.0)];
}
void opal_audio_loaded(void) {
    [audio.table reloadData];
    audio.lyrics.hidden = !audio.lines.count;
}
int opal_audio_tick(double pos, double duration, bool paused, bool loading, bool failed, int index, double *seek) {
    if (!audio) return 0;
    audio.duration = duration;
    if (!audio.slider.tracking) {
        audio.slider.value = duration > 0 ? pos/duration : 0;
        if (audio.lastElapsed != (NSInteger)pos) {
            audio.lastElapsed = (NSInteger)pos;
            audio.elapsed.text = clockText(pos);
        }
        NSInteger remaining = duration > 0 ? MAX(0,(NSInteger)(duration-pos)) : -2;
        if (audio.lastRemaining != remaining) {
            audio.lastRemaining = remaining;
            audio.remaining.text = duration > 0 ? [@"−" stringByAppendingString:clockText(remaining)] : @"LIVE";
        }
    }
    audio.slider.enabled = duration > 0 && !loading;
    audio.play.enabled = !loading || failed;
    if (audio.paused != paused || audio.failed != failed) {
        audio.paused = paused;
        audio.failed = failed;
        [audio.play setImage:[UIImage systemImageNamed:failed ? @"arrow.clockwise" : paused ? @"play.fill" : @"pause.fill"] forState:UIControlStateNormal];
        audio.play.accessibilityLabel = failed ? @"Retry" : paused ? @"Play" : @"Pause";
    }
    audio.status.text = failed ? @"Couldn’t play this track" : loading ? @"Loading…" : @"";
    if (audio.current != index && index < (int)audio.lines.count) {
        audio.current = index;
        // Recolor in place. Replacing rows while scrolling produced a second
        // overlapping set of lines during landscape rotation.
        for (UITableViewCell *cell in audio.table.visibleCells) {
            NSIndexPath *path = [audio.table indexPathForCell:cell];
            UIListContentConfiguration *config = (UIListContentConfiguration *)cell.contentConfiguration;
            config.textProperties.color = [UIColor.whiteColor colorWithAlphaComponent:path.row == index ? 1 : .54];
            cell.contentConfiguration = config;
        }
        [audio follow:YES];
    }
    *seek = audio.seek;
    int action = audio.action;
    audio.action = 0;
    return action;
}

// The opt-in music walk exercises the same UIKit targets as a finger tap.
bool opal_audio_test(int tag) {
    if (!audio) return false;
    if (tag == 0) return audio.window && audio.backdrop.image && !audio.lyrics.hidden;
    if (tag == 10) {
        extern void opal_music_test_previous(void);
        opal_music_test_previous();
        return true;
    }
    if (tag == 11) {
        audio.slider.value = 1 - 2.0 / MAX(3,audio.duration);
        [audio.slider sendActionsForControlEvents:UIControlEventValueChanged];
        return true;
    }
    if (tag == 5) {
        audio.slider.value = .25;
        [audio.slider sendActionsForControlEvents:UIControlEventValueChanged];
        return true;
    }
    if (tag == 7) return audio.showingLyrics && audio.table.visibleCells.count > 0;
    UIButton *b = (UIButton *)[audio viewWithTag:tag];
    if (![b isKindOfClass:UIButton.class] || b.hidden) return false;
    [b sendActionsForControlEvents:UIControlEventTouchUpInside];
    return true;
}

void opal_audio_list_reset(bool shuffled, int mode) {
    [audio.items removeAllObjects];
    audio.list.hidden = audio.shuffle.hidden = audio.repeat.hidden = YES;
    audio.shuffle.tintColor = shuffled ? UIColor.systemCyanColor : UIColor.whiteColor;
    audio.shuffle.accessibilityValue = shuffled ? @"On" : @"Off";
    audio.repeat.tintColor = mode ? UIColor.systemCyanColor : UIColor.whiteColor;
    audio.repeat.accessibilityValue = mode == 2 ? @"One" : mode ? @"All" : @"Off";
    [audio.repeat setImage:[UIImage systemImageNamed:mode == 2 ? @"repeat.1" : @"repeat"] forState:UIControlStateNormal];
    [audio setNeedsLayout];
}
void opal_audio_list_item(const char *title,size_t tn,const char *artist,size_t an,bool selected) {
    if (!audio) return;
    audio.list.hidden = audio.shuffle.hidden = audio.repeat.hidden = NO;
    int index = (int)audio.items.count;
    uint64_t serial = audio.serial;
    UIAction *item = [UIAction actionWithTitle:string(title,tn) image:nil identifier:nil handler:^(UIAction *sender) {
        if (!audio || audio.serial != serial) return;
        audio.action = 100 + index;
        opal_audio_wake();
    }];
    item.subtitle = string(artist,an);
    item.state = selected ? UIMenuElementStateOn : UIMenuElementStateOff;
    [audio.items addObject:item];
}

void opal_music_add_art(NSMutableDictionary *info) {
    if (lockArtwork) info[MPMediaItemPropertyArtwork] = lockArtwork;
}
void opal_music_metadata(uint64_t serial, bool tracks, bool live, const char *art, size_t cn) {
    MPRemoteCommandCenter *cc = MPRemoteCommandCenter.sharedCommandCenter;
    cc.nextTrackCommand.enabled = cc.previousTrackCommand.enabled = tracks;
    cc.skipForwardCommand.enabled = cc.skipBackwardCommand.enabled = !tracks && !live;
    cc.changePlaybackPositionCommand.enabled = !live;
    [artworkTask cancel];
    artworkSerial = serial;
    coverImage = nil;
    lockArtwork = nil;
    if (!cn) return;
    NSString *path = string(art,cn);
    NSURL *url = [NSURL URLWithString:path];
    if (!([url.scheme isEqual:@"https"] || [url.scheme isEqual:@"http"])) return;
    artworkTask = [NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!data.length || error) return;
        CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (!src) return;
        NSDictionary *opts = @{(id)kCGImageSourceCreateThumbnailFromImageAlways:@YES, (id)kCGImageSourceCreateThumbnailWithTransform:@YES, (id)kCGImageSourceThumbnailMaxPixelSize:@1024};
        CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src,0,(__bridge CFDictionaryRef)opts);
        CFRelease(src);
        if (!cg) return;
        UIImage *image = [UIImage imageWithCGImage:cg];
        CGImageRelease(cg);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (artworkSerial != serial) return;
            coverImage = image;
            if (audio && audio.serial == serial) [audio setCover:image];
            lockArtwork = [[MPMediaItemArtwork alloc] initWithBoundsSize:image.size requestHandler:^UIImage *(CGSize size) { return image; }];
            MPNowPlayingInfoCenter *center = MPNowPlayingInfoCenter.defaultCenter;
            NSMutableDictionary *info = [center.nowPlayingInfo mutableCopy];
            if (info) {
                opal_music_add_art(info);
                center.nowPlayingInfo = info;
            }
        });
    }];
    [artworkTask resume];
}
