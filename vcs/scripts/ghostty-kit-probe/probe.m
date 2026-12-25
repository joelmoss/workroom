// ADR 0094's upgrade gate: can a host open the full image in the frame the pane has published?
// No NSWindow, app activation, personal configuration, daemon or real shell session. Exits 0 when
// every check passes. vcs/scripts/ghostty-kit-probe/probe.sh builds and runs it.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <fcntl.h>
#import <sys/ioctl.h>
#import <unistd.h>
#import <ghostty.h>

#define require(c) do { if (!(c)) { fprintf(stderr, "Failed at %d: %s\n", __LINE__, #c); exit(1); } } while (0)
static NSView *pane;
static ghostty_app_t app;
static ghostty_surface_t surface;
static int stream;
static NSString *stage;
static const double scale = 2;
static const char *clear = "\033_Ga=d,d=A,q=2\033\\\033[2J\033[H";

static void wake(void *ctx) { dispatch_async(dispatch_get_main_queue(), ^{ if (app) ghostty_app_tick(app); }); }
static bool action(ghostty_app_t a, ghostty_target_s target, ghostty_action_s event) { return false; }
static ghostty_clipboard_read_result_e unavailable(void *ctx, ghostty_clipboard_e clip, void *state,
    const char *const *mimes, size_t n, bool list) { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE; }
static void deny(void *ctx, const ghostty_clipboard_confirm_s *c, void *s, ghostty_clipboard_request_e r) {
  ghostty_surface_deny_clipboard_request(surface, s);
}
static void noClipboard(void *ctx, ghostty_clipboard_e c, const ghostty_clipboard_content_s *v, size_t n, bool b) {
  require(false);
}

static void sendOutput(NSString *text) {
  NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
  for (size_t offset = 0; offset < data.length;) {
    ssize_t n = write(stream, (const uint8_t *)data.bytes + offset, data.length - offset);
    if (n <= 0) {
      perror("PTY write");
      fprintf(stderr, "Stage %s, exited: %d\n", stage.UTF8String, ghostty_surface_process_exited(surface));
      exit(1);
    }
    offset += n;
  }
}

static void until(BOOL (^ready)(void)) {
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
  while (!ready()) {
    if (deadline.timeIntervalSinceNow <= 0) {
      fprintf(stderr, "Timeout: %s, layer %s\n", stage.UTF8String, [pane.layer.description UTF8String]);
      exit(1);
    }
    @autoreleasepool {
      [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.005]];
    }
  }
}

// A PTY read can stop halfway through a row of Unicode placeholders. The first coloured
// pixel then belongs to an incomplete image, not the rectangle capture() checks.
static void sendFixture(NSString *text) {
  sendOutput([NSString stringWithFormat:@"\033[?2026h%@\033[?2026l", text]);
}

static BOOL parsedMarker(void) {
  ghostty_selection_s range = {{GHOSTTY_POINT_VIEWPORT, GHOSTTY_POINT_COORD_TOP_LEFT},
                               {GHOSTTY_POINT_VIEWPORT, GHOSTTY_POINT_COORD_BOTTOM_RIGHT}, false};
  ghostty_text_s text;
  if (!ghostty_surface_read_text(surface, range, &text)) return NO;
  BOOL found = text.text_len >= 7 && !memcmp(text.text, "pending", 7);
  ghostty_surface_free_text(surface, &text);
  return found;
}

// Retain the clicked source, not a placement crop, terminal ID, or screenshot.
static id<MTLTexture> lookup(double x, double y, bool overLink) {
  return (__bridge_transfer id<MTLTexture>)ghostty_surface_copy_image_texture(surface, x / scale, y / scale, overLink);
}

static id<MTLTexture> hit(double x, double y) {
  return lookup(x, y, false);
}

