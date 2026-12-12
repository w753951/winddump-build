// WindDump.mm v3 —— 万得 App 进程内接口探针
// 目标：com.wind.info.iphone (IPhoneWindInfo)
//
// v3: 修 ARC 类型转换（纯 C hook 表 + __bridge 读取），无外部依赖
//
// 输出：/var/mobile/Documents/WindDump/

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <string.h>

#define OUT_DIR   @"/var/mobile/Documents/WindDump"
#define LOG_REQ   @"req.log"
#define LOG_MET   @"methods.log"
#define LOG_CMD   @"cmd.log"
#define LOG_CB    @"callback.log"

static NSMutableArray *gCaptured = nil;
static id gSkyClient = nil;
static BOOL gInstalled = NO;

static IMP orig_doSpeedUp = NULL, orig_doSpeedUpData = NULL, orig_resetParam = NULL;
static IMP orig_SendSky = NULL, orig_postMsg = NULL;
static IMP orig_subscribe2 = NULL, orig_subscribe1 = NULL, orig_unsub = NULL;
static IMP orig_subMarket = NULL, orig_subRankReq = NULL;

/* ---------------- 纯 C 的 hook 表（避开 ARC 对 IMP/void* 的转换限制） ---------------- */

#define MAX_HOOKS 128
typedef struct {
    char cls[64];
    char sel[96];
    IMP  imp;
} HookEntry;

static HookEntry gHooks[MAX_HOOKS];
static int gHookCount = 0;

static void hookTablePut(const char *cls, const char *sel, IMP imp) {
    if (gHookCount >= MAX_HOOKS) return;
    for (int i = 0; i < gHookCount; i++) {
        if (strcmp(gHooks[i].cls, cls) == 0 && strcmp(gHooks[i].sel, sel) == 0) {
            gHooks[i].imp = imp;
            return;
        }
    }
    strncpy(gHooks[gHookCount].cls, cls, sizeof(gHooks[0].cls) - 1);
    strncpy(gHooks[gHookCount].sel, sel, sizeof(gHooks[0].sel) - 1);
    gHooks[gHookCount].imp = imp;
    gHookCount++;
}

static IMP hookTableGet(const char *cls, const char *sel) {
    for (int i = 0; i < gHookCount; i++)
        if (strcmp(gHooks[i].cls, cls) == 0 && strcmp(gHooks[i].sel, sel) == 0)
            return gHooks[i].imp;
    return NULL;
}

/* ---------------- 输出 ---------------- */

static void ensureDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:OUT_DIR
                              withIntermediateDirectories:YES attributes:nil error:nil];
}

static void wlog(NSString *file, NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *path = [OUT_DIR stringByAppendingPathComponent:file];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], body];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        fh = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    [fh seekToEndOfFile];
    [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
}

/* ---------------- ivar 读取 ---------------- */

static NSString *ivarValue(id obj, Ivar iv) {
    const char *t = ivar_getTypeEncoding(iv);
    if (!t || !t[0]) return @"?";
    ptrdiff_t off = ivar_getOffset(iv);
    char *base = (char *)(__bridge void *)obj;
    @try {
        switch (t[0]) {
            case '@': {
                void *raw = *(void **)(base + off);
                if (!raw) return @"nil";
                id v = (__bridge id)raw;
                NSString *d = [v description];
                if (d.length > 4000) d = [[d substringToIndex:4000] stringByAppendingString:@"…"];
                return d ? d : @"(空)";
            }
            case 'i': return [NSString stringWithFormat:@"%d", *(int *)(base + off)];
            case 'I': return [NSString stringWithFormat:@"%u", *(unsigned *)(base + off)];
            case 'q': return [NSString stringWithFormat:@"%lld", *(long long *)(base + off)];
            case 'Q': return [NSString stringWithFormat:@"%llu", *(unsigned long long *)(base + off)];
            case 's': return [NSString stringWithFormat:@"%d", *(short *)(base + off)];
            case 'S': return [NSString stringWithFormat:@"%u", *(unsigned short *)(base + off)];
            case 'c': case 'B': return [NSString stringWithFormat:@"%d", *(char *)(base + off)];
            case 'C': return [NSString stringWithFormat:@"%u", *(unsigned char *)(base + off)];
            case 'd': return [NSString stringWithFormat:@"%f", *(double *)(base + off)];
            case 'f': return [NSString stringWithFormat:@"%f", *(float *)(base + off)];
            case '*': {
                char *s = *(char **)(base + off);
                return s ? [NSString stringWithUTF8String:s] : @"nil";
            }
            case '{': case '[': return @"(聚合类型)";
            default: return [NSString stringWithFormat:@"(类型%c)", t[0]];
        }
    } @catch (NSException *e) { return @"(读取异常)"; }
}

