// bsync-helper — native half of bsync.
//
// Reads the MacBook's built-in display brightness and mirrors it onto every
// connected external monitor:
//   * DDC/CI over the display's I2C channel (IOAVService, Apple Silicon)
//   * DisplayServices for Apple displays (Studio Display, Pro Display XDR, LG UltraFine)
//
// All private symbols are resolved at runtime with dlsym, so the binary links
// only against public frameworks and degrades gracefully when one is missing.
//
// Commands (JSON on stdout unless noted):
//   list                      displays + control method + current brightness
//   get                       built-in brightness
//   set <id|key|all> <0-100>  set an external monitor's brightness once
//   run --config <path> [--verbose]   sync loop (log lines on stdout)
//   debug                     dump matching details (human readable)
//   version

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <math.h>
#include <sys/stat.h>
#include <unistd.h>

#define BSYNC_VERSION "1.0.0"

#pragma mark - Private API (resolved at runtime)

typedef CFTypeRef IOAVServiceRef;
static IOAVServiceRef (*pAVCreate)(CFAllocatorRef, io_service_t);
static IOReturn (*pAVReadI2C)(IOAVServiceRef, uint32_t, uint32_t, void *, uint32_t);
static IOReturn (*pAVWriteI2C)(IOAVServiceRef, uint32_t, uint32_t, void *, uint32_t);
static int (*pDSGetBrightness)(CGDirectDisplayID, float *);
static int (*pDSSetBrightness)(CGDirectDisplayID, float);
static bool (*pDSCanChangeBrightness)(CGDirectDisplayID);
static CFDictionaryRef (*pCDInfoDict)(CGDirectDisplayID);

static void loadSymbols(void) {
  dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
  dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
  pAVCreate = dlsym(RTLD_DEFAULT, "IOAVServiceCreateWithService");
  pAVReadI2C = dlsym(RTLD_DEFAULT, "IOAVServiceReadI2C");
  pAVWriteI2C = dlsym(RTLD_DEFAULT, "IOAVServiceWriteI2C");
  pDSGetBrightness = dlsym(RTLD_DEFAULT, "DisplayServicesGetBrightness");
  pDSSetBrightness = dlsym(RTLD_DEFAULT, "DisplayServicesSetBrightness");
  pDSCanChangeBrightness = dlsym(RTLD_DEFAULT, "DisplayServicesCanChangeBrightness");
  pCDInfoDict = dlsym(RTLD_DEFAULT, "CoreDisplay_DisplayCreateInfoDictionary");
  if (!pAVReadI2C || !pAVWriteI2C) pAVCreate = NULL;  // all-or-nothing
}

#pragma mark - Logging / JSON

static BOOL gVerbose = NO;

static void logmsg(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logmsg(NSString *fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  static NSDateFormatter *df;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    df = [NSDateFormatter new];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
  });
  @synchronized(df) {
    printf("[%s] %s\n", [df stringFromDate:[NSDate date]].UTF8String, msg.UTF8String);
    fflush(stdout);
  }
}

static void printJSON(id obj) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
  fwrite(data.bytes, 1, data.length, stdout);
  fputc('\n', stdout);
  fflush(stdout);
}

static int fail(NSString *msg) {
  fprintf(stderr, "%s\n", msg.UTF8String);
  return 1;
}

static double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }
static double numOr(id v, double def) { return [v isKindOfClass:NSNumber.class] ? [v doubleValue] : def; }

#pragma mark - DDC/CI

static const uint8_t kDDCChip = 0x37;   // 0x6E >> 1
static const uint8_t kDDCHost = 0x51;
static const uint8_t kVCPBrightness = 0x10;

static BOOL ddcWrite(IOAVServiceRef av, uint8_t vcp, uint16_t value) {
  if (!av || !pAVWriteI2C) return NO;
  uint8_t p[6] = {0x84, 0x03, vcp, (uint8_t)(value >> 8), (uint8_t)(value & 0xFF), 0};
  uint8_t chk = 0x6E ^ kDDCHost;
  for (int i = 0; i < 5; i++) chk ^= p[i];
  p[5] = chk;
  for (int attempt = 0; attempt < 3; attempt++) {
    BOOL ok = NO;
    // Some monitors silently drop the first packet, so every write goes out twice.
    for (int i = 0; i < 2; i++) {
      usleep(10000);
      if (pAVWriteI2C(av, kDDCChip, kDDCHost, p, sizeof p) == kIOReturnSuccess) ok = YES;
    }
    if (ok) return YES;
    usleep(30000);
  }
  return NO;
}

static BOOL ddcRead(IOAVServiceRef av, uint8_t vcp, uint16_t *outCur, uint16_t *outMax) {
  if (!av || !pAVWriteI2C || !pAVReadI2C) return NO;
#ifdef BSYNC_TEST_NO_DDC_SECONDS  // test builds only: act like a TV for the first N seconds
  static CFAbsoluteTime t0;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ t0 = CFAbsoluteTimeGetCurrent(); });
  if (CFAbsoluteTimeGetCurrent() - t0 < BSYNC_TEST_NO_DDC_SECONDS) return NO;
#endif
  // Spec checksum first, then the variant several monitors expect on Apple Silicon.
  const uint8_t seeds[2] = {0x6E ^ kDDCHost, 0x6E};
  for (int attempt = 0; attempt < 4; attempt++) {
    uint8_t p[4] = {0x82, 0x01, vcp, seeds[attempt % 2]};
    for (int i = 0; i < 3; i++) p[3] ^= p[i];
    usleep(10000);
    if (pAVWriteI2C(av, kDDCChip, kDDCHost, p, sizeof p) != kIOReturnSuccess) {
      usleep(30000);
      continue;
    }
    usleep(50000);  // DDC/CI: host must wait >= 40ms before reading the reply
    uint8_t r[11] = {0};
    if (pAVReadI2C(av, kDDCChip, kDDCHost, r, sizeof r) != kIOReturnSuccess) {
      usleep(30000);
      continue;
    }
    uint8_t chk = 0x50;
    for (int i = 0; i < 10; i++) chk ^= r[i];
    if (r[2] != 0x02 || r[3] != 0x00 || r[4] != vcp || chk != r[10]) {
      usleep(30000);
      continue;
    }
    if (outMax) *outMax = (uint16_t)((r[6] << 8) | r[7]);
    if (outCur) *outCur = (uint16_t)((r[8] << 8) | r[9]);
    return YES;
  }
  return NO;
}

