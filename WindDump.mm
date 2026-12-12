// WindDump.mm —— 万得 App 进程内接口探针 / 数据拉取
// 目标：com.wind.info.iphone (IPhoneWindInfo)
//
// 零依赖：只用 Objective-C Runtime，不链接 substrate/ellekit，
//         任何越狱注入方式（TrollStore / 重签 / MobileSubstrate）都能用。
//
// 能力：
//   1) dump 关键类的方法表 + ivar（含类型编码）
//   2) hook 请求构造点，把 reqType 和请求对象完整 description 落盘
//   3) hook Sky 发包点，把 NSData 原始字节落盘
//   4) 保存客户端实例，支持「改字段后原地重发」，复用已登录的 Sky 长连接
//
// 输出：/var/mobile/Documents/WindDump/

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>

#define OUT_DIR   @"/var/mobile/Documents/WindDump"
#define LOG_REQ   @"req.log"
#define LOG_RSP   @"rsp.log"
#define LOG_MET   @"methods.log"
#define LOG_CMD   @"cmd.log"

static NSMutableArray *gCaptured = nil;
static id gSkyClient = nil;
static id gSpeedMgr  = nil;

static IMP orig_doSpeedUp     = NULL;
static IMP orig_doSpeedUpData = NULL;
static IMP orig_resetParam    = NULL;
static IMP orig_SendSky       = NULL;
static IMP orig_postMsg       = NULL;
static IMP orig_subscribe2    = NULL;
static IMP orig_subscribe1    = NULL;
static IMP orig_unsub         = NULL;

/* ---------------- 输出通道 ---------------- */

static void ensureDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:OUT_DIR
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

static void wlog(NSString *file, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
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

static void wdump(NSString *name, NSData *d) {
    if (!d || d.length == 0) return;
    NSString *path = [OUT_DIR stringByAppendingPathComponent:name];
    [d writeToFile:path atomically:YES];
    wlog(LOG_RSP, @"dump %@  %lu bytes -> %@", name, (unsigned long)d.length, path);
}

/* ---------------- 工具 ---------------- */

static NSString *describe(id obj) {
    if (!obj) return @"(nil)";
    @try {
        NSString *d = [obj description];
        if (d.length > 8000) d = [[d substringToIndex:8000] stringByAppendingString:@"...(截断)"];
        return d;
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"<desc错误 %@>", e.reason];
    }
}

static const char *clsNameOf(id obj) {
    return obj ? object_getClassName(obj) : "(nil)";
}

// 替换方法实现，返回原 IMP
static IMP swizzle(Class cls, const char *selName, IMP newImp) {
    if (!cls) return NULL;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        wlog(LOG_MET, @"!! 方法不存在: %s -%s", class_getName(cls), selName);
        return NULL;
    }
    return method_setImplementation(m, newImp);
}

