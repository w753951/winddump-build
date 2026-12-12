// WindDump.mm v4 —— 万得 App 进程内接口探针
// 目标：com.wind.info.iphone (IPhoneWindInfo)
//
// v4 关键修正：全部改为「按真实类型编码精确 hook」，彻底删掉盲 hook。
//   v3 崩溃根因：-[CapitalFlowWidgetView onSpeedUpReceive:responseType:] 的
//   第二参数是 long long(q)，被当成 id 解引用 → 主线程 SIGSEGV。
//   同类坑：-[SpeedRequestManage doSpeedUpRequest::] 第二参数是 BOOL(B)。
//
// 所有方法签名均来自 methods.log 里的实测 type encoding：
//   doSpeedUpRequest:                     [v24@0:8@16]
//   doSpeedUpRequest::                    [v28@0:8@16B24]
//   doneCloudIndicator:windcodes:obs:     [v40@0:8@16@24@32]
//   doneCloudPlateRankListIndicator:obs:  [v32@0:8@16@24]
//   sendRequest:                          [I24@0:8@16]
//   onSeclectTabItem:                     [v24@0:8@16]
//   onSpeedUpReceive:responseType:        [v32@0:8@16q24]
//   onSpeedUpConnectReceive:responseType: [v32@0:8@16q24]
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
#define LOG_RSP   @"rsp.log"
#define LOG_MET   @"methods.log"
#define LOG_CMD   @"cmd.log"

static NSMutableArray *gCaptured = nil;
static id gSkyClient = nil;
static BOOL gInstalled = NO;

/* ---------------- 输出 ---------------- */

static void ensureDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:OUT_DIR
                              withIntermediateDirectories:YES attributes:nil error:nil];
}

static void wlog(NSString *file, NSString *fmt, ...) {
    @try {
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
    } @catch (NSException *e) {}
}

/* ---------------- ivar 读取（严格按类型，绝不解引用非对象） ---------------- */

static NSString *dumpObjectFullD(id obj, int depth);

#define MAX_DEPTH 4

static NSString *ivarValue(id obj, Ivar iv, int depth) {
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
                // 数组/字典：递归展开前几项，这是拿数值的关键
                if (depth < MAX_DEPTH && [v isKindOfClass:[NSArray class]]) {
                    NSArray *a = (NSArray *)v;
                    NSMutableString *s = [NSMutableString stringWithFormat:@"Array(%lu)", (unsigned long)a.count];
                    NSUInteger n = (a.count <= 12) ? a.count : 3;
                    for (NSUInteger i = 0; i < n; i++) {
                        @try { [s appendFormat:@"\n    [%lu] %@", (unsigned long)i, dumpObjectFullD(a[i], depth + 1)]; }
                        @catch (NSException *e) {}
                    }
                    if (a.count > n) [s appendFormat:@"\n    …(共 %lu 项)", (unsigned long)a.count];
                    return s;
                }
                if (depth < MAX_DEPTH && [v isKindOfClass:[NSDictionary class]]) {
                    return [NSString stringWithFormat:@"Dict(%lu) %@", (unsigned long)[(NSDictionary *)v count], [v description]];
                }
                NSString *d = [v description];
                if (d.length > 2000) d = [[d substringToIndex:2000] stringByAppendingString:@"…"];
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
            case '{': case '[': return @"(聚合)";
            default: return [NSString stringWithFormat:@"(类型%c)", t[0]];
        }
    } @catch (NSException *e) { return @"(异常)"; }
}

static NSString *dumpObjectFullD(id obj, int depth) {
    if (!obj) return @"(nil)";
    @try {
        NSMutableString *s = [NSMutableString stringWithFormat:@"<%s %p>\n",
                              object_getClassName(obj), (__bridge void *)obj];
        Class c = object_getClass(obj);
        int lvl = 0;
        while (c && c != [NSObject class] && lvl++ < 5) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(c, &n);
            for (unsigned int i = 0; i < n; i++) {
                @try {
                    [s appendFormat:@"  %-22s %-14s = %@\n",
                     ivar_getName(ivs[i]), ivar_getTypeEncoding(ivs[i]),
                     ivarValue(obj, ivs[i], depth)];
                } @catch (NSException *e) {}
            }
            if (ivs) free(ivs);
            c = class_getSuperclass(c);
        }
        return s;
    } @catch (NSException *e) { return @"(dump异常)"; }
}