#pragma mark - Framebuffer discovery (I/O registry)

@interface BSFramebuffer : NSObject
@property(copy) NSString *path;
@property(copy) NSString *productName;
@property uint32_t vendor, product, serial;
@property NSInteger extIndex;
@property(assign) IOAVServiceRef av;  // +1, released in dealloc
@end

@implementation BSFramebuffer
- (void)dealloc {
  if (_av) CFRelease(_av);
}
@end

static id regProp(io_registry_entry_t e, NSString *key) {
  return CFBridgingRelease(IORegistryEntryCreateCFProperty(e, (__bridge CFStringRef)key, kCFAllocatorDefault, 0));
}

static NSString *regPath(io_registry_entry_t e) {
  io_string_t path = {0};
  return IORegistryEntryGetPath(e, kIOServicePlane, path) == KERN_SUCCESS ? @(path) : nil;
}

// "/dispext2@..." -> 2 for prefix "dispext"; -1 if absent.
static NSInteger pathIndex(NSString *path, NSString *prefix) {
  if (!path) return -1;
  NSString *pattern = [NSString stringWithFormat:@"/%@(\\d+)@", prefix];
  NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
  NSTextCheckingResult *m = [re firstMatchInString:path options:0 range:NSMakeRange(0, path.length)];
  return m ? [[path substringWithRange:[m rangeAtIndex:1]] integerValue] : -1;
}

// Each external framebuffer (dispextN/…/IOMobileFramebufferShim) has a matching
// DCPAVServiceProxy under dcpextN whose Location is "External". That proxy is the
// I2C channel to the monitor. Pair them by N, falling back to registry order.
static NSArray<BSFramebuffer *> *scanFramebuffers(void) {
  NSMutableArray<BSFramebuffer *> *fbs = [NSMutableArray array];
  if (!pAVCreate) return fbs;

  io_registry_entry_t root = IORegistryGetRootEntry(MACH_PORT_NULL);
  io_iterator_t it = 0;
  kern_return_t kr = IORegistryEntryCreateIterator(root, kIOServicePlane, kIORegistryIterateRecursively, &it);
  IOObjectRelease(root);
  if (kr != KERN_SUCCESS) return fbs;

  NSMutableArray<NSDictionary *> *proxies = [NSMutableArray array];
  BSFramebuffer *last = nil;
  io_registry_entry_t e;
  while ((e = IOIteratorNext(it))) {
    io_name_t name = {0};
    IORegistryEntryGetName(e, name);
    if (!strcmp(name, "AppleCLCD2") || !strcmp(name, "IOMobileFramebufferShim")) {
      BSFramebuffer *fb = [BSFramebuffer new];
      fb.path = regPath(e);
      fb.extIndex = pathIndex(fb.path, @"dispext");
      NSDictionary *attrs = regProp(e, @"DisplayAttributes");
      NSDictionary *pa = [attrs isKindOfClass:NSDictionary.class] ? attrs[@"ProductAttributes"] : nil;
      if ([pa isKindOfClass:NSDictionary.class]) {
        fb.vendor = (uint32_t)numOr(pa[@"LegacyManufacturerID"], 0);
        fb.product = (uint32_t)numOr(pa[@"ProductID"], 0);
        fb.serial = (uint32_t)numOr(pa[@"SerialNumber"], 0);
        if ([pa[@"ProductName"] isKindOfClass:NSString.class]) fb.productName = pa[@"ProductName"];
      }
      [fbs addObject:fb];
      last = fb;
    } else if (!strcmp(name, "DCPAVServiceProxy")) {
      if ([regProp(e, @"Location") isEqual:@"External"]) {
        IOAVServiceRef av = pAVCreate(kCFAllocatorDefault, e);
        if (av) {
          [proxies addObject:@{
            @"av" : (__bridge_transfer id)av,
            @"idx" : @(pathIndex(regPath(e), @"dcpext")),
            @"after" : last ?: (id)NSNull.null,
          }];
        }
      }
    }
    IOObjectRelease(e);
  }
  IOObjectRelease(it);

  for (NSDictionary *p in proxies) {
    BSFramebuffer *target = nil;
    NSInteger idx = [p[@"idx"] integerValue];
    if (idx >= 0) {
      for (BSFramebuffer *fb in fbs) {
        if (fb.extIndex == idx && !fb.av) { target = fb; break; }
      }
    }
    if (!target && p[@"after"] != NSNull.null && !((BSFramebuffer *)p[@"after"]).av) target = p[@"after"];
    if (target) target.av = CFRetain((__bridge CFTypeRef)p[@"av"]);
  }
  return fbs;
}

#pragma mark - Displays

typedef NS_ENUM(NSInteger, BSMethod) { BSMethodNone = 0, BSMethodApple, BSMethodDDC, BSMethodSoftware };

// Why a screen gets software dimming (shown by `bsync list` and in the log).
static NSString *const kNoteNoChannel = @"no DDC/CI connection";
static NSString *const kNoteNoAnswer = @"doesn't answer DDC/CI, normal for TVs";
static NSString *const kNoteForced = @"chosen in config";