static void dumpClassMethods(const char *name) {
    Class cls = objc_getClass(name);
    if (!cls) {
        wlog(LOG_MET, @"===== %s : 未找到 =====", name);
        return;
    }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    NSMutableString *s = [NSMutableString stringWithFormat:@"\n===== %s  (%u 个方法) =====\n", name, n];
    for (unsigned int i = 0; i < n; i++) {
        [s appendFormat:@"- %s\n    type: %s\n",
            sel_getName(method_getName(ms[i])),
            method_getTypeEncoding(ms[i])];
    }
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

/* ---------------- hook 实现 ---------------- */

static void hook_doSpeedUp(id self, SEL _cmd, id req, id reqType) {
    @try {
        gSpeedMgr = self;
        if (!gCaptured) gCaptured = [NSMutableArray array];
        if (req) {
            [gCaptured addObject:req];
            if (gCaptured.count > 100) [gCaptured removeObjectAtIndex:0];
        }
        NSUInteger idx = gCaptured.count ? gCaptured.count - 1 : 0;
        wlog(LOG_REQ, @"\n########## doSpeedUpRequest #%lu ##########\nreqType = %@\nreqCls  = %s\nreqObj  = %@",
             (unsigned long)idx, describe(reqType), clsNameOf(req), describe(req));
    } @catch (NSException *e) {
        wlog(LOG_REQ, @"hook_doSpeedUp 异常: %@", e.reason);
    }
    if (orig_doSpeedUp)
        ((void (*)(id, SEL, id, id))orig_doSpeedUp)(self, _cmd, req, reqType);
}

static void hook_doSpeedUpData(id self, SEL _cmd, id arg) {
    @try {
        wlog(LOG_REQ, @"\n##### doSpeedUpRequestWithData #####\ncls=%s\nobj=%@", clsNameOf(arg), describe(arg));
        if ([arg isKindOfClass:[NSData class]]) wdump(@"req_withdata.bin", arg);
    } @catch (NSException *e) {}
    if (orig_doSpeedUpData)
        ((void (*)(id, SEL, id))orig_doSpeedUpData)(self, _cmd, arg);
}

static void hook_resetParam(id self, SEL _cmd, int v) {
    @try { wlog(LOG_REQ, @"resetSpeedParamForInt: %d", v); } @catch (NSException *e) {}
    if (orig_resetParam)
        ((void (*)(id, SEL, int))orig_resetParam)(self, _cmd, v);
}

static void hook_SendSky(id self, SEL _cmd, id req) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== SendSkyThroughRequest =====\ncls=%s\n%@", clsNameOf(req), describe(req));
        if ([req isKindOfClass:[NSData class]]) wdump(@"sky_send.bin", req);
    } @catch (NSException *e) {}
    if (orig_SendSky)
        ((void (*)(id, SEL, id))orig_SendSky)(self, _cmd, req);
}

static void hook_postMsg(id self, SEL _cmd, id msg) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== postSkyThroughMsg =====\ncls=%s\n%@", clsNameOf(msg), describe(msg));
        if ([msg isKindOfClass:[NSData class]]) wdump(@"sky_post.bin", msg);
    } @catch (NSException *e) {}
    if (orig_postMsg)
        ((void (*)(id, SEL, id))orig_postMsg)(self, _cmd, msg);
}

static void hook_subscribe2(id self, SEL _cmd, id a, id requestor) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== subscribe:requestor: =====\narg1=%s %@\nrequestor=%s %@",
             clsNameOf(a), describe(a), clsNameOf(requestor), describe(requestor));
    } @catch (NSException *e) {}
    if (orig_subscribe2)
        ((void (*)(id, SEL, id, id))orig_subscribe2)(self, _cmd, a, requestor);
}

static void hook_subscribe1(id self, SEL _cmd, id a) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== subscribe_ =====\ncls=%s\n%@", clsNameOf(a), describe(a));
    } @catch (NSException *e) {}
    if (orig_subscribe1)
        ((void (*)(id, SEL, id))orig_subscribe1)(self, _cmd, a);
}

static void hook_unsub(id self, SEL _cmd, id a) {
    @try {
        gSkyClient = self;
        wlog(LOG_REQ, @"\n===== unSubscribe =====\ncls=%s\n%@", clsNameOf(a), describe(a));
    } @catch (NSException *e) {}
    if (orig_unsub)
        ((void (*)(id, SEL, id))orig_unsub)(self, _cmd, a);
}

/* ---------------- 主动拉取：命令文件 ---------------- */

