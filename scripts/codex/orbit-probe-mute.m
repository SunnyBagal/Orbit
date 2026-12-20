// Orbit synthetic probes only. No system volume, defaults, device or key-event changes.
// Build as a standalone inserted library, or compile into the linked v2 guard.
#import <AppKit/AppKit.h>
#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <ApplicationServices/ApplicationServices.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <unistd.h>
#import <limits.h>
#import <fcntl.h>
#import <sandbox.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static atomic_uint mutedBeeps, mutedRequests;
static IMP priorUnhandled;
#ifdef ORBIT_EMBEDDED_MUTE
// Some probes discard their children's stderr. Each sandboxed process gets an independent log.
static int soundFD=-1;
#endif
static void muteFail(void) { fputs("ORBIT-MUTE failed\n",stderr); _exit(125); }
unsigned orbit_muted_beep_count(void) { return atomic_load(&mutedBeeps); }
unsigned orbit_muted_sound_count(void) { return atomic_load(&mutedRequests); }
static void blockedSound(const char *source, BOOL beep) {
    unsigned n = atomic_fetch_add(&mutedRequests,1)+1;
    unsigned b = beep ? atomic_fetch_add(&mutedBeeps,1)+1 : 0;
#ifdef ORBIT_EMBEDDED_MUTE
    if (soundFD>=0 && dprintf(soundFD,"ORBIT-SILENT pid=%d event=%u beep=%u source=%s\n",getpid(),n,b,source)<0) muteFail();
#endif
    fprintf(stderr,"ORBIT-SILENT pid=%d event=%u beep=%u source=%s\n",getpid(),n,b,source);
}
static void quietBeep(void) { blockedSound("NSBeep",YES); }
static void quietClassBeep(id obj, SEL cmd) { blockedSound("NSSound.beep",YES); }
static void quietUnhandled(id obj, SEL cmd, SEL event) {
    // Only the terminal AppKit key-down fallback beeps. Preserve the entire responder chain.
    if (event == @selector(keyDown:)) { blockedSound("NSResponder.noResponderFor:keyDown:",YES); return; }
    ((void (*)(id,SEL,SEL))priorUnhandled)(obj,cmd,event);
}
static BOOL quietPlay(id obj, SEL cmd) {
    blockedSound(cmd == @selector(play) ? "NSSound.play" : "NSSound.resume",NO);
    return NO;
}
static BOOL quietSpeech(id obj, SEL cmd, id text) { blockedSound("NSSpeechSynthesizer.start",NO); return NO; }
static BOOL quietSpeechURL(id obj, SEL cmd, id text, id url) { blockedSound("NSSpeechSynthesizer.toURL",NO); return NO; }
static void quietUtterance(id obj, SEL cmd, id utterance) { blockedSound("AVSpeechSynthesizer.speak",NO); }
static void quietAudio(const char *source, SystemSoundID sound) {
    if (sound == kSystemSoundID_UserPreferredAlert) blockedSound("AudioServices.userPreferredAlert",YES);
    else blockedSound(source,NO);
}
static void quietAlert(SystemSoundID sound) { quietAudio("AudioServices.alert",sound); }
static void quietSystem(SystemSoundID sound) { quietAudio("AudioServices.system",sound); }
static void quietAlertDone(SystemSoundID sound, void (^done)(void)) {
    quietAudio("AudioServices.alertWithCompletion",sound);
    if (done) dispatch_async(dispatch_get_main_queue(),done);
}
static void quietSystemDone(SystemSoundID sound, void (^done)(void)) {
    quietAudio("AudioServices.systemWithCompletion",sound);
    if (done) dispatch_async(dispatch_get_main_queue(),done);
}
static OSErr quietString(ConstStr255Param s) { blockedSound("SpeakString",NO); return userCanceledErr; }
static OSErr quietText(SpeechChannel c, const void *s, unsigned long n) { blockedSound("SpeakText",NO); return userCanceledErr; }
static OSErr quietBuffer(SpeechChannel c, const void *s, unsigned long n, SInt32 f) { blockedSound("SpeakBuffer",NO); return userCanceledErr; }
static OSErr quietCF(SpeechChannel c, CFStringRef s, CFDictionaryRef options) { blockedSound("SpeakCFString",NO); return userCanceledErr; }

// Interpose only within this process. No call through to an audible implementation.
#define MUTED_C_ROUTES(X) \
    X(quietBeep,NSBeep) \
    X(quietAlert,AudioServicesPlayAlertSound) \
    X(quietSystem,AudioServicesPlaySystemSound) \
    X(quietAlertDone,AudioServicesPlayAlertSoundWithCompletion) \
    X(quietSystemDone,AudioServicesPlaySystemSoundWithCompletion) \
    X(quietString,SpeakString) X(quietText,SpeakText) X(quietBuffer,SpeakBuffer) X(quietCF,SpeakCFString)
#define MUTE_PAIR(repl,orig) { (const void *)&repl, (const void *)&orig },
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } soundPairs[] = {
    MUTED_C_ROUTES(MUTE_PAIR)
};