@interface BSDisplay : NSObject {
 @public
  CGDirectDisplayID displayID;
  uint32_t vendor, model, serial;
  BOOL builtin;
  BOOL canApple;       // DisplayServices can set it (Apple displays)
  BOOL ddcUnverified;  // auto mode: DDC channel exists, monitor not yet confirmed to answer
  BOOL fellBack;       // auto mode fell back to software dimming; keep retrying DDC
  BSMethod method;
  IOAVServiceRef av;  // +1
  int ddcMax;
  dispatch_queue_t queue;
  // sync state, main queue only
  BOOL ready, busy;
  double pendingPct;  // < 0: nothing pending
  int lastSent;       // device units, -1: unknown
  int failures;
}
@property(copy) NSString *name;
@property(copy) NSString *key;
@property(copy) NSString *reason;  // why there is no control method
@property(copy) NSString *note;    // why software dimming is used
@end

@implementation BSDisplay
- (instancetype)init {
  if ((self = [super init])) {
    ddcMax = 100;
    pendingPct = -1;
    lastSent = -1;
  }
  return self;
}
- (void)dealloc {
  if (av) CFRelease(av);
}
- (NSString *)methodName {
  switch (method) {
    case BSMethodApple: return @"apple";
    case BSMethodDDC: return @"ddc";
    case BSMethodSoftware: return @"software";
    default: return @"none";
  }
}
- (int)deviceValueForPercent:(double)pct {
  pct = clampd(pct, 0, 100);
  return method == BSMethodDDC ? (int)lround(pct / 100.0 * ddcMax) : (int)lround(pct * 10.0);
}
- (double)percentForDeviceValue:(int)v {
  return method == BSMethodDDC ? v * 100.0 / (ddcMax ?: 100) : v / 10.0;
}
// Blocking: call from a background queue (or the CLI's one-shot commands).
- (BOOL)writeDeviceValue:(int)v {
  if (method == BSMethodDDC) return ddcWrite(av, kVCPBrightness, (uint16_t)v);
  if (method == BSMethodApple) return pDSSetBrightness && pDSSetBrightness(displayID, v / 1000.0f) == 0;
  return NO;
}
- (BOOL)readPercent:(double *)outPct max:(int *)outMax {
  if (method == BSMethodDDC) {
    uint16_t cur = 0, max = 0;
    if (!ddcRead(av, kVCPBrightness, &cur, &max)) return NO;
    if (max == 0) max = 100;
    if (outMax) *outMax = max;
    if (outPct) *outPct = cur * 100.0 / max;
    return YES;
  }
  if (method == BSMethodApple || builtin) {
    float f = 0;
    if (pDSGetBrightness && pDSGetBrightness(displayID, &f) == 0) {
      if (outPct) *outPct = f * 100.0;
      return YES;
    }
  }
  return NO;
}
@end

static NSString *nameFromInfo(NSDictionary *info) {
  NSDictionary *names = info[@"DisplayProductName"];
  if ([names isKindOfClass:NSDictionary.class]) {
    NSString *n = names[@"en_US"] ?: names.allValues.firstObject;
    if ([n isKindOfClass:NSString.class] && n.length) return n;
  }
  return nil;
}

static BSFramebuffer *matchFramebuffer(CGDirectDisplayID d, NSDictionary *info, NSArray<BSFramebuffer *> *fbs,
                                       NSSet *used) {
  NSString *loc = info[@"IODisplayLocation"];
  if ([loc isKindOfClass:NSString.class]) {
    for (BSFramebuffer *fb in fbs) {
      if (fb.av && ![used containsObject:fb] && [fb.path isEqualToString:loc]) return fb;
    }
  }
  uint32_t v = CGDisplayVendorNumber(d), m = CGDisplayModelNumber(d), s = CGDisplaySerialNumber(d);
  BSFramebuffer *best = nil;
  int bestScore = 0;
  BOOL tie = NO;
  for (BSFramebuffer *fb in fbs) {
    if (!fb.av || [used containsObject:fb]) continue;
    int score = (fb.vendor == v) + (fb.product == m) + ((s && fb.serial == s) ? 2 : 0);
    if (score > bestScore) {
      best = fb;
      bestScore = score;
      tie = NO;
    } else if (score == bestScore) {
      tie = YES;
    }
  }
  return (bestScore >= 2 && !tie) ? best : nil;
}

static NSString *configuredMethod(NSDictionary *config, NSString *key) {
  NSDictionary *all = config[@"displays"];
  NSDictionary *c = [all isKindOfClass:NSDictionary.class] ? all[key] : nil;
  NSString *m = [c isKindOfClass:NSDictionary.class] ? c[@"method"] : nil;
  return [m isKindOfClass:NSString.class] ? m : @"auto";
}

static void useSoftware(BSDisplay *d, NSString *note) {
  if (CGDisplayGammaTableCapacity(d->displayID) > 0) {
    d->method = BSMethodSoftware;
    d.note = note;
  } else {
    d->method = BSMethodNone;
    d.reason = @"no DDC/CI, and this screen can't be dimmed in software either";
  }
  d->ddcUnverified = NO;
  d->lastSent = -1;
}

// auto: Apple API > DDC/CI (confirmed later by a read) > software dimming.
static void resolveMethod(BSDisplay *d, NSDictionary *config) {
  if (d->builtin) return;
  NSString *want = configuredMethod(config, d.key);
  d->ddcUnverified = NO;
  if ([want isEqualToString:@"software"]) {
    useSoftware(d, kNoteForced);
  } else if ([want isEqualToString:@"ddc"]) {
    d->method = d->av ? BSMethodDDC : BSMethodNone;
    if (!d->av && !d.reason) d.reason = @"no DDC/CI connection to this screen";
  } else if (d->canApple) {
    d->method = BSMethodApple;
  } else if (d->av) {
    d->method = BSMethodDDC;
    d->ddcUnverified = YES;
  } else {
    useSoftware(d, kNoteNoChannel);
  }
}