static NSData *pixels(id<MTLTexture> t) {
  require(t.width == 480 && t.height == 240 && t.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB);
  NSMutableData *data = [NSMutableData dataWithLength:t.width * t.height * 4];
  [t getBytes:data.mutableBytes bytesPerRow:t.width * 4 fromRegion:MTLRegionMake2D(0,0,t.width,t.height) mipmapLevel:0];
  return data;
}

// Independent oracle: the BGRA pixels of the offscreen IOSurface in the layer, not the hit map.
// The fixtures have a solid yellow or cyan border and a black chart inside it.
static CGRect visible(BOOL cyan) {
  IOSurfaceRef io = (__bridge IOSurfaceRef)pane.layer.contents;
  if (!io) return CGRectNull;
  require(IOSurfaceLock(io, kIOSurfaceLockReadOnly, NULL) == 0);
  size_t w = IOSurfaceGetWidth(io), h = IOSurfaceGetHeight(io), stride = IOSurfaceGetBytesPerRow(io);
  const unsigned char *base = IOSurfaceGetBaseAddress(io);
  NSInteger x0 = w, y0 = h, x1 = -1, y1 = -1;
  for (NSInteger y = 0; y < h; ++y) {
    const unsigned char *p = base + y * stride;
    for (NSInteger x = 0; x < w; ++x, p += 4) {
      if (p[1] < 175 || !(cyan ? (p[0] > 175 && p[2] < 100) : (p[2] > 175 && p[0] < 100))) continue;
      x0 = MIN(x0, x); x1 = MAX(x1, x); y0 = MIN(y0, y); y1 = MAX(y1, y);
    }
  }
  require(IOSurfaceUnlock(io, kIOSurfaceLockReadOnly, NULL) == 0);
  if (x1 < 0) return CGRectNull;
  return CGRectMake(x0, y0, x1 - x0 + 1, y1 - y0 + 1);
}

static void blank(void) {
  stage = @"erase";
  sendOutput(@(clear));
  until(^BOOL{ return CGRectIsNull(visible(NO)) && CGRectIsNull(visible(YES)); });
}

static void backgroundOcclusion(ghostty_surface_size_s size) {
  stage = @"yellow behind cell backgrounds";
  sendOutput(@"\033[3;3H\033_Ga=T,f=24,s=1,v=1,i=101,C=1,c=4,r=1,z=-1073741825,q=2;/+oA\033\\\033[H");
  until(^BOOL{ return !CGRectIsNull(visible(NO)); });
  CGRect r = visible(NO);
  double cell = size.cell_width_px, x = r.origin.x + cell / 2, y = CGRectGetMidY(r);
  require(r.size.width == 4 * cell);
  id<MTLTexture> yellow = hit(x, y);
  require(yellow && !lookup(x, y, true));

  // Obscure just the leftmost cell. Wait for the actual rendered edge to move.
  stage = @"opaque cell over yellow";
  sendOutput(@"\033[3;3H\033[41m \033[m\033[H");
  until(^BOOL{ return visible(NO).origin.x == r.origin.x + cell; });
  require(!hit(x, y) && hit(x + cell, y) == yellow);

  // Negative control: the same opaque cell cannot hide a placement between background and text.
  stage = @"cyan above background but below text";
  sendOutput(@"\033[3;3H\033_Ga=T,f=24,s=1,v=1,i=102,C=1,c=1,r=1,z=-1,q=2;AObv\033\\\033[H");
  until(^BOOL{ return CGRectContainsPoint(visible(YES), CGPointMake(x, y)); });
  id<MTLTexture> cyan = hit(x, y);
  require(cyan && cyan != yellow && !lookup(x, y, true));
  require(hit(x + cell, y) == yellow);
  fprintf(stderr, "Opaque cells hid only images below backgrounds; links won over both lower layers\n");
}

