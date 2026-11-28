#import <AVFAudio/AVAudioSession.h>
#import <CoreAudioTypes/CoreAudioTypes.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <os/log.h>
#include <string.h>
#include <sys/utsname.h>

typedef BOOL (*Activation)(AVAudioSession *, SEL, BOOL, AVAudioSessionSetActiveOptions, NSError **);
typedef BOOL (*SetCategory)(AVAudioSession *, SEL, AVAudioSessionCategory, AVAudioSessionMode,
                            AVAudioSessionRouteSharingPolicy, AVAudioSessionCategoryOptions, NSError **);
static Activation original;
static SetCategory originalCategory;
static char savedModeKey;
static BOOL inSettings;
static const NSInteger notRoutable = 561145203; /* '!res' */

/* ADAM handles diagnostic copies of buffers, not the speech input itself.
 * Keep its setup, per-buffer analysis and teardown consistently inactive. */
static int skipFormat(id self, SEL cmd, AudioStreamBasicDescription format, unsigned int frames) {
    (void)self; (void)cmd; (void)format; (void)frames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        os_log(OS_LOG_DEFAULT, "SpeechRouteSE: ADAM format skipped");
    });
    return 0;
}

static int skipAnalysis(id self, SEL cmd, AudioBufferList buffers, unsigned int frames,
                        const AudioTimeStamp *timestamp, bool shouldAnalyze) {
    (void)self; (void)cmd; (void)buffers; (void)frames; (void)timestamp; (void)shouldAnalyze;
    return 0;
}

static int skipReset(id self, SEL cmd) {
    (void)self; (void)cmd;
    return 0;
}

static BOOL installMetricsWorkaround(void) {
    Class cls = NSClassFromString(@"AVVCMetricsManager");
    const struct { const char *name, *encoding; IMP replacement; } hooks[] = {
        {"setADAMFormat:numFrames:", "i60@0:8{CAStreamBasicDescription=dIIIIIIII}16I56", (IMP)skipFormat},
        {"adamAnalyzeBuffer:numFrames:timeStamp:shouldAnalyze:",
         "i56@0:8{AudioBufferList=I[1{AudioBuffer=II^v}]}16I40r^{AudioTimeStamp=dQdQ{SMPTETime=ssIIIssss}II}44B52",
         (IMP)skipAnalysis},
        {"resetADAM", "i16@0:8", (IMP)skipReset},
    };
    Method methods[sizeof(hooks) / sizeof(hooks[0])];
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        methods[i] = class_getInstanceMethod(cls, sel_registerName(hooks[i].name));
        if (!methods[i] || strcmp(method_getTypeEncoding(methods[i]), hooks[i].encoding)) return NO;
    }
    for (size_t i = 0; i < sizeof(methods) / sizeof(methods[0]); i++) {
        method_setImplementation(methods[i], hooks[i].replacement);
    }
    return YES;
}

static BOOL configure(AVAudioSession *session, SEL cmd, AVAudioSessionCategory category,
                      AVAudioSessionMode mode, AVAudioSessionRouteSharingPolicy policy,
                      AVAudioSessionCategoryOptions options, NSError **outError) {
    NSString *previous = objc_getAssociatedObject(session, &savedModeKey);
    if (previous && [previous isEqualToString:mode] &&
        [category isEqualToString:AVAudioSessionCategoryPlayAndRecord]) {
        BOOL ok = originalCategory(session, cmd, category, AVAudioSessionModeDefault, policy, options, outError);
        os_log(OS_LOG_DEFAULT, "SpeechRouteSE: keep default on reconfigure: %{public}s", ok ? "OK" : "failed");
        return ok;
    }
    return originalCategory(session, cmd, category, mode, policy, options, outError);
}

static void restore(AVAudioSession *session) {
    NSString *previous = objc_getAssociatedObject(session, &savedModeKey);
    if (!previous) return;
    /* A setMode: restore may itself reach the combined category setter. */
    objc_setAssociatedObject(session, &savedModeKey, nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if ([session.mode isEqualToString:AVAudioSessionModeDefault]) {
        NSError *error = nil;
        if (![session setMode:previous error:&error]) {
            objc_setAssociatedObject(session, &savedModeKey, previous, OBJC_ASSOCIATION_COPY_NONATOMIC);
            os_log_error(OS_LOG_DEFAULT, "SpeechRouteSE: restore failed (%{public}ld)", (long)error.code);
        }
    }
}

static BOOL activate(AVAudioSession *session, SEL cmd, BOOL active,
                     AVAudioSessionSetActiveOptions options, NSError **outError) {
    NSError *initial = nil;
    BOOL ok = original(session, cmd, active, options, &initial);
    if (ok && !active) restore(session);
    if (ok || !active || (inSettings && !NSClassFromString(@"CSVTUIAudioRecorder")) ||
        initial.code != notRoutable ||
        ![initial.domain isEqualToString:NSOSStatusErrorDomain]) {
        if (!ok && outError) *outError = initial;
        return ok;
    }

    NSString *mode = session.mode;
    NSString *category = session.category;
    os_log(OS_LOG_DEFAULT, "SpeechRouteSE: !res category=%{public}@ mode=%{public}@", category, mode);
    if ([category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
        ([mode isEqualToString:@"AVAudioSessionModeSpeechRecognition"] ||
         [mode isEqualToString:@"SpeechRecognition"])) {
        NSError *fallback = nil;
        if ([session setMode:AVAudioSessionModeDefault error:&fallback]) {
            objc_setAssociatedObject(session, &savedModeKey, mode, OBJC_ASSOCIATION_COPY_NONATOMIC);
            if (original(session, cmd, active, options, &fallback)) {
                os_log(OS_LOG_DEFAULT, "SpeechRouteSE: default mode activated");
                return YES;
            }
            restore(session);
        }
        os_log_error(OS_LOG_DEFAULT, "SpeechRouteSE: fallback failed (%{public}@/%{public}ld)",
                     fallback.domain, (long)fallback.code);
    }
    if (outError) *outError = initial;
    return NO;
}

__attribute__((constructor))
static void install(void) {
    @autoreleasepool {
        struct utsname device;
        NSProcessInfo *info = NSProcessInfo.processInfo;
        NSOperatingSystemVersion v = info.operatingSystemVersion;
        inSettings = [info.processName isEqualToString:@"Preferences"] &&
            [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.Preferences"];
        if ((!inSettings && ![info.processName isEqualToString:@"corespeechd"]) || v.majorVersion != 16 ||
            v.minorVersion != 1 || uname(&device) || strcmp(device.machine, "iPhone8,4")) return;
        Method method = class_getInstanceMethod(AVAudioSession.class, @selector(setActive:withOptions:error:));
        Method category = class_getInstanceMethod(AVAudioSession.class, @selector(setCategory:mode:routeSharingPolicy:options:error:));
        if (!method || !category) return;
        if (!inSettings && !installMetricsWorkaround()) {
            os_log_error(OS_LOG_DEFAULT, "SpeechRouteSE: 0.4 incompatible metrics methods; no changes");
            return;
        }
        originalCategory = (SetCategory)method_getImplementation(category);
        method_setImplementation(category, (IMP)configure);
        original = (Activation)method_getImplementation(method);
        method_setImplementation(method, (IMP)activate);
        os_log(OS_LOG_DEFAULT, "SpeechRouteSE: 0.4 ready in %{public}@", info.processName);
    }
}