static NSArray<BSDisplay *> *scanDisplays(NSDictionary *config) {
  CGDirectDisplayID ids[32];
  uint32_t n = 0;
  if (CGGetOnlineDisplayList(32, ids, &n) != kCGErrorSuccess) n = 0;

  NSArray<BSFramebuffer *> *fbs = scanFramebuffers();
  NSMutableSet *used = [NSMutableSet set];
  NSMutableArray<BSDisplay *> *out = [NSMutableArray array];
  NSMutableArray<NSDictionary *> *unmatched = [NSMutableArray array];
  NSCountedSet *keys = [NSCountedSet set];

  for (uint32_t i = 0; i < n; i++) {
    CGDirectDisplayID d = ids[i];
    BSDisplay *disp = [BSDisplay new];
    disp->displayID = d;
    disp->builtin = CGDisplayIsBuiltin(d);
    disp->vendor = CGDisplayVendorNumber(d);
    disp->model = CGDisplayModelNumber(d);
    disp->serial = CGDisplaySerialNumber(d);
    NSString *key = [NSString stringWithFormat:@"%04x-%04x-%08x", disp->vendor, disp->model, disp->serial];
    [keys addObject:key];
    disp.key = [keys countForObject:key] > 1 ? [NSString stringWithFormat:@"%@-%lu", key, (unsigned long)[keys countForObject:key]] : key;
    disp->queue = dispatch_queue_create([NSString stringWithFormat:@"bsync.display.%u", d].UTF8String, DISPATCH_QUEUE_SERIAL);

    NSDictionary *info = pCDInfoDict ? CFBridgingRelease(pCDInfoDict(d)) : nil;
    disp.name = nameFromInfo(info);

    if (disp->builtin) {
      disp->method = pDSGetBrightness ? BSMethodApple : BSMethodNone;
      if (!disp.name) disp.name = @"Built-in Display";
    } else if (pDSCanChangeBrightness && pDSCanChangeBrightness(d)) {
      disp->canApple = YES;
    } else if (!pAVCreate) {
      disp.reason = @"DDC/CI is only supported on Apple Silicon Macs";
    } else {
      BSFramebuffer *fb = matchFramebuffer(d, info, fbs, used);
      if (fb) {
        [used addObject:fb];
        disp->av = CFRetain(fb.av);
        if (!disp.name) disp.name = fb.productName;
      } else {
        [unmatched addObject:@{@"display" : disp}];
      }
    }
    if (!disp.name) disp.name = [NSString stringWithFormat:@"Display %u", d];
    [out addObject:disp];
  }

  // Last resort: exactly one unmatched monitor and one unclaimed DDC channel.
  NSMutableArray *freeFbs = [NSMutableArray array];
  for (BSFramebuffer *fb in fbs) if (fb.av && ![used containsObject:fb]) [freeFbs addObject:fb];
  if (unmatched.count == 1 && freeFbs.count == 1) {
    BSDisplay *disp = unmatched[0][@"display"];
    disp->av = CFRetain(((BSFramebuffer *)freeFbs[0]).av);
  } else {
    for (NSDictionary *u in unmatched) {
      ((BSDisplay *)u[@"display"]).reason =
          @"no DDC channel found (DisplayLink/AirPlay/Sidecar, or a port/adapter without DDC)";
    }
  }
  for (BSDisplay *d in out) resolveMethod(d, config);
  return out;
}

static BSDisplay *builtinOf(NSArray<BSDisplay *> *displays) {
  for (BSDisplay *d in displays) if (d->builtin) return d;
  return nil;
}

static NSArray<BSDisplay *> *externalsOf(NSArray<BSDisplay *> *displays) {
  NSMutableArray *out = [NSMutableArray array];
  for (BSDisplay *d in displays) if (!d->builtin) [out addObject:d];
  return out;
}

#pragma mark - One-shot commands

static NSDictionary *readConfig(NSString *path) {
  NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
  id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  return [obj isKindOfClass:NSDictionary.class] ? obj : @{};
}

static int cmdList(NSDictionary *config) {
  NSArray<BSDisplay *> *displays = scanDisplays(config);
  NSMutableArray *rows = [NSMutableArray array];
  dispatch_group_t g = dispatch_group_create();
  NSMutableDictionary *readings = [NSMutableDictionary dictionary];
  for (BSDisplay *d in displays) {
    if (d->method == BSMethodNone || d->method == BSMethodSoftware) continue;
    dispatch_group_async(g, d->queue, ^{
      double pct = 0;
      int max = 0;
      BOOL ok = [d readPercent:&pct max:&max];
      @synchronized(readings) {
        readings[@(d->displayID)] = ok ? @{@"pct" : @(pct), @"max" : @(max)} : @{};
      }
    });
  }
  dispatch_group_wait(g, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));

  for (BSDisplay *d in displays) {
    NSDictionary *r;
    @synchronized(readings) {
      r = readings[@(d->displayID)];
    }
    // Same decision the sync loop makes: a screen that doesn't answer DDC/CI gets software dimming.
    if (d->method == BSMethodDDC && d->ddcUnverified && !r[@"pct"]) useSoftware(d, kNoteNoAnswer);
    NSMutableDictionary *row = [@{
      @"id" : @(d->displayID),
      @"name" : d.name,
      @"key" : d.key,
      @"builtin" : @(d->builtin),
      @"main" : CGDisplayIsMain(d->displayID) ? @YES : @NO,
      @"method" : d.methodName,
      @"brightness" : r[@"pct"] ? @(lround([r[@"pct"] doubleValue])) : NSNull.null,
    } mutableCopy];
    if ([r[@"max"] intValue] > 0) row[@"ddcMax"] = r[@"max"];
    if (d->method == BSMethodNone && d.reason) row[@"reason"] = d.reason;
    if (d->method == BSMethodSoftware && d.note) row[@"note"] = d.note;
    [rows addObject:row];
  }
  printJSON(rows);
  return 0;
}