static id<MTLTexture> capture(NSString *name, BOOL cyan) {
  stage = name;
  until(^BOOL{ return !CGRectIsNull(visible(cyan)); });
  CGRect r = visible(cyan);
  double w = pane.bounds.size.width * scale, h = pane.bounds.size.height * scale;
  id<MTLTexture> image = hit(CGRectGetMidX(r), CGRectGetMidY(r));
  require(image);
  NSData *data = pixels(image);
  const uint8_t *bytes = data.bytes;
  require(cyan ? (bytes[0] == 0 && bytes[1] == 230 && bytes[2] == 239) :
                 (bytes[0] == 255 && bytes[1] == 234 && bytes[2] == 0));
  // Probe each row and column including the exact transition to empty space, then sample the pane.
  int probes = 0, mismatches = 0;
  for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
    if ((x % 11 || y % 11) && x != (int)CGRectGetMidX(r) && y != (int)CGRectGetMidY(r)) continue;
    BOOL inside = CGRectContainsPoint(r, CGPointMake(x+.5, y+.5));
    if (hit(x+.5, y+.5) != (inside ? image : nil)) {
      if (!mismatches) fprintf(stderr, "First mismatch: %d,%d expected %s\n", x, y, inside ? "image" : "blank");
      ++mismatches;
    }
    ++probes;
  }
  fprintf(stderr, "%s: %s, %d/%d probes matched; full texture %lux%lu\n", name.UTF8String,
          NSStringFromRect(r).UTF8String, probes - mismatches, probes, image.width, image.height);
  require(!mismatches && !hit(-1, 0) && !hit(w, h));
  return image;
}

// Ghostty resizes the terminal's grid some 25 ms after the frame, telling the PTY under the lock it
// resizes the grid with. Until then output is laid out on the old grid, and a frame shows it. The
// read takes that lock, so the grid has the new size when this returns.
static void gridResized(void) {
  until(^BOOL{
    ghostty_surface_size_s size = ghostty_surface_size(surface);
    struct winsize tty;
    require(ioctl(stream, TIOCGWINSZ, &tty) == 0);
    return tty.ws_col == size.columns && tty.ws_row == size.rows;
  });
  parsedMarker();
}

// `edge` is the last pixel of the image in the frame published before the resize.
static void resize(int width, int height, double edge) {
  double oldWidth = pane.bounds.size.width * scale;
  [pane setFrameSize:NSMakeSize(width/scale, height/scale)];
  pane.layer.bounds = pane.bounds;
  ghostty_surface_set_size(surface, width, height);
  if (width == 420) {
    // Before dispatching the new frame, the old image must be clipped to the new layer bounds.
    require(hit(419.5, 150) && !hit(420, 150));
    fprintf(stderr, "Pending shrink: last visible pixel opened, first clipped pixel rejected\n");
  } else if (oldWidth == 420 && width > oldWidth) {
    // The placement extends beyond the old IOSurface, but those pixels have not been published.
    require(IOSurfaceGetWidth((__bridge IOSurfaceRef)pane.layer.contents) == 420);
    require(hit(edge, 150) && !hit(420, 150));
    fprintf(stderr, "Pending growth: rejected the first pixel beyond the published frame\n");
  }
  ghostty_surface_refresh(surface);
  until(^BOOL{
    IOSurfaceRef io = (__bridge IOSurfaceRef)pane.layer.contents;
    return io && IOSurfaceGetWidth(io) == width && IOSurfaceGetHeight(io) == height;
  });
  gridResized();
}

