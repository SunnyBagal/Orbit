// Orbit test harness only. Required link dependency, loaded before any probe entry point.
#import <AppKit/AppKit.h>
#define ORBIT_EMBEDDED_MUTE 1
#import "orbit-probe-mute.m"
#import <objc/runtime.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdatomic.h>
#import <limits.h>
#import <errno.h>
#import <string.h>
#import <stdlib.h>
#import <libproc.h>
#import <spawn.h>
#import <sys/file.h>

static BOOL ready;
static atomic_uint orders, refused, opens;
static IMP namedBoard;
static void stop(void) __attribute__((noreturn));
static void stop(void) { _exit(125); }

// The journal is private to one launch. Register before any probe code runs,
// including a child with a different process group or redirected standard error.
static int journal(void) {
    const char *path=getenv("ORBIT_PROCESS_JOURNAL");
    if (!path) stop();
    int fd=open(path,O_RDWR|O_APPEND|O_CLOEXEC|O_NOFOLLOW);
    if (fd<0 || flock(fd,LOCK_EX)) stop();
    return fd;
}
static void registerProcess(pid_t pid) {
    if (pid<=1) stop();
    struct proc_bsdinfo info={0};
    if (proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&info,sizeof(info))!=sizeof(info)) {
        if (pid==getpid()) stop();
        return; // Already exited, or the child will register itself.
    }
    if (pid!=getpid() && info.pbi_ppid!=getpid()) return;
    int fd=journal();
    char state;
    if (pread(fd,&state,1,0)!=1 || state!='+' ||
        dprintf(fd,"P %s %d %llu %llu\n",getenv("ORBIT_GUARD_TOKEN"),pid,
                (unsigned long long)info.pbi_start_tvsec,(unsigned long long)info.pbi_start_tvusec)<0 ||
        close(fd)) stop();
}
static void denied(const char *route) {
    int fd=journal();
    if (dprintf(fd,"D %s %d %s\n",getenv("ORBIT_GUARD_TOKEN"),getpid(),route)<0 || close(fd)) stop();
    fprintf(stderr,"ORBIT-DENY %s\n",route);
}
// Record the child at launch as well as at guard initialization. This covers
// a parent that returns before its child has even finished loading dyld.
static int trackedSpawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                        const posix_spawnattr_t *attr, char *const argv[], char *const envp[]) {
    pid_t child=0;
    int result=posix_spawn(&child,path,actions,attr,argv,envp);
    if (pid) *pid=child;
    if (!result && ready) registerProcess(child);
    return result;
}
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } spawnPair =
    { (const void *)&trackedSpawn, (const void *)&posix_spawn };