static int cmdGet(void) {
  BSDisplay *b = builtinOf(scanDisplays(nil));
  if (!b) return fail(@"No built-in display is active (is the lid closed?)");
  double pct = 0;
  if (![b readPercent:&pct max:NULL]) return fail(@"Could not read the built-in display brightness");
  printJSON(@{@"id" : @(b->displayID), @"name" : b.name, @"brightness" : @(pct)});
  return 0;
}

static int cmdSet(NSString *selector, NSString *value, NSDictionary *config) {
  double pct = value.doubleValue;
  if (!value.length || pct < 0 || pct > 100) return fail(@"Brightness must be a number from 0 to 100");
  NSMutableArray<BSDisplay *> *targets = [NSMutableArray array];
  for (BSDisplay *d in externalsOf(scanDisplays(config))) {
    if ([selector isEqualToString:@"all"] || [selector isEqualToString:d.key] ||
        [selector isEqualToString:[NSString stringWithFormat:@"%u", d->displayID]]) {
      [targets addObject:d];
    }
  }
  if (!targets.count) return fail([NSString stringWithFormat:@"No external display matches \"%@\"", selector]);

  NSMutableArray *results = [NSMutableArray array];
  BOOL allOK = YES;
  for (BSDisplay *d in targets) {
    NSString *err = nil;
    if (d->method == BSMethodSoftware) {
      err = @"this screen uses software dimming, which only works while bsync is running (it already follows the MacBook)";
    } else if (d->method == BSMethodNone) {
      err = d.reason ?: @"brightness can't be controlled";
    } else {
      if (d->method == BSMethodDDC) {
        int max = 0;
        if ([d readPercent:NULL max:&max] && max > 0) d->ddcMax = max;
      }
      if (![d writeDeviceValue:[d deviceValueForPercent:pct]]) err = @"the monitor did not accept the DDC command";
    }
    allOK = allOK && !err;
    NSMutableDictionary *r = [@{@"id" : @(d->displayID), @"name" : d.name, @"ok" : @(!err)} mutableCopy];
    if (err) r[@"error"] = err;
    [results addObject:r];
  }
  printJSON(results);
  return allOK ? 0 : 1;
}

static int cmdDebug(NSDictionary *config) {
  printf("bsync-helper %s\n", BSYNC_VERSION);
  printf("symbols: IOAVService=%s DisplayServices=%s CoreDisplayInfo=%s\n", pAVCreate ? "yes" : "no",
         pDSGetBrightness ? "yes" : "no", pCDInfoDict ? "yes" : "no");
  printf("\nframebuffers:\n");
  for (BSFramebuffer *fb in scanFramebuffers()) {
    printf("  %s\n    ext=%ld vendor=%04x product=%04x serial=%u name=%s ddc=%s\n", fb.path.UTF8String,
           (long)fb.extIndex, fb.vendor, fb.product, fb.serial, fb.productName.UTF8String ?: "-", fb.av ? "yes" : "no");
  }
  printf("\ndisplays:\n");
  for (BSDisplay *d in scanDisplays(config)) {
    NSDictionary *info = pCDInfoDict ? CFBridgingRelease(pCDInfoDict(d->displayID)) : nil;
    printf("  #%u %s builtin=%d method=%s%s key=%s gamma=%u\n    IODisplayLocation=%s\n", d->displayID,
           d.name.UTF8String, d->builtin, d.methodName.UTF8String, d->ddcUnverified ? " (unverified)" : "",
           d.key.UTF8String, CGDisplayGammaTableCapacity(d->displayID),
           [info[@"IODisplayLocation"] description].UTF8String ?: "-");
    if (d.reason) printf("    reason: %s\n", d.reason.UTF8String);
    if (d.note) printf("    note: %s\n", d.note.UTF8String);
  }
  return 0;
}

#pragma mark - Sync daemon (main queue only)

static NSString *gConfigPath;
static NSDictionary *gConfig;
static struct timespec gConfigMtime;
static NSArray<BSDisplay *> *gDisplays;
static NSMutableDictionary<NSString *, NSNumber *> *gKnownMax;  // key -> DDC max, for monitors that answered
static NSMutableSet<NSString *> *gNoDDC;                         // keys that didn't answer DDC/CI
static NSMutableDictionary<NSString *, NSData *> *gOrigGamma;    // key -> gamma table before we dimmed it
static BOOL gTouchedGamma = NO;
static NSString *gOnlineSig;
static float gLastLevel = -1;
static BOOL gAsleep = NO;
static int gRescanGen = 0;
static dispatch_source_t gFastTimer;
static int gPollMs = 0;

static NSDictionary *configFor(BSDisplay *d) {
  NSDictionary *all = gConfig[@"displays"];
  NSDictionary *c = [all isKindOfClass:NSDictionary.class] ? all[d.key] : nil;
  return [c isKindOfClass:NSDictionary.class] ? c : @{};
}

static BOOL syncEnabled(BSDisplay *d) {
  id v = configFor(d)[@"enabled"];
  return ![v isKindOfClass:NSNumber.class] || [v boolValue];
}

static double targetPercent(BSDisplay *d, float level) {
  NSDictionary *c = configFor(d);
  double mn = clampd(numOr(c[@"min"], 0), 0, 100);
  double mx = clampd(numOr(c[@"max"], 100), 0, 100);
  return mn + (mx - mn) * clampd(level, 0, 1);
}

static NSString *describe(BSDisplay *d) {
  switch (d->method) {
    case BSMethodDDC: return [NSString stringWithFormat:@"DDC/CI (range 0-%d)", d->ddcMax];
    case BSMethodApple: return @"Apple display";
    case BSMethodSoftware: return [NSString stringWithFormat:@"software dimming (%@)", d.note];
    default: return [NSString stringWithFormat:@"can't control brightness: %@", d.reason];
  }
}