static NSString *dumpObjectFull(id obj) {
    if (!obj) return @"(nil)";
    NSMutableString *s = [NSMutableString stringWithFormat:@"<%s %p>\n",
                          object_getClassName(obj), (__bridge void *)obj];
    Class c = object_getClass(obj);
    int depth = 0;
    while (c && c != [NSObject class] && depth++ < 5) {
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            @try {
                [s appendFormat:@"  %-22s %-14s = %@\n",
                 ivar_getName(ivs[i]), ivar_getTypeEncoding(ivs[i]), ivarValue(obj, ivs[i])];
            } @catch (NSException *e) {}
        }
        if (ivs) free(ivs);
        c = class_getSuperclass(c);
    }
    return s;
}

/* ---------------- 请求 hook ---------------- */

static void hook_doSpeedUp(id self, SEL _cmd, id req, id reqType) {
    @try {
        if (!gCaptured) gCaptured = [NSMutableArray array];
        if (req) [gCaptured addObject:req];
        wlog(LOG_REQ, @"\n##### doSpeedUpRequest #%lu #####\nreqType=%@\n%@",
             (unsigned long)(gCaptured.count ? gCaptured.count - 1 : 0),
             reqType ? (id)reqType : (id)@"(nil)", dumpObjectFull(req));
    } @catch (NSException *e) { wlog(LOG_REQ, @"err %@", e.reason); }
    if (orig_doSpeedUp) ((void (*)(id, SEL, id, id))orig_doSpeedUp)(self, _cmd, req, reqType);
}

static void hook_doSpeedUpData(id self, SEL _cmd, id arg) {
    @try { wlog(LOG_REQ, @"\n##### doSpeedUpRequestWithData #####\n%@", dumpObjectFull(arg)); }
    @catch (NSException *e) {}
    if (orig_doSpeedUpData) ((void (*)(id, SEL, id))orig_doSpeedUpData)(self, _cmd, arg);
}

static void hook_resetParam(id self, SEL _cmd, int v) {
    @try { wlog(LOG_REQ, @"resetSpeedParamForInt: %d", v); } @catch (NSException *e) {}
    if (orig_resetParam) ((void (*)(id, SEL, int))orig_resetParam)(self, _cmd, v);
}

static void hook_SendSky(id self, SEL _cmd, id req) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== SendSkyThroughRequest =====\n%@", dumpObjectFull(req));
    } @catch (NSException *e) {}
    if (orig_SendSky) ((void (*)(id, SEL, id))orig_SendSky)(self, _cmd, req);
}

static void hook_postMsg(id self, SEL _cmd, id msg) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== postSkyThroughMsg =====\n%@", dumpObjectFull(msg));
    } @catch (NSException *e) {}
    if (orig_postMsg) ((void (*)(id, SEL, id))orig_postMsg)(self, _cmd, msg);
}

static void hook_subscribe2(id self, SEL _cmd, id a, id requestor) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== subscribe:requestor: =====\narg1: %@\nrequestor: %@",
             dumpObjectFull(a), dumpObjectFull(requestor));
    } @catch (NSException *e) {}
    if (orig_subscribe2) ((void (*)(id, SEL, id, id))orig_subscribe2)(self, _cmd, a, requestor);
}

static void hook_subscribe1(id self, SEL _cmd, id a) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== subscribe_ =====\n%@", dumpObjectFull(a));
    } @catch (NSException *e) {}
    if (orig_subscribe1) ((void (*)(id, SEL, id))orig_subscribe1)(self, _cmd, a);
}

static void hook_unsub(id self, SEL _cmd, id a) {
    if (orig_unsub) ((void (*)(id, SEL, id))orig_unsub)(self, _cmd, a);
}

static unsigned int hook_subMarket(id self, SEL _cmd, id arg) {
    @try {
        if (!gCaptured) gCaptured = [NSMutableArray array];
        [gCaptured addObject:self];
        wlog(LOG_REQ, @"\n########## MarketSubArgs sendRequest: #%lu ##########\n%@",
             (unsigned long)(gCaptured.count - 1), dumpObjectFull(self));
    } @catch (NSException *e) {}
    unsigned int r = 0;
    if (orig_subMarket) r = ((unsigned int (*)(id, SEL, id))orig_subMarket)(self, _cmd, arg);
    return r;
}