static void handleCommandLine(NSString *line) {
    NSArray *parts = [line componentsSeparatedByString:@" "];
    if (parts.count == 0) return;
    NSString *cmd = parts[0];

    if ([cmd isEqualToString:@"clean"]) {
        [gCaptured removeAllObjects];
        wlog(LOG_CMD, @"清空捕获列表");
        return;
    }
    if (parts.count < 2) {
        wlog(LOG_CMD, @"参数不足: %@", line);
        return;
    }

    NSInteger idx = [parts[1] integerValue];
    if (idx < 0 || (NSUInteger)idx >= gCaptured.count) {
        wlog(LOG_CMD, @"索引越界 %ld (共 %lu)", (long)idx, (unsigned long)gCaptured.count);
        return;
    }
    id req = gCaptured[idx];

    if ([cmd isEqualToString:@"dump"]) {
        wlog(LOG_CMD, @"#%ld = %@", (long)idx, describe(req));
        return;
    }

    if ([cmd isEqualToString:@"patch"]) {
        for (NSUInteger i = 2; i < parts.count; i++) {
            NSArray *kv = [parts[i] componentsSeparatedByString:@"="];
            if (kv.count != 2) continue;
            @try {
                [req setValue:kv[1] forKey:kv[0]];
                wlog(LOG_CMD, @"patch #%ld  %@ = %@", (long)idx, kv[0], kv[1]);
            } @catch (NSException *e) {
                wlog(LOG_CMD, @"patch 失败 %@: %@", kv[0], e.reason);
            }
        }
    }

    if ([cmd isEqualToString:@"resend"] || [cmd isEqualToString:@"patch"]) {
        if (gSkyClient && orig_SendSky) {
            ((void (*)(id, SEL, id))orig_SendSky)(gSkyClient, sel_registerName("SendSkyThroughRequest:"), req);
            wlog(LOG_CMD, @"已通过 Sky 重发 #%ld", (long)idx);
        } else if (gSpeedMgr && orig_doSpeedUp) {
            ((void (*)(id, SEL, id, id))orig_doSpeedUp)(gSpeedMgr, sel_registerName("doSpeedUpRequest::"), req, nil);
            wlog(LOG_CMD, @"已通过 SpeedRequestManage 重发 #%ld", (long)idx);
        } else {
            wlog(LOG_CMD, @"没有可用客户端实例，无法重发");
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
        @try { handleCommandLine(line); }
        @catch (NSException *e) { wlog(LOG_CMD, @"命令异常: %@", e.reason); }
    }
}

/* ---------------- 安装 ---------------- */

static void installHooks(void) {
    ensureDir();
    wlog(LOG_MET, @"\n\n=========== WindDump 启动 pid=%d ===========", getpid());

    dumpClassMethods("SpeedRequestManage");
    dumpClassMethods("SQSkyClient");
    dumpClassMethods("SpeedRequest");
    dumpClassMethods("MarketSubArgs");
    dumpClassMethods("OC_SPD_PagedRankingListReq");
    dumpClassMethods("OC_SPD_PagedRankingListRsp");
    dumpClassMethods("CapitalFlowWidgetView");
    dumpClassMethods("ZJLXTabBarListViewController");

    Class mgr = objc_getClass("SpeedRequestManage");
    if (mgr) {
        orig_doSpeedUp     = swizzle(mgr, "doSpeedUpRequest::",            (IMP)hook_doSpeedUp);
        orig_doSpeedUpData = swizzle(mgr, "doSpeedUpRequestWithData:",     (IMP)hook_doSpeedUpData);
        orig_resetParam    = swizzle(mgr, "resetSpeedParamForInt:",        (IMP)hook_resetParam);
        wlog(LOG_MET, @"已挂 SpeedRequestManage");
    }

    Class sky = objc_getClass("SQSkyClient");
    if (sky) {
        orig_SendSky    = swizzle(sky, "SendSkyThroughRequest:", (IMP)hook_SendSky);
        orig_postMsg    = swizzle(sky, "postSkyThroughMsg_:",    (IMP)hook_postMsg);
        orig_subscribe2 = swizzle(sky, "subscribe:requestor:",   (IMP)hook_subscribe2);
        orig_subscribe1 = swizzle(sky, "subscribe_:",            (IMP)hook_subscribe1);
        orig_unsub      = swizzle(sky, "unSubscribe:",           (IMP)hook_unsub);
        wlog(LOG_MET, @"已挂 SQSkyClient");
    }

    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        pollCommands();
    }];

    wlog(LOG_MET, @"安装完成，等待数据");
}

__attribute__((constructor))
static void WindDumpInit(void) {
    @autoreleasepool {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try { installHooks(); }
            @catch (NSException *e) {
                ensureDir();
                wlog(LOG_MET, @"安装失败: %@", e.reason);
            }
        });
    }
}