#pragma mark Software dimming
// Scales the screen's gamma table. macOS drops it as soon as this process exits,
// so a crash or `bsync stop` never leaves a screen dimmed.

static NSData *originalGamma(BSDisplay *d) {
  NSData *t = gOrigGamma[d.key];
  if (t) return t;
  uint32_t cap = CGDisplayGammaTableCapacity(d->displayID);
  if (cap == 0) return nil;
  if (cap > 4096) cap = 4096;
  CGGammaValue *buf = calloc(cap * 3, sizeof(CGGammaValue));
  uint32_t n = 0;
  if (CGGetDisplayTransferByTable(d->displayID, cap, buf, buf + cap, buf + 2 * cap, &n) == kCGErrorSuccess && n > 0) {
    NSMutableData *m = [NSMutableData dataWithLength:sizeof(CGGammaValue) * n * 3];
    CGGammaValue *q = m.mutableBytes;
    memcpy(q, buf, n * sizeof(CGGammaValue));
    memcpy(q + n, buf + cap, n * sizeof(CGGammaValue));
    memcpy(q + 2 * n, buf + 2 * cap, n * sizeof(CGGammaValue));
    gOrigGamma[d.key] = t = m;
  }
  free(buf);
  return t;
}

// 0..1000 -> gamma scale. Scaling the (gamma-encoded) table by f dims light output by
// about f^2.2, so take the 2.2th root to make "40%" look like a 40% backlight.
// Floor at 5% so the screen never goes black.
static double gammaFactor(int v) { return pow(fmax(v / 1000.0, 0.05), 1 / 2.2); }

static BOOL applyGamma(BSDisplay *d, double factor) {
  NSData *t = originalGamma(d);
  if (!t) return NO;
  uint32_t n = (uint32_t)(t.length / sizeof(CGGammaValue) / 3);
  const CGGammaValue *o = t.bytes;
  CGGammaValue *s = malloc(sizeof(CGGammaValue) * n * 3);
  for (uint32_t i = 0; i < n * 3; i++) s[i] = o[i] * (CGGammaValue)factor;
  CGError err = CGSetDisplayTransferByTable(d->displayID, n, s, s + n, s + 2 * n);
  free(s);
  if (err == kCGErrorSuccess) gTouchedGamma = YES;
  return err == kCGErrorSuccess;
}

static void undim(BSDisplay *d) {
  if (d->method == BSMethodSoftware && d->lastSent >= 0) applyGamma(d, 1.0);
  d->lastSent = -1;
}

// macOS resets gamma on some events (color profile changes, some wakes); put the dimming back.
static void reassertGamma(void) {
  for (BSDisplay *d in gDisplays) {
    if (d->method != BSMethodSoftware || d->lastSent < 0 || !syncEnabled(d)) continue;
    NSData *t = gOrigGamma[d.key];
    if (!t) continue;
    uint32_t n = (uint32_t)(t.length / sizeof(CGGammaValue) / 3), got = 0;
    CGGammaValue *cur = calloc(n * 3, sizeof(CGGammaValue));
    if (CGGetDisplayTransferByTable(d->displayID, n, cur, cur + n, cur + 2 * n, &got) == kCGErrorSuccess && got == n) {
      double want = ((const CGGammaValue *)t.bytes)[n - 1] * gammaFactor(d->lastSent);
      if (fabs(cur[n - 1] - want) > 0.01) {
        if (gVerbose) logmsg(@"%@: software dimming was reset by macOS — reapplying", d.name);
        applyGamma(d, gammaFactor(d->lastSent));
      }
    }
    free(cur);
  }
}

#pragma mark Writing

static void pump(BSDisplay *d) {
  if (!d->ready || d->busy || d->pendingPct < 0) return;
  double pct = d->pendingPct;
  d->pendingPct = -1;
  int v = [d deviceValueForPercent:pct];
  if (v == d->lastSent) return;
  if (gVerbose) logmsg(@"%@ -> %.0f%%", d.name, pct);

  if (d->method == BSMethodSoftware) {  // instant, no hardware round trip
    if (applyGamma(d, gammaFactor(v))) {
      d->lastSent = v;
      d->failures = 0;
    } else if (d->failures++ == 0) {
      logmsg(@"%@: could not apply software dimming", d.name);
    }
    return;
  }

  d->busy = YES;
  dispatch_async(d->queue, ^{
    BOOL ok = [d writeDeviceValue:v];
    usleep(15000);  // breathing room so the monitor's DDC controller doesn't get flooded
    dispatch_async(dispatch_get_main_queue(), ^{
      d->busy = NO;
      if (ok) {
        if (d->failures) logmsg(@"%@: brightness control working again", d.name);
        d->lastSent = v;
        d->failures = 0;
      } else {
        d->lastSent = -1;
        if (d->failures++ == 0) logmsg(@"%@: monitor did not accept the brightness command", d.name);
      }
      pump(d);
    });
  });
}

static void applyLevel(float level, BOOL force) {
  for (BSDisplay *d in gDisplays) {
    if (d->builtin || d->method == BSMethodNone) continue;
    if (!syncEnabled(d)) {
      if (d->method == BSMethodSoftware && d->lastSent >= 0) undim(d);
      continue;
    }
    if (force) d->lastSent = -1;
    d->pendingPct = targetPercent(d, level);
    pump(d);
  }
}

#pragma mark Discovery

static void becameDDC(BSDisplay *d, uint16_t max) {
  d->method = BSMethodDDC;
  d->ddcUnverified = NO;
  d->fellBack = NO;
  d.note = nil;
  d->ddcMax = max > 0 ? max : 100;
  gKnownMax[d.key] = @(d->ddcMax);
  [gNoDDC removeObject:d.key];
}