static unsigned int hook_subRankReq(id self, SEL _cmd, id arg) {
    @try {
        if (!gCaptured) gCaptured = [NSMutableArray array];
        [gCaptured addObject:self];
        wlog(LOG_REQ, @"\n########## PagedRankingListReq sendRequest: #%lu ##########\n%@",
             (unsigned long)(gCaptured.count - 1), dumpObjectFull(self));
    } @catch (NSException *e) {}
    unsigned int r = 0;
    if (orig_subRankReq) r = ((unsigned int (*)(id, SEL, id))orig_subRankReq)(self, _cmd, arg);
    return r;
}

/* ---------------- 回调自动捕获 ---------------- */

static void genericCallback(id self, SEL _cmd, id a1, id a2, id a3) {
    @try {
        const char *cn = class_getName(object_getClass(self));
        const char *sn = sel_getName(_cmd);
        IMP o = hookTableGet(cn, sn);
        NSString *s1 = a1 ? dumpObjectFull(a1) : @"(nil)";
        NSString *s2 = a2 ? dumpObjectFull(a2) : @"(nil)";
        NSString *s3 = a3 ? dumpObjectFull(a3) : @"(nil)";
        wlog(LOG_CB, @"\n>>> -[%s %s]\n  A1=%@\n  A2=%@\n  A3=%@", cn, sn, s1, s2, s3);
        if (o) ((void (*)(id, SEL, id, id, id))o)(self, _cmd, a1, a2, a3);
    } @catch (NSException *e) {}
}

static BOOL looksLikeCallback(const char *sn) {
    static const char *keys[] = { "on", "On", "recv", "Recv", "receive", "Receive",
        "did", "Did", "handle", "Handle", "callback", "Callback", "update", "Update",
        "changed", "Changed", "notify", "Notify", "response", "Response", "rsp", "Rsp",
        "arrive", "Arrive", "finish", "Finish", NULL };
    for (int i = 0; keys[i]; i++)
        if (strstr(sn, keys[i])) return YES;
    return NO;
}

static void autoHookCallbacks(const char *clsName) {
    Class c = objc_getClass(clsName);
    if (!c) return;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned int i = 0; i < n; i++) {
        SEL sel = method_getName(ms[i]);
        const char *sn = sel_getName(sel);
        const char *te = method_getTypeEncoding(ms[i]);
        if (!te || te[0] != 'v') continue;
        if (sn[0] == '.' || strstr(sn, "set")) continue;
        if (!looksLikeCallback(sn)) continue;
        if (hookTableGet(clsName, sn)) continue;
        IMP orig = method_setImplementation(ms[i], (IMP)genericCallback);
        hookTablePut(clsName, sn, orig);
        wlog(LOG_MET, @"  回调 hook: -[%s %s]", clsName, sn);
    }
    if (ms) free(ms);
}

/* ---------------- 类方法 dump ---------------- */

static void dumpClassMethodsAll(const char *name) {
    Class cls = objc_getClass(name);
    if (!cls) { wlog(LOG_MET, @"===== %s : 未找到 =====", name); return; }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    NSMutableString *s = [NSMutableString stringWithFormat:@"\n===== %s  (%u 方法) =====\n", name, n];
    for (unsigned int i = 0; i < n; i++)
        [s appendFormat:@"- %s  [%s]\n", sel_getName(method_getName(ms[i])), method_getTypeEncoding(ms[i])];
    if (ms) free(ms);
    unsigned int ivn = 0;
    Ivar *ivs = class_copyIvarList(cls, &ivn);
    if (ivn && ivs) {
        [s appendString:@"-- ivars --\n"];
        for (unsigned int i = 0; i < ivn; i++)
            [s appendFormat:@"   %s : %s\n", ivar_getName(ivs[i]), ivar_getTypeEncoding(ivs[i])];
        free(ivs);
    }
    wlog(LOG_MET, @"%@", s);
}

/* ---------------- 命令 ---------------- */