int main(int argc, char **argv) { @autoreleasepool {
  require(argc == 2);
  NSDictionary *inputs = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:@(argv[1])] options:0 error:nil];
  require(inputs);
  NSData *original = [[NSData alloc] initWithBase64EncodedString:inputs[@"png"] options:0];
  require([original writeToFile:@"fixture.png" atomically:YES]);
  NSString *path = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"fixture.png"];
  NSString *file = [inputs[@"file"] stringByReplacingOccurrencesOfString:@"Zml4dHVyZS5wbmc="
      withString:[[path dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]];
  require(ghostty_init(1, argv) == GHOSTTY_SUCCESS);
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
  ghostty_config_t config = ghostty_config_new();
  ghostty_config_load_file(config, "ghostty.conf");
  ghostty_config_finalize(config);
  require(!ghostty_config_diagnostics_count(config));
  ghostty_runtime_config_s runtime = {.wakeup_cb=wake, .action_cb=action, .read_clipboard_cb=unavailable,
      .confirm_read_clipboard_cb=deny, .write_clipboard_cb=noClipboard};
  app = ghostty_app_new(&runtime, config);
  require(app);
  const int width = 1920, height = 1120;
  pane = [[NSView alloc] initWithFrame:NSMakeRect(0,0,width/scale,height/scale)];
  ghostty_surface_config_s options = ghostty_surface_config_new();
  options.platform_tag = GHOSTTY_PLATFORM_MACOS;
  options.platform.macos.nsview = (__bridge void *)pane;
  options.scale_factor = scale;
  options.command = "/bin/sleep 30";
  options.working_directory = NSFileManager.defaultManager.currentDirectoryPath.fileSystemRepresentation;
  surface = ghostty_surface_new_with_size(app, &options, width, height);
  require(surface);
  // Use only this host's freshly created surface PTY. Write as a program would, not as paste.
  stage = @"waiting for PTY";
  until(^BOOL{
    ghostty_string_s tty = ghostty_surface_tty_name(surface);
    if (!tty.len) return NO;
    stream = open(tty.ptr, O_WRONLY | O_NOCTTY | O_CLOEXEC);
    ghostty_string_free(tty);
    require(stream >= 0);
    return YES;
  });
  ghostty_surface_size_s size = ghostty_surface_size(surface);
  fprintf(stderr, "Offscreen GhosttyKit at 2x: %d x %d cells, %d x %d px per cell\n",
          size.columns, size.rows, size.cell_width_px, size.cell_height_px);
  // Before any resize, the attach helper and renderer must already agree on the pane's grid.
  struct winsize ttySize;
  require(ioctl(stream, TIOCGWINSZ, &ttySize) == 0);
  require(size.width_px == width && size.height_px == height);
  require(ttySize.ws_col == size.columns && ttySize.ws_row == size.rows);
  require(ttySize.ws_col >= 54 && ttySize.ws_row >= 20);
  // A one-pixel image can arrive immediately after the caption. Place it as a reattach does,
  // with no intervening resize or wait for the first frame.
  stage = @"first image";
  sendOutput(@"\033[2J\033[Hpending\033_Ga=t,f=24,s=1,v=1,i=99,q=2;/+oA\033\\"
              "\033[3;1H\033_Ga=p,i=99,C=1,c=54,r=16,q=2\033\\\033[20;1H");
  until(^BOOL{ return !CGRectIsNull(visible(NO)); });
  CGRect first = visible(NO);
  require(parsedMarker());
  require(first.origin.y >= 2 * size.cell_height_px && first.origin.y < 3 * size.cell_height_px);
  require(first.size.height == 16 * size.cell_height_px);
  require(hit(CGRectGetMidX(first), CGRectGetMidY(first)).width == 1);
  fprintf(stderr, "First PTY grid matched; caption and all 16 image rows visible before resize\n");
  blank();
  // Without wraparound a resize cuts rows at the new width rather than wrapping them, so the images
  // keep their rows.
  sendOutput(@"\033[?7l");
  resize(800, 600, 0);
  backgroundOcclusion(ghostty_surface_size(surface));
  for (NSString *key in @[@"fixed", @"bands", @"file", @"virtual"]) {
    blank();
    sendFixture([key isEqual:@"file"] ? file : inputs[key]);
    capture(key, NO);
  }
  id<MTLTexture> saved = capture(@"before", NO);
  NSData *savedBytes = pixels(saved);
  NSBitmapImageRep *decoded = [NSBitmapImageRep imageRepWithData:original];
  require(decoded.pixelsWide == 480 && decoded.pixelsHigh == 240 && decoded.bitsPerPixel == 32);
  for (NSUInteger row = 0; row < 240; ++row)
    require(!memcmp(decoded.bitmapData + row * decoded.bytesPerRow,
                    (const uint8_t *)savedBytes.bytes + row * 480 * 4, 480 * 4));
  stage = @"synchronized replacement";
  sendOutput([NSString stringWithFormat:@"\033[?2026h%@\033[Hpending", inputs[@"replace"]]);
  until(^BOOL{ return parsedMarker(); });
  require(capture(@"pending", NO) == saved);
  sendOutput(@"\033[H\033[K\033[?2026l");
  id<MTLTexture> after = capture(@"after", YES);
  require(saved != after && [pixels(saved) isEqual:savedBytes]);
  stage = @"narrow";
  require(hit(420, 150) == after);
  resize(420, 600, 0);
  // Placeholders are text, so the image ends with the narrow grid's last column.
  double gridEdge = 10 + ghostty_surface_size(surface).columns * size.cell_width_px;
  until(^BOOL{ return CGRectGetMaxX(visible(YES)) == gridEdge; });
  capture(@"narrow", YES);
  resize(800, 600, gridEdge - .5);
  blank();
  sendFixture(inputs[@"virtual"]);
  capture(@"restored", NO);
  stage = @"scroll off";
  sendOutput(@"\033[999;1H\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n\r\n");
  until(^BOOL{ return CGRectIsNull(visible(NO)); });
  require(!hit(160, 160));
  const char *scroll = "scroll_page_lines:-7";
  require(ghostty_surface_binding_action(surface, scroll, strlen(scroll)));
  capture(@"history", NO);
  stage = @"scroll to bottom";
  const char *bottom = "scroll_to_bottom";
  require(ghostty_surface_binding_action(surface, bottom, strlen(bottom)));
  until(^BOOL{ return CGRectIsNull(visible(NO)); });
  require(!hit(160, 160));
  // An opaque red placement should win over the yellow one only within their intersection.
  stage = @"show lower placement";
  sendOutput(inputs[@"fixed"]);
  until(^BOOL{ return !CGRectIsNull(visible(NO)); });
  id<MTLTexture> lower = hit(160, 160);
  require(lower && hit(300, 160) == lower);
  sendOutput(@"\033[4;8H\033_Ga=T,f=24,s=1,v=1,i=8888,c=4,r=2,z=10,q=2;/wAA\033\\");
  stage = @"show overlapping placement";
  until(^BOOL{ return hit(160, 160).width == 1; });
  require(lookup(160, 160, true) == hit(160, 160));
  require(hit(300, 160) == lower);
  sendOutput(@"\033_Ga=d,d=I,i=8888,q=2\033\\");
  stage = @"delete overlapping placement";
  until(^BOOL{ return hit(160, 160) == lower; });
  fprintf(stderr, "Overlapping placement won only inside its bounds; deletion exposed original\n");
  // Unlike a virtual placement, the fixed rectangle extends past the narrow frame. Its hidden
  // portion must not become clickable until the wider frame has actually been presented.
  stage = @"clip fixed placement";
  resize(420, 600, 0);
  require(capture(@"fixed clipped to narrow frame", NO) == lower);
  resize(800, 600, 419.5);
  require(hit(420, 150) == lower);
  close(stream);
  ghostty_surface_free(surface);
  ghostty_app_free(app);
  app = NULL;
  ghostty_config_free(config);
  require([pixels(saved) isEqual:savedBytes]);
  fprintf(stderr, "Retained source still matches all %lu bytes after surface teardown\n", savedBytes.length);
  fprintf(stderr, "GhosttyKit image probe: passed\n");
  return 0;
} }