// A monitor that was slow to answer (e.g. still waking up) shouldn't be stuck on
// software dimming: retry DDC a couple of times.
static void scheduleRetry(BSDisplay *d, int seconds) {
  if (seconds > 120) return;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    if (![gDisplays containsObject:d] || !d->fellBack) return;
    dispatch_async(d->queue, ^{
      uint16_t cur = 0, max = 0;
      BOOL ok = ddcRead(d->av, kVCPBrightness, &cur, &max);
      dispatch_async(dispatch_get_main_queue(), ^{
        if (![gDisplays containsObject:d] || !d->fellBack) return;
        if (!ok) {
          scheduleRetry(d, seconds * 6);
          return;
        }
        logmsg(@"%@ answers DDC/CI now — switching from software dimming", d.name);
        undim(d);
        becameDDC(d, max);
        if (gLastLevel >= 0 && syncEnabled(d)) d->pendingPct = targetPercent(d, gLastLevel);
        pump(d);
      });
    });
  });
}

static void fallBack(BSDisplay *d) {
  [gNoDDC addObject:d.key];
  useSoftware(d, kNoteNoAnswer);
  d->fellBack = d->method == BSMethodSoftware;
  if (d->fellBack) scheduleRetry(d, 10);
}

// Ask the monitor for its brightness range. Monitors answer; most TVs don't, and get software dimming.
static void probe(BSDisplay *d, BOOL isNew) {
  dispatch_async(d->queue, ^{
    uint16_t cur = 0, max = 0;
    BOOL ok = ddcRead(d->av, kVCPBrightness, &cur, &max);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (ok) becameDDC(d, max);
      else if (d->ddcUnverified) fallBack(d);
      else d->ddcMax = 100;  // DDC forced in config: write blind
      if (![gDisplays containsObject:d]) return;
      if (isNew) logmsg(@"Found %@ — %@", d.name, describe(d));
      d->ready = YES;
      pump(d);
    });
  });
}

static NSString *onlineSignature(void) {
  CGDirectDisplayID ids[32];
  uint32_t n = 0;
  CGGetOnlineDisplayList(32, ids, &n);
  NSMutableArray *parts = [NSMutableArray array];
  for (uint32_t i = 0; i < n; i++) [parts addObject:@(ids[i])];
  [parts sortUsingSelector:@selector(compare:)];
  return [parts componentsJoinedByString:@","];
}

static void rescan(NSString *reason) {
  NSArray<BSDisplay *> *old = gDisplays ?: @[];
  NSArray<BSDisplay *> *fresh = scanDisplays(gConfig);
  gOnlineSig = onlineSignature();

  NSMutableDictionary<NSString *, BSDisplay *> *oldByKey = [NSMutableDictionary dictionary];
  for (BSDisplay *d in old) oldByKey[d.key] = d;
  NSMutableSet *newKeys = [NSMutableSet set];
  for (BSDisplay *d in fresh) [newKeys addObject:d.key];
  for (BSDisplay *d in old) {
    if (![newKeys containsObject:d.key]) logmsg(@"Disconnected: %@", d.name);
  }
  if (reason && gVerbose) logmsg(@"Rescanning displays (%@)", reason);

  NSMutableArray<BSDisplay *> *toProbe = [NSMutableArray array];
  for (BSDisplay *d in fresh) {
    BSDisplay *prev = oldByKey[d.key];
    BOOL isNew = prev == nil;
    if (d->builtin) {
      if (isNew) logmsg(@"Built-in display: %@", d.name);
      continue;
    }
    // Use what we already learned about this screen instead of asking it again.
    if (d->method == BSMethodDDC && gKnownMax[d.key]) {
      becameDDC(d, gKnownMax[d.key].unsignedShortValue);
    } else if (d->method == BSMethodDDC && d->ddcUnverified && [gNoDDC containsObject:d.key]) {
      fallBack(d);
    }
    // Leaving software dimming (e.g. method changed in config): restore the normal picture.
    if (prev && prev->method == BSMethodSoftware && prev->lastSent >= 0 && d->method != BSMethodSoftware) undim(prev);

    if (d->method == BSMethodNone) {
      if (isNew) logmsg(@"Found %@ — %@", d.name, describe(d));
    } else if (d->method == BSMethodDDC && (d->ddcUnverified || !gKnownMax[d.key])) {
      [toProbe addObject:d];
    } else {
      if (isNew) logmsg(@"Found %@ — %@", d.name, describe(d));
      d->ready = YES;
    }
  }
  gDisplays = fresh;
  for (BSDisplay *d in toProbe) probe(d, oldByKey[d.key] == nil);

  if (!builtinOf(fresh)) {
    gLastLevel = -1;
    if (builtinOf(old) || !old.count) logmsg(@"Built-in display is not active (lid closed?) — waiting");
  } else if (gLastLevel >= 0) {
    applyLevel(gLastLevel, YES);
  }
}

static void scheduleRescan(NSString *reason, double delay) {
  int gen = ++gRescanGen;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    if (gen == gRescanGen) rescan(reason);
  });
}

static void reconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *ctx) {
  if (flags & kCGDisplayBeginConfigurationFlag) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    scheduleRescan(@"display configuration changed", 1.0);
  });
}

#pragma mark Loop

static void tick(void) {
  BSDisplay *b = builtinOf(gDisplays);
  if (!b) return;
  if (CGDisplayIsAsleep(b->displayID)) {
    gAsleep = YES;
    return;
  }
  if (gAsleep) {
    gAsleep = NO;
    logmsg(@"Displays woke up — resyncing");
    scheduleRescan(@"wake", 2.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      if (gLastLevel >= 0) applyLevel(gLastLevel, YES);
    });
  }
  float level = 0;
  if (!pDSGetBrightness || pDSGetBrightness(b->displayID, &level) != 0) return;
  if (gLastLevel >= 0 && fabsf(level - gLastLevel) < 0.0005f) return;
  if (gVerbose) logmsg(@"Built-in brightness %.0f%%", level * 100);
  BOOL first = gLastLevel < 0;
  gLastLevel = level;
  applyLevel(level, first);
}