static void handleCommandLine(NSString *line) {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    if (parts.count == 0) return;
    NSString *cmd = parts[0];

    if ([cmd isEqualToString:@"clean"]) { [gCaptured removeAllObjects]; wlog(LOG_CMD, @"已清空"); return; }
    if ([cmd isEqualToString:@"list"]) {
        for (NSUInteger i = 0; i < gCaptured.count; i++)
            wlog(LOG_CMD, @"#%lu %s", (unsigned long)i, object_getClassName(gCaptured[i]));
        return;
    }
    if (parts.count < 2) return;
    NSInteger idx = [parts[1] integerValue];
    if (idx < 0 || (NSUInteger)idx >= gCaptured.count) {
        wlog(LOG_CMD, @"越界 %ld / %lu", (long)idx, (unsigned long)gCaptured.count);
        return;
    }
    id req = gCaptured[idx];

    if ([cmd isEqualToString:@"dump"]) { wlog(LOG_CMD, @"#%ld\n%@", (long)idx, dumpObjectFull(req)); return; }

    if ([cmd isEqualToString:@"patch"] || [cmd isEqualToString:@"resend"]) {
        for (NSUInteger i = 2; i < parts.count; i++) {
            NSArray *kv = [parts[i] componentsSeparatedByString:@"="];
            if (kv.count != 2) continue;
            @try {
                [req setValue:kv[1] forKey:kv[0]];
                wlog(LOG_CMD, @"patch %@ = %@", kv[0], kv[1]);
            } @catch (NSException *e) { wlog(LOG_CMD, @"patch 失败 %@: %@", kv[0], e.reason); }
        }
        SEL sendSel = sel_registerName("sendRequest:");
        if ([req respondsToSelector:sendSel]) {
            @try {
                ((unsigned int (*)(id, SEL, id))method_getImplementation(
                    class_getInstanceMethod(object_getClass(req), sendSel)))(req, sendSel, nil);
                wlog(LOG_CMD, @"已重发 #%ld", (long)idx);
            } @catch (NSException *e) { wlog(LOG_CMD, @"重发异常 %@", e.reason); }
        }
    }
}

static void pollCommands(void) {
    NSString *path = [OUT_DIR stringByAppendingPathComponent:@"cmd.txt"];
    NSString *txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!txt || txt.length == 0) return;
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    for (NSString *raw in [txt componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        wlog(LOG_CMD, @">>> %@", line);
        @try { handleCommandLine(line); } @catch (NSException *e) { wlog(LOG_CMD, @"异常 %@", e.reason); }
    }
}

/* ---------------- 安装 ---------------- */

static IMP swz(Class cls, const char *selName, IMP newImp) {
    if (!cls) return NULL;
    Method m = class_getInstanceMethod(cls, sel_registerName(selName));
    if (!m) { wlog(LOG_MET, @"!! 缺方法 %s -%s", class_getName(cls), selName); return NULL; }
    return method_setImplementation(m, newImp);
}

static void installHooks(void) {
    if (gInstalled) return;
    gInstalled = YES;
    ensureDir();
    wlog(LOG_MET, @"\n\n=========== WindDump v3 启动 pid=%d ===========", getpid());

    const char *classes[] = { "SpeedRequestManage", "SQSkyClient", "SpeedRequest", "SQSkyReqMsg",
        "MarketSubArgs", "OC_SPD_PagedRankingListReq", "OC_SPD_PagedRankingListRsp",
        "CapitalFlowWidgetView", "ZJLXTabBarListViewController", NULL };
    for (int i = 0; classes[i]; i++) dumpClassMethodsAll(classes[i]);

    Class mgr = objc_getClass("SpeedRequestManage");
    if (mgr) {
        orig_doSpeedUp     = swz(mgr, "doSpeedUpRequest::", (IMP)hook_doSpeedUp);
        orig_doSpeedUpData = swz(mgr, "doSpeedUpRequestWithData:", (IMP)hook_doSpeedUpData);
        orig_resetParam    = swz(mgr, "resetSpeedParamForInt:", (IMP)hook_resetParam);
    }
    Class sky = objc_getClass("SQSkyClient");
    if (sky) {
        orig_SendSky    = swz(sky, "SendSkyThroughRequest:", (IMP)hook_SendSky);
        orig_postMsg    = swz(sky, "postSkyThroughMsg_:", (IMP)hook_postMsg);
        orig_subscribe2 = swz(sky, "subscribe:requestor:", (IMP)hook_subscribe2);
        orig_subscribe1 = swz(sky, "subscribe_:", (IMP)hook_subscribe1);
        orig_unsub      = swz(sky, "unSubscribe:", (IMP)hook_unsub);
    }
    Class sub = objc_getClass("MarketSubArgs");
    if (sub) orig_subMarket = swz(sub, "sendRequest:", (IMP)hook_subMarket);
    Class rank = objc_getClass("OC_SPD_PagedRankingListReq");
    if (rank) orig_subRankReq = swz(rank, "sendRequest:", (IMP)hook_subRankReq);

    const char *cbClasses[] = { "SpeedRequestManage", "SQSkyClient", "SpeedRequest",
        "CapitalFlowWidgetView", "ZJLXTabBarListViewController", "OC_SPD_PagedRankingListRsp", NULL };
    for (int i = 0; cbClasses[i]; i++) autoHookCallbacks(cbClasses[i]);

    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { pollCommands(); }];
    wlog(LOG_MET, @"安装完成");
}

__attribute__((constructor))
static void WindDumpInit(void) {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { installHooks(); }
            @catch (NSException *e) { ensureDir(); wlog(LOG_MET, @"安装失败: %@", e.reason); }
        });
    }
}