// Refuse input at the process boundary. Do not create an event, install a
// tap, check TCC, or forward a request to the foreground application.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void denyInput(void) __attribute__((noreturn));
static void denyInput(void) { denied("external-input"); stop(); }
static void denyPost(CGEventTapLocation tap, CGEventRef event) { denyInput(); }
#define BLOCK_INPUT(name) { (const void *)&denyInput, (const void *)&name }
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } inputPairs[] = {
    { (const void *)&denyPost, (const void *)&CGEventPost },
    BLOCK_INPUT(CGEventPostToPid), BLOCK_INPUT(CGEventPostToPSN), BLOCK_INPUT(CGEventTapPostEvent),
    BLOCK_INPUT(CGEventTapCreate), BLOCK_INPUT(CGEventTapCreateForPid), BLOCK_INPUT(CGEventTapCreateForPSN),
    BLOCK_INPUT(CGEventTapEnable), BLOCK_INPUT(CGPostKeyboardEvent), BLOCK_INPUT(CGPostMouseEvent),
    BLOCK_INPUT(CGPostScrollWheelEvent), BLOCK_INPUT(CGWarpMouseCursorPosition),
    BLOCK_INPUT(CGDisplayMoveCursorToPoint), BLOCK_INPUT(CGAssociateMouseAndMouseCursorPosition),
    BLOCK_INPUT(AXUIElementPerformAction), BLOCK_INPUT(AXUIElementPostKeyboardEvent),
    BLOCK_INPUT(AXUIElementSetAttributeValue)
};
#undef BLOCK_INPUT
#pragma clang diagnostic pop
// Validate the executable's actual bindings before exercising an inert null event.
// An absent interposition must never fall through to the system.
int orbit_test_input(const void *const *bindings,size_t count) {
    if (count!=sizeof(inputPairs)/sizeof(inputPairs[0])) return 70;
    for (size_t i=0;i<count;i++) if (bindings[i]!=inputPairs[i].replacement) return 71;
    ((void(*)(CGEventTapLocation,CGEventRef))bindings[0])(kCGHIDEventTap,NULL);
    return 72;
}
static Method requireMethod(Class cls, SEL sel) {
    Method m = class_getInstanceMethod(cls,sel);
    if (!m) stop();
    return m;
}
static void hook(Class cls, SEL sel, id block) {
    Method m = requireMethod(cls,sel);
    class_replaceMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(m));
}
// An unhandled presentation request fails the probe rather than saying the user cancelled.
static void reject(id receiver, SEL sel, ...) {
    denied(sel_getName(sel));
    stop();
}
static void prohibit(Class cls, NSArray<NSString *> *names) {
    for (NSString *name in names) {
        SEL s = NSSelectorFromString(name);
        Method m = class_getInstanceMethod(cls,s);
        if (m) class_replaceMethod(cls,s,(IMP)reject,method_getTypeEncoding(m));
    }
}
// The guard's own lowering operations must not replace a caller's request.
// The association dies with the window and never keeps it alive.
static char requestedLevelKey, alphaKey, mouseKey, shadowKey, keyRequest, mainRequest;
static IMP nativeSetLevel, nativeAlpha, nativeIgnores, nativeShadow;
static _Thread_local unsigned applyingGuard;
static atomic_uint activationRequests, presentationRequests;
// Fixed operation names and scalar arguments only. Never record URLs, keys,
// window titles, preference values or clipboard contents.
static void request(const char *operation, long value) {
    if (ready && !applyingGuard && dprintf(soundFD,"ORBIT-REQUEST %s %ld\n",operation,value)<0) stop();
}
static void remember(NSWindow *w, const void *key, NSNumber *value) {
    if (!applyingGuard) objc_setAssociatedObject(w,key,value,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
// Save the native initial state before the first lowering operation, including
// borderless windows whose AppKit defaults can differ from titled ones.
static void rememberDefaults(NSWindow *w) {
    if (!objc_getAssociatedObject(w,&requestedLevelKey)) remember(w,&requestedLevelKey,@(w.level));
    if (!objc_getAssociatedObject(w,&alphaKey)) remember(w,&alphaKey,@(w.alphaValue));
    if (!objc_getAssociatedObject(w,&mouseKey)) remember(w,&mouseKey,@(w.ignoresMouseEvents));
    if (!objc_getAssociatedObject(w,&shadowKey)) remember(w,&shadowKey,@(w.hasShadow));
}
double orbit_requested_alpha(const void *window) {
    NSNumber *v=objc_getAssociatedObject((id)window,&alphaKey);
    return v ? v.doubleValue : [(NSWindow *)window alphaValue];
}
int orbit_requested_flags(const void *window) {
    NSWindow *w=(NSWindow *)window;
    NSNumber *mouse=objc_getAssociatedObject(w,&mouseKey), *shadow=objc_getAssociatedObject(w,&shadowKey);
    return ((mouse ? mouse.boolValue : w.ignoresMouseEvents) ? 1 : 0)
        | ((shadow ? shadow.boolValue : w.hasShadow) ? 2 : 0)
        | (objc_getAssociatedObject(w,&keyRequest) ? 4 : 0)
        | (objc_getAssociatedObject(w,&mainRequest) ? 8 : 0);
}
unsigned orbit_presentation_requests(void) { return atomic_load(&presentationRequests); }
unsigned orbit_activation_requests(void) { return atomic_load(&activationRequests); }
NSInteger orbit_requested_window_level(const void *window) {
    NSNumber *value = objc_getAssociatedObject((id)window, &requestedLevelKey);
    return value ? value.integerValue : NSIntegerMin;
}
static void lower(NSWindow *w, NSInteger requested) {
    // Keep the status strip below Classic's content panels even when both are hidden.
    NSInteger safe = requested == NSStatusWindowLevel ? NSNormalWindowLevel-2 : MIN(requested,NSNormalWindowLevel-1);
    ((void(*)(id,SEL,NSInteger))nativeSetLevel)(w,@selector(setLevel:),safe);
}
static BOOL seal(NSWindow *w) {
    // A receiver that cannot be protected must never reach AppKit's ordering IMP.
    if (![w isKindOfClass:NSWindow.class]) { refused++; return NO; }
    rememberDefaults(w);
    applyingGuard++;
    if (w.level >= NSNormalWindowLevel) lower(w,NSNormalWindowLevel-1);
    ((void(*)(id,SEL,CGFloat))nativeAlpha)(w,@selector(setAlphaValue:),0);
    ((void(*)(id,SEL,BOOL))nativeIgnores)(w,@selector(setIgnoresMouseEvents:),YES);
    ((void(*)(id,SEL,BOOL))nativeShadow)(w,@selector(setHasShadow:),NO);
    applyingGuard--;
    if (w.level >= NSNormalWindowLevel || w.alphaValue != 0 || !w.ignoresMouseEvents || w.hasShadow) stop();
    for (NSWindow *child in w.childWindows) if (!seal(child)) stop();
    orders++;
    return YES;
}
// Give each system board its own token-scoped backing store. Preserve
// caller-created private names, including names exchanged with a child.
static NSString *boardName(NSString *name) {
    if (!name) return nil;
    NSString *kind=nil;
    if ([name isEqual:NSPasteboardNameGeneral] || [name isEqual:@"com.apple.pasteboard.clipboard"]) kind=@"general";
    else if ([name isEqual:NSPasteboardNameFind] || [name isEqual:@"com.apple.pasteboard.find"]) kind=@"find";
    else if ([name isEqual:NSPasteboardNameDrag] || [name isEqual:@"com.apple.pasteboard.drag"]) kind=@"drag";
    else if ([name isEqual:NSPasteboardNameFont] || [name isEqual:@"com.apple.pasteboard.font"]) kind=@"font";
    else if ([name isEqual:NSPasteboardNameRuler] || [name isEqual:@"com.apple.pasteboard.ruler"]) kind=@"ruler";
    if (!kind) return name;
    const char *token=getenv("ORBIT_GUARD_TOKEN");
    if (!token || strlen(token)!=32) stop();
    return [NSString stringWithFormat:@"org.orbit.probe.%s.%@",token,kind];
}
static NSPasteboard *privateBoard(NSString *name) {
    NSString *mapped=boardName(name);
    if (mapped==name) return ((id(*)(id,SEL,id))namedBoard)(NSPasteboard.class,@selector(pasteboardWithName:),name);
    static NSMutableDictionary *boards;
    @synchronized (NSPasteboard.class) {
        if (!boards) boards=[NSMutableDictionary new];
        NSPasteboard *board=boards[mapped];
        if (!board) {
            board=((id(*)(id,SEL,id))namedBoard)(NSPasteboard.class,@selector(pasteboardWithName:),mapped);
            if (!board || ![board.name isEqual:mapped]) stop();
            boards[mapped]=board;
        }
        return board;
    }
}
static OSStatus isolatedCreate(CFStringRef name,PasteboardRef *out) {
    return PasteboardCreate((CFStringRef)boardName((NSString *)name),out);
}
__attribute__((used,section("__DATA,__interpose")))
static const struct { const void *replacement, *original; } boardPair =
    { (const void *)&isolatedCreate, (const void *)&PasteboardCreate };
static BOOL denyURL(id receiver, SEL sel, id url) { opens++; denied("open"); return NO; }
// Only disposable probe UUID domains may reach the preference service.
// Record a claim before opening. Children of this probe share the same journal.
// Never copy values, flush on exit, or override reads, writes or removals.
#import <sys/stat.h>
static NSString *requiredEnv(const char *key) {
    const char *v=getenv(key);
    if (!v || !*v) stop();
    return [NSString stringWithUTF8String:v];
}
static NSString *guardSuite(void) {
    return [@"orbit-guard-check-" stringByAppendingString:requiredEnv("ORBIT_TEST_UUID")];
}
static void claimSuite(NSString *name) {
    NSString *root=requiredEnv("HOME");
    NSString *flag=[root stringByAppendingPathComponent:[@"claims/" stringByAppendingString:name]];
    NSString *journal=[root stringByAppendingPathComponent:@"suites.log"];
    int fd=open(journal.fileSystemRepresentation,O_WRONLY|O_CREAT|O_APPEND|O_NOFOLLOW,0600);
    if (fd<0 || flock(fd,LOCK_EX)) stop();
    struct stat st;
    if (lstat(flag.fileSystemRepresentation,&st)) {
        if (errno!=ENOENT) stop();
        NSString *file=[name stringByAppendingString:@".plist"];
        NSString *real=[requiredEnv("ORBIT_PREF_DIR") stringByAppendingPathComponent:file];
        if (!lstat(real.fileSystemRepresentation,&st) || errno!=ENOENT) stop();
        NSString *before=[NSString stringWithContentsOfFile:requiredEnv("ORBIT_PREF_BASELINE")
            encoding:NSUTF8StringEncoding error:NULL];
        if (!before || [before containsString:[NSString stringWithFormat:@"\n%@\n",file.lowercaseString]]) stop();
        int marker=open(flag.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
        if (marker<0 || close(marker)) stop();
    } else if (!S_ISREG(st.st_mode)) stop();
    if (dprintf(fd,"%d %s\n",getpid(),name.UTF8String)<0 || close(fd)) stop();
}
static NSString *suitePath(NSString *name) {
    if (!name) name=@"orbit-guard-standard";
    if ([name hasPrefix:@"com.apple."] || [name hasPrefix:@"NS"]) return name;
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        pattern=[[NSRegularExpression alloc] initWithPattern:requiredEnv("ORBIT_SUITE_PATTERN") options:0 error:NULL];
        if (!pattern) stop();
    });
    NSRange all=NSMakeRange(0,name.length);
    if (name.length && NSEqualRanges([pattern rangeOfFirstMatchInString:name options:0 range:all],all)) {
        claimSuite(name);
        return name;
    }
    // PID-based, com.*, non-probe and standard suites remain in private storage.
    NSString *base=[requiredEnv("HOME") stringByAppendingPathComponent:@"suites"];
    NSString *prefix=[base stringByAppendingString:@"/"];
    if ([name hasPrefix:prefix]) name=[name substringFromIndex:prefix.length];
    if (!name.length || [name containsString:@"/"] || [name isEqual:@"."] || [name isEqual:@".."]) stop();
    return [base stringByAppendingPathComponent:name];
}

static void preferences(void) {
    Class c=NSUserDefaults.class;
    SEL init=@selector(initWithSuiteName:);
    IMP construct=method_getImplementation(requireMethod(c,init));
    // Pre-create before replacing the getter so initialization cannot recurse into the hook.
    NSUserDefaults *standard=[[NSUserDefaults alloc] initWithSuiteName:suitePath(nil)];
    if (!standard) stop();
    hook(object_getClass(c),@selector(standardUserDefaults),^id(id cls){ return standard; });
    if (NSUserDefaults.standardUserDefaults != standard) stop();
    hook(c,init,^id(id d,NSString *name){ return ((id(*)(id,SEL,id))construct)(d,init,suitePath(name)); });
    for (NSString *selector in @[@"addSuiteNamed:",@"removeSuiteNamed:"]) {
        SEL sel=NSSelectorFromString(selector);
        IMP original=method_getImplementation(requireMethod(c,sel));
        hook(c,sel,^(id d,NSString *name){ ((void(*)(id,SEL,id))original)(d,sel,suitePath(name)); });
    }
    SEL remove=@selector(removePersistentDomainForName:);
    IMP rm=method_getImplementation(requireMethod(c,remove));
    hook(c,remove,^(id d,NSString *name){ ((void(*)(id,SEL,id))rm)(d,remove,suitePath(name)); });
    SEL get=@selector(persistentDomainForName:);
    IMP read=method_getImplementation(requireMethod(c,get));
    hook(c,get,^id(id d,NSString *name){ return ((id(*)(id,SEL,id))read)(d,get,suitePath(name)); });
    SEL set=@selector(setPersistentDomain:forName:);
    IMP write=method_getImplementation(requireMethod(c,set));
    hook(c,set,^(id d,id dict,NSString *name){ ((void(*)(id,SEL,id,id))write)(d,set,dict,suitePath(name)); });
    // Foundation's concrete Process subclass can bypass the base setter.
    // Validate the final command and rewrite just its domain immediately before launch.
    Class taskClass=object_getClass([NSTask new]);
    SEL launch=@selector(launchAndReturnError:);
    IMP start=method_getImplementation(requireMethod(taskClass,launch));
    hook(taskClass,launch,^BOOL(NSTask *task,NSError **error){
        if ([task.executableURL.path isEqual:@"/usr/bin/defaults"]) {
            NSArray *a=task.arguments;
            if (a.count!=5 || ![a[0] isEqual:@"write"] || ![a[1] hasPrefix:@"orbit-panel-background-probe-"]
                || ![a[3] isEqual:@"-string"]) stop();
            NSString *path=suitePath(a[1]);
            task.arguments=@[a[0],path,a[2],a[3],a[4]];
            if (![task.arguments[1] isEqual:path]) stop();
        }
        BOOL launched=((BOOL(*)(id,SEL,NSError **))start)(task,launch,error);
        if (launched) {
            registerProcess(task.processIdentifier);
            if ([task.executableURL.path isEqual:@"/usr/bin/defaults"] &&
                dprintf(soundFD,"ORBIT-DEFAULTS %d\n",task.processIdentifier)<0) stop();
        }
        return launched;
    });
}
static void install(void) {
    preferences();
    const char *path = getenv("TMPDIR");
    if (!path || path[0]!='/') stop();
    NSURL *scratch = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path] isDirectory:YES];
    hook(NSFileManager.class,@selector(temporaryDirectory),^NSURL *(id manager){ return scratch; });
    SEL lookup = @selector(URLForDirectory:inDomain:appropriateForURL:create:error:);
    IMP original = method_getImplementation(requireMethod(NSFileManager.class,lookup));
    hook(NSFileManager.class,lookup,^NSURL *(NSFileManager *manager, NSSearchPathDirectory dir,
                                          NSSearchPathDomainMask mask, NSURL *url, BOOL create, NSError **error){
        if (dir==NSItemReplacementDirectory) {
            NSURL *newURL=[scratch URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
            if (create && ![manager createDirectoryAtURL:newURL withIntermediateDirectories:NO attributes:nil error:error]) return nil;
            return newURL;
        }
        return ((id(*)(id,SEL,NSUInteger,NSUInteger,id,BOOL,NSError **))original)(manager,lookup,dir,mask,url,create,error);
    });
    Class win = NSWindow.class;
    SEL level = @selector(setLevel:);
    nativeSetLevel = method_getImplementation(requireMethod(win,level));
    hook(win,level,^(NSWindow *w,NSInteger requested){
        remember(w,&requestedLevelKey,@(requested));
        lower(w,requested);
    });
    SEL a = @selector(setAlphaValue:), i = @selector(setIgnoresMouseEvents:);
    SEL h = @selector(setHasShadow:);
    nativeAlpha = method_getImplementation(requireMethod(win,a));
    nativeIgnores = method_getImplementation(requireMethod(win,i));
    nativeShadow = method_getImplementation(requireMethod(win,h));
    hook(win,a,^(NSWindow *w, CGFloat value){
        remember(w,&alphaKey,@(value));
        applyingGuard++;
        ((void(*)(id,SEL,CGFloat))nativeAlpha)(w,a,0);
        applyingGuard--;
    });
    hook(win,i,^(NSWindow *w, BOOL value){
        remember(w,&mouseKey,@(value));
        ((void(*)(id,SEL,BOOL))nativeIgnores)(w,i,YES);
    });
    hook(win,h,^(NSWindow *w, BOOL value){
        remember(w,&shadowKey,@(value));
        ((void(*)(id,SEL,BOOL))nativeShadow)(w,h,NO);
    });
    // No front/key operation reaches AppKit. Preserve native visibility and order-out
    // semantics at a real below-normal level. Never fake the level or visibility getters.
    SEL order = @selector(orderWindow:relativeTo:);
    IMP originalOrder = method_getImplementation(requireMethod(win,order));
    void (^place)(NSWindow *,NSWindowOrderingMode) = ^(NSWindow *w,NSWindowOrderingMode mode){
        if (mode!=NSWindowOut && [w isKindOfClass:NSWindow.class]) presentationRequests++;
        if (!seal(w)) return;
        ((void(*)(id,SEL,NSInteger,NSInteger))originalOrder)(w,order,
            mode==NSWindowOut ? NSWindowOut : NSWindowBelow,0);
        if (w.level>=NSNormalWindowLevel || w.alphaValue!=0 || !w.ignoresMouseEvents) stop();
    };
    hook(win,order,^(NSWindow *w, NSWindowOrderingMode mode,NSInteger n){ request("orderWindow",mode); place(w,mode); });
    for (NSString *name in @[@"orderFront:",@"orderBack:",@"makeKeyAndOrderFront:"]) {
        hook(win,NSSelectorFromString(name),^(NSWindow *w,id sender){
            request(name.UTF8String,0);
            if ([name isEqual:@"makeKeyAndOrderFront:"]) remember(w,&keyRequest,@YES);
            place(w,NSWindowBelow);
        });
    }
    hook(win,@selector(orderFrontRegardless),^(NSWindow *w){ request("orderFrontRegardless",0); place(w,NSWindowBelow); });
    SEL child = @selector(addChildWindow:ordered:);
    IMP add = method_getImplementation(requireMethod(win,child));
    hook(win,child,^(NSWindow *w, NSWindow *c, NSWindowOrderingMode order){
        request("addChildWindow",order);
        if (seal(w) && seal(c)) {
            // AppKit copies the already lowered parent level into the child.
            applyingGuard++;
            @try { ((void(*)(id,SEL,id,NSInteger))add)(w,child,c,order); }
            @finally { applyingGuard--; }
            if (!seal(c)) stop();
        }
    });
    hook(win,@selector(makeKeyWindow),^(NSWindow *w){ request("makeKeyWindow",0); remember(w,&keyRequest,@YES); seal(w); });
    hook(win,@selector(makeMainWindow),^(NSWindow *w){ request("makeMainWindow",0); remember(w,&mainRequest,@YES); seal(w); });
    // Start transparent at construction too, before later ordering via controllers.
    SEL init4 = @selector(initWithContentRect:styleMask:backing:defer:);
    SEL init5 = @selector(initWithContentRect:styleMask:backing:defer:screen:);
    IMP ctor4 = method_getImplementation(requireMethod(win,init4));
    IMP ctor5 = method_getImplementation(requireMethod(win,init5));
    hook(win,init4,^id(id w,NSRect r,NSUInteger mask,NSUInteger b,BOOL d){
        id obj = ((id(*)(id,SEL,NSRect,NSUInteger,NSUInteger,BOOL))ctor4)(w,init4,r,mask,b,d);
        if (obj && !seal(obj)) stop();
        return obj;
    });
    hook(win,init5,^id(id w,NSRect r,NSUInteger mask,NSUInteger b,BOOL d,NSScreen *screen){
        id obj = ((id(*)(id,SEL,NSRect,NSUInteger,NSUInteger,BOOL,id))ctor5)(w,init5,r,mask,b,d,screen);
        if (obj && !seal(obj)) stop();
        return obj;
    });
    prohibit(win,@[@"beginSheet:completionHandler:",@"beginCriticalSheet:completionHandler:",
                   @"toggleFullScreen:",@"miniaturize:",@"performMiniaturize:",@"orderFrontStandardAboutPanel:"]);
    prohibit(NSAlert.class,@[@"runModal",@"beginSheetModalForWindow:completionHandler:",
                            @"beginSheetModalForWindow:modalDelegate:didEndSelector:contextInfo:"]);
    prohibit(NSMenu.class,@[@"popUpMenuPositioningItem:atLocation:inView:"]);
    prohibit(object_getClass(NSMenu.class),@[@"popUpContextMenu:withEvent:forView:",
                                              @"popUpContextMenu:withEvent:forView:withFont:"]);
    prohibit(NSPopUpButtonCell.class,@[@"performClickWithFrame:inView:"]);
    prohibit(NSPopUpButton.class,@[@"performClick:"]);
    prohibit(NSPopover.class,@[@"showRelativeToRect:ofView:preferredEdge:",@"showRelativeToToolbarItem:"]);
    prohibit(NSStatusBar.class,@[@"statusItemWithLength:"]);
    for (Class cls in @[NSSavePanel.class,NSOpenPanel.class]) {
        prohibit(cls,@[@"runModal",@"beginWithCompletionHandler:",@"beginSheetModalForWindow:completionHandler:"]);
    }
    prohibit(NSApplication.class,@[@"runModalForWindow:",@"runModalForWindow:relativeToWindow:",
        @"beginModalSessionForWindow:",@"beginSheet:modalForWindow:modalDelegate:didEndSelector:contextInfo:",
        @"orderFrontStandardAboutPanel:",@"orderFrontStandardAboutPanelWithOptions:",@"presentError:"]);
    SEL policy=@selector(setActivationPolicy:);
    IMP applyPolicy=method_getImplementation(requireMethod(NSApplication.class,policy));
    hook(NSApplication.class,policy,^BOOL(NSApplication *app,NSApplicationActivationPolicy requested){
        request("activationPolicy",requested);
        if (requested==NSApplicationActivationPolicyRegular) { activationRequests++; return NO; }
        return ((BOOL(*)(id,SEL,NSInteger))applyPolicy)(app,policy,requested);
    });
    hook(NSApplication.class,@selector(activateIgnoringOtherApps:),^(NSApplication *app,BOOL flag){ request("activateIgnoringOtherApps",flag); activationRequests++; });
    hook(NSApplication.class,NSSelectorFromString(@"activate"),^(NSApplication *app){ request("activate",0); activationRequests++; });
    hook(NSRunningApplication.class,@selector(activateWithOptions:),^BOOL(id app,NSUInteger options){ request("activateWithOptions",options); activationRequests++; return NO; });
    prohibit(NSRunningApplication.class,@[@"terminate",@"forceTerminate",@"hide",@"unhide",@"activateFromApplication:options:"]);
    Class ws = NSWorkspace.class;
    SEL openURL = @selector(openURL:);
    class_replaceMethod(ws,openURL,(IMP)denyURL,method_getTypeEncoding(requireMethod(ws,openURL)));
    unsigned count = 0;
    Method *methods = class_copyMethodList(ws,&count);
    for (unsigned n=0;n<count;n++) {
        SEL selector = method_getName(methods[n]);
        NSString *name = NSStringFromSelector(selector);
        if (selector != openURL && ([name hasPrefix:@"open"] || [name hasPrefix:@"launch"] ||
             [name hasPrefix:@"selectFile"] || [name hasPrefix:@"activateFileViewer"] ||
             [name hasPrefix:@"recycle"] || [name hasPrefix:@"duplicate"] || [name hasPrefix:@"performFileOperation"]))
            prohibit(ws,@[name]);
    }
    free(methods);
    // Mandatory routes must be installed on this SDK. Never silently lose protection.
    for (NSArray *pair in @[
        @[NSMenu.class,@"popUpMenuPositioningItem:atLocation:inView:"],
        @[object_getClass(NSMenu.class),@"popUpContextMenu:withEvent:forView:"],
        @[NSPopover.class,@"showRelativeToRect:ofView:preferredEdge:"],
        @[NSPopover.class,@"showRelativeToToolbarItem:"],
        @[NSWindow.class,@"beginSheet:completionHandler:"],
        @[NSAlert.class,@"runModal"],@[NSAlert.class,@"beginSheetModalForWindow:completionHandler:"],
        @[NSWorkspace.class,@"activateFileViewerSelectingURLs:"],
        @[NSWorkspace.class,@"openApplicationAtURL:configuration:completionHandler:"],
        @[NSWorkspace.class,@"openFile:"],@[NSWorkspace.class,@"openURL:configuration:completionHandler:"]
    ]) {
        if (class_getMethodImplementation(pair[0],NSSelectorFromString(pair[1]))!=(IMP)reject) stop();
    }
    prohibit(NSDocumentController.class,@[@"openDocument:",@"openDocumentWithContentsOfURL:display:completionHandler:"]);
    Class pb = object_getClass(NSPasteboard.class);
    SEL named = @selector(pasteboardWithName:);
    namedBoard = method_getImplementation(requireMethod(pb,named));
    hook(pb,@selector(generalPasteboard),^NSPasteboard *(id c){ return privateBoard(NSPasteboardNameGeneral); });
    hook(pb,named,^NSPasteboard *(id c,NSString *name){
        return privateBoard(name);
    });
}
__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        const char *token = getenv("ORBIT_GUARD_TOKEN"), *lib = getenv("DYLD_INSERT_LIBRARIES");
        const char *canary = getenv("ORBIT_DENIED_FILE");
        Dl_info info;
        if (!token || strlen(token)!=32 || !lib || !canary || !dladdr((void *)start,&info)
            || strcmp(info.dli_fname,lib) || access(canary,F_OK)) stop();
        // File is owned and writable by this user but outside the allowed per-probe directory.
        if (open(canary,O_WRONLY) >= 0 || (errno!=EPERM && errno!=EACCES)) stop();
        registerProcess(getpid());
        installMute();
        install();
        ready=YES;
        fprintf(stderr,"ORBIT-GUARD %s %d\n",token,getpid());
        fflush(stderr);
    }
}
int orbit_guard_ready(void) { return ready && soundFD >= 0; }
void orbit_guard_enter(void) {
    // Child stderr may be /dev/null. Confirm both guard installation and entry in
    // the per-PID mute log before running any Swift probe code.
    if (!orbit_guard_ready() || dprintf(soundFD,"ORBIT-ENTER %s %d isolated=%d\n",
        getenv("ORBIT_GUARD_TOKEN"),getpid(),getenv("ORBIT_A11Y_ISOLATED")!=NULL)<0) stop();
}
void orbit_guard_complete(void) {
    if (!orbit_guard_ready() || dprintf(soundFD,"ORBIT-COMPLETE %s %d\n",
        getenv("ORBIT_GUARD_TOKEN"),getpid())<0) stop();
    const char *parent=getenv("ORBIT_SUPERVISOR_PID");
    if (!parent) stop();
    if (getppid()==atoi(parent))
        fprintf(stderr,"ORBIT-COMPLETE %s %d\n",getenv("ORBIT_GUARD_TOKEN"),getpid());
}
__attribute__((destructor)) static void finish(void) {
    fprintf(stderr,"ORBIT-END %d orders=%u blocked=%u beeps=%u sounds=%u\n",
            getpid(),atomic_load(&orders),atomic_load(&opens),orbit_muted_beep_count(),orbit_muted_sound_count());
}
// Negative controls only. None performs any real input, link or shared-board write.
int orbit_negative_control(const char *mode) {
    @autoreleasepool {
        if (!strcmp(mode,"link")) {
            SEL sel=@selector(openURL:);
            IMP method=class_getMethodImplementation(NSWorkspace.class,sel);
            if (method!=(IMP)denyURL) return 73;
            return ((BOOL(*)(id,SEL,id))method)([NSObject new],sel,nil) ? 74 : 0;
        }
        if (!strcmp(mode,"unset")) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
            NSWindow *w=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,10,10)
                styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
            if (!w || orbit_requested_alpha(w)!=1 || (orbit_requested_flags(w)&1) ||
                w.alphaValue!=0 || !w.ignoresMouseEvents || w.hasShadow) return 75;
            NSWindow *child=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,10,10)
                styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
            child.level=NSStatusWindowLevel;
            [w addChildWindow:child ordered:NSWindowAbove];
            if (orbit_requested_window_level(child)!=NSStatusWindowLevel ||
                child.level>=NSNormalWindowLevel || child.alphaValue!=0) return 88;
            [w removeChildWindow:child];
            w.level=NSStatusWindowLevel;
            child.level=NSStatusWindowLevel+1;
            if (orbit_requested_window_level(w)!=NSStatusWindowLevel ||
                orbit_requested_window_level(child)!=NSStatusWindowLevel+1 ||
                w.level>=child.level || child.level>=NSNormalWindowLevel) return 89;
            // Deliberately make the assertion that the old guard falsely passed.
            if (!(orbit_requested_flags(w)&1)) denied("unset-window-value");
            return 0;
        }
        if (!strcmp(mode,"find") || !strcmp(mode,"drag")) {
            NSString *name=!strcmp(mode,"find") ? NSPasteboardNameFind : NSPasteboardNameDrag;
            NSPasteboard *pb=[NSPasteboard pasteboardWithName:name];
            if ([pb.name isEqual:name] || ![pb.name isEqual:boardName(name)] ||
                [pb.name isEqual:boardName(NSPasteboardNameGeneral)]) return 76;
            [pb releaseGlobally];
            denied(!strcmp(mode,"find") ? "private-find" : "private-drag");
            return 0;
        }
        return 77;
    }
}
// Check both preference routes in a second, independently initialized process.
int orbit_preferences_child(void) {
    orbit_guard_enter();
    @autoreleasepool {
        NSUserDefaults *d=[[NSUserDefaults alloc] initWithSuiteName:guardSuite()];
        return [d boolForKey:@"Synthetic"] &&
            [NSUserDefaults.standardUserDefaults boolForKey:@"OrbitGuardStandardCheck"] ? 0 : 19;
    }
}
// A non-window receiver cannot show pixels, even if guard installation regresses.
// No NSApplication, actual window or workspace is created by these checks.
int orbit_guard_test(void) {
    orbit_guard_enter();
    @autoreleasepool {
        NSObject *tripwire=[NSObject new];
        SEL order=@selector(orderFront:);
        IMP f=class_getMethodImplementation(NSWindow.class,order);
        ((void(*)(id,SEL,id))f)(tripwire,order,nil);
        if (atomic_load(&refused)!=1) return 10;
        SEL child=@selector(addChildWindow:ordered:);
        IMP add=class_getMethodImplementation(NSWindow.class,child);
        ((void(*)(id,SEL,id,NSInteger))add)(tripwire,child,tripwire,NSWindowAbove);
        if (atomic_load(&refused)!=2) return 18;
        SEL link=@selector(openURL:);
        IMP g=class_getMethodImplementation(NSWorkspace.class,link);
        if (g!=(IMP)denyURL) return 11; // Exercised in the silent-child negative control.
        if (strcmp(NSFileManager.defaultManager.temporaryDirectory.path.fileSystemRepresentation,
                   [NSString stringWithUTF8String:getenv("TMPDIR")].stringByStandardizingPath.fileSystemRepresentation)) return 14;
        NSURL *scratchFile = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:@"atomic.txt"];
        NSError *error=nil;
        if (![@"synthetic" writeToURL:scratchFile atomically:YES encoding:NSUTF8StringEncoding error:&error]) {
            fprintf(stderr,"atomic scratch write failed: %ld\n",(long)error.code);
            return 15;
        }
        NSUserDefaults *d=[[NSUserDefaults alloc] initWithSuiteName:guardSuite()];
        [d setBool:YES forKey:@"Synthetic"];
        if (![d synchronize]) return 16;
        NSUserDefaults *standard=NSUserDefaults.standardUserDefaults;
        [standard setBool:YES forKey:@"OrbitGuardStandardCheck"];
        if (![standard synchronize] ||
            ![NSFileManager.defaultManager fileExistsAtPath:[suitePath(nil) stringByAppendingString:@".plist"]]) return 20;
        NSTask *reader=[NSTask new];
        reader.executableURL=[NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.firstObject];
        reader.arguments=@[@"--read-private-defaults"];
        if (![reader launchAndReturnError:&error]) return 21;
        [reader waitUntilExit];
        if (reader.terminationStatus!=0 || reader.terminationReason!=NSTaskTerminationReasonExit) return 22;
        NSPasteboard *safe = privateBoard(NSPasteboardNameGeneral);
        if (NSPasteboard.generalPasteboard != safe || [NSPasteboard pasteboardWithName:NSPasteboardNameGeneral]!=safe) return 12;
        [safe clearContents];
        if (![safe setString:@"synthetic" forType:NSPasteboardTypeString]) return 13;
        [safe releaseGlobally];
        puts("PASS window refused; URL hook installed; general write isolated");
        return 0;
    }
}