static void setPollInterval(int ms) {
  ms = (int)clampd(ms, 30, 2000);
  if (ms == gPollMs) return;
  gPollMs = ms;
  dispatch_source_set_timer(gFastTimer, dispatch_time(DISPATCH_TIME_NOW, 0), (uint64_t)ms * NSEC_PER_MSEC,
                            10 * NSEC_PER_MSEC);
}

static BOOL methodsChanged(NSDictionary *a, NSDictionary *b) {
  for (BSDisplay *d in gDisplays) {
    if (![configuredMethod(a, d.key) isEqualToString:configuredMethod(b, d.key)]) return YES;
  }
  return NO;
}

static void loadConfig(BOOL initial) {
  if (!gConfigPath) return;
  NSDictionary *prev = gConfig ?: @{};
  struct stat st;
  if (stat(gConfigPath.fileSystemRepresentation, &st) != 0) {
    if (!initial && gConfig.count) logmsg(@"Config file removed — using defaults");
    if (!initial && !gConfig.count) return;
    gConfig = @{};
    gConfigMtime = (struct timespec){0, 0};
  } else {
    if (!initial && st.st_mtimespec.tv_sec == gConfigMtime.tv_sec && st.st_mtimespec.tv_nsec == gConfigMtime.tv_nsec)
      return;
    gConfigMtime = st.st_mtimespec;
    NSData *data = [NSData dataWithContentsOfFile:gConfigPath];
    id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![obj isKindOfClass:NSDictionary.class]) {
      logmsg(@"Config file %@ is not valid JSON — keeping previous settings", gConfigPath);
      if (!gConfig) gConfig = @{};
      return;
    }
    gConfig = obj;
    if (!initial) logmsg(@"Config reloaded");
  }
  setPollInterval((int)numOr(gConfig[@"pollMs"], 100));
  if (initial) return;
  if (methodsChanged(prev, gConfig)) rescan(@"control method changed");
  else if (gLastLevel >= 0) applyLevel(gLastLevel, NO);
}

static int cmdRun(NSString *configPath) {
  gConfigPath = configPath;
  gKnownMax = [NSMutableDictionary dictionary];
  gNoDDC = [NSMutableSet set];
  gOrigGamma = [NSMutableDictionary dictionary];
  logmsg(@"bsync %s started (pid %d)", BSYNC_VERSION, getpid());
  if (!pDSGetBrightness) logmsg(@"WARNING: DisplayServices is unavailable — can't read the built-in brightness");
  if (!pAVCreate) logmsg(@"WARNING: IOAVService is unavailable — DDC/CI monitors can't be controlled on this Mac");

  gFastTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(gFastTimer, ^{ tick(); });
  loadConfig(YES);
  rescan(nil);
  dispatch_resume(gFastTimer);

  // Slow housekeeping: config changes, hot-plug the callback might miss, gamma resets.
  dispatch_source_t slow = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(slow, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC,
                            500 * NSEC_PER_MSEC);
  dispatch_source_set_event_handler(slow, ^{
    loadConfig(NO);
    if (![onlineSignature() isEqualToString:gOnlineSig]) scheduleRescan(@"display list changed", 0.5);
    else if (!gAsleep) reassertGamma();
  });
  dispatch_resume(slow);

  CGDisplayRegisterReconfigurationCallback(reconfigCallback, NULL);

  signal(SIGTERM, SIG_IGN);
  signal(SIGINT, SIG_IGN);
  void (^quit)(void) = ^{
    if (gTouchedGamma) CGDisplayRestoreColorSyncSettings();
    logmsg(@"bsync stopped");
    exit(0);
  };
  dispatch_source_t term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
  dispatch_source_t intr = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(term, quit);
  dispatch_source_set_event_handler(intr, quit);
  dispatch_resume(term);
  dispatch_resume(intr);

  // `bsync config` sends SIGHUP so changes apply immediately.
  signal(SIGHUP, SIG_IGN);
  dispatch_source_t hup = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGHUP, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(hup, ^{ loadConfig(NO); });
  dispatch_resume(hup);

  CFRunLoopRun();  // services both the main dispatch queue and CoreGraphics callbacks
  return 0;
}

#pragma mark - main

static void usage(void) {
  fprintf(stderr,
          "bsync-helper %s\n"
          "usage: bsync-helper list | get | set <id|key|all> <0-100> | run [--verbose] | debug | version\n"
          "       [--config <path>]\n",
          BSYNC_VERSION);
}

int main(int argc, const char *argv[]) {
  @autoreleasepool {
    loadSymbols();
    NSMutableArray<NSString *> *pos = [NSMutableArray array];
    NSString *configPath = nil;
    for (int i = 1; i < argc; i++) {
      if (!strcmp(argv[i], "--verbose") || !strcmp(argv[i], "-v")) gVerbose = YES;
      else if (!strcmp(argv[i], "--config") && i + 1 < argc) configPath = @(argv[++i]);
      else [pos addObject:@(argv[i])];
    }
    NSString *cmd = pos.firstObject;
    if ([cmd isEqualToString:@"list"]) return cmdList(readConfig(configPath));
    if ([cmd isEqualToString:@"get"]) return cmdGet();
    if ([cmd isEqualToString:@"debug"]) return cmdDebug(readConfig(configPath));
    if ([cmd isEqualToString:@"run"]) return cmdRun(configPath);
    if ([cmd isEqualToString:@"set"] && pos.count == 3) return cmdSet(pos[1], pos[2], readConfig(configPath));
    if ([cmd isEqualToString:@"version"]) {
      printf("%s\n", BSYNC_VERSION);
      return 0;
    }
    usage();
    return 2;
  }
}