static void soundHook(Class cls, SEL sel, IMP imp) {
    Method m = class_getInstanceMethod(cls,sel);
    if (!m) muteFail();
    class_replaceMethod(cls,sel,imp,method_getTypeEncoding(m));
    if (class_getMethodImplementation(cls,sel)!=imp) muteFail();
}
static void installMute(void) {
#ifndef ORBIT_EMBEDDED_MUTE
    // v2 applies these denials in sandbox-exec before the host loads.
    const char *profile = "(version 1)(allow default)"
        "(deny mach-lookup (global-name-regex #\"^com[.]apple[.](audio[.]|speech[.](speechsynthesis|synthesis)|audiohald|coreaudiod|soundboardservices[.])\"))";
    if (sandbox_init(profile,0,NULL)!=0) muteFail();
#endif
#ifdef ORBIT_EMBEDDED_MUTE
    const char *home=getenv("HOME");
    char logPath[PATH_MAX];
    if (!home || *home!='/' || snprintf(logPath,sizeof(logPath),"%s/sound-%d.log",home,getpid()) >= (int)sizeof(logPath)) muteFail();
    soundFD=open(logPath,O_CREAT|O_EXCL|O_WRONLY|O_NOFOLLOW|O_CLOEXEC,0600);
    if (soundFD<0 || dprintf(soundFD,"ORBIT-MUTE ready pid=%d\n",getpid())<0) muteFail();
#endif
    Class soundMeta=object_getClass(NSSound.class);
    SEL beep=sel_registerName("beep");
    // The Swift overlay can import NSBeep as NSSound.beep without an ObjC method.
    if (!class_getInstanceMethod(soundMeta,beep))
        class_addMethod(soundMeta,beep,(IMP)quietClassBeep,"v@:");
    soundHook(soundMeta,beep,(IMP)quietClassBeep);
    priorUnhandled=class_getMethodImplementation(NSResponder.class,@selector(noResponderFor:));
    soundHook(NSResponder.class,@selector(noResponderFor:),(IMP)quietUnhandled);
    soundHook(NSSound.class,@selector(play),(IMP)quietPlay);
    soundHook(NSSound.class,@selector(resume),(IMP)quietPlay);
    soundHook(NSSpeechSynthesizer.class,@selector(startSpeakingString:),(IMP)quietSpeech);
    soundHook(NSSpeechSynthesizer.class,@selector(startSpeakingString:toURL:),(IMP)quietSpeechURL);
    soundHook(AVSpeechSynthesizer.class,@selector(speakUtterance:),(IMP)quietUtterance);
    fprintf(stderr,"ORBIT-MUTE ready pid=%d\n",getpid());
}
#ifndef ORBIT_EMBEDDED_MUTE
__attribute__((constructor)) static void startMute(void) { @autoreleasepool { installMute(); } }
#endif

// Self-test receives the executable's actual dyld bindings. An unexpected target
// always goes to an inert counter. No test can fall through to the real sound API.
static unsigned finalSoundCalls;
static void inertFinalSound(void) { finalSoundCalls++; }
#define SAFE_CALL(binding,expected,args) do { \
    if ((const void *)(binding) != (const void *)&expected) inertFinalSound(); \
    else ((__typeof__(&expected))(binding))args; \
} while(0)
#define SAFE_METHOD(cls,sel,expected,args) do { \
    IMP target=class_getMethodImplementation(cls,sel); \
    SAFE_CALL(target,expected,args); \
} while(0)
int orbit_mute_test(const void *const *bindings, size_t count) {
    if (count!=9) return 41;
    unsigned before=orbit_muted_sound_count(), beeps=orbit_muted_beep_count();
    finalSoundCalls=0;
    SAFE_CALL(NULL,quietBeep,());
    if (finalSoundCalls!=1 || before!=orbit_muted_sound_count()) return 42;
    finalSoundCalls=0;
    SAFE_CALL(bindings[0],quietBeep,());
    SAFE_CALL(bindings[1],quietAlert,(0));
    SAFE_CALL(bindings[1],quietAlert,(kSystemSoundID_UserPreferredAlert));
    SAFE_CALL(bindings[2],quietSystem,(0));
    SAFE_CALL(bindings[3],quietAlertDone,(0,nil));
    SAFE_CALL(bindings[4],quietSystemDone,(0,nil));
    SAFE_CALL(bindings[5],quietString,(NULL));
    SAFE_CALL(bindings[6],quietText,(NULL,NULL,0));
    SAFE_CALL(bindings[7],quietBuffer,(NULL,NULL,0,0));
    SAFE_CALL(bindings[8],quietCF,(NULL,NULL,NULL));
    SAFE_METHOD(object_getClass(NSSound.class),sel_registerName("beep"),quietClassBeep,(nil,NULL));
    SAFE_METHOD(NSResponder.class,@selector(noResponderFor:),quietUnhandled,(nil,NULL,@selector(keyDown:)));
    SAFE_METHOD(NSSound.class,@selector(play),quietPlay,(nil,@selector(play)));
    SAFE_METHOD(NSSound.class,@selector(resume),quietPlay,(nil,@selector(resume)));
    SAFE_METHOD(NSSpeechSynthesizer.class,@selector(startSpeakingString:),quietSpeech,(nil,NULL,nil));
    SAFE_METHOD(NSSpeechSynthesizer.class,@selector(startSpeakingString:toURL:),quietSpeechURL,(nil,NULL,nil,nil));
    SAFE_METHOD(AVSpeechSynthesizer.class,@selector(speakUtterance:),quietUtterance,(nil,NULL,nil));
    unsigned n=orbit_muted_sound_count()-before, b=orbit_muted_beep_count()-beeps;
    fprintf(stderr,"ORBIT-MUTE test requests=%u beeps=%u final=%u control=1\n",n,b,finalSoundCalls);
    return n==17 && b==4 && !finalSoundCalls ? 0 : 43;
}
#pragma clang diagnostic pop