static NSString *dumpObjectFull(id obj) { return dumpObjectFullD(obj, 0); }

/* ---------------- hook 实现：全部按实测签名 ---------------- */

// -[SpeedRequestManage doSpeedUpRequest:]   [v24@0:8@16]
static IMP o1 = NULL; static void h1(id s, SEL c, id a1) {
    @try { wlog(LOG_REQ, @"\n##### doSpeedUpRequest: #####\n%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o1) ((void (*)(id, SEL, id))o1)(s, c, a1);
}

// -[SpeedRequestManage doSpeedUpRequest::]  [v28@0:8@16B24]   第二参数 BOOL
static IMP o2 = NULL; static void h2(id s, SEL c, id a1, BOOL a2) {
    @try { wlog(LOG_REQ, @"\n##### doSpeedUpRequest:: (flag=%d) #####\n%@", (int)a2, dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o2) ((void (*)(id, SEL, id, BOOL))o2)(s, c, a1, a2);
}

// -[SpeedRequestManage resetSpeedParamForInt:]  int
static IMP o3 = NULL; static void h3(id s, SEL c, int a1) {
    @try { wlog(LOG_REQ, @"resetSpeedParamForInt: %d", a1); } @catch (NSException *e) {}
    if (o3) ((void (*)(id, SEL, int))o3)(s, c, a1);
}

// -[SpeedRequestManage doneCloudIndicator:windcodes:obs:]  [v40@0:8@16@24@32]
static IMP o4 = NULL; static void h4(id s, SEL c, id a1, id a2, id a3) {
    @try { wlog(LOG_RSP, @"\n##### doneCloudIndicator #####\nA1=%@\nA2=%@\nA3=%@",
                dumpObjectFull(a1), dumpObjectFull(a2), dumpObjectFull(a3)); } @catch (NSException *e) {}
    if (o4) ((void (*)(id, SEL, id, id, id))o4)(s, c, a1, a2, a3);
}

// -[SpeedRequestManage doneCloudPlateRankListIndicator:obs:] [v32@0:8@16@24]
static IMP o5 = NULL; static void h5(id s, SEL c, id a1, id a2) {
    @try { wlog(LOG_RSP, @"\n##### doneCloudPlateRankListIndicator #####\nA1=%@\nA2=%@",
                dumpObjectFull(a1), dumpObjectFull(a2)); } @catch (NSException *e) {}
    if (o5) ((void (*)(id, SEL, id, id))o5)(s, c, a1, a2);
}

// -[SQSkyClient SendSkyThroughRequest:]
static IMP o6 = NULL; static void h6(id s, SEL c, id a1) {
    @try { gSkyClient = s; wlog(LOG_REQ, @"\n===== SendSkyThroughRequest =====\n%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o6) ((void (*)(id, SEL, id))o6)(s, c, a1);
}

// -[SQSkyClient postSkyThroughMsg_:]
static IMP o7 = NULL; static void h7(id s, SEL c, id a1) {
    @try { gSkyClient = s; wlog(LOG_REQ, @"\n===== postSkyThroughMsg =====\n%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o7) ((void (*)(id, SEL, id))o7)(s, c, a1);
}

// -[MarketSubArgs sendRequest:]           [I24@0:8@16]
static IMP o8 = NULL; static unsigned int h8(id s, SEL c, id a1) {
    @try {
        if (!gCaptured) gCaptured = [NSMutableArray array];
        [gCaptured addObject:s];
        wlog(LOG_REQ, @"\n########## MarketSubArgs sendRequest: #%lu ##########\n%@",
             (unsigned long)(gCaptured.count - 1), dumpObjectFull(s));
    } @catch (NSException *e) {}
    return o8 ? ((unsigned int (*)(id, SEL, id))o8)(s, c, a1) : 0;
}

// -[OC_SPD_PagedRankingListReq sendRequest:]  [I24@0:8@16]
static IMP o9 = NULL; static unsigned int h9(id s, SEL c, id a1) {
    @try {
        if (!gCaptured) gCaptured = [NSMutableArray array];
        [gCaptured addObject:s];
        wlog(LOG_REQ, @"\n########## PagedRankingListReq sendRequest: #%lu ##########\n%@",
             (unsigned long)(gCaptured.count - 1), dumpObjectFull(s));
    } @catch (NSException *e) {}
    return o9 ? ((unsigned int (*)(id, SEL, id))o9)(s, c, a1) : 0;
}

// -[CapitalFlowWidgetView onSpeedUpReceive:responseType:]  [v32@0:8@16q24]
static IMP o10 = NULL; static void h10(id s, SEL c, id a1, long long a2) {
    @try {
        wlog(LOG_RSP, @"\n########## onSpeedUpReceive  (responseType=%lld) ##########\n%@",
             a2, dumpObjectFull(a1));
        if ([a1 isKindOfClass:[NSData class]]) {
            [(NSData *)a1 writeToFile:[OUT_DIR stringByAppendingPathComponent:
                [NSString stringWithFormat:@"rsp_%lld_%d.bin", a2, (int)time(NULL)]] atomically:YES];
        }
    } @catch (NSException *e) {}
    if (o10) ((void (*)(id, SEL, id, long long))o10)(s, c, a1, a2);
}

// -[CapitalFlowWidgetView onSpeedUpConnectReceive:responseType:] [v32@0:8@16q24]
static IMP o11 = NULL; static void h11(id s, SEL c, id a1, long long a2) {
    @try { wlog(LOG_RSP, @"\n########## onSpeedUpConnectReceive (responseType=%lld) ##########\n%@",
                a2, dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o11) ((void (*)(id, SEL, id, long long))o11)(s, c, a1, a2);
}

// -[CapitalFlowWidgetView onSeclectTabItem:]  [v24@0:8@16]
static IMP o12 = NULL; static void h12(id s, SEL c, id a1) {
    @try { wlog(LOG_REQ, @"\n##### onSeclectTabItem #####\n%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o12) ((void (*)(id, SEL, id))o12)(s, c, a1);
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
    wlog(LOG_MET, @"\n\n=========== WindDump v4 启动 pid=%d ===========", getpid());

    Class mgr  = objc_getClass("SpeedRequestManage");
    Class sky  = objc_getClass("SQSkyClient");
    Class sub  = objc_getClass("MarketSubArgs");
    Class rank = objc_getClass("OC_SPD_PagedRankingListReq");
    Class cf   = objc_getClass("CapitalFlowWidgetView");

    if (mgr) {
        o1 = swz(mgr, "doSpeedUpRequest:", (IMP)h1);
        o2 = swz(mgr, "doSpeedUpRequest::", (IMP)h2);
        o3 = swz(mgr, "resetSpeedParamForInt:", (IMP)h3);
        o4 = swz(mgr, "doneCloudIndicator:windcodes:obs:", (IMP)h4);
        o5 = swz(mgr, "doneCloudPlateRankListIndicator:obs:", (IMP)h5);
    }
    if (sky) {
        o6 = swz(sky, "SendSkyThroughRequest:", (IMP)h6);
        o7 = swz(sky, "postSkyThroughMsg_:", (IMP)h7);
    }
    if (sub)  o8  = swz(sub, "sendRequest:", (IMP)h8);
    if (rank) o9  = swz(rank, "sendRequest:", (IMP)h9);
    if (cf) {
        o10 = swz(cf, "onSpeedUpReceive:responseType:", (IMP)h10);
        o11 = swz(cf, "onSpeedUpConnectReceive:responseType:", (IMP)h11);
        o12 = swz(cf, "onSeclectTabItem:", (IMP)h12);
    }

    wlog(LOG_MET, @"v4 装配完成：12 个精确 hook（无盲 hook）");
}

__attribute__((constructor))
static void WindDumpInit(void) {
    @autoreleasepool {
        // 心跳：证明 dylib 确实被加载
        @try {
            ensureDir();
            wlog(LOG_MET, @"[heartbeat] dylib 已加载 pid=%d", getpid());
        } @catch (NSException *e) {}
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { installHooks(); }
            @catch (NSException *e) { ensureDir(); wlog(LOG_MET, @"安装失败: %@", e.reason); }
        });
    }
}
