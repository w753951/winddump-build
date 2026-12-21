// WindDump.mm v7 —— 万得进程内探针 + 本地 HTTP 数据接口
// 目标：com.wind.info.iphone (IPhoneWindInfo)
//
// v7 新增：进程内 HTTP 服务器，电脑可直接拉数据
//   GET http://<手机IP>:18080/            帮助页
//   GET http://<手机IP>:18080/status      状态
//   GET http://<手机IP>:18080/fundflow    最新资金流全量 JSON
//   GET http://<手机IP>:18080/fundflow?code=884028   单条
//   GET http://<手机IP>:18080/fundflow?limit=20      限制条数
//
// 同时把 JSON 落到 /var/mobile/Documents/WindDump/data.json
//
// 全部 hook 按实测 type encoding 精确挂载，无盲 hook。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <string.h>
#import <signal.h>
#import <pthread.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <math.h>

#define OUT_DIR   @"/var/mobile/Documents/WindDump"
#define LOG_REQ   @"req.log"
#define LOG_RSP   @"rsp.log"
#define LOG_MET   @"methods.log"
#define LOG_HTTP  @"http.log"
#define LOG_CURVE @"curve.log"
#define HTTP_PORT 18080

static NSMutableArray *gCaptured = nil;
static id gSkyClient = nil;
static BOOL gInstalled = NO;

/* ---------------- 数据缓存（HTTP 用） ---------------- */

static NSArray      *gLatestItems = nil;     // [{code, i3, i81, i130, i131, i136, i390, ...}]
static NSString     *gLatestTime  = nil;
static long long     gLatestRsp   = -1;
static NSLock       *gLock        = nil;
static int           gHitCount    = 0;

/* ---------------- 输出 ---------------- */

static void ensureDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:OUT_DIR
                              withIntermediateDirectories:YES attributes:nil error:nil];
}

static void wlog(NSString *file, NSString *fmt, ...) {
    @try {
        va_list ap; va_start(ap, fmt);
        NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
        if (body.length > 2500) body = [[body substringToIndex:2500] stringByAppendingString:@"...(截断)"];   // v49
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

/* ---------------- ivar / 对象展开（日志用） ---------------- */

static NSString *dumpObjectFullD(id obj, int depth);

#define MAX_DEPTH 3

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
                // v51：先验证指针指向的是合法对象，避免 SIGBUS
                Class vc = object_getClass((__bridge id)raw);
                if (!vc) return @"(无效指针)";
                id v = (__bridge id)raw;
                if (depth < MAX_DEPTH && [v isKindOfClass:[NSArray class]]) {
                    NSArray *a = (NSArray *)v;
                    NSMutableString *s = [NSMutableString stringWithFormat:@"Array(%lu)", (unsigned long)a.count];
                    NSUInteger n = (a.count <= 12) ? a.count : 3;
                    for (NSUInteger i = 0; i < n; i++) {
                        @try {
                            id el = a[i];
                            if ([el isKindOfClass:[NSString class]] || [el isKindOfClass:[NSNumber class]])
                                [s appendFormat:@"\n    [%lu] %@", (unsigned long)i, el];
                            else
                                [s appendFormat:@"\n    [%lu] %@", (unsigned long)i, dumpObjectFullD(el, depth + 1)];
                        } @catch (NSException *e) {}
                    }
                    if (a.count > n) [s appendFormat:@"\n    …(共 %lu 项)", (unsigned long)a.count];
                    return s;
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
            case '*': { char *s = *(char **)(base + off); return s ? [NSString stringWithUTF8String:s] : @"nil"; }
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
        while (c && c != [NSObject class] && lvl++ < 4) {
            unsigned int n = 0;
            Ivar *ivs = class_copyIvarList(c, &n);
            for (unsigned int i = 0; i < n; i++) {
                @try {
                    [s appendFormat:@"  %-20s = %@\n", ivar_getName(ivs[i]), ivarValue(obj, ivs[i], depth)];
                } @catch (NSException *e) {}
            }
            if (ivs) free(ivs);
            c = class_getSuperclass(c);
            // v49：限制长度，避免日志爆炸拖死 App
            if (s.length > 3000) {
                [s appendString:@"  ...(截断)"];
                break;
            }
        }
        return s;
    } @catch (NSException *e) { return @"(dump异常)"; }
}
static NSString *dumpObjectFull(id obj) { return dumpObjectFullD(obj, 0); }

/* ---------------- 数据解析（HTTP 用） ---------------- */

// 把 OC_SubData 转成 [{code, i3, i81, i130, i131, i136, i390, _name}]
static NSArray *parseSubData(id subData) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        NSArray *items = nil;
        @try { items = [subData valueForKey:@"SubItems"]; } @catch (NSException *e) {}
        if (![items isKindOfClass:[NSArray class]]) return out;

        for (id item in items) {
            @autoreleasepool {
                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                @try {
                    id code = [item valueForKey:@"WindCode"];
                    if (code) d[@"code"] = code;
                } @catch (NSException *e) {}

                NSArray *inds = nil;
                @try { inds = [item valueForKey:@"IndicatorsData"]; } @catch (NSException *e) {}
                if ([inds isKindOfClass:[NSArray class]]) {
                    for (id ind in inds) {
                        @try {
                            int iid = [[ind valueForKey:@"Indicator"] intValue];
                            id sv = [ind valueForKey:@"StringValue"];
                            id dv = [ind valueForKey:@"DoubleValue"];
                            id tc = [ind valueForKey:@"TxtColor"];
                            if (sv && sv != [NSNull null]) {
                                d[[NSString stringWithFormat:@"i%d", iid]] = [sv description];
                            }
                            if (dv) {
                                double val = [dv doubleValue];
                                // 关键：Wind 的 DoubleValue 经常是 nan/inf，
                                // 直接塞进字典会让 NSJSONSerialization 整体失败
                                if (isfinite(val)) {
                                    d[[NSString stringWithFormat:@"n%d", iid]] = @(val);
                                }
                            }
                            if (tc) d[[NSString stringWithFormat:@"c%d", iid]] = tc;
                        } @catch (NSException *e) {}
                    }
                }
                if (d.count) [out addObject:d];
            }
        }
    } @catch (NSException *e) {}
    return out;
}

static void cacheSubData(id subData, long long rspType) {
    @try {
        NSArray *items = parseSubData(subData);
        if (items.count == 0) return;
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        NSString *now = [df stringFromDate:[NSDate date]];

        [gLock lock];
        gLatestItems = items;
        gLatestTime = now;
        gLatestRsp = rspType;
        gHitCount++;
        [gLock unlock];

        // 落盘一份 JSON
        @try {
            NSDictionary *root = @{ @"time": now,
                                    @"responseType": @(rspType),
                                    @"count": @(items.count),
                                    @"items": items };
            NSData *jd = [NSJSONSerialization dataWithJSONObject:root
                                                         options:NSJSONWritingPrettyPrinted
                                                           error:nil];
            if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"data.json"] atomically:YES];
        } @catch (NSException *e) {}

        wlog(LOG_RSP, @"缓存更新: %lu 条, responseType=%lld", (unsigned long)items.count, rspType);
    } @catch (NSException *e) {}
}

/* ---------------- hook ---------------- */

static id gMgr = nil;          // v57：SpeedRequestManage 实例，从 hook 里白捡，用来发自己的订阅

// 前置声明（定义在下方工具区）
static id ivarObjectNamed(id obj, const char *name);
static NSString *stringOfAny(id v);

// v58：把每次订阅的「指标集合 + 代码数」压成一行，方便看周期切换后的 ID 变化
static void logSubReq(id a1) {
    @try {
        if (!a1 || !object_getClass(a1)) return;
        id codes = ivarObjectNamed(a1, "WindCodes");
        id inds  = ivarObjectNamed(a1, "SubArray");
        if (!inds) return;
        NSMutableString *s = [NSMutableString string];
        if ([inds isKindOfClass:[NSArray class]]) {
            for (id v in (NSArray *)inds) [s appendFormat:@"%@,", stringOfAny(v)];
        }
        unsigned long nc = [codes isKindOfClass:[NSArray class]] ? (unsigned long)[(NSArray *)codes count] : 0;
        id rt = ivarObjectNamed(a1, "requestType");
        wlog(LOG_REQ, @"[SUBREQ] type=%@ codes=%lu ids=[%@]",
             stringOfAny(rt), nc, s);
    } @catch (NSException *e) {}
}

static IMP o1 = NULL; static void h1(id s, SEL c, id a1) {
    if (!gMgr) gMgr = s;
    @try { logSubReq(a1); } @catch (NSException *e) {}
    @try { wlog(LOG_REQ, @"\n##### doSpeedUpRequest: #####\n%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o1) ((void (*)(id, SEL, id))o1)(s, c, a1);
}
static IMP o2 = NULL; static void h2(id s, SEL c, id a1, BOOL a2) {
    if (!gMgr) gMgr = s;
    @try { logSubReq(a1); } @catch (NSException *e) {}
    @try { wlog(LOG_REQ, @"\n##### doSpeedUpRequest:: (flag=%d) #####\n%@", (int)a2, dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o2) ((void (*)(id, SEL, id, BOOL))o2)(s, c, a1, a2);
}
static IMP o3 = NULL; static void h3(id s, SEL c, int a1) {
    if (o3) ((void (*)(id, SEL, int))o3)(s, c, a1);
}
static IMP o4 = NULL; static void h4(id s, SEL c, id a1, id a2, id a3) {
    @try { wlog(LOG_RSP, @"\n##### doneCloudIndicator #####\nA1=%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o4) ((void (*)(id, SEL, id, id, id))o4)(s, c, a1, a2, a3);
}
static IMP o5 = NULL; static void h5(id s, SEL c, id a1, id a2) {
    @try { wlog(LOG_RSP, @"\n##### doneCloudPlateRankList #####\nA1=%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o5) ((void (*)(id, SEL, id, id))o5)(s, c, a1, a2);
}
static IMP o6 = NULL; static void h6(id s, SEL c, id a1) {
    @try { gSkyClient = s; } @catch (NSException *e) {}
    if (o6) ((void (*)(id, SEL, id))o6)(s, c, a1);
}
static IMP o7 = NULL; static void h7(id s, SEL c, id a1) {
    @try { gSkyClient = s; } @catch (NSException *e) {}
    if (o7) ((void (*)(id, SEL, id))o7)(s, c, a1);
}
static IMP o8 = NULL; static unsigned int h8(id s, SEL c, id a1) {
    @try {
        if (!gCaptured) gCaptured = [NSMutableArray array];
        [gCaptured addObject:s];
        wlog(LOG_REQ, @"\n########## MarketSubArgs sendRequest: #%lu ##########\n%@",
             (unsigned long)(gCaptured.count - 1), dumpObjectFull(s));
    } @catch (NSException *e) {}
    return o8 ? ((unsigned int (*)(id, SEL, id))o8)(s, c, a1) : 0;
}
static IMP o9 = NULL; static unsigned int h9(id s, SEL c, id a1) {
    @try { wlog(LOG_REQ, @"\n########## PagedRankingListReq sendRequest ##########\n%@", dumpObjectFull(s)); } @catch (NSException *e) {}
    return o9 ? ((unsigned int (*)(id, SEL, id))o9)(s, c, a1) : 0;
}
// 核心：数据到达
static IMP o10 = NULL; static void h10(id s, SEL c, id a1, long long a2) {
    @try {
        wlog(LOG_RSP, @"\n########## onSpeedUpReceive responseType=%lld ##########\n%@",
             a2, dumpObjectFull(a1));
        @try { cacheSubData(a1, a2); } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o10) ((void (*)(id, SEL, id, long long))o10)(s, c, a1, a2);
}
static IMP o11 = NULL; static void h11(id s, SEL c, id a1, long long a2) {
    if (o11) ((void (*)(id, SEL, id, long long))o11)(s, c, a1, a2);
}
static IMP o12 = NULL; static void h12(id s, SEL c, id a1) {
    @try { wlog(LOG_REQ, @"\n##### onSeclectTabItem #####\n%@", dumpObjectFull(a1)); } @catch (NSException *e) {}
    if (o12) ((void (*)(id, SEL, id))o12)(s, c, a1);
}

/* ---------------- v10：曲线数据通道（MoneyFlowView） ---------------- */

static NSString *gCurveRaw = nil;      // 曲线数据原始 dump
static NSString *gCurveTime = nil;
static int gCurveHit = 0;

static IMP o13 = NULL; static void h13(id s, SEL c, id a1) {
    @try {
        NSString *dump = dumpObjectFull(a1);
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        [gLock lock];
        gCurveRaw = dump;
        gCurveTime = [df stringFromDate:[NSDate date]];
        gCurveHit++;
        [gLock unlock];
        wlog(LOG_CURVE, @"\n########## handleSpeedReceiveData #%d ##########\n%@", gCurveHit, dump);
        @try {
            [dump writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
                   atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o13) ((void (*)(id, SEL, id))o13)(s, c, a1);
}

static IMP o14 = NULL; static void h14(id s, SEL c) {
    @try { wlog(LOG_CURVE, @"--- requestDataFromServer ---"); } @catch (NSException *e) {}
    if (o14) ((void (*)(id, SEL))o14)(s, c);
}

/* ---------------- v11：全面覆盖曲线可能路径 ---------------- */

static IMP o15=NULL,o16=NULL,o17=NULL,o18=NULL,o19=NULL,o20=NULL,o21=NULL,o22=NULL;

// CapitalFlowWidgetView 的四个无参入口
static void h15(id s, SEL c) { @try{wlog(LOG_CURVE,@"[CFW] requestDataFromServer");}@catch(NSException*e){} if(o15)((void(*)(id,SEL))o15)(s,c); }
static void h16(id s, SEL c) { @try{wlog(LOG_CURVE,@"[CFW] setModelData");}@catch(NSException*e){} if(o16)((void(*)(id,SEL))o16)(s,c); }
static void h17(id s, SEL c) { @try{wlog(LOG_CURVE,@"[CFW] reloadData");}@catch(NSException*e){} if(o17)((void(*)(id,SEL))o17)(s,c); }

// requestCodeList:  [v24@0:8q16]
static void h22(id s, SEL c, long long a1) {
    @try{wlog(LOG_CURVE,@"[CFW] requestCodeList: %lld", a1);}@catch(NSException*e){}
    if(o22)((void(*)(id,SEL,long long))o22)(s,c,a1);
}

// MoneyFlowView setLineChart:
static void h18(id s, SEL c, id chart) {
    @try{wlog(LOG_CURVE,@"\n[MFV] setLineChart:\n%@", dumpObjectFull(chart));}@catch(NSException*e){}
    if(o18)((void(*)(id,SEL,id))o18)(s,c,chart);
}

// WKWebView evaluateJavaScript:completionHandler:
static void h19(id s, SEL c, id js, id handler) {
    @try{
        NSString *t = [js isKindOfClass:[NSString class]] ? (NSString*)js : [js description];
        wlog(LOG_CURVE,@"\n[WK] JS(%lu字): %@", (unsigned long)t.length,
             t.length>3000?[t substringToIndex:3000]:t);
    }@catch(NSException*e){}
    if(o19)((void(*)(id,SEL,id,id))o19)(s,c,js,handler);
}

// UIWebView stringByEvaluatingJavaScriptFromString:
static id h20(id s, SEL c, id js) {
    @try{
        NSString *t = [js isKindOfClass:[NSString class]] ? (NSString*)js : [js description];
        wlog(LOG_CURVE,@"\n[UIW] JS(%lu字): %@", (unsigned long)t.length,
             t.length>3000?[t substringToIndex:3000]:t);
    }@catch(NSException*e){}
    return o20 ? ((id(*)(id,SEL,id))o20)(s,c,js) : nil;
}

// pagejump:webView:
static id h21(id s, SEL c, id a1, id a2) {
    @try{wlog(LOG_CURVE,@"[CFW] pagejump: %@ webView:%@", a1, a2);}@catch(NSException*e){}
    return o21 ? ((id(*)(id,SEL,id,id))o21)(s,c,a1,a2) : nil;
}

/* ---------------- v12：ZJLX 页面控制器数据通道 ---------------- */

static IMP o23=NULL,o24=NULL,o25=NULL;

// 当前分组更新消息 —— 曲线刷新的核心入口
static void h23(id s, SEL c, id a1) {
    @try {
        wlog(LOG_CURVE, @"\n########## [ZJLX] processCurrentGroupUpdatedMsg ##########\n%@",
             dumpObjectFull(a1));
        @try {
            id l = [s valueForKey:@"leftDetailsVC"];
            id r = [s valueForKey:@"rightDetailsVC"];
            id d = [s valueForKey:@"detailsController"];
            wlog(LOG_CURVE, @"  left  = %s\n  right = %s\n  detail= %s",
                 l ? object_getClassName(l) : "nil",
                 r ? object_getClassName(r) : "nil",
                 d ? object_getClassName(d) : "nil");
        } @catch (NSException *e) {}
        @try {
            [dumpObjectFull(a1) writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
                                 atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o23) ((void (*)(id, SEL, id))o23)(s, c, a1);
}

// tab 点击
static void h24(id s, SEL c, id a1) {
    @try { wlog(LOG_CURVE, @"[ZJLX] onHeadClick: %@", a1); } @catch (NSException *e) {}
    if (o24) ((void (*)(id, SEL, id))o24)(s, c, a1);
}

// 取子控制器
static id h25(id s, SEL c, long long idx) {
    id r = o25 ? ((id (*)(id, SEL, long long))o25)(s, c, idx) : nil;
    @try {
        wlog(LOG_CURVE, @"[ZJLX] getDetailController: %lld → %s",
             idx, r ? object_getClassName(r) : "nil");
        @try {
            [dumpObjectFull(r) writeToFile:[OUT_DIR stringByAppendingPathComponent:@"detail.txt"]
                                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    return r;
}

static void cacheCurve(id view);
static void cacheCapsule(id view);

/* ---------------- v45：RankListDetailsController 数据入口 ---------------- */

static IMP oRLDC = NULL, oRLDC2 = NULL, oRLDC3 = NULL;

// 数据到达
static void hRLDC(id s, SEL c, id d, long long rt) {
    @try {
        NSMutableString *o = [NSMutableString stringWithFormat:
            @"\n########## [RLDC] onSpeedUpReceive rt=%lld ##########\n%@", rt, dumpObjectFull(d)];
        @try {
            id ds = [s valueForKey:@"rankListDataSource"];
            [o appendFormat:@"\n--- rankListDataSource ---\n%@\n", dumpObjectFull(ds)];
        } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"%@", o);
        @try {
            [o writeToFile:[OUT_DIR stringByAppendingPathComponent:@"rldc.txt"]
               atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (oRLDC) ((void (*)(id, SEL, id, long long))oRLDC)(s, c, d, rt);
}

// 主动刷新
static void hRLDC2(id s, SEL c) {
    @try { wlog(LOG_CURVE, @"[RLDC] onRefreshData"); } @catch (NSException *e) {}
    if (oRLDC2) ((void (*)(id, SEL))oRLDC2)(s, c);
}

static void hRLDC3(id s, SEL c) {
    @try {
        wlog(LOG_CURVE, @"[RLDC] refreshScreenData");
        @try {
            id ds = [s valueForKey:@"rankListDataSource"];
            wlog(LOG_CURVE, @"  rankListDataSource = %@", dumpObjectFull(ds));
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (oRLDC3) ((void (*)(id, SEL))oRLDC3)(s, c);
}

/* ---------------- v43：cell 生成 hook ---------------- */

static IMP oCell = NULL;

static id hCell(id s, SEL c, id tv, id indexPath) {
    id cell = nil;
    if (oCell) cell = ((id (*)(id, SEL, id, id))oCell)(s, c, tv, indexPath);
    @try {
        NSInteger sec = 0, row = 0;
        @try { sec = [[indexPath valueForKey:@"section"] integerValue]; } @catch (NSException *e) {}
        @try { row = [[indexPath valueForKey:@"row"] integerValue]; } @catch (NSException *e) {}
        // 限流：每 25 个 cell dump 一次，避免日志爆炸
        static int n = 0;
        n++;
        if (n <= 5 || n % 25 == 0) {
            NSString *d = dumpObjectFull(cell);
            wlog(LOG_CURVE, @"\n[CELL s=%ld r=%ld #%d]\n%@", (long)sec, (long)row, n, d);
            @try {
                [d writeToFile:[OUT_DIR stringByAppendingPathComponent:
                    [NSString stringWithFormat:@"cell_%d.txt", n]]
                   atomically:YES encoding:NSUTF8StringEncoding error:nil];
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    return cell;
}

/* ---------------- v24：定时自动扫描，不依赖用户点击 ---------------- */

static NSMutableSet *gViewClasses = nil;
static NSArray *gIndustryRows = nil;
static NSString *gIndustryTime = nil;
static int gModelRowCount = 0;            // v54：模型层拿到的行数（0 = 还没成功）
static int gModelFilled = 0;              // v56：其中真正有数值的行数

/* ---------------- v54：直接从模型树取行业榜数值（不依赖读屏） ---------------- */

// 安全读 @ 类型 ivar：先验指针再转，避免 SIGBUS
static id safeIvarObject(id obj, Ivar iv) {
    if (!obj || !iv) return nil;
    const char *t = ivar_getTypeEncoding(iv);
    if (!t || t[0] != '@') return nil;
    char *base = (char *)(__bridge void *)obj;
    void *raw = *(void **)(base + ivar_getOffset(iv));
    if (!raw) return nil;
    Class vc = object_getClass((__bridge id)raw);
    if (!vc) return nil;
    return (__bridge id)raw;
}

// 沿继承链按名字找 ivar 并取值（KVC 没有 getter 时用）
static id ivarObjectNamed(id obj, const char *name) {
    if (!obj || !name) return nil;
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) {
            id v = safeIvarObject(obj, iv);
            if (v) return v;
        }
    }
    return nil;
}

static NSString *stringOfAny(id v) {
    if (!v) return @"";
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    @try {
        if ([v isKindOfClass:[NSAttributedString class]])
            return [(NSAttributedString *)v string] ?: @"";
        if ([v respondsToSelector:@selector(stringValue)]) {
            NSString *s = [(id)v stringValue];
            if ([s isKindOfClass:[NSString class]] && s.length) return s;
        }
        NSString *d = [v description];
        if (d.length > 200) d = [d substringToIndex:200];
        return d ?: @"";
    } @catch (NSException *e) { return @""; }
}

// 一个 RankListCellModel（或任意 cell 对象）里抽值：先试常见字段名，再兜底扫 ivar
static NSString *cellValueOf(id cell) {
    if (!cell) return @"";
    if ([cell isKindOfClass:[NSString class]] || [cell isKindOfClass:[NSNumber class]])
        return stringOfAny(cell);
    static const char *pref[] = {
        "mValue", "_mValue", "value", "_value", "mText", "_mText",
        "mTitle", "mTitleText", "mDisplayValue", "mShowValue",
        "mStrValue", "mContent", "mDataString", "mNumber", NULL
    };
    for (int i = 0; pref[i]; i++) {
        id v = ivarObjectNamed(cell, pref[i]);
        NSString *s = stringOfAny(v);
        if (s.length) return s;
    }
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(object_getClass(cell), &n);
    NSString *found = nil;
    for (unsigned int i = 0; i < n && !found; i++) {
        @try {
            id v = safeIvarObject(cell, ivs[i]);
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length])
                found = v;
            else if ([v isKindOfClass:[NSNumber class]])
                found = [(NSNumber *)v stringValue];
        } @catch (NSException *e) {}
    }
    if (ivs) free(ivs);
    return found ?: @"";
}

// 一次遍历 unitModelByCodeDict → sectionItem → indicatorCellDict，返回 124 行
// 行格式：[名称, 代码, 指标0值, 指标1值, ...]（指标顺序 = ds.indicatorList）
static NSArray *gProbeIds;          // v61 前置声明
static void ensureProbeIds(void);
static NSArray *collectIndustryFromModel(id ds) {
    NSMutableArray *rows = [NSMutableArray array];
    @try {
        if (!ds) return rows;
        id dict = ivarObjectNamed(ds, "unitModelByCodeDict");
        if (![dict isKindOfClass:[NSDictionary class]] || [(NSDictionary *)dict count] == 0)
            return rows;

        id codeList  = ivarObjectNamed(ds, "sectionWindCodeList");
        id idxList   = ivarObjectNamed(ds, "indicatorList");
        NSArray *indicators = [idxList isKindOfClass:[NSArray class]] ? (NSArray *)idxList : @[];
        NSArray *order = ([codeList isKindOfClass:[NSArray class]] && [(NSArray *)codeList count])
            ? (NSArray *)codeList
            : [[(NSDictionary *)dict allKeys] sortedArrayUsingSelector:@selector(compare:)];
        if (!order) order = [NSArray array];

        for (id code in order) {
            @try {
                id unit = [(NSDictionary *)dict objectForKey:code];
                if (!unit) continue;
                id item = ivarObjectNamed(unit, "sectionItem");
                if (!item) continue;
                id cd = ivarObjectNamed(item, "indicatorCellDict");

                NSMutableArray *vals = [NSMutableArray array];
                NSString *name = @"";
                NSMutableDictionary *byInd = [NSMutableDictionary dictionary];
                if ([cd isKindOfClass:[NSDictionary class]]) {
                    // v60：key 集合一变就打一次，用来发现新回来的指标 ID
                    if ([(NSDictionary *)cd count]) {
                        static NSString *lastKs = nil;
                        NSArray *sorted = [[(NSDictionary *)cd allKeys] sortedArrayUsingComparator:
                            ^NSComparisonResult(id a, id b) {
                                return [stringOfAny(a) compare:stringOfAny(b) options:NSNumericSearch];
                            }];
                        NSMutableString *ks = [NSMutableString string];
                        for (id k in sorted) [ks appendFormat:@"%@,", stringOfAny(k)];
                        if (!lastKs || ![lastKs isEqualToString:ks]) {
                            wlog(LOG_CURVE, @"[CELLKEYS] %@ : %@", stringOfAny(code), ks);
                            lastKs = [ks copy];
                        }
                    }
                    for (id k in (NSDictionary *)cd) {
                        id cell = [(NSDictionary *)cd objectForKey:k];
                        NSString *val = cellValueOf(cell);
                        NSString *ks = [k isKindOfClass:[NSNumber class]] ? [(NSNumber *)k stringValue]
                                                                       : stringOfAny(k);
                        byInd[ks] = val;
                        if ([ks isEqualToString:@"131"] && val.length) name = val;
                    }
                }
                for (id ind in indicators) {
                    NSString *ks = [ind isKindOfClass:[NSNumber class]] ? [(NSNumber *)ind stringValue]
                                                                       : stringOfAny(ind);
                    [vals addObject:byInd[ks] ?: @""];
                }
                if (!name.length) name = stringOfAny(ivarObjectNamed(item, "sectionName"));
                if (!name.length) name = stringOfAny(byInd[@"131"]);
                if (!name.length) name = stringOfAny(code);

                NSMutableArray *row = [NSMutableArray arrayWithCapacity:vals.count + 2];
                [row addObject:name];
                [row addObject:stringOfAny(code)];
                [row addObjectsFromArray:vals];
                [rows addObject:row];
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    return rows;
}

// 模型层结果落盘 + 覆盖 /industry 数据源（v59：按周期隔离累积）
// gProbeIds 在 collectIndustryFromModel 之前已定义（v61 前置声明处）

/* v66：周期只认指标 ID，不认 UI 索引
   389/390/391=当日  392/393/394=5日  395/396/397=10日  398/399/400=20日  401/402/403=60日 */
static NSString *const kPeriodNames[5] = { @"当日实时", @"5日", @"10日", @"20日", @"60日" };

static int periodFromIndicatorList(id indList) {
    if (![indList isKindOfClass:[NSArray class]]) return -1;
    for (id v in (NSArray *)indList) {
        int n = [stringOfAny(v) intValue];
        if (n == 389 || n == 390 || n == 391) return 0;
        if (n == 392 || n == 393 || n == 394) return 1;
        if (n == 395 || n == 396 || n == 397) return 2;
        if (n == 398 || n == 399 || n == 400) return 3;
        if (n == 401 || n == 402 || n == 403) return 4;
    }
    return -1;
}
static NSString *gLastPage = nil;                 // v69：最近一次看到的真实页面
static NSString *gPeriodPage[5] = { nil, nil, nil, nil, nil };   // 每个周期数据来自哪页
static NSMutableDictionary *gAccumByPeriod = nil;   // @(period) -> {code: row}

static void ensureProbeIds(void) {
    if (gProbeIds) return;
    NSMutableArray *a = [NSMutableArray arrayWithObjects:@131, @81, @59, @75, @4, nil];
    for (int i = 385; i <= 405; i++) [a addObject:@(i)];
    gProbeIds = a;
}
static NSMutableDictionary *gPeriodRows = nil;      // @(period) -> NSArray rows
static NSMutableArray      *gPeriodNames = nil;     // [周期名]，从分段控件读

static void writeIndustryMulti(void) {
    @try {
        if (!gPeriodRows) return;
        NSMutableArray *periods = [NSMutableArray array];
        int ready = 0;
        for (int i = 0; i < 5; i++) {
            NSArray *rows = gPeriodRows[@(i)];
            if (!rows) rows = @[];
            NSUInteger filled = 0;
            for (NSArray *r in rows) {
                if (![r isKindOfClass:[NSArray class]]) continue;
                for (NSUInteger k = 3; k < r.count; k++)
                    if (stringOfAny(r[k]).length) { filled++; break; }
            }
            if (rows.count >= 100 && filled >= 100) ready++;
            [periods addObject:@{ @"index": @(i), @"name": kPeriodNames[i],
                                  @"page": gPeriodPage[i] ?: @"unknown",
                                  @"count": @(rows.count), @"filled": @(filled),
                                  @"rows": rows }];
        }
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        NSData *jd = [NSJSONSerialization dataWithJSONObject:
                      @{ @"time": [df stringFromDate:[NSDate date]],
                         @"source": @"model",
                         @"scheme": @"indicator-id",
                         @"page": @"industry",
                         @"last_page": gLastPage ?: @"unknown",
                         @"ready": @(ready >= 5),
                         @"periods": periods }
                                                    options:NSJSONWritingPrettyPrinted error:nil];
        if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"industry_multi.json"] atomically:YES];
        static int lastReady = -1;
        if (ready != lastReady) {
            wlog(LOG_CURVE, @"[MULTI] 周期就绪 %d/5", ready);
            lastReady = ready;
        }
    } @catch (NSException *e) {}
}

static void publishIndustryModel(NSArray *rows, int period) {
    if (!rows.count) return;
    @try {
        if (!gAccumByPeriod) gAccumByPeriod = [NSMutableDictionary dictionary];
        if (!gPeriodRows) gPeriodRows = [NSMutableDictionary dictionary];
        NSMutableDictionary *accum = gAccumByPeriod[@(period)];
        if (!accum) { accum = [NSMutableDictionary dictionary]; gAccumByPeriod[@(period)] = accum; }
        NSUInteger ncol = 2;

        // 1) 累积：同一周期内不同屏互相补齐；空值绝不覆盖已有数值
        for (id r in rows) {
            if (![r isKindOfClass:[NSArray class]]) continue;
            NSArray *nr = (NSArray *)r;
            if (nr.count < 2) continue;
            if (nr.count > ncol) ncol = nr.count;
            NSString *code = stringOfAny(nr[1]);
            if (!code.length) continue;
            NSMutableArray *acc = accum[code];
            if (!acc) { accum[code] = [NSMutableArray arrayWithArray:nr]; continue; }
            for (NSUInteger i = 0; i < nr.count; i++) {
                NSString *nv = stringOfAny(nr[i]);
                if (!nv.length) continue;
                while (acc.count <= i) [acc addObject:@""];
                acc[i] = nv;
            }
        }

        // 2) 按 unit 顺序输出 —— 一个板块都不能少
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:rows.count];
        NSUInteger filled = 0;
        for (id r in rows) {
            if (![r isKindOfClass:[NSArray class]]) continue;
            NSArray *nr = (NSArray *)r;
            NSString *code = nr.count >= 2 ? stringOfAny(nr[1]) : @"";
            NSArray *acc = accum[code];
            NSString *name = acc.count ? stringOfAny(acc[0]) : @"";
            if (!name.length && nr.count) name = stringOfAny(nr[0]);
            NSMutableArray *row = [NSMutableArray arrayWithCapacity:ncol];
            [row addObject:name.length ? name : code];
            [row addObject:code];
            BOOL hasVal = NO;
            for (NSUInteger i = 2; i < ncol; i++) {
                NSString *v = (acc.count > i) ? stringOfAny(acc[i]) : @"";
                [row addObject:v];
                if (i >= 3 && v.length) hasVal = YES;
            }
            if (hasVal) filled++;
            [out addObject:row];
        }
        if (!out.count) return;

        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        NSString *t = [df stringFromDate:[NSDate date]];
        gPeriodRows[@(period)] = out;
        if (period >= 0 && period < 5) gPeriodPage[period] = @"industry";

        if (period == 0) {
            [gLock lock];
            gIndustryRows = out;
            gIndustryTime = t;
            gModelRowCount = (int)out.count;
            gModelFilled = (int)filled;
            [gLock unlock];
        }

        wlog(LOG_CURVE, @"[MODEL] period=%d unit=%lu 有值=%lu",
             period, (unsigned long)out.count, (unsigned long)filled);

        NSString *fn = [NSString stringWithFormat:@"industry_p%d", period];
        NSMutableString *txt = [NSMutableString string];
        for (NSArray *r in out) [txt appendFormat:@"%@\n", [r componentsJoinedByString:@" | "]];
        [txt writeToFile:[OUT_DIR stringByAppendingPathComponent:[fn stringByAppendingString:@".txt"]]
              atomically:YES encoding:NSUTF8StringEncoding error:nil];
        NSData *jd = [NSJSONSerialization dataWithJSONObject:
                      @{ @"time": t ?: @"", @"source": @"model", @"period": @(period),
                         @"count": @(out.count), @"filled": @(filled), @"rows": out }
                                                    options:NSJSONWritingPrettyPrinted error:nil];
        if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:[fn stringByAppendingString:@".json"]]
                     atomically:YES];

        if (period == 0) {
            NSMutableString *t2 = [NSMutableString string];
            for (NSArray *r in out) [t2 appendFormat:@"%@\n", [r componentsJoinedByString:@" | "]];
            [t2 writeToFile:[OUT_DIR stringByAppendingPathComponent:@"industry_model.txt"]
                 atomically:YES encoding:NSUTF8StringEncoding error:nil];
            if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"industry_model.json"] atomically:YES];
        }
        writeIndustryMulti();
    } @catch (NSException *e) {}
}

// 自动滚动采集用的状态
static UIView *gRankView = nil;
static NSArray *rebuildTable(id rankView);   // 前置声明

/* ---------------- v57：主动订阅行业榜全部代码 ----------------
   App 自己只对首屏 15 个代码发 MarketSubArgs，滚动不会补订阅，
   所以界面滑下去全是 --。这里拿 sectionWindCodeList 的 124 个代码自己发一次。 */

static int gSubAllTries = 0;

/* ---------------- v58/v59：找周期切换控件（当日实时 / 5日 / 10日 / 20日 / 60日） ---------------- */

static id   gPeriodSeg  = nil;    // 周期分段控件
static int  gPeriodStep = 0;      // 扫描步数，0..10
static BOOL gPeriodDone = NO;    // v62：重开轮扫，每周期停 30 秒

static NSString *segText(id sg) {
    if (!sg) return @"?";
    if ([sg isKindOfClass:[NSString class]]) return sg;
    const char *names[] = {"title", "_title", "text", "_text", "normalTitle", "_normalTitle",
                           "name", "_name", "value", "_value", NULL};
    for (int i = 0; names[i]; i++) {
        @try {
            NSString *s = stringOfAny(ivarObjectNamed(sg, names[i]));
            if (s.length && ![s hasPrefix:@"<"]) return s;
        } @catch (NSException *e) {}
    }
    @try { return [sg description]; } @catch (NSException *e) { return @"?"; }
}

// 遍历窗口树，把所有分段控件（STSegmentedControl / UISegmentedControl 等）的分段文本打出来
static void dumpSegments(void) {
    @try {
        NSMutableArray *stack = [NSMutableArray array];
        @try {
            for (UIWindow *w in [UIApplication sharedApplication].windows) [stack addObject:w];
        } @catch (NSException *e) { return; }
        NSMutableSet *seen = [NSMutableSet set];
        int guard = 0;
        while (stack.count && guard++ < 5000) {
            UIView *v = [stack lastObject];
            [stack removeLastObject];
            NSString *cn = NSStringFromClass([v class]);
            if ([cn containsString:@"SegmentedControl"] || [cn containsString:@"SegmentView"]) {
                NSMutableString *s = [NSMutableString stringWithFormat:@"[SEG] %@", cn];
                @try {
                    id idx = [v valueForKey:@"selectedSegmentIndex"];
                    if (idx) [s appendFormat:@" idx=%@", idx];
                } @catch (NSException *e) {}
                @try {
                    id segs = [v valueForKey:@"segments"];
                    if ([segs isKindOfClass:[NSArray class]] && [(NSArray *)segs count]) {
                        [s appendString:@" ["];
                        for (id sg in (NSArray *)segs) [s appendFormat:@"%@ | ", segText(sg)];
                        [s appendString:@"]"];
                    }
                } @catch (NSException *e) {}
                if (![seen containsObject:s]) {
                    [seen addObject:s];
                    wlog(LOG_CURVE, @"%@", s);
                }
                // v59：认领周期控件（分段里有「5日 / 10日 / 20日 / 60日」的那个）
                if (!gPeriodSeg && ([s containsString:@"5日"] || [s containsString:@"10日"]
                                    || [s containsString:@"20日"] || [s containsString:@"60日"])) {
                    gPeriodSeg = v;
                    NSMutableArray *names = [NSMutableArray array];
                    @try {
                        id segs = [v valueForKey:@"segments"];
                        if ([segs isKindOfClass:[NSArray class]])
                            for (id sg in (NSArray *)segs) [names addObject:segText(sg)];
                    } @catch (NSException *e) {}
                    if (names.count) gPeriodNames = names;
                    wlog(LOG_CURVE, @"[PERIOD] 认领周期控件，%lu 段: %@",
                         (unsigned long)names.count, [names componentsJoinedByString:@" | "]);
                }
            }
            @try { for (UIView *sub in v.subviews) [stack addObject:sub]; }
            @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
}

// 只打印 ivar 名字（不取值，零风险），用来找 period / cycle 之类的字段
static void dumpIvarNames(const char *clsName) {
    @try {
        Class c = objc_getClass(clsName);
        if (!c) return;
        NSMutableString *s = [NSMutableString stringWithFormat:@"[IVARS] %s:", clsName];
        unsigned int n = 0;
        Ivar *ivs = class_copyIvarList(c, &n);
        for (unsigned int i = 0; i < n; i++) {
            const char *nm = ivar_getName(ivs[i]);
            if (nm) [s appendFormat:@" %s", nm];
        }
        if (ivs) free(ivs);
        wlog(LOG_MET, @"%@", s);
    } @catch (NSException *e) {}
}

// v59：每 10 秒切一个周期，切完让采集跟上去，5 个周期走两圈（100 秒）
static void drivePeriodSweep(void) {
    @try {
        if (!gPeriodSeg || gPeriodDone) return;
        if (gPeriodStep >= 10) {
            gPeriodDone = YES;
            // 扫描结束，切回「当日实时」，别把用户界面留在别的周期上
            @try {
                [gPeriodSeg setValue:@(0) forKey:@"selectedSegmentIndex"];
                if ([gPeriodSeg respondsToSelector:@selector(sendActionsForControlEvents:)])
                    [gPeriodSeg sendActionsForControlEvents:UIControlEventValueChanged];
            } @catch (NSException *e) {}
            wlog(LOG_CURVE, @"[PERIOD] 扫描完成，已切回 0");
            writeIndustryMulti();
            return;
        }
        int target = gPeriodStep / 2;
        int cur = 0;
        @try { cur = [[gPeriodSeg valueForKey:@"selectedSegmentIndex"] intValue]; } @catch (NSException *e) { return; }
        if (cur != target) {
            @try {
                [gPeriodSeg setValue:@(target) forKey:@"selectedSegmentIndex"];
                if ([gPeriodSeg respondsToSelector:@selector(sendActionsForControlEvents:)])
                    [gPeriodSeg sendActionsForControlEvents:UIControlEventValueChanged];
                gSubAllTries = 0;   // v63：换周期重新允许补订阅
                wlog(LOG_CURVE, @"[PERIOD] 切到 %d（原 %d）", target, cur);
            } @catch (NSException *e) {
                wlog(LOG_CURVE, @"[PERIOD] 切换失败: %@", e.reason);
            }
        }
        gPeriodStep++;
    } @catch (NSException *e) {}
}

static void subscribeAllIndustry(id ds) {
    @try {
        if (!gMgr) return;
        if (gSubAllTries >= 40) return;
        id codeList = ivarObjectNamed(ds, "sectionWindCodeList");
        id indList  = ivarObjectNamed(ds, "indicatorList");
        if (![codeList isKindOfClass:[NSArray class]] || [(NSArray *)codeList count] == 0) return;
        if (![indList isKindOfClass:[NSArray class]] || [(NSArray *)indList count] == 0) return;
        Class subCls = objc_getClass("MarketSubArgs");
        if (!subCls) { wlog(LOG_REQ, @"[SUBALL] 找不到 MarketSubArgs"); return; }

        id args = [[subCls alloc] init];
        @try { [args setValue:codeList forKey:@"WindCodes"]; }
        @catch (NSException *e) { wlog(LOG_REQ, @"[SUBALL] 设 WindCodes 失败: %@", e.reason); return; }
        @try { [args setValue:indList forKey:@"SubArray"]; } @catch (NSException *e) {}
        @try { [args setValue:@(7) forKey:@"requestType"]; } @catch (NSException *e) {}
        @try {
            id vc = [gRankView valueForKey:@"viewController"];
            if (vc) [args setValue:vc forKey:@"receiver"];
        } @catch (NSException *e) {}

        gSubAllTries++;
        wlog(LOG_REQ, @"[SUBALL] 第 %d 次：订阅 %lu 个代码 × %lu 个指标",
             gSubAllTries, (unsigned long)[(NSArray *)codeList count], (unsigned long)[(NSArray *)indList count]);
        if (o2)      ((void (*)(id, SEL, id, BOOL))o2)(gMgr, @selector(doSpeedUpRequest::), args, NO);
        else if (o1) ((void (*)(id, SEL, id))o1)(gMgr, @selector(doSpeedUpRequest:), args);
    } @catch (NSException *e) {
        wlog(LOG_REQ, @"[SUBALL] 异常: %@", e.reason);
    }
}
static void dumpClassMethods(const char *name);
static IMP swz(Class cls, const char *selName, IMP newImp);
static CGFloat gScrollY = 0;
static NSMutableDictionary *gScanRowsDict = nil;   // 行首文本 -> 整行
static int gScanPass = 0;
static time_t gLastScanTick = 0;

// 收集所有 UITableView
static void collectTables(id root, NSMutableArray *out) {
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    int guard = 0;
    while (stack.count && guard++ < 6000) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        if ([v isKindOfClass:[UITableView class]]) [out addObject:v];
        for (UIView *s in v.subviews) [stack addObject:s];
    }
}

static NSInteger gCurRow = 0;

// 用 scrollToRowAtIndexPath 滚动（比 setContentOffset 可靠，会触发 cell 复用）
static BOOL scrollStep(id rankView) {
    @try {
        NSMutableArray *tables = [NSMutableArray array];
        collectTables(rankView, tables);
        if (tables.count == 0) return NO;

        NSInteger maxRows = 0;
        for (UITableView *tv in tables) {
            NSInteger secs = [tv numberOfSections];
            NSInteger total = secs;   // 该表格每个 section 就是一行
            if (total > maxRows) maxRows = total;
        }
        if (maxRows <= 0) return NO;

        gCurRow += 15;  // v56：每步滚一屏（约 15 行），124 行 9 步 ≈ 36 秒
        if (gCurRow >= maxRows) { gCurRow = 0; gScanPass++; }

        for (UITableView *tv in tables) {
            NSInteger secs = [tv numberOfSections];
            if (secs <= 0) continue;
            NSInteger target = MIN(gCurRow, secs - 1);
            // 每行是一个 section，row 固定 0
            if ([tv numberOfRowsInSection:target] > 0) {
                [tv scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:target]
                            atScrollPosition:UITableViewScrollPositionTop animated:NO];
            } else {
                CGRect r = [tv rectForSection:target];
                [tv setContentOffset:CGPointMake(0, r.origin.y) animated:NO];
            }
        }
        return YES;
    } @catch (NSException *e) { return NO; }
}

// 一行文本采集并合并（首列去重，有数值的版本优先）
static void collectCurrentScreen(id rankView) {
    @try {
        NSArray *rows = rebuildTable(rankView);
        if (!gScanRowsDict) gScanRowsDict = [NSMutableDictionary dictionary];
        for (NSArray *r in rows) {
            if (r.count < 2) continue;
            NSString *key = r[0];
            if ([key isEqualToString:@"行业名称"]) continue;   // 表头

            // 判断这一行是否带真实数值（第 3 列不是 "--"）
            BOOL newHasData = (r.count >= 3 && ![r[2] isEqualToString:@"--"]);
            NSArray *old = gScanRowsDict[key];
            BOOL oldHasData = (old && old.count >= 3 && ![old[2] isEqualToString:@"--"]);

            if (!old) {
                gScanRowsDict[key] = r;          // 首次见到
            } else if (newHasData && !oldHasData) {
                gScanRowsDict[key] = r;          // 旧的是空值，用新的覆盖
            }
            // 否则保留已有的（避免有值被 "--" 冲掉）
        }
    } @catch (NSException *e) {}
}

// 每次调用滚动一小步
// 把累积结果输出
static void flushScanResults(void) {
    @try {
        // v55：模型层已经接管数据源，读屏结果不再覆盖（否则会把 124 行冲成 14 行）
        if (gModelRowCount > 0) return;
        if (!gScanRowsDict || gScanRowsDict.count == 0) return;
        NSArray *keys = [[gScanRowsDict allKeys] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray *all = [NSMutableArray array];
        for (NSString *k in keys) [all addObject:gScanRowsDict[k]];

        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        [gLock lock];
        gIndustryRows = all;
        gIndustryTime = [df stringFromDate:[NSDate date]];
        [gLock unlock];

        NSString *txt = [all componentsJoinedByString:@"\n"];
        [txt writeToFile:[OUT_DIR stringByAppendingPathComponent:@"industry_all.txt"]
              atomically:YES encoding:NSUTF8StringEncoding error:nil];
        @try {
            NSData *jd = [NSJSONSerialization dataWithJSONObject:
                          @{ @"time": gIndustryTime ?: @"", @"rows": all }
                                                          options:NSJSONWritingPrettyPrinted error:nil];
            if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"industry.json"] atomically:YES];
        } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"[SCAN] 已累积 %lu 行（第 %d 轮）",
             (unsigned long)all.count, gScanPass);
    } @catch (NSException *e) {}
}

// 按 UILabel 的屏幕坐标重建表格行
static NSArray *rebuildTable(id rankView) {
    NSMutableArray *debug = [NSMutableArray array];   // 调试用：全部 label
    NSMutableArray *lefts  = [NSMutableArray array];   // 名称列（x 小）
    NSMutableArray *rights = [NSMutableArray array];   // 数值列（x 大）
    @try {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:rankView];
        int guard = 0;
        while (stack.count && guard++ < 6000) {
            UIView *v = [stack lastObject];
            [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *l = (UILabel *)v;
                if (l.text.length) {
                    CGRect r = [l convertRect:l.bounds toView:nil];
                    NSDictionary *d = @{ @"x": @(r.origin.x), @"y": @(r.origin.y), @"t": l.text };
                    [debug addObject:d];
                    if (r.origin.x < 172.0) [lefts addObject:d];
                    else [rights addObject:d];
                }
            }
            for (UIView *s in v.subviews) [stack addObject:s];
        }
        // 输出原始坐标，便于诊断
        static time_t lastDbg = 0;
        time_t now = time(NULL);
        if (NO && now - lastDbg > 10 && debug.count > 0) {   // v49：关闭 label 调试输出
            lastDbg = now;
            NSMutableString *s = [NSMutableString stringWithFormat:
                @"labels=%lu  lefts=%lu  rights=%lu\n",
                (unsigned long)debug.count, (unsigned long)lefts.count, (unsigned long)rights.count];
            [s appendString:@"-- lefts (x<172) --\n"];
            int n = 0;
            for (NSDictionary *d in lefts) {
                if (n++ > 12) break;
                [s appendFormat:@"  x=%6.1f y=%7.1f  %@\n",
                 [d[@"x"] doubleValue], [d[@"y"] doubleValue], d[@"t"]];
            }
            [s appendString:@"-- tableView 状态 --\n"];
            NSMutableArray *tabs = [NSMutableArray array];
            collectTables(rankView, tabs);
            for (UITableView *tv in tabs) {
                [s appendFormat:@"  %s sections=%ld rows0=%ld rowsAll=%ld contentH=%.0f offsetY=%.0f boundsH=%.0f\n",
                 object_getClassName(tv),
                 (long)[tv numberOfSections],
                 (long)[tv numberOfRowsInSection:0],
                 (long)[tv numberOfRowsInSection:(tv.numberOfSections > 0 ? tv.numberOfSections - 1 : 0)],
                 tv.contentSize.height, tv.contentOffset.y, tv.bounds.size.height];
            }
            wlog(LOG_CURVE, @"\n[LABELS]\n%@", s);
            @try {
                [s writeToFile:[OUT_DIR stringByAppendingPathComponent:@"labels_dbg.txt"]
                    atomically:YES encoding:NSUTF8StringEncoding error:nil];
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}

    if (lefts.count == 0 && rights.count == 0) return @[];

    // 正确做法：全部 label 按 y 分组（同一行 y 相同），组内按 x 排序
    NSMutableArray *all = [NSMutableArray arrayWithArray:lefts];
    [all addObjectsFromArray:rights];
    [all sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"y"] compare:b[@"y"]];
    }];

    NSMutableArray *grouped = [NSMutableArray array];
    NSMutableArray *curGroup = nil;
    double curY = -1e9;
    for (NSDictionary *d in all) {
        double y = [d[@"y"] doubleValue];
        // 行高 50，同一行的名称/代码/数值 y 差可达 28，容差要放大
        if (fabs(y - curY) > 30.0) {
            if (curGroup) [grouped addObject:curGroup];
            curGroup = [NSMutableArray array];
            curY = y;
        }
        [curGroup addObject:d];
    }
    if (curGroup) [grouped addObject:curGroup];

    NSMutableArray *out = [NSMutableArray array];
    for (NSArray *g in grouped) {
        // 行内先按 x 排，x 相同再按 y 排（名称在代码上方）
        NSArray *sorted = [g sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSComparisonResult r = [a[@"x"] compare:b[@"x"]];
            if (r != NSOrderedSame) return r;
            return [a[@"y"] compare:b[@"y"]];
        }];
        NSMutableArray *texts = [NSMutableArray array];
        for (NSDictionary *d in sorted) [texts addObject:d[@"t"]];
        [out addObject:texts];
    }
    return out;
}

static void collectLabelTexts(UIView *v, NSMutableArray *out) {
    if (!v) return;
    @try {
        if ([v isKindOfClass:[UILabel class]]) {
            NSString *t = [(UILabel *)v text];
            if (t && t.length) [out addObject:t];
        }
        for (UIView *s in v.subviews) collectLabelTexts(s, out);
    } @catch (NSException *e) {}
}

static NSString *readTableCellsDump(id rankView) {
    NSMutableString *out = [NSMutableString string];
    @try {
        NSArray *rows = rebuildTable(rankView);
        [out appendFormat:@"重建 %lu 行\n\n", (unsigned long)rows.count];
        for (NSArray *r in rows) {
            [out appendFormat:@"%@\n", [r componentsJoinedByString:@" | "]];
        }
        // 同时缓存为 JSON
        if (rows.count) {
            NSDateFormatter *df = [[NSDateFormatter alloc] init];
            df.dateFormat = @"HH:mm:ss";
            [gLock lock];
            gIndustryRows = rows;
            gIndustryTime = [df stringFromDate:[NSDate date]];
            [gLock unlock];
            @try {
                NSData *jd = [NSJSONSerialization dataWithJSONObject:
                              @{ @"time": gIndustryTime ?: @"", @"rows": rows }
                                                              options:NSJSONWritingPrettyPrinted error:nil];
                if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"industry.json"] atomically:YES];
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    return out;
}

static void scanViewTreeAuto(UIView *v, int depth) {
    if (!v || depth > 14) return;
    @try {
        const char *cn = object_getClassName(v);
        if (!gViewClasses) gViewClasses = [NSMutableSet set];
        [gViewClasses addObject:[NSString stringWithUTF8String:cn]];
        // 曲线宿主
        if (strcmp(cn, "MoneyFlowMoneyFlowView") == 0) {
            cacheCurve((id)v);
        }
        // 「行业/概念」板块视图
        else if (strcmp(cn, "IndustryAndConceptCapsuleView") == 0) {
            cacheCapsule((id)v);
        }
        // v41：MultipleTableView 自己就是 dataSource，数据可能在它身上
        else if (strcmp(cn, "MultipleTableView") == 0) {
            static time_t lastMTV = 0;
            time_t now = time(NULL);
            if (now - lastMTV > 20) {
                lastMTV = now;
                NSString *d = dumpObjectFull((id)v);
                wlog(LOG_CURVE, @"\n[MTV-DUMP]\n%@", d);
                @try {
                    [d writeToFile:[OUT_DIR stringByAppendingPathComponent:@"mtv.txt"]
                       atomically:YES encoding:NSUTF8StringEncoding error:nil];
                } @catch (NSException *e) {}
            }
        }
        // 榜单视图：定期 dump 一次结构，找数据字段
        else if (strcmp(cn, "CapitalFlowWidgetView") == 0 ||
                 strcmp(cn, "RankListDetailsView") == 0) {
            static time_t lastDump = 0;
            time_t now = time(NULL);
            if (now - lastDump > 45) {
                lastDump = now;
                NSString *d = dumpObjectFull((id)v);
                wlog(LOG_CURVE, @"\n[LIST-DUMP %s]\n%@", cn, d);
                @try {
                    [d writeToFile:[OUT_DIR stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"list_%s.txt", cn]]
                       atomically:YES encoding:NSUTF8StringEncoding error:nil];
                } @catch (NSException *e) {}
            }
            // v28：数据在 RankListDetailsController 里，顺着 viewController 掏
            @try {
                id vc = [v valueForKey:@"viewController"];
                if (vc) {
                    static time_t lastVC = 0;
                    time_t now2 = time(NULL);
                    if (now2 - lastVC > 45) {
                        lastVC = now2;
                        NSString *vd = dumpObjectFull(vc);
                        wlog(LOG_CURVE, @"\n[VC-DUMP %s]\n%@",
                             object_getClassName(vc), vd);
                        @try {
                            [vd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"list_vc.txt"]
                                atomically:YES encoding:NSUTF8StringEncoding error:nil];
                        } @catch (NSException *e) {}
                    }
                }
            } @catch (NSException *e) {}

            // v29：controller 模型层是空的，数据只在 UI 层 —— 直接读 cell 文本
            @try {
                gRankView = (UIView *)v;   // 交给 0.5s 高频定时器滚动采集
            } @catch (NSException *e) {}
        }
        for (UIView *sub in v.subviews) scanViewTreeAuto(sub, depth + 1);
    } @catch (NSException *e) {}
}

static time_t gLastClassDump = 0;

static void dumpClassInventory(void) {
    @try {
        if (!gViewClasses || gViewClasses.count == 0) return;
        time_t now = time(NULL);
        if (now - gLastClassDump < 30) return;
        gLastClassDump = now;
        NSArray *sorted = [[gViewClasses allObjects] sortedArrayUsingSelector:@selector(compare:)];
        NSString *s = [sorted componentsJoinedByString:@"\n"];
        [s writeToFile:[OUT_DIR stringByAppendingPathComponent:@"viewclasses.txt"]
           atomically:YES encoding:NSUTF8StringEncoding error:nil];
        wlog(LOG_CURVE, @"[CLASSES] 当前视图树共 %lu 个类", (unsigned long)sorted.count);
    } @catch (NSException *e) {}
}

static void autoScan(void) {
    @try {
        @autoreleasepool {
            NSArray *wins = [[UIApplication sharedApplication] windows];
            for (UIWindow *w in wins) scanViewTreeAuto(w, 0);
            dumpClassInventory();

            // v44：类懒加载，等它出现后再 dump 方法表
            static BOOL dumpedRLDC = NO;
            if (!dumpedRLDC && objc_getClass("RankListDetailsController")) {
                dumpedRLDC = YES;
                dumpClassMethods("RankListDetailsController");
                dumpClassMethods("MultipleTableView");
                wlog(LOG_MET, @"v44 已 dump RankListDetailsController");

                // v45：挂数据入口
                Class rldc = objc_getClass("RankListDetailsController");
                if (rldc) {
                    oRLDC  = swz(rldc, "onSpeedUpReceive:responseType:", (IMP)hRLDC);
                    oRLDC2 = swz(rldc, "onRefreshData", (IMP)hRLDC2);
                    oRLDC3 = swz(rldc, "refreshScreenData", (IMP)hRLDC3);
                    wlog(LOG_MET, @"v45 RLDC hooks: recv=%d refresh=%d screen=%d",
                         oRLDC != NULL, oRLDC2 != NULL, oRLDC3 != NULL);
                }
            }
        }
    } @catch (NSException *e) {}
}

/* ---------------- v22：曲线数据结构化缓存 ---------------- */

static NSArray *gCurveLines = nil;   // [{name, points:[{x,y}]}, ...]
static NSString *gCurveTime2 = nil;
static NSInteger gCurveCount = 0;

static NSArray *convertLine(id arr) {
    NSMutableArray *out = [NSMutableArray array];
    if (![arr isKindOfClass:[NSArray class]]) return out;
    for (id it in (NSArray *)arr) {
        @autoreleasepool {
            @try {
                id x = nil, y = nil;
                @try { x = [it valueForKey:@"x"]; } @catch (NSException *e) {}
                @try { y = [it valueForKey:@"y"]; } @catch (NSException *e) {}
                if (x && y && x != [NSNull null]) {
                    [out addObject:@{ @"x": [x description], @"y": y }];
                }
            } @catch (NSException *e) {}
        }
    }
    return out;
}

static NSString *gCapsuleDump = nil;
static NSDictionary *gCapsuleDict = nil;
static NSString *gCapsuleTime = nil;

static void cacheCapsule(id view) {
    @try {
        id md = [view valueForKey:@"modelDict"];
        if (!md) return;
        if ([md isKindOfClass:[NSDictionary class]] && [(NSDictionary *)md count] == 0) return;

        NSString *d = dumpObjectFull(md);
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        [gLock lock];
        gCapsuleDict = [md isKindOfClass:[NSDictionary class]] ? (NSDictionary *)md : nil;
        gCapsuleDump = d;
        gCapsuleTime = [df stringFromDate:[NSDate date]];
        [gLock unlock];

        [d writeToFile:[OUT_DIR stringByAppendingPathComponent:@"capsule.txt"]
           atomically:YES encoding:NSUTF8StringEncoding error:nil];
        @try {
            if ([md isKindOfClass:[NSDictionary class]]) {
                NSData *jd = [NSJSONSerialization dataWithJSONObject:md
                                                             options:NSJSONWritingPrettyPrinted error:nil];
                if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"capsule.json"] atomically:YES];
            }
        } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"[CAPSULE] 已缓存 modelDict，%lu 项", (unsigned long)[md count]);
    } @catch (NSException *e) {}
}

static void cacheCurve(id view) {
    @try {
        NSArray *names = @[@"机构", @"主力", @"大户", @"散户"];        const char *keys[] = {"money1Netins","money2Netins","money3Netins","money4Netins"};
        NSMutableArray *lines = [NSMutableArray array];
        NSInteger maxPts = 0;
        for (int i = 0; i < 4; i++) {
            id arr = nil;
            @try { arr = [view valueForKey:@(keys[i])]; } @catch (NSException *e) {}
            NSArray *pts = convertLine(arr);
            if ((NSInteger)pts.count > maxPts) maxPts = (NSInteger)pts.count;
            [lines addObject:@{ @"name": names[i], @"count": @(pts.count), @"points": pts }];
        }
        if (maxPts == 0) return;   // 视图刚创建时读到空数组，不覆盖已有缓存
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        [gLock lock];
        gCurveLines = lines;
        gCurveTime2 = [df stringFromDate:[NSDate date]];
        gCurveCount = maxPts;
        [gLock unlock];

        // 落盘
        @try {
            NSData *jd = [NSJSONSerialization dataWithJSONObject:
                          @{ @"time": gCurveTime2 ?: @"", @"count": @(maxPts), @"lines": lines }
                                                          options:NSJSONWritingPrettyPrinted error:nil];
            if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.json"] atomically:YES];
        } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"[CURVE] 已缓存 %ld 点 × %lu 条线", (long)maxPts, (unsigned long)lines.count);
    } @catch (NSException *e) {}
}

/* ---------------- v20：MoneyFlowMoneyFlowView 曲线数据 ---------------- */

static IMP o40=NULL,o41=NULL,o42=NULL,o43=NULL,o44=NULL,o45=NULL,o46=NULL,o47=NULL;

static void saveCurve(NSString *tag, NSString *dump) {
    @try {
        wlog(LOG_CURVE, @"\n########## %@ ##########\n%@", tag, dump);
        [dump writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
               atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } @catch (NSException *e) {}
}

static void h40(id s, SEL c, id d) {
    @try { saveCurve(@"MFMFV handleSpeedReceiveData", dumpObjectFull(d)); } @catch (NSException *e) {}
    if (o40) ((void (*)(id, SEL, id))o40)(s, c, d);
}
static void h41(id s, SEL c, id d, long long rt) {
    @try { cacheCurve(s); } @catch (NSException *e) {}
    @try {
        saveCurve([NSString stringWithFormat:@"MFMFV onSpeedUpReceive rt=%lld", rt], dumpObjectFull(d));
        // 顺手把四个 money 值打出来
        @try {
            NSMutableString *m = [NSMutableString string];
            const char *keys[] = {"money1Netins","money2Netins","money3Netins","money4Netins"};
            for (int i = 0; i < 4; i++) {
                id arr = [s valueForKey:@(keys[i])];
                NSUInteger cnt = [arr isKindOfClass:[NSArray class]] ? [(NSArray *)arr count] : 0;
                [m appendFormat:@"\n%@  count=%lu\n", @(keys[i]), (unsigned long)cnt];
                if (cnt > 0) {
                    NSInteger n = cnt < 3 ? (NSInteger)cnt : 3;
                    for (NSInteger k = 0; k < n; k++) {
                        @try {
                            [m appendFormat:@"  [%ld] %@", (long)k,
                                dumpObjectFull([(NSArray *)arr objectAtIndex:(NSUInteger)k])];
                        } @catch (NSException *e) {}
                    }
                    // 同时把整个数组序列化
                    @try {
                        NSData *jd = [NSJSONSerialization dataWithJSONObject:arr
                                                                     options:NSJSONWritingPrettyPrinted error:nil];
                        if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:
                            [NSString stringWithFormat:@"%s.json", keys[i]]] atomically:YES];
                    } @catch (NSException *e) {}
                }
            }
            wlog(LOG_CURVE, @"\n--- 四条线数据点 ---\n%@", m);
            [m writeToFile:[OUT_DIR stringByAppendingPathComponent:@"money.txt"]
                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o41) ((void (*)(id, SEL, id, long long))o41)(s, c, d, rt);
}
static void h42(id s, SEL c, id chart) {
    @try { saveCurve(@"MFMFV setLineChart", dumpObjectFull(chart)); } @catch (NSException *e) {}
    if (o42) ((void (*)(id, SEL, id))o42)(s, c, chart);
}
static void h43(id s, SEL c, id v) { @try{wlog(LOG_CURVE,@"money1Netins = %@",v);}@catch(NSException*e){} if(o43)((void(*)(id,SEL,id))o43)(s,c,v); }
static void h44(id s, SEL c, id v) { @try{wlog(LOG_CURVE,@"money2Netins = %@",v);}@catch(NSException*e){} if(o44)((void(*)(id,SEL,id))o44)(s,c,v); }
static void h45(id s, SEL c, id v) { @try{wlog(LOG_CURVE,@"money3Netins = %@",v);}@catch(NSException*e){} if(o45)((void(*)(id,SEL,id))o45)(s,c,v); }
static void h46(id s, SEL c, id v) { @try{wlog(LOG_CURVE,@"money4Netins = %@",v);}@catch(NSException*e){} if(o46)((void(*)(id,SEL,id))o46)(s,c,v); }
static void h47(id s, SEL c) {
    @try { wlog(LOG_CURVE, @"\n[MFMFV] watchIndicatorFirstAndSecond"); } @catch (NSException *e) {}
    if (o47) ((void (*)(id, SEL))o47)(s, c);
}

/* ---------------- v18：IndustryAndConceptCapsuleView 曲线数据 ---------------- */

static IMP o36=NULL,o37=NULL,o38=NULL,o39=NULL;

// 数据到达
static void h36(id s, SEL c, id a1, long long rt) {
    @try {
        NSMutableString *o = [NSMutableString stringWithFormat:
            @"\n########## [CAPSULE] onSpeedUpReceive rt=%lld ##########\n", rt];
        [o appendFormat:@"入参: %@\n", dumpObjectFull(a1)];
        @try {
            id md = [s valueForKey:@"modelDict"];
            [o appendFormat:@"\n_modelDict: %@\n", dumpObjectFull(md)];
            if ([md isKindOfClass:[NSDictionary class]]) {
                NSData *jd = [NSJSONSerialization dataWithJSONObject:md options:NSJSONWritingPrettyPrinted error:nil];
                if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"modelDict.json"] atomically:YES];
            }
        } @catch (NSException *e) {}
        @try {
            id up = [s valueForKey:@"upWindcodelist"];
            id dn = [s valueForKey:@"downWindcodelist"];
            id rc = [s valueForKey:@"rspCodes"];
            [o appendFormat:@"\nupWindcodelist   = %@\ndownWindcodelist = %@\nrspCodes = %@\n", up, dn, rc];
        } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"%@", o);
        [o writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
            atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } @catch (NSException *e) {}
    if (o36) ((void (*)(id, SEL, id, long long))o36)(s, c, a1, rt);
}

// 订阅
static void h37(id s, SEL c, id list) {
    @try {
        wlog(LOG_CURVE, @"\n[CAPSULE] watchIndicatorWithWindcodeList: %s\n%@",
             list ? object_getClassName(list) : "nil", dumpObjectFull(list));
    } @catch (NSException *e) {}
    if (o37) ((void (*)(id, SEL, id))o37)(s, c, list);
}

// 请求排序
static void h38(id s, SEL c, id name, int sortID, int dirID, long long obs) {
    @try {
        wlog(LOG_CURVE, @"[CAPSULE] requestCollating sector=%@ sortID=%d dir=%d obs=%lld",
             name, sortID, dirID, obs);
    } @catch (NSException *e) {}
    if (o38) ((void (*)(id, SEL, id, int, int, long long))o38)(s, c, name, sortID, dirID, obs);
}

// 画每条线：title + money
static id h39(id s, SEL c, id title, id money, double a3, double a4, BOOL up, int idx) {
    @try {
        wlog(LOG_CURVE, @"\n[CAPSULE] creatLineView  title=%@  money=%@  a3=%f a4=%f up=%d index=%d",
             title, money, a3, a4, (int)up, idx);
    } @catch (NSException *e) {}
    return o39 ? ((id (*)(id, SEL, id, id, double, double, BOOL, int))o39)(s, c, title, money, a3, a4, up, idx) : nil;
}

/* ---------------- v16：递归 dump 视图树，直接找曲线视图 ---------------- */

static void dumpViewTree(UIView *v, int depth, NSMutableString *out) {
    if (!v || depth > 7) return;
    @try {
        NSString *pad = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2)
                                          withString:@" " startingAtIndex:0];
        [out appendFormat:@"%@%s  %s\n", pad,
            object_getClassName(v),
            NSStringFromCGRect(v.frame).UTF8String];
        // v17：曲线候选视图 —— 直接把它的数据掏出来
        if (strcmp(object_getClassName(v), "IndustryAndConceptCapsuleView") == 0) {            NSString *d = dumpObjectFull(v);
            wlog(LOG_CURVE, @"\n========== CAPSULE 实例数据 ==========\n%@", d);
            [d writeToFile:[OUT_DIR stringByAppendingPathComponent:@"capsule.txt"]
                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        // v23：曲线视图 —— 直接从实例读 money1~4，不等推送
        if (strcmp(object_getClassName(v), "MoneyFlowMoneyFlowView") == 0) {
            @try {
                cacheCurve((id)v);
                wlog(LOG_CURVE, @"[CURVE] 从视图树抓取 MoneyFlowMoneyFlowView 成功");
            } @catch (NSException *e) {}
        }
        for (UIView *sub in v.subviews) dumpViewTree(sub, depth + 1, out);
    } @catch (NSException *e) {}
}

static void dumpTreeOf(id controller, const char *tag) {
    @try {
        NSMutableString *tree = [NSMutableString string];
        UIView *root = nil;
        @try { root = [controller valueForKey:@"view"]; } @catch (NSException *e) {}
        if (!root) return;
        [tree appendFormat:@"\n===== 视图树 [%s] %s =====\n", tag, object_getClassName(controller)];
        dumpViewTree(root, 0, tree);
        [tree writeToFile:[OUT_DIR stringByAppendingPathComponent:@"viewtree.txt"]
               atomically:YES encoding:NSUTF8StringEncoding error:nil];
        wlog(LOG_CURVE, @"%@", tree);
    } @catch (NSException *e) {}
}

/* ---------------- v15：MoneyFlowViewController 的 chartView ---------------- */

static IMP o33=NULL,o34=NULL,o35=NULL;

static void h33(id s, SEL c, id v) {
    @try {
        wlog(LOG_CURVE, @"\n########## [MFVC] setChartView: %s ##########\n%@",
             v ? object_getClassName(v) : "nil", dumpObjectFull(v));
        @try {
            [dumpObjectFull(v) writeToFile:[OUT_DIR stringByAppendingPathComponent:@"chart.txt"]
                               atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o33) ((void (*)(id, SEL, id))o33)(s, c, v);
}

static void h34(id s, SEL c) {
    @try {
        wlog(LOG_CURVE, @"\n########## [MFVC] viewDidLoad ##########");
        id cv = nil, mfv = nil;
        @try { cv = [s valueForKey:@"chartView"]; } @catch (NSException *e) {}
        @try { mfv = [s valueForKey:@"moneyFlowView"]; } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"  chartView     = %s\n  moneyFlowView = %s",
             cv ? object_getClassName(cv) : "nil",
             mfv ? object_getClassName(mfv) : "nil");
        @try {
            [dumpObjectFull(cv) writeToFile:[OUT_DIR stringByAppendingPathComponent:@"chart.txt"]
                                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o34) ((void (*)(id, SEL))o34)(s, c);
}

static void h35(id s, SEL c, id a1) {
    @try {
        wlog(LOG_CURVE, @"\n########## [MFVC] onHeadClick ##########\n%@", dumpObjectFull(a1));
        id cv = nil;
        @try { cv = [s valueForKey:@"chartView"]; } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"  chartView = %s", cv ? object_getClassName(cv) : "nil");
        dumpTreeOf(s, "MFVC-onHeadClick");
    } @catch (NSException *e) {}
    if (o35) ((void (*)(id, SEL, id))o35)(s, c, a1);
}

/* ---------------- v14：FundTrendLineView 才是曲线 ------------------ */

static IMP o29=NULL,o30=NULL,o31=NULL,o32=NULL;

// 折线数据项 —— 核心
static void h29(id s, SEL c, id items) {
    @try {
        NSString *d = dumpObjectFull(items);
        wlog(LOG_CURVE, @"\n########## FundTrendLineView setLineItems ##########\n%@", d);
        @try {
            [d writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
        // 同时尝试直接序列化成 JSON
        @try {
            if ([items isKindOfClass:[NSArray class]]) {
                NSData *jd = [NSJSONSerialization dataWithJSONObject:@{@"lineItems": items}
                                                             options:NSJSONWritingPrettyPrinted error:nil];
                if (jd) [jd writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.json"] atomically:YES];
            }
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o29) ((void (*)(id, SEL, id))o29)(s, c, items);
}

static void h30(id s, SEL c) {
    @try {
        NSString *wc = nil;
        @try { wc = [s valueForKey:@"windcode"]; } @catch (NSException *e) {}
        wlog(LOG_CURVE, @"\n[FTLV] requestFundDayKLineData  windcode=%@", wc ?: @"?");
    } @catch (NSException *e) {}
    if (o30) ((void (*)(id, SEL))o30)(s, c);
}

static void h31(id s, SEL c, id a1, long long rt) {
    @try {
        wlog(LOG_CURVE, @"\n########## [FTLV] onSpeedUpReceive rt=%lld ##########\n%@", rt, dumpObjectFull(a1));
        @try {
            [dumpObjectFull(a1) writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
                                atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o31) ((void (*)(id, SEL, id, long long))o31)(s, c, a1, rt);
}

static void h32(id s, SEL c, id code) {
    @try { wlog(LOG_CURVE, @"[FTLV] setWindcode: %@", code); } @catch (NSException *e) {}
    if (o32) ((void (*)(id, SEL, id))o32)(s, c, code);
}

static IMP o26=NULL,o27=NULL,o28=NULL;

static void h26(id s, SEL c) {
    @try { wlog(LOG_CURVE, @"\n[CFVC] viewDidLoad"); } @catch (NSException *e) {}
    if (o26) ((void (*)(id, SEL))o26)(s, c);
}
static void h27(id s, SEL c, BOOL animated) {
    @try {
        wlog(LOG_CURVE, @"\n########## [CFVC] viewWillAppear ##########");
        wlog(LOG_CURVE, @"%@", dumpObjectFull(s));
    } @catch (NSException *e) {}
    if (o27) ((void (*)(id, SEL, BOOL))o27)(s, c, animated);
}
// 通用带参方法（可能是数据回调）
static void h28(id s, SEL c, id a1) {
    @try {
        wlog(LOG_CURVE, @"\n[CFVC %@] %@", NSStringFromSelector(c), dumpObjectFull(a1));
        @try {
            [dumpObjectFull(a1) writeToFile:[OUT_DIR stringByAppendingPathComponent:@"curve.txt"]
                                 atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } @catch (NSException *e) {}
    } @catch (NSException *e) {}
    if (o28) ((void (*)(id, SEL, id))o28)(s, c, a1);
}

/* ---------------- 本机 IP ---------------- */

static NSString *localIP(void) {
    NSString *res = @"127.0.0.1";
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
            if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
            char buf[INET_ADDRSTRLEN] = {0};
            struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
            if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                NSString *name = [NSString stringWithUTF8String:p->ifa_name];
                if ([name isEqualToString:@"en0"] || [name hasPrefix:@"en"]) {
                    res = [NSString stringWithUTF8String:buf];
                    break;
                }
                res = [NSString stringWithUTF8String:buf];
            }
        }
        freeifaddrs(ifa);
    }
    return res;
}

/* ---------------- HTTP 响应 ---------------- */

static NSData *jsonResponse(id obj) {
    NSError *err = nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj
                                                options:NSJSONWritingPrettyPrinted
                                                  error:&err];
    if (!d) return [@"{\"code\":-1,\"msg\":\"json error\"}" dataUsingEncoding:NSUTF8StringEncoding];
    return d;
}

/* ================= v65：/ui 与 /cmd（程序化刷新行业榜） =================
   路线 A 优先：先在模型层找 rankListDataSource，有就直接读；
   没有（界面不在行业页 / 视图被回收）才降级到 B：程序化切 tab。 */

static void runOnMain(void (^blk)(void)) {
    if ([NSThread isMainThread]) { blk(); return; }
    // 用 semaphore 而不是 dispatch_sync：主线程万一卡住，最多等 3 秒就放弃，绝不拖死 HTTP 线程
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { blk(); } @catch (NSException *e) {}
        dispatch_semaphore_signal(sem);
    });
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)));
}

static UIWindow *keyWindowNow(void) {
    UIWindow *key = nil;
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            if ([w isKeyWindow]) { key = w; break; }
        }
        if (!key) {
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (!w.hidden && w.windowLevel == UIWindowLevelNormal) { key = w; break; }
            }
        }
    } @catch (NSException *e) {}
    return key;
}

static NSString *viewTextOf(UIView *v) {
    NSMutableString *s = [NSMutableString string];
    @try {
        if ([v isKindOfClass:[UILabel class]]) {
            NSString *t = ((UILabel *)v).text;
            if (t.length) [s appendString:t];
        }
        if ([v isKindOfClass:[UIButton class]]) {
            NSString *t = [(UIButton *)v titleForState:UIControlStateNormal];
            if (t.length) [s appendString:t];
        }
        if (v.accessibilityLabel.length) [s appendString:v.accessibilityLabel];
        if (!s.length && v.subviews.count && v.subviews.count <= 8) {
            for (UIView *sub in v.subviews) {
                if ([sub isKindOfClass:[UILabel class]]) {
                    NSString *t = ((UILabel *)sub).text;
                    if (t.length) { [s appendString:t]; break; }
                }
            }
        }
    } @catch (NSException *e) {}
    return s.length > 60 ? [s substringToIndex:60] : s;
}

/* 视图树快照（调用方保证在主线程） */
static NSArray *collectViewNodes(UIWindow *key, NSUInteger maxNodes, NSUInteger maxDepth) {
    if (!key) return nil;
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:key];
    NSMutableArray *depths = [NSMutableArray arrayWithObject:@(0)];
    while (stack.count && out.count < maxNodes) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        NSUInteger d = [[depths lastObject] unsignedIntegerValue];
        [depths removeLastObject];
        CGRect r = CGRectZero;
        @try { r = [v convertRect:v.bounds toView:key]; } @catch (NSException *e) {}
        NSString *txt = viewTextOf(v);
        [out addObject:@{
            @"cls": NSStringFromClass([v class]),
            @"text": txt ?: @"",
            @"x": @((int)r.origin.x), @"y": @((int)r.origin.y),
            @"w": @((int)r.size.width), @"h": @((int)r.size.height),
            @"depth": @(d),
            @"ctrl": @([v isKindOfClass:[UIControl class]])
        }];
        if (d >= maxDepth) continue;
        NSArray *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) {
            [stack addObject:subs[i]];
            [depths addObject:@(d + 1)];
        }
    }
    return out;
}

/* 找文字等于 name 的视图（调用方保证在主线程） */
static NSArray *findViewsWithText(UIWindow *key, NSString *name, NSUInteger maxDepth) {
    NSMutableArray *hits = [NSMutableArray array];
    if (!key || !name.length) return hits;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:key];
    NSMutableArray *depths = [NSMutableArray arrayWithObject:@(0)];
    while (stack.count && hits.count < 200) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        NSUInteger d = [[depths lastObject] unsignedIntegerValue];
        [depths removeLastObject];
        NSString *t = viewTextOf(v);
        if (t.length && [t isEqualToString:name]) [hits addObject:v];
        if (d >= maxDepth) continue;
        for (UIView *s in v.subviews) {
            [stack addObject:s];
            [depths addObject:@(d + 1)];
        }
    }
    return hits;
}

/* 找「万得全A / 指数 / 行业 / 概念 / 沪深港通」那个分段控件（主线程） */
static id findMainTabSeg(UIWindow *key) {
    if (!key) return nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:key];
    int guard = 0;
    while (stack.count && guard++ < 6000) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        NSString *cn = NSStringFromClass([v class]);
        if ([cn containsString:@"SegmentedControl"]) {
            @try {
                id segs = [v valueForKey:@"segments"];
                if ([segs isKindOfClass:[NSArray class]]) {
                    for (id sg in (NSArray *)segs) {
                        NSString *t = segText(sg);
                        if (t.length && [t containsString:@"万得全A"]) return v;
                    }
                }
            } @catch (NSException *e) {}
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
    return nil;
}

/* 触发点击：自身/祖先 UIControl，或祖先 UICollectionViewCell（主线程） */
static BOOL fireControl(UIView *v) {
    UIView *cur = v;
    int guard = 0;
    while (cur && guard++ < 14) {
        @try {
            if ([cur isKindOfClass:[UIControl class]]) {
                [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                return YES;
            }
        } @catch (NSException *e) {}
        if ([cur isKindOfClass:[UICollectionViewCell class]]) {
            UIView *sv = cur.superview;
            int g2 = 0;
            while (sv && ![sv isKindOfClass:[UICollectionView class]] && g2++ < 14) sv = sv.superview;
            if ([sv isKindOfClass:[UICollectionView class]]) {
                UICollectionView *cv = (UICollectionView *)sv;
                @try {
                    NSIndexPath *ip = [cv indexPathForCell:(UICollectionViewCell *)cur];
                    if (ip) {
                        [cv selectItemAtIndexPath:ip animated:NO
                                 scrollPosition:UICollectionViewScrollPositionNone];
                        id dg = cv.delegate;
                        if ([dg respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)])
                            [dg collectionView:cv didSelectItemAtIndexPath:ip];
                        return YES;
                    }
                } @catch (NSException *e) {}
            }
        }
        cur = cur.superview;
    }
    return NO;
}

/* v69：当前榜单属于哪个页面（给电脑端一个明确标记，不靠代码前缀猜） */
static NSString *pageTagOf(id ds) {
    if (!ds) return @"unknown";
    id codes = ivarObjectNamed(ds, "sectionWindCodeList");
    if (![codes isKindOfClass:[NSArray class]] || [(NSArray *)codes count] == 0) return @"unknown";
    NSString *first = stringOfAny([(NSArray *)codes firstObject]);
    if (!first.length) return @"unknown";
    if ([first hasPrefix:@"801"]) return @"industry";
    if ([first hasPrefix:@"884"] || [first hasPrefix:@"885"] || [first hasPrefix:@"886"]) return @"concept";
    if ([first hasPrefix:@"0000"] || [first hasPrefix:@"3990"] || [first hasPrefix:@"399"]) return @"index";
    if ([first hasPrefix:@"HK"] || [first hasPrefix:@"h"]) return @"shsc";
    return @"unknown";
}

/* 校验是不是「行业榜」的数据源：124 个 801xxx.SI 左右（概念榜是 884xxx.WI / 377 个） */
static BOOL looksLikeIndustryDS(id ds) {
    if (!ds) return NO;
    id codes = ivarObjectNamed(ds, "sectionWindCodeList");
    if (![codes isKindOfClass:[NSArray class]]) return NO;
    NSUInteger n = [(NSArray *)codes count];
    if (n < 50 || n > 200) return NO;
    NSString *first = stringOfAny([(NSArray *)codes firstObject]);
    if (first.length && ![first hasPrefix:@"801"]) return NO;
    id dict = ivarObjectNamed(ds, "unitModelByCodeDict");
    if ([dict isKindOfClass:[NSDictionary class]] && [(NSDictionary *)dict count] > 300) return NO;
    return YES;
}

/* 找行业榜数据源（主线程）。先试 gRankView，再全树扫 viewController */
static id findRankDataSource(void) {
    if (gRankView) {
        @try {
            id vc = [gRankView valueForKey:@"viewController"];
            if (vc) {
                id ds = nil;
                @try { ds = [vc valueForKey:@"rankListDataSource"]; } @catch (NSException *e) {}
                if (!ds) { @try { ds = [vc valueForKey:@"dataSource"]; } @catch (NSException *e) {} }
                if (looksLikeIndustryDS(ds)) return ds;
            }
        } @catch (NSException *e) {}
    }
    UIWindow *key = keyWindowNow();
    if (!key) return nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:key];
    int guard = 0;
    while (stack.count && guard++ < 8000) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        id vc = nil;
        @try { vc = [v valueForKey:@"viewController"]; } @catch (NSException *e) {}
        if (vc) {
            id ds = nil;
            @try { ds = [vc valueForKey:@"rankListDataSource"]; } @catch (NSException *e) {}
            if (looksLikeIndustryDS(ds)) return ds;
        }
        for (UIView *s in v.subviews) [stack addObject:s];
    }
    return nil;
}

/* 在主线程里读一次行业数据，返回 rows（可为 nil） */
static NSArray *readIndustryRowsNow(int *filledOut, int *periodOut) {
    id ds = findRankDataSource();
    if (!ds) return nil;
    if (periodOut) {
        @try { *periodOut = periodFromIndicatorList(ivarObjectNamed(ds, "indicatorList")); }
        @catch (NSException *e) { *periodOut = -1; }
    }
    NSArray *rows = collectIndustryFromModel(ds);
    if (!rows.count) return nil;
    NSUInteger fv = 0;
    for (NSArray *r in rows) {
        if (![r isKindOfClass:[NSArray class]]) continue;
        for (NSUInteger i = 3; i < r.count; i++) {
            if (stringOfAny(r[i]).length) { fv++; break; }
        }
    }
    if (filledOut) *filledOut = (int)fv;
    return rows;
}

/* ---------- /cmd?op=refresh_industry ----------
   v67：先记录原 tab 和原周期 → 点「行业」→ 周期复位到「当日实时」→ 等填满 → 切回原状态。
   返回里带 period / period_name，避免再把别的周期数据当当日。 */
static NSData *cmdRefreshIndustry(void) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:12.0];
    __block NSString *hitCls = nil;
    __block BOOL switched = NO, restored = NO;
    __block NSInteger origTab = -1, origPeriod = -1;
    __block id tabSeg = nil, perSeg = nil;
    __block NSArray *hint = nil, *rows = nil;
    __block int filled = 0, periodNow = -1;

    runOnMain(^{
        UIWindow *key = keyWindowNow();
        if (!key) return;
        tabSeg = findMainTabSeg(key);
        if (tabSeg) {
            @try { origTab = [[tabSeg valueForKey:@"selectedSegmentIndex"] integerValue]; }
            @catch (NSException *e) {}
        }
        perSeg = gPeriodSeg;
        if (perSeg) {
            @try { origPeriod = [[perSeg valueForKey:@"selectedSegmentIndex"] integerValue]; }
            @catch (NSException *e) {}
            @try {
                [perSeg setValue:@(0) forKey:@"selectedSegmentIndex"];
                if ([perSeg respondsToSelector:@selector(sendActionsForControlEvents:)])
                    [(UIControl *)perSeg sendActionsForControlEvents:UIControlEventValueChanged];
            } @catch (NSException *e) {}
        }
        NSArray *hits = findViewsWithText(key, @"行业", 30);
        if (!hits.count) {
            NSMutableArray *cand = [NSMutableArray array];
            for (NSDictionary *n in collectViewNodes(key, 4000, 30)) {
                if ([n[@"text"] containsString:@"行业"]) { [cand addObject:n]; if (cand.count >= 12) break; }
            }
            hint = cand;
            return;
        }
        UIView *pick = nil;
        for (UIView *v in hits) if ([v isKindOfClass:[UIControl class]]) { pick = v; break; }
        if (!pick) pick = hits.firstObject;
        hitCls = NSStringFromClass([pick class]);
        switched = pick ? fireControl(pick) : NO;
    });

    if (!hitCls) {
        return jsonResponse(@{ @"code": @(-10), @"msg": @"未找到『行业』控件", @"nodes_hint": hint ?: @[] });
    }

    double waited = 0;
    while (waited < 10.0 && [deadline timeIntervalSinceNow] > 1.5) {
        __block NSArray *r = nil;
        __block int f = 0, pn = -1;
        runOnMain(^{ r = readIndustryRowsNow(&f, &pn); });
        if (r && r.count) {
            if (!rows) { rows = r; filled = f; periodNow = pn; }
            if (pn == 0 && f >= 100) { rows = r; filled = f; periodNow = pn; break; }
        }
        [NSThread sleepForTimeInterval:1.0];
        waited += 1.0;
    }

    runOnMain(^{
        if (perSeg && origPeriod >= 0) {
            @try {
                [perSeg setValue:@(origPeriod) forKey:@"selectedSegmentIndex"];
                if ([perSeg respondsToSelector:@selector(sendActionsForControlEvents:)])
                    [(UIControl *)perSeg sendActionsForControlEvents:UIControlEventValueChanged];
            } @catch (NSException *e) {}
        }
        if (tabSeg && origTab >= 0) {
            @try {
                [tabSeg setValue:@(origTab) forKey:@"selectedSegmentIndex"];
                if ([tabSeg respondsToSelector:@selector(sendActionsForControlEvents:)])
                    [(UIControl *)tabSeg sendActionsForControlEvents:UIControlEventValueChanged];
                restored = YES;
            } @catch (NSException *e) {}
        }
    });

    if (!rows) {
        return jsonResponse(@{ @"code": @(-11),
                               @"msg": @"切到行业页后仍读不到数据（超时或页面未渲染）",
                               @"switched": @(switched), @"hit": hitCls ?: @"" });
    }

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    return jsonResponse(@{ @"code": @0, @"time": [df stringFromDate:[NSDate date]],
                           @"switched": @(switched), @"hit": hitCls ?: @"",
                           @"restored": @(restored),
                           @"period": @(periodNow),
                           @"period_name": (periodNow >= 0 && periodNow < 5) ? kPeriodNames[periodNow] : @"",
                           @"source": @"model",
                           @"page": @"industry", @"last_page": gLastPage ?: @"unknown",
                           @"count": @(rows.count), @"filled": @(filled),
                           @"rows": rows });
}

/* ---------- /cmd?op=switch_tab&name=概念 ---------- */
static NSData *cmdSwitchTab(NSString *name) {
    if (!name.length) return jsonResponse(@{ @"code": @(-9), @"msg": @"缺少 name 参数" });
    __block BOOL ok = NO;
    __block NSString *hitCls = nil;
    __block NSArray *hint = nil;
    runOnMain(^{
        UIWindow *key = keyWindowNow();
        if (!key) return;
        NSArray *hits = findViewsWithText(key, name, 30);
        if (!hits.count) {
            NSMutableArray *cand = [NSMutableArray array];
            NSArray *all = collectViewNodes(key, 4000, 30);
            for (NSDictionary *n in all) {
                if ([n[@"text"] containsString:name]) {
                    [cand addObject:n];
                    if (cand.count >= 12) break;
                }
            }
            hint = cand;
            return;
        }
        UIView *pick = hits.firstObject;
        for (UIView *v in hits) {
            if ([v isKindOfClass:[UIControl class]]) { pick = v; break; }
        }
        hitCls = NSStringFromClass([pick class]);
        ok = fireControl(pick);
    });
    if (!hitCls) return jsonResponse(@{ @"code": @(-10), @"msg": @"未找到目标控件",
                                        @"name": name, @"nodes_hint": hint ?: @[] });
    return jsonResponse(@{ @"code": @0, @"switched": @(ok), @"hit": hitCls, @"name": name });
}

/* ================= v70：/cmd?op=tap 与 /cmd?op=open_fundflow =================
   说明：tap 走「坐标 → hitTest → 命中控件 → sendActions」，
   不用 IOHIDEvent 注入——iOS 15 上 IOHID 私有符号不稳定，而这条路径行为等价且不会崩。 */

static NSString *tabPageName(NSInteger idx) {
    switch (idx) {
        case 0: return @"all";
        case 1: return @"index";
        case 2: return @"industry";
        case 3: return @"concept";
        case 4: return @"shsc";
        default: return @"unknown";
    }
}

/* 当前真实页面（必须主线程调用）：以主 tab 的选择为准，不再靠代码前缀猜 */
static NSString *currentPageTag(void) {
    UIWindow *key = keyWindowNow();
    if (!key) return nil;
    id seg = findMainTabSeg(key);
    if (!seg) return nil;
    @try {
        NSInteger idx = [[seg valueForKey:@"selectedSegmentIndex"] integerValue];
        return tabPageName(idx);
    } @catch (NSException *e) { return nil; }
}

/* /cmd?op=tap&x=&y= —— 按逻辑坐标命中控件并触发 */
static NSData *cmdTap(int x, int y) {
    static NSTimeInterval lastTapAt = 0;
    static int lastTapX = -9999, lastTapY = -9999;
    static NSData *lastTapResp = nil;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (lastTapResp && x == lastTapX && y == lastTapY && (now - lastTapAt) < 0.3) {
        return lastTapResp;   // 300ms 内同坐标重复，直接返回上次结果
    }

    __block BOOL tapped = NO;
    __block BOOL outOfRange = NO;
    __block NSString *hitCls = nil;
    __block NSString *hitText = nil;
    __block int winW = 0, winH = 0;

    runOnMain(^{
        UIWindow *key = keyWindowNow();
        if (!key) return;
        CGRect b = key.bounds;
        winW = (int)b.size.width;
        winH = (int)b.size.height;
        if (x < 0 || y < 0 || x >= winW || y >= winH) { outOfRange = YES; return; }
        UIView *v = nil;
        @try { v = [key hitTest:CGPointMake(x, y) withEvent:nil]; } @catch (NSException *e) {}
        UIView *cur = v;
        int g = 0;
        while (cur && g++ < 24) {
            @try {
                if ([cur isKindOfClass:[UIControl class]]) {
                    [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                    tapped = YES;
                    hitCls = NSStringFromClass([cur class]);
                    hitText = viewTextOf(cur);
                    return;
                }
            } @catch (NSException *e) {}
            cur = cur.superview;
        }
        if (v) hitCls = NSStringFromClass([v class]);
    });

    NSData *resp = nil;
    if (outOfRange) {
        resp = jsonResponse(@{ @"code": @(-11), @"msg": @"坐标超界",
                               @"w": @(winW), @"h": @(winH) });
    } else if (!tapped) {
        resp = jsonResponse(@{ @"code": @(-13), @"msg": @"该坐标没有可触发的控件",
                               @"x": @(x), @"y": @(y), @"hit": hitCls ?: @"" });
    } else {
        resp = jsonResponse(@{ @"code": @0, @"tapped": @(YES), @"x": @(x), @"y": @(y),
                               @"hit": hitCls ?: @"", @"text": hitText ?: @"",
                               @"method": @"hitTest" });
    }
    lastTapAt = now; lastTapX = x; lastTapY = y; lastTapResp = resp;
    return resp;
}

/* /cmd?op=open_fundflow —— 找到首页资金流向卡片，点它最右侧的按钮 */
static NSData *cmdOpenFundflow(void) {
    __block BOOL clicked = NO;
    __block NSString *hitCls = nil;
    __block int rx = -1, ry = -1, rw = 0, rh = 0;

    runOnMain(^{
        UIWindow *key = keyWindowNow();
        if (!key) return;
        UIView *widget = nil;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:key];
        int guard = 0;
        while (stack.count && guard++ < 8000) {
            UIView *v = [stack lastObject];
            [stack removeLastObject];
            if ([NSStringFromClass([v class]) isEqualToString:@"CapitalFlowWidgetView"]) { widget = v; break; }
            for (UIView *s in v.subviews) [stack addObject:s];
        }
        if (!widget) return;

        UIButton *best = nil;
        CGRect bestRect = CGRectZero;
        NSMutableArray *st2 = [NSMutableArray arrayWithObject:widget];
        int g2 = 0;
        while (st2.count && g2++ < 4000) {
            UIView *v = [st2 lastObject];
            [st2 removeLastObject];
            if ([v isKindOfClass:[UIButton class]]) {
                CGRect r = CGRectZero;
                @try { r = [v convertRect:v.bounds toView:key]; } @catch (NSException *e) {}
                if (!best || r.origin.x > bestRect.origin.x) { best = (UIButton *)v; bestRect = r; }
            }
            for (UIView *s in v.subviews) [st2 addObject:s];
        }
        if (!best) return;
        @try {
            [best sendActionsForControlEvents:UIControlEventTouchUpInside];
            clicked = YES;
            hitCls = NSStringFromClass([best class]);
            rx = (int)bestRect.origin.x; ry = (int)bestRect.origin.y;
            rw = (int)bestRect.size.width; rh = (int)bestRect.size.height;
        } @catch (NSException *e) {}
    });

    if (!clicked) {
        return jsonResponse(@{ @"code": @(-12), @"msg": @"没找到资金流向入口",
                               @"hint": @"确认 App 停在首页，且有『资金流向』卡片" });
    }

    [NSThread sleepForTimeInterval:1.5];

    NSInteger cnt = 0;
    BOOL hasCurve = NO;
    [gLock lock];
    hasCurve = (gCurveLines.count > 0 && gCurveCount > 0);
    cnt = gCurveCount;
    [gLock unlock];

    return jsonResponse(@{ @"code": @0, @"opened": @(hasCurve), @"hit": hitCls ?: @"",
                           @"curve_points": @(cnt),
                           @"hit_rect": @{ @"x": @(rx), @"y": @(ry), @"w": @(rw), @"h": @(rh) },
                           @"hint": hasCurve ? @"" : @"已点按钮，但 /curve 仍无数据；可改用 /cmd?op=tap&x=&y= 试另一坐标" });
}

/* ================= v74：任意表格全量直读（不滚动） =================
   思路：UITableView / UICollectionView 只创建可见 cell，但 dataSource 能对任意
   indexPath 现场构造 cell —— 直接问 dataSource 要每一行的 cell，再读它的 UILabel 文本。
   不滚动、不碰主线程循环，规避 v56 自动滚动卡死的坑。 */

static void collectAllTables(id root, NSMutableArray *out) {
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    int guard = 0;
    while (stack.count && guard++ < 30000) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        if ([v isKindOfClass:[UITableView class]] || [v isKindOfClass:[UICollectionView class]])
            [out addObject:v];
        for (UIView *s in v.subviews) [stack addObject:s];
    }
}

static NSString *labelTextOf(UIView *v) {
    @try {
        if ([v isKindOfClass:[UILabel class]]) {
            NSString *t = [(UILabel *)v text];
            return t.length ? t : nil;
        }
    } @catch (NSException *e) {}
    return nil;
}

static NSArray *textsOfCell(UIView *cell) {
    NSMutableArray *a = [NSMutableArray array];
    if (!cell) return a;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:cell];
    int guard = 0;
    while (stack.count && guard++ < 400) {
        UIView *v = [stack lastObject];
        [stack removeLastObject];
        NSString *t = labelTextOf(v);
        if (t) [a addObject:t];
        NSArray *subs = v.subviews;
        for (NSInteger i = (NSInteger)subs.count - 1; i >= 0; i--) [stack addObject:subs[i]];
    }
    return a;
}

static NSData *cmdTables(void) {
    __block NSMutableArray *tables = [NSMutableArray array];
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) return;
            NSMutableArray *list = [NSMutableArray array];
            collectAllTables(key, list);
            int idx = 0;
            for (UIView *v in list) {
                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                d[@"i"] = @(idx);
                d[@"cls"] = NSStringFromClass([v class]);
                d[@"rect"] = @{ @"x": @(v.frame.origin.x), @"y": @(v.frame.origin.y),
                                @"w": @(v.frame.size.width), @"h": @(v.frame.size.height) };
                if ([v isKindOfClass:[UITableView class]]) {
                    UITableView *tv = (UITableView *)v;
                    d[@"sections"] = @([tv numberOfSections]);
                    NSInteger total = 0;
                    for (NSInteger s = 0; s < [tv numberOfSections]; s++)
                        total += [tv numberOfRowsInSection:s];
                    d[@"rows"] = @(total);
                } else if ([v isKindOfClass:[UICollectionView class]]) {
                    UICollectionView *cv = (UICollectionView *)v;
                    d[@"sections"] = @([cv numberOfSections]);
                    NSInteger total = 0;
                    for (NSInteger s = 0; s < [cv numberOfSections]; s++)
                        total += [cv numberOfItemsInSection:s];
                    d[@"rows"] = @(total);
                    d[@"contentH"] = @(cv.contentSize.height);
                }
                d[@"contentH"] = d[@"contentH"] ?: @([(UIScrollView *)v contentSize].height);
                [tables addObject:d];
                idx++;
            }
        } @catch (NSException *e) {}
    });
    return jsonResponse(@{ @"code": @0, @"count": @(tables.count), @"tables": tables });
}

static NSData *cmdCells(int tblIndex, int maxRows, int mode) {
    __block NSMutableArray *rows = [NSMutableArray array];
    __block NSString *err = nil;
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) { err = @"拿不到 keyWindow"; return; }
            NSMutableArray *list = [NSMutableArray array];
            collectAllTables(key, list);
            if (tblIndex < 0 || tblIndex >= (int)list.count) {
                err = [NSString stringWithFormat:@"表格索引超界，共 %lu 个", (unsigned long)list.count];
                return;
            }
            UIView *v = list[tblIndex];
            int emitted = 0;
            if ([v isKindOfClass:[UITableView class]]) {
                UITableView *tv = (UITableView *)v;
                id ds = tv.dataSource;
                if (!ds) { err = @"没有 dataSource"; return; }
                for (NSInteger s = 0; s < (NSInteger)[tv numberOfSections] && emitted < maxRows; s++) {
                    NSInteger n = [tv numberOfRowsInSection:s];
                    for (NSInteger r = 0; r < n && emitted < maxRows; r++) {
                        NSIndexPath *ip = [NSIndexPath indexPathForRow:r inSection:s];
                        UITableViewCell *cell = nil;
                        @try {
                            if ([ds respondsToSelector:@selector(tableView:cellForRowAtIndexPath:)])
                                cell = [ds tableView:tv cellForRowAtIndexPath:ip];
                        } @catch (NSException *e) {}
                        NSArray *texts = textsOfCell(cell);
                        if (texts.count == 0) continue;
                        [rows addObject:@{ @"s": @(s), @"r": @(r), @"t": texts }];
                        emitted++;
                    }
                }
            } else if ([v isKindOfClass:[UICollectionView class]]) {
                UICollectionView *cv = (UICollectionView *)v;
                id ds = cv.dataSource;
                if (!ds) { err = @"没有 dataSource"; return; }
                for (NSInteger s = 0; s < (NSInteger)[cv numberOfSections] && emitted < maxRows; s++) {
                    NSInteger n = [cv numberOfItemsInSection:s];
                    for (NSInteger r = 0; r < n && emitted < maxRows; r++) {
                        NSIndexPath *ip = [NSIndexPath indexPathForItem:r inSection:s];
                        UICollectionViewCell *cell = nil;
                        @try {
                            if ([ds respondsToSelector:@selector(collectionView:cellForItemAtIndexPath:)])
                                cell = [ds collectionView:cv cellForItemAtIndexPath:ip];
                        } @catch (NSException *e) {}
                        NSArray *texts = textsOfCell(cell);
                        if (texts.count == 0) continue;
                        [rows addObject:@{ @"s": @(s), @"r": @(r), @"t": texts }];
                        emitted++;
                    }
                }
            } else {
                err = @"不是表格";
            }
        } @catch (NSException *e) { err = e.reason ?: @"异常"; }
    });
    if (err) return jsonResponse(@{ @"code": @(-7), @"msg": err });
    return jsonResponse(@{ @"code": @0, @"t": @(tblIndex), @"count": @(rows.count), @"rows": rows });
}

/* ================= v75：程序化选中列表行 / 自动返回 =================
   自选股列表的行是普通 UIView（IndcatorView 之类），不是 UIControl，tap 打不开。
   这里直接走 tableView / collectionView 的 delegate 回调：didSelectRow/ItemAtIndexPath。 */

static UITableView *nearestTableOf(UIView *v) {
    UIView *cur = v;
    int g = 0;
    while (cur && g++ < 40) {
        if ([cur isKindOfClass:[UITableView class]]) return (UITableView *)cur;
        cur = cur.superview;
    }
    return nil;
}

static UICollectionView *nearestCollectionOf(UIView *v) {
    UIView *cur = v;
    int g = 0;
    while (cur && g++ < 40) {
        if ([cur isKindOfClass:[UICollectionView class]]) return (UICollectionView *)cur;
        cur = cur.superview;
    }
    return nil;
}

static NSData *cmdSelect(int x, int y) {
    __block BOOL ok = NO;
    __block NSString *hitCls = nil, *detail = nil, *kind = nil;
    __block int sec = -1, row = -1;
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) { detail = @"拿不到 keyWindow"; return; }
            CGPoint pt = CGPointMake(x, y);
            UIView *v = nil;
            @try { v = [key hitTest:pt withEvent:nil]; } @catch (NSException *e) {}
            if (!v) { detail = @"hitTest 为空"; return; }
            hitCls = NSStringFromClass([v class]);

            UITableView *tv = nearestTableOf(v);
            if (tv) {
                kind = @"table";
                CGPoint p = [tv convertPoint:pt fromView:key];
                NSIndexPath *ip = [tv indexPathForRowAtPoint:p];
                if (!ip) { detail = @"该点不在任何行"; return; }
                sec = (int)ip.section; row = (int)ip.row;
                id del = tv.delegate;
                if ([del respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                    [del tableView:tv didSelectRowAtIndexPath:ip];
                    ok = YES;
                } else detail = @"delegate 未实现 didSelectRowAtIndexPath";
                @try { [tv deselectRowAtIndexPath:ip animated:NO]; } @catch (NSException *e) {}
                return;
            }

            UICollectionView *cv = nearestCollectionOf(v);
            if (cv) {
                kind = @"collection";
                CGPoint p = [cv convertPoint:pt fromView:key];
                NSIndexPath *ip = [cv indexPathForItemAtPoint:p];
                if (!ip) { detail = @"该点不在任何 item"; return; }
                sec = (int)ip.section; row = (int)ip.row;
                id del = cv.delegate;
                if ([del respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                    [del collectionView:cv didSelectItemAtIndexPath:ip];
                    ok = YES;
                } else detail = @"delegate 未实现 didSelectItemAtIndexPath";
                @try { [cv deselectItemAtIndexPath:ip animated:NO]; } @catch (NSException *e) {}
                return;
            }
            detail = @"这一点不在任何表格里";
        } @catch (NSException *e) { detail = e.reason ?: @"异常"; }
    });
    if (ok) return jsonResponse(@{ @"code": @0, @"selected": @(YES), @"kind": kind ?: @"",
                                   @"x": @(x), @"y": @(y), @"hit": hitCls ?: @"",
                                   @"section": @(sec), @"row": @(row) });
    return jsonResponse(@{ @"code": @(-14), @"msg": detail ?: @"选中失败",
                           @"hit": hitCls ?: @"", @"x": @(x), @"y": @(y) });
}

/* 找最顶层的 UINavigationController */
static UINavigationController *topNavController(UIViewController *root) {
    UIViewController *vc = root;
    int g = 0;
    while (vc && g++ < 20) {
        if ([vc isKindOfClass:[UITabBarController class]]) {
            vc = ((UITabBarController *)vc).selectedViewController;
            continue;
        }
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UINavigationController *nav = (UINavigationController *)vc;
            if (nav.presentedViewController) { vc = nav.presentedViewController; continue; }
            return nav;
        }
        if (vc.presentedViewController) { vc = vc.presentedViewController; continue; }
        return nil;
    }
    return nil;
}

/* v76：按名字切底部 tab（不依赖 /ui 里可能算错位的坐标） */
static UITabBarController *findTabBarController(UIViewController *root) {
    if (!root) return nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    int guard = 0;
    while (stack.count && guard++ < 400) {
        UIViewController *vc = [stack lastObject];
        [stack removeLastObject];
        if ([vc isKindOfClass:[UITabBarController class]]) return (UITabBarController *)vc;
        if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
        if ([vc isKindOfClass:[UINavigationController class]]) {
            for (UIViewController *c in ((UINavigationController *)vc).viewControllers) [stack addObject:c];
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            for (UIViewController *c in ((UITabBarController *)vc).viewControllers) [stack addObject:c];
        }
        for (UIViewController *c in vc.childViewControllers) [stack addObject:c];
    }
    return nil;
}

static NSData *cmdTab(NSString *name, int idx) {
    __block BOOL ok = NO;
    __block NSString *hit = nil;
    __block int sel = -1;
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) return;
            UITabBarController *tb = findTabBarController(key.rootViewController);
            if (tb) {
                NSArray *items = tb.tabBar.items;
                if (idx >= 0 && idx < (int)items.count) {
                    tb.selectedIndex = idx;
                    ok = YES; sel = idx;
                    hit = [(UITabBarItem *)items[idx] title] ?: @"";
                    return;
                }
                for (NSUInteger i = 0; i < items.count; i++) {
                    UITabBarItem *it = items[i];
                    if (name.length && [it.title isEqualToString:name]) {
                        tb.selectedIndex = (NSInteger)i;
                        ok = YES; sel = (int)i; hit = it.title;
                        return;
                    }
                }
            }
            // 兜底：直接点 tabBar 里的控件
            UIView *bar = tb ? tb.tabBar : nil;
            if (bar) {
                NSMutableArray *stack = [NSMutableArray arrayWithObject:bar];
                int g = 0;
                while (stack.count && g++ < 200) {
                    UIView *v = [stack lastObject];
                    [stack removeLastObject];
                    NSString *t = nil;
                    @try {
                        if ([v isKindOfClass:[UILabel class]]) t = [(UILabel *)v text];
                        else if ([v isKindOfClass:[UIButton class]]) t = [(UIButton *)v titleForState:UIControlStateNormal];
                    } @catch (NSException *e) {}
                    if (t && [t isEqualToString:name]) {
                        UIView *cur = v;
                        int gg = 0;
                        while (cur && gg++ < 8) {
                            if ([cur isKindOfClass:[UIControl class]]) {
                                [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                                ok = YES; hit = t;
                                return;
                            }
                            cur = cur.superview;
                        }
                    }
                    for (UIView *s in v.subviews) [stack addObject:s];
                }
            }
        } @catch (NSException *e) {}
    });
    return jsonResponse(@{ @"code": ok ? @0 : @(-16), @"ok": @(ok), @"index": @(sel), @"name": hit ?: @"" });
}

/* v76：dismiss 掉所有 present 出来的页面 */
static NSData *cmdDismiss(void) {
    __block BOOL ok = NO;
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) return;
            UIViewController *vc = key.rootViewController;
            int g = 0;
            while (vc.presentedViewController && g++ < 10) {
                UIViewController *p = vc.presentedViewController;
                [p dismissViewControllerAnimated:NO completion:nil];
                ok = YES;
                break;
            }
        } @catch (NSException *e) {}
    });
    return jsonResponse(@{ @"code": @0, @"dismissed": @(ok) });
}

static NSData *cmdBack(void) {
    __block BOOL ok = NO;
    __block NSString *how = @"";
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) return;
            UINavigationController *nav = topNavController(key.rootViewController);
            if (nav && nav.viewControllers.count > 1) {
                [nav popViewControllerAnimated:NO];
                ok = YES; how = @"nav.pop";
                return;
            }
            UIViewController *top = key.rootViewController;
            int g = 0;
            while (top.presentedViewController && g++ < 10) top = top.presentedViewController;
            if (top && top != key.rootViewController) {
                [top dismissViewControllerAnimated:NO completion:nil];
                ok = YES; how = @"dismiss";
            }
        } @catch (NSException *e) {}
    });
    return jsonResponse(@{ @"code": ok ? @0 : @(-15), @"back": @(ok), @"how": how ?: @"" });
}

/* v71：/curve 每次都从视图重读，不复用上一次的解析结果 */
static BOOL refreshCurveNow(void) {
    __block BOOL ok = NO;
    runOnMain(^{
        @try {
            UIWindow *key = keyWindowNow();
            if (!key) return;
            UIView *target = nil;
            NSMutableArray *stack = [NSMutableArray arrayWithObject:key];
            int guard = 0;
            while (stack.count && guard++ < 8000) {
                UIView *v = [stack lastObject];
                [stack removeLastObject];
                if ([NSStringFromClass([v class]) isEqualToString:@"MoneyFlowMoneyFlowView"]) {
                    target = v;
                    break;
                }
                for (UIView *sub in v.subviews) [stack addObject:sub];
            }
            if (!target) return;
            cacheCurve(target);
            ok = YES;
        } @catch (NSException *e) {}
    });
    return ok;
}


/* ===== v77 probe: dump class ivars/methods ===== */
static NSData *cmdDumpClass(NSString *name) {
    Class cls = name.length ? objc_getClass(name.UTF8String) : Nil;
    if (!cls) return jsonResponse(@{ @"code": @(-404), @"msg": @"class not found", @"name": name ?: @"" });
    NSMutableArray *ivars = [NSMutableArray array];
    unsigned int ivn = 0;
    Ivar *ivs = class_copyIvarList(cls, &ivn);
    for (unsigned int i = 0; i < ivn; i++) {
        const char *n = ivar_getName(ivs[i]);
        const char *t = ivar_getTypeEncoding(ivs[i]);
        [ivars addObject:[NSString stringWithFormat:@"%s %s", n ?: "", t ?: ""]];
    }
    if (ivs) free(ivs);
    NSMutableArray *methods = [NSMutableArray array];
    unsigned int mn = 0;
    Method *ms = class_copyMethodList(cls, &mn);
    for (unsigned int i = 0; i < mn; i++) {
        [methods addObject:[NSString stringWithFormat:@"%s  [%s]", sel_getName(method_getName(ms[i])), method_getTypeEncoding(ms[i]) ?: ""]];
    }
    if (ms) free(ms);
    NSMutableArray *cms = [NSMutableArray array];
    Class meta = object_getClass((id)cls);
    unsigned int cmn = 0;
    Method *cmsArr = class_copyMethodList(meta, &cmn);
    for (unsigned int i = 0; i < cmn; i++) {
        [cms addObject:[NSString stringWithFormat:@"%s  [%s]", sel_getName(method_getName(cmsArr[i])), method_getTypeEncoding(cmsArr[i]) ?: ""]];
    }
    if (cmsArr) free(cmsArr);
    Class sup = class_getSuperclass(cls);
    return jsonResponse(@{ @"code": @0, @"name": name,
        @"super": sup ? NSStringFromClass(sup) : @"",
        @"ivars": ivars, @"methods": methods, @"classMethods": cms });
}


/* ===== v78 probe: dump live view ivars ===== */
static NSString *safeDesc(id obj) {
    if (!obj) return @"<nil>";
    @try {
        if ([obj isKindOfClass:[NSArray class]]) {
            NSArray *a = (NSArray *)obj;
            NSMutableArray *parts = [NSMutableArray array];
            NSUInteger n = MIN((NSUInteger)8, a.count);
            for (NSUInteger i = 0; i < n; i++) {
                NSString *d = [a[i] description] ?: @"";
                if (d.length > 300) d = [[d substringToIndex:300] stringByAppendingString:@"…"];
                [parts addObject:d];
            }
            return [NSString stringWithFormat:@"NSArray(%lu) [%@]", (unsigned long)a.count, [parts componentsJoinedByString:@" | "]];
        }
        if ([obj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *d = (NSDictionary *)obj;
            NSMutableArray *parts = [NSMutableArray array];
            NSUInteger n = 0;
            for (id k in d) {
                NSString *one = [NSString stringWithFormat:@"%@=%@", k, [d[k] description] ?: @""];
                if (one.length > 300) one = [[one substringToIndex:300] stringByAppendingString:@"…"];
                [parts addObject:one];
                if (++n >= 8) break;
            }
            return [NSString stringWithFormat:@"NSDictionary(%lu) [%@]", (unsigned long)d.count, [parts componentsJoinedByString:@" | "]];
        }
        NSString *d = [obj description] ?: @"";
        if (d.length > 800) d = [[d substringToIndex:800] stringByAppendingString:@"…"];
        return d;
    } @catch (NSException *e) { return @"<desc-exception>"; }
}

static NSData *cmdDumpView(NSString *name) {
    NSMutableArray *instances = [NSMutableArray array];
    __block void (^scan)(UIView *) = nil;
    scan = ^(UIView *v) {
        if (!v) return;
        if (!name.length || [NSStringFromClass([v class]) isEqualToString:name]) {
            NSMutableDictionary *ivmap = [NSMutableDictionary dictionary];
            unsigned int ivn = 0;
            Ivar *ivs = class_copyIvarList([v class], &ivn);
            for (unsigned int i = 0; i < ivn; i++) {
                const char *ivName = ivar_getName(ivs[i]);
                const char *ivType = ivar_getTypeEncoding(ivs[i]);
                if (!ivName || !ivType || ivType[0] != '@') continue;
                @try {
                    id val = object_getIvar(v, ivs[i]);
                    ivmap[[NSString stringWithUTF8String:ivName]] = @{
                        @"class": val ? [NSString stringWithUTF8String:object_getClassName(val)] : @"",
                        @"desc": safeDesc(val)
                    };
                } @catch (NSException *e) {}
            }
            if (ivs) free(ivs);
            [instances addObject:@{ @"addr": [NSString stringWithFormat:@"%p", v], @"ivars": ivmap }];
        }
        for (UIView *s in v.subviews) scan(s);
    };
    runOnMain(^{
        UIWindow *key = keyWindowNow();
        if (key) scan(key);
    });
    return jsonResponse(@{ @"code": @0, @"name": name ?: @"", @"count": @(instances.count), @"instances": instances });
}


/* ===== v79: suppress new-version / upgrade prompt ===== */
static BOOL tpHasUpgradeText(NSString *s) {
    if (!s || ![s isKindOfClass:[NSString class]] || s.length == 0) return NO;
    NSString *l = [s lowercaseString];
    return [l rangeOfString:@"升级"].location != NSNotFound ||
           [l rangeOfString:@"更新"].location != NSNotFound ||
           [l rangeOfString:@"新版本"].location != NSNotFound ||
           [l rangeOfString:@"版本过低"].location != NSNotFound ||
           [l rangeOfString:@"upgrade"].location != NSNotFound ||
           [l rangeOfString:@"update"].location != NSNotFound;
}
static BOOL tpIsUpdateViewClass(NSString *cn) {
    NSString *l = [cn lowercaseString];
    return [l rangeOfString:@"newversion"].location != NSNotFound ||
           [l rangeOfString:@"upgrade"].location != NSNotFound ||
           [l rangeOfString:@"versionalert"].location != NSNotFound ||
           [l rangeOfString:@"updatealert"].location != NSNotFound;
}
static NSString *tpVCText(UIViewController *vc) {
    NSMutableString *t = [NSMutableString string];
    for (NSString *k in @[@"title", @"message", @"alertTitle", @"alertMessage"]) {
        @try { id v = [vc valueForKey:k]; if ([v isKindOfClass:[NSString class]]) [t appendFormat:@" %@", v]; } @catch (NSException *e) {}
    }
    return t;
}
static void suppressUpdatePromptNow(void) {
    NSMutableArray *hideViews = [NSMutableArray array];
    NSMutableArray *dismissVCs = [NSMutableArray array];
    @try {
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
            int guard = 0;
            while (stack.count && guard++ < 6000) {
                UIView *v = [stack lastObject];
                [stack removeLastObject];
                NSString *cn = NSStringFromClass([v class]) ?: @"";
                if (tpIsUpdateViewClass(cn)) [hideViews addObject:v];
                for (UIView *s in v.subviews) [stack addObject:s];
            }
            UIViewController *root = w.rootViewController;
            UIViewController *vc = root;
            int vg = 0;
            while (vc && vg++ < 20) {
                UIViewController *p = vc.presentedViewController;
                if (!p) break;
                NSString *cn = NSStringFromClass([p class]) ?: @"";
                if (tpIsUpdateViewClass(cn) || tpHasUpgradeText(tpVCText(p))) [dismissVCs addObject:p];
                vc = p;
            }
        }
    } @catch (NSException *e) {}
    for (UIView *v in hideViews) {
        wlog(LOG_MET, @"[UPDATE-SUPPRESS] hide %@ addr=%p super=%@", NSStringFromClass([v class]), v,
             v.superview ? NSStringFromClass([v.superview class]) : @"nil");
        @try { v.hidden = YES; v.userInteractionEnabled = NO; [v removeFromSuperview]; } @catch (NSException *e) {}
    }
    for (UIViewController *vc in dismissVCs) {
        wlog(LOG_MET, @"[UPDATE-SUPPRESS] dismiss %@ text=%@", NSStringFromClass([vc class]), tpVCText(vc));
        @try { [vc dismissViewControllerAnimated:NO completion:nil]; } @catch (NSException *e) {}
    }
}
static NSTimer *gUpdateSuppressTimer = nil;
static void startUpdateSuppression(void) {
    if (gUpdateSuppressTimer) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gUpdateSuppressTimer) return;
        suppressUpdatePromptNow();
        gUpdateSuppressTimer = [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *t) {
            suppressUpdatePromptNow();
        }];
    });
}

static NSData *handlePath(NSString *path) {
    NSString *p = path;
    NSRange qr = [path rangeOfString:@"?"];
    NSString *query = @"";
    if (qr.location != NSNotFound) {
        p = [path substringToIndex:qr.location];
        query = [path substringFromIndex:qr.location + 1];
    }

    if ([p isEqualToString:@"/"] || [p isEqualToString:@"/help"]) {
        NSString *ip = localIP();
        NSString *help = [NSString stringWithFormat:
            @"WindDump HTTP 接口已就绪\n\n"
             "本机地址: http://%@:%d\n\n"
             "GET /multi                     多周期行业榜（当日/5/10/20/60日）\n"
             "GET /fundflow                  全部最新数据\n"
             "GET /fundflow?limit=20         限制条数\n"
             "GET /fundflow?code=884028      按代码查\n"
             "GET /status                    运行状态\n"
             "GET /ui                        当前视图树（诊断）\n"
             "GET /cmd?op=refresh_industry   程序化切到行业 tab 并刷新\n"
             "GET /cmd?op=switch_tab&name=概念  只切 tab\n"
             "GET /cmd?op=tap&x=408&y=289       按坐标点控件\n"
             "GET /cmd?op=open_fundflow        打开资金流向页\n"
             "GET /cmd?op=tables               列出当前页面所有表格（索引/类名/行数）\n"
             "GET /cmd?op=cells&t=0&max=120    直读第 t 个表格的全部行文本（不滚动）\n"
             "GET /cmd?op=select&x=96&y=228    选中列表某行（走 delegate，专治非 UIControl 的行）\n"
             "GET /cmd?op=back                返回上一页\n"
             "GET /cmd?op=tab&name=自选         按名字切底部 tab（也可 tab&i=1）\n"
             "GET /cmd?op=dismiss             关掉弹出来的页面\n"
             "GET /cmd?op=dumpclass&name=类名     运行期类 ivar/method 列表\n",
             "GET /cmd?op=dumpview&name=类名      列出当前类实例的 ivar 值\n",
             "GET /cmd?op=hideupdate           立即关闭升级提示\n",
            ip, HTTP_PORT];
        return [help dataUsingEncoding:NSUTF8StringEncoding];
    }

    if ([p isEqualToString:@"/status"]) {
        [gLock lock];
        NSDictionary *d = @{
            @"ok": @(YES),
            @"ip": localIP(),
            @"port": @(HTTP_PORT),
            @"pid": @(getpid()),
            @"hits": @(gHitCount),
            @"cachedCount": @(gLatestItems.count),
            @"cachedTime": gLatestTime ?: @"",
            @"responseType": @(gLatestRsp),
            @"page": gLastPage ?: @"unknown",
            @"pidFile": [OUT_DIR stringByAppendingPathComponent:@"data.json"]
        };
        [gLock unlock];
        return jsonResponse(d);
    }

    if ([p isEqualToString:@"/ui"]) {
        __block NSArray *nodes = nil;
        runOnMain(^{ nodes = collectViewNodes(keyWindowNow(), 4000, 30); });
        if (!nodes) return jsonResponse(@{ @"code": @(-7), @"msg": @"拿不到 keyWindow" });
        return jsonResponse(@{ @"code": @0, @"count": @(nodes.count), @"nodes": nodes });
    }

    if ([p isEqualToString:@"/cmd"]) {
        NSString *op = nil, *tabName = nil;
        for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
            NSArray *parts = [kv componentsSeparatedByString:@"="];
            if (parts.count != 2) continue;
            if ([parts[0] isEqualToString:@"op"]) op = parts[1];
            if ([parts[0] isEqualToString:@"name"])
                tabName = [parts[1] stringByRemovingPercentEncoding] ?: parts[1];
        }
        if ([op isEqualToString:@"refresh_industry"]) return cmdRefreshIndustry();
        if ([op isEqualToString:@"refresh_multi"]) {
            gPeriodStep = 0;
            gPeriodDone = NO;
            return jsonResponse(@{ @"code": @0, @"accepted": @(YES), @"eta": @(100),
                                   @"msg": @"已开始轮扫 5 个周期，约 100 秒后 /multi 返回完整数据" });
        }
        if ([op isEqualToString:@"switch_tab"]) return cmdSwitchTab(tabName);
        if ([op isEqualToString:@"tap"]) {
            int tx = -1, ty = -1;
            for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
                NSArray *parts = [kv componentsSeparatedByString:@"="];
                if (parts.count != 2) continue;
                if ([parts[0] isEqualToString:@"x"]) tx = [parts[1] intValue];
                if ([parts[0] isEqualToString:@"y"]) ty = [parts[1] intValue];
            }
            if (tx < 0 || ty < 0) return jsonResponse(@{ @"code": @(-9), @"msg": @"需要 x 和 y 参数" });
            return cmdTap(tx, ty);
        }
        if ([op isEqualToString:@"open_fundflow"]) return cmdOpenFundflow();
        if ([op isEqualToString:@"tables"]) return cmdTables();
        if ([op isEqualToString:@"cells"]) {
            int t = -1, mx = 120, md = 0;
            for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
                NSArray *parts = [kv componentsSeparatedByString:@"="];
                if (parts.count != 2) continue;
                if ([parts[0] isEqualToString:@"t"]) t = [parts[1] intValue];
                if ([parts[0] isEqualToString:@"max"]) mx = [parts[1] intValue];
                if ([parts[0] isEqualToString:@"mode"]) md = [parts[1] intValue];
            }
            if (t < 0) return jsonResponse(@{ @"code": @(-9), @"msg": @"需要 t 参数，先用 op=tables 看索引" });
            if (mx <= 0 || mx > 600) mx = 120;
            return cmdCells(t, mx, md);
        }
        if ([op isEqualToString:@"select"]) {
            int sx = -1, sy = -1;
            for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
                NSArray *parts = [kv componentsSeparatedByString:@"="];
                if (parts.count != 2) continue;
                if ([parts[0] isEqualToString:@"x"]) sx = [parts[1] intValue];
                if ([parts[0] isEqualToString:@"y"]) sy = [parts[1] intValue];
            }
            if (sx < 0 || sy < 0) return jsonResponse(@{ @"code": @(-9), @"msg": @"需要 x 和 y 参数" });
            return cmdSelect(sx, sy);
        }
        if ([op isEqualToString:@"back"]) return cmdBack();
        if ([op isEqualToString:@"tab"]) {
            int ti = -1;
            for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
                NSArray *parts = [kv componentsSeparatedByString:@"="];
                if (parts.count != 2) continue;
                if ([parts[0] isEqualToString:@"i"]) ti = [parts[1] intValue];
            }
            return cmdTab(tabName, ti);
        }
        if ([op isEqualToString:@"dismiss"]) return cmdDismiss();
        if ([op isEqualToString:@"dumpclass"]) return cmdDumpClass(tabName);
        if ([op isEqualToString:@"dumpview"]) return cmdDumpView(tabName);
        if ([op isEqualToString:@"hideupdate"]) { runOnMain(^{ suppressUpdatePromptNow(); }); return jsonResponse(@{ @"code": @0, @"done": @YES }); }
        return jsonResponse(@{ @"code": @(-9), @"msg": @"未知 op，支持 refresh_industry / switch_tab / tap / tables / cells" });
    }

    if ([p isEqualToString:@"/industry"]) {
        [gLock lock];
        NSArray *rows = gIndustryRows;
        NSString *t = gIndustryTime;
        int model = gModelRowCount;
        int filled = gModelFilled;
        [gLock unlock];
        if (!rows) {
            return jsonResponse(@{ @"code": @(-4),
                                   @"msg": @"还没有行业榜单数据。请切到「行业」tab 并等表格渲染出来。" });
        }
        return jsonResponse(@{ @"code": @0, @"time": t ?: @"",
                               @"source": model ? @"model" : @"screen",
                               @"page": @"industry", @"last_page": gLastPage ?: @"unknown",
                               @"count": @(rows.count), @"filled": @(filled),
                               @"rows": rows });
    }

    if ([p isEqualToString:@"/multi"]) {
        // v64：直接把多周期文件吐出去，电脑端一条 curl 拿 5 个周期
        NSString *fp = [OUT_DIR stringByAppendingPathComponent:@"industry_multi.json"];
        NSData *fd = [NSData dataWithContentsOfFile:fp];
        if (!fd) {
            return jsonResponse(@{ @"code": @(-5),
                                   @"msg": @"还没有多周期数据。先注入 v63+ 并切到行业 tab 等 170 秒完成轮扫。" });
        }
        id obj = nil;
        @try { obj = [NSJSONSerialization JSONObjectWithData:fd options:0 error:nil]; }
        @catch (NSException *e) {}
        if (!obj) return jsonResponse(@{ @"code": @(-6), @"msg": @"industry_multi.json 解析失败" });
        return jsonResponse(obj);
    }

    if ([p isEqualToString:@"/curve"]) {
        // v71：每次请求都回主线程从 MoneyFlowMoneyFlowView 重读，避免返回旧图
        BOOL forced = [query rangeOfString:@"refresh=1"].location != NSNotFound;
        BOOL reread = refreshCurveNow();
        [gLock lock];
        NSArray *lines = gCurveLines;
        NSString *sampledAt = gCurveTime2 ?: gCurveTime;
        NSInteger cnt = gCurveCount;
        int hit = gCurveHit;
        [gLock unlock];
        if (!lines) {
            return jsonResponse(@{ @"code": @(-3),
                                   @"msg": @"还没有曲线数据。请进入资金流向页并切换一次 tab。",
                                   @"reread": @(reread) });
        }
        NSDateFormatter *dfC = [[NSDateFormatter alloc] init];
        dfC.dateFormat = @"HH:mm:ss";
        NSString *now = [dfC stringFromDate:[NSDate date]];
        return jsonResponse(@{ @"code": @0,
                               @"time": now,                    // 本次读取的时刻（v71 起）
                               @"sampled_at": sampledAt ?: @"", // 数据真正采集到的时刻
                               @"reread": @(reread),
                               @"forced": @(forced),
                               @"count": @(cnt),
                               @"hits": @(hit),
                               @"lines": lines });
    }

    if ([p isEqualToString:@"/fundflow"]) {
        NSInteger limit = 0;
        NSString *codeFilter = nil;
        for (NSString *kv in [query componentsSeparatedByString:@"&"]) {
            NSArray *parts = [kv componentsSeparatedByString:@"="];
            if (parts.count != 2) continue;
            if ([parts[0] isEqualToString:@"limit"]) limit = [parts[1] integerValue];
            if ([parts[0] isEqualToString:@"code"]) codeFilter = parts[1];
        }

        [gLock lock];
        NSArray *all = gLatestItems;
        NSString *t = gLatestTime;
        long long rt = gLatestRsp;
        [gLock unlock];

        if (!all) {
            return jsonResponse(@{ @"code": @(-2),
                                   @"msg": @"还没有数据。请先进入 App 的资金流向页面，等榜单加载出来。" });
        }

        NSMutableArray *filtered = [NSMutableArray array];
        if (codeFilter) {
            for (NSDictionary *d in all) {
                NSString *c = d[@"code"];
                if (c && [[c uppercaseString] hasPrefix:[codeFilter uppercaseString]]) {
                    [filtered addObject:d];
                }
            }
        } else {
            [filtered addObjectsFromArray:all];
        }
        if (limit > 0 && filtered.count > (NSUInteger)limit) {
            filtered = [[filtered subarrayWithRange:NSMakeRange(0, (NSUInteger)limit)] mutableCopy];
        }

        NSDictionary *out = @{ @"code": @0,
                               @"time": t ?: @"",
                               @"responseType": @(rt),
                               @"total": @(all.count),
                               @"count": @(filtered.count),
                               @"items": filtered };
        return jsonResponse(out);
    }

    return jsonResponse(@{ @"code": @(-404), @"msg": @"未知路径，访问 / 看帮助" });
}

static void *httpThread(void *arg) {
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        int sfd = socket(AF_INET, SOCK_STREAM, 0);
        if (sfd < 0) { wlog(LOG_MET, @"HTTP socket 创建失败"); return NULL; }
        int opt = 1;
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = INADDR_ANY;
        addr.sin_port = htons(HTTP_PORT);

        if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
            wlog(LOG_MET, @"HTTP bind %d 失败", HTTP_PORT);
            close(sfd);
            return NULL;
        }
        listen(sfd, 16);
        wlog(LOG_MET, @"HTTP 服务已启动: http://%@:%d", localIP(), HTTP_PORT);

        while (1) {
            @autoreleasepool {
                struct sockaddr_in cli;
                socklen_t cl = sizeof(cli);
                int cfd = accept(sfd, (struct sockaddr *)&cli, &cl);
                if (cfd < 0) { usleep(100000); continue; }

                char buf[2048];
                memset(buf, 0, sizeof(buf));
                ssize_t n = recv(cfd, buf, sizeof(buf) - 1, 0);
                if (n <= 0) { close(cfd); continue; }

                NSString *reqLine = [[NSString stringWithUTF8String:buf] componentsSeparatedByString:@"\r\n"].firstObject;
                NSArray *tokens = [reqLine componentsSeparatedByString:@" "];
                NSString *path = (tokens.count >= 2) ? tokens[1] : @"/";

                NSData *body = handlePath(path);
                NSString *hdr = [NSString stringWithFormat:
                    @"HTTP/1.1 200 OK\r\n"
                     "Content-Type: application/json; charset=utf-8\r\n"
                     "Content-Length: %lu\r\n"
                     "Access-Control-Allow-Origin: *\r\n"
                     "Connection: close\r\n\r\n",
                    (unsigned long)body.length];

                NSData *hd = [hdr dataUsingEncoding:NSUTF8StringEncoding];
                send(cfd, hd.bytes, hd.length, 0);
                send(cfd, body.bytes, body.length, 0);
                close(cfd);
            }
        }
    }
    return NULL;
}

/* ---------------- 安装 ---------------- */

/* ---------------- v9 新增：类方法表 dump + HTTP 抓取 ---------------- */

static void dumpClassMethods(const char *name) {
    Class cls = objc_getClass(name);
    if (!cls) { wlog(LOG_MET, @"===== %s : 未找到 =====", name); return; }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    NSMutableString *s = [NSMutableString stringWithFormat:@"\n===== %s (%u) =====\n", name, n];
    for (unsigned int i = 0; i < n; i++)
        [s appendFormat:@"- %s  [%s]\n", sel_getName(method_getName(ms[i])), method_getTypeEncoding(ms[i])];
    if (ms) free(ms);
    wlog(LOG_MET, @"%@", s);
}

static IMP oTask1 = NULL, oTask2 = NULL;

static id h_task1(id self, SEL _c, id req, id handler) {
    @try {
        NSString *u = [req valueForKey:@"URL"];
        NSString *m = [req valueForKey:@"HTTPMethod"];
        wlog(LOG_HTTP, @"HTTPS %@ %@", m ?: @"GET", u ?: @"?");
    } @catch (NSException *e) {}
    return oTask1 ? ((id (*)(id, SEL, id, id))oTask1)(self, _c, req, handler) : nil;
}
static id h_task2(id self, SEL _c, id url, id handler) {
    @try { wlog(LOG_HTTP, @"HTTPS GET %@", url); } @catch (NSException *e) {}
    return oTask2 ? ((id (*)(id, SEL, id, id))oTask2)(self, _c, url, handler) : nil;
}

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
    gLock = [[NSLock alloc] init];
    wlog(LOG_MET, @"\n=========== WindDump v76 启动 pid=%d ===========", getpid());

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

    // v9：dump 关键类方法表，找曲线数据入口
    dumpClassMethods("CapitalFlowWidgetView");
    dumpClassMethods("MoneyFlowView");
    dumpClassMethods("MoneyFlowViewController");
    dumpClassMethods("ZJLXTabBarListViewController");

    // v58：只打 ivar 名字，找 period / cycle / 周期字段
    dumpIvarNames("RankListDetailsController");
    dumpIvarNames("RankListModel");
    dumpIvarNames("RankListUnitModel");
    dumpIvarNames("RankListItemModel");
    dumpIvarNames("RankListCellModel");

    // v9：抓 HTTP 请求
    Class sess = objc_getClass("NSURLSession");
    if (sess) {
        oTask1 = swz(sess, "dataTaskWithRequest:completionHandler:", (IMP)h_task1);
        oTask2 = swz(sess, "dataTaskWithURL:completionHandler:", (IMP)h_task2);
        wlog(LOG_MET, @"HTTP hook: %s", oTask1 ? "ok" : "fail");
    }

    // v10：曲线数据通道
    Class mfv = objc_getClass("MoneyFlowView");
    if (mfv) {
        o13 = swz(mfv, "handleSpeedReceiveData:", (IMP)h13);
        o14 = swz(mfv, "requestDataFromServer", (IMP)h14);
        wlog(LOG_MET, @"曲线 hook: handleSpeedReceiveData=%@ requestDataFromServer=%@",
             o13 ? @"ok" : @"fail", o14 ? @"ok" : @"fail");
    }

    // v11：全面覆盖曲线路径
    Class cfw = objc_getClass("CapitalFlowWidgetView");
    if (cfw) {
        o15 = swz(cfw, "requestDataFromServer", (IMP)h15);
        o16 = swz(cfw, "setModelData", (IMP)h16);
        o17 = swz(cfw, "reloadData", (IMP)h17);
        o22 = swz(cfw, "requestCodeList:", (IMP)h22);
        o21 = swz(cfw, "pagejump:webView:", (IMP)h21);
    }
    if (mfv) o18 = swz(mfv, "setLineChart:", (IMP)h18);

    Class wkv = objc_getClass("WKWebView");
    if (wkv) o19 = swz(wkv, "evaluateJavaScript:completionHandler:", (IMP)h19);
    Class uiv = objc_getClass("UIWebView");
    if (uiv) o20 = swz(uiv, "stringByEvaluatingJavaScriptFromString:", (IMP)h20);

    wlog(LOG_MET, @"v11 曲线覆盖: cfw=%d mfv=%d wkv=%d uiv=%d",
         o15!=NULL, o18!=NULL, o19!=NULL, o20!=NULL);

    // v12：ZJLX 页面控制器
    Class zjlx = objc_getClass("ZJLXTabBarListViewController");
    if (zjlx) {
        o23 = swz(zjlx, "processCurrentGroupUpdatedMsg:", (IMP)h23);
        o24 = swz(zjlx, "onHeadClick:", (IMP)h24);
        o25 = swz(zjlx, "getDetailController:", (IMP)h25);
        wlog(LOG_MET, @"v12 ZJLX: msg=%d head=%d detail=%d",
             o23 != NULL, o24 != NULL, o25 != NULL);
    }

    // v13：CaptialFlowViewController（官方拼写 Captial）
    dumpClassMethods("CaptialFlowViewController");
    dumpClassMethods("CapitalFlowView");
    dumpClassMethods("FundTrendLineView");
    Class cfvc = objc_getClass("CaptialFlowViewController");
    if (cfvc) {
        o26 = swz(cfvc, "viewDidLoad", (IMP)h26);
        o27 = swz(cfvc, "viewWillAppear:", (IMP)h27);
        wlog(LOG_MET, @"v13 CFVC: didLoad=%d willAppear=%d", o26 != NULL, o27 != NULL);
    }

    // v14：FundTrendLineView（真正的曲线视图）
    Class ftlv = objc_getClass("FundTrendLineView");
    if (ftlv) {
        o29 = swz(ftlv, "setLineItems:", (IMP)h29);
        o30 = swz(ftlv, "requestFundDayKLineData", (IMP)h30);
        o31 = swz(ftlv, "onSpeedUpReceive:responseType:", (IMP)h31);
        o32 = swz(ftlv, "setWindcode:", (IMP)h32);
        wlog(LOG_MET, @"v14 FTLV: items=%d req=%d recv=%d code=%d",
             o29!=NULL, o30!=NULL, o31!=NULL, o32!=NULL);
    }

    // v15：MoneyFlowViewController 的 chartView
    Class mfvc = objc_getClass("MoneyFlowViewController");
    if (mfvc) {
        o33 = swz(mfvc, "setChartView:", (IMP)h33);
        o34 = swz(mfvc, "viewDidLoad", (IMP)h34);
        o35 = swz(mfvc, "onHeadClick:", (IMP)h35);
        wlog(LOG_MET, @"v15 MFVC: set=%d didLoad=%d head=%d",
             o33!=NULL, o34!=NULL, o35!=NULL);
    }

    // v17：dump 曲线候选类的方法表
    dumpClassMethods("MoneyFlowMoneyFlowView");
    dumpClassMethods("WUChart");
    dumpClassMethods("WUTrendLineChart");
    dumpClassMethods("WUChartDataItem");
    dumpClassMethods("IndustryAndConceptCapsuleView");
    dumpClassMethods("IndexCapsuleView");

    // v18：曲线数据
    Class capv = objc_getClass("IndustryAndConceptCapsuleView");
    if (capv) {
        o36 = swz(capv, "onSpeedUpReceive:responseType:", (IMP)h36);
        o37 = swz(capv, "watchIndicatorWithWindcodeList:", (IMP)h37);
        o38 = swz(capv, "requestCollatingSequence:sortID:directionID:observerID:", (IMP)h38);
        o39 = swz(capv, "creatLineViewWithTitle:andMoney:andOriginY:andCapsuleWidth:isUp:andIndex:", (IMP)h39);
        wlog(LOG_MET, @"v18 CAPSULE: recv=%d watch=%d req=%d line=%d",
             o36!=NULL, o37!=NULL, o38!=NULL, o39!=NULL);
    }

    // v20：MoneyFlowMoneyFlowView 曲线数据
    Class mfmv = objc_getClass("MoneyFlowMoneyFlowView");
    if (mfmv) {
        o40 = swz(mfmv, "handleSpeedReceiveData:", (IMP)h40);
        o41 = swz(mfmv, "onSpeedUpReceive:responseType:", (IMP)h41);
        o42 = swz(mfmv, "setLineChart:", (IMP)h42);
        o43 = swz(mfmv, "setMoney1Netins:", (IMP)h43);
        o44 = swz(mfmv, "setMoney2Netins:", (IMP)h44);
        o45 = swz(mfmv, "setMoney3Netins:", (IMP)h45);
        o46 = swz(mfmv, "setMoney4Netins:", (IMP)h46);
        o47 = swz(mfmv, "watchIndicatorFirstAndSecondWindcode", (IMP)h47);
        wlog(LOG_MET, @"v20 MFMFV: recv=%d rcv2=%d chart=%d m1-4=%d%d%d%d watch=%d",
             o40!=NULL, o41!=NULL, o42!=NULL,
             o43!=NULL, o44!=NULL, o45!=NULL, o46!=NULL, o47!=NULL);
    }

    // v42：dump 方法表（类可能要进页面才注册，失败就跳过）
    dumpClassMethods("RankListDetailsController");

    // v43：hook cell 生成，抓 cell 里的数据模型（比读 label 文本精确）
    Class mtvCls = objc_getClass("MultipleTableView");
    if (mtvCls) {
        oCell = swz(mtvCls, "tableView:cellForRowAtIndexPath:", (IMP)hCell);
        wlog(LOG_MET, @"v43 cell hook: %s", oCell ? "ok" : "fail");
    }

    // 起 HTTP 线程
    pthread_t th;
    pthread_create(&th, NULL, httpThread, NULL);
    pthread_detach(th);

    // v24：每 5 秒自动扫描视图树，不依赖用户点击
    [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) {
        autoScan();
    }];
    wlog(LOG_MET, @"v24 自动扫描已启动（5s 间隔）");

    // v40：每 0.5 秒采集一次，但每 2.5 秒才滚动一次（给数值列足够加载时间）
    [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        @try {
            static int tick = 0;
            tick++;
            if (!gRankView) return;
            collectCurrentScreen((id)gRankView);
            // 采集 + 滚动已合并到下面的 tick%8（4s）分支，这里不再单独滚动
            if (tick % 10 == 0) {         // 5s 输出一次
                flushScanResults();
            }
            // v47：主动触发刷新，让 App 重新拉数据，把模型层填满
            if (tick % 80 == 0) {         // v51：40s 一次，降低频率
                @try {
                    id vc = [gRankView valueForKey:@"viewController"];
                    if (vc && oRLDC2) {
                        ((void (*)(id, SEL))oRLDC2)(vc, @selector(onRefreshData));
                        wlog(LOG_CURVE, @"[REFRESH] 已触发 onRefreshData");
                        // 2 秒后看模型有没有被填上
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                                       dispatch_get_main_queue(), ^{
                            @try {
                                id mi = nil;
                                @try { mi = [vc valueForKey:@"mInfoModel"]; } @catch (NSException *e) {}
                                wlog(LOG_CURVE, @"[REFRESH] mInfoModel = %@", dumpObjectFull(mi));
                                id ds = nil;
                                @try { ds = [vc valueForKey:@"rankListDataSource"]; } @catch (NSException *e) {}
                                wlog(LOG_CURVE, @"[REFRESH] dataSource = %@", dumpObjectFull(ds));
                                // v48：unitModelByCodeDict 里就是每个行业的数据
                                @try {
                                    id dict = [ds valueForKey:@"unitModelByCodeDict"];
                                    if (dict && [dict count] > 0) {
                                        wlog(LOG_CURVE, @"[UNIT] unitModelByCodeDict count=%lu",
                                             (unsigned long)[dict count]);
                                        NSString *fk = [[dict allKeys] firstObject];
                                        id unit = dict[fk];
                                        NSMutableString *ud = [NSMutableString stringWithFormat:
                                            @"[UNIT] unit[%@] = %@", fk, dumpObjectFull(unit)];
                                        // v51：只读 item 的直接字段，深度 1，避免 SIGBUS
                                        @try {
                                            id item = [unit valueForKey:@"sectionItem"];
                                            if (item) {
                                                [ud appendFormat:@"\n[ITEM] class=%s\n",
                                                 object_getClassName(item)];
                                                // v53：用 ivar 直接读 indicatorCellDict（KVC 可能没有 getter）
                                                @try {
                                                    Ivar cdiv = class_getInstanceVariable(object_getClass(item), "indicatorCellDict");
                                                    id cellDict = cdiv ? object_getIvar(item, cdiv) : nil;
                                                    if (!cellDict) {
                                                        @try { cellDict = [item valueForKey:@"indicatorCellDict"]; } @catch (NSException *e) {}
                                                    }
                                                    if ([cellDict isKindOfClass:[NSDictionary class]]) {
                                                        NSDictionary *cd = (NSDictionary *)cellDict;
                                                        [ud appendFormat:@"[CELLDICT] count=%lu\n", (unsigned long)cd.count];
                                                        for (id key in cd) {
                                                            @try {
                                                                id cell = cd[key];
                                                                [ud appendFormat:@"  [%@] %s\n", key, object_getClassName(cell)];
                                                                unsigned int cn = 0;
                                                                Ivar *civs = class_copyIvarList(object_getClass(cell), &cn);
                                                                for (unsigned int k = 0; k < cn && k < 15; k++) {
                                                                    @try {
                                                                        [ud appendFormat:@"      %-18s = %@\n",
                                                                         ivar_getName(civs[k]), ivarValue(cell, civs[k], 1)];
                                                                    } @catch (NSException *e) {}
                                                                }
                                                                if (civs) free(civs);
                                                            } @catch (NSException *e) {}
                                                        }
                                                    } else {
                                                        [ud appendFormat:@"[CELLDICT] 不是字典: %s\n",
                                                         cellDict ? object_getClassName(cellDict) : "nil"];
                                                    }
                                                } @catch (NSException *e) {}
                                            }
                                        } @catch (NSException *e) {}
                                        wlog(LOG_CURVE, @"%@", ud);
                                        @try {
                                            [ud writeToFile:[OUT_DIR stringByAppendingPathComponent:@"unit.txt"]
                                                atomically:YES encoding:NSUTF8StringEncoding error:nil];
                                        } @catch (NSException *e) {}
                                    }
                                } @catch (NSException *e) {}
                            } @catch (NSException *e) {}
                        });
                    }
                } @catch (NSException *e) {}
            }
            // v46：直接从 controller 取 rankListDataSource（RankListModel）并 dump
            if (tick % 20 == 0) {         // v57：10s 一次；不滚动（滚动不补订阅，还会卡死主线程）
                @try {
                    id vc = [gRankView valueForKey:@"viewController"];
                    if (!vc) vc = gRankView;
                    id ds = nil;
                    @try { ds = [vc valueForKey:@"rankListDataSource"]; } @catch (NSException *e) {}
                    if (!ds) {
                        @try { ds = [vc valueForKey:@"dataSource"]; } @catch (NSException *e) {}
                    }
                    {
                        NSString *pg = currentPageTag();
                        if (!pg.length && ds) pg = pageTagOf(ds);
                        if (pg.length) {
                            static NSString *lastPg = nil;
                            if (!lastPg || ![lastPg isEqualToString:pg]) {
                                wlog(LOG_CURVE, @"[PAGE] 当前页 = %@", pg);
                                lastPg = [pg copy];
                            }
                            gLastPage = pg;
                        }
                    }
                    if (looksLikeIndustryDS(ds)) {
                        // v56：全量 dump 降到 20s 一次，免得 4s 采样的日志把 App 拖死
                        static int rlmTick = 0;
                        if (rlmTick++ % 5 == 0) {
                            NSString *d = dumpObjectFull(ds);
                            wlog(LOG_CURVE, @"\n[RLM] rankListDataSource = %s\n%@",
                                 object_getClassName(ds), d);
                            @try {
                                [d writeToFile:[OUT_DIR stringByAppendingPathComponent:@"ranklistmodel.txt"]
                                   atomically:YES encoding:NSUTF8StringEncoding error:nil];
                            } @catch (NSException *e) {}
                        }

                        // v54：从模型树直接取 124 行 × 全指标，不依赖读屏
                        @try {
                            NSArray *mrows = collectIndustryFromModel(ds);
                            if (mrows.count) {
                                if (gModelRowCount == 0) {
                                    wlog(LOG_CURVE, @"[MODEL] 首次命中，unit 数=%lu",
                                         (unsigned long)mrows.count);
                                    NSArray *first = mrows.firstObject;
                                    if (first) wlog(LOG_CURVE, @"[MODEL] 首行 = %@",
                                                    [first componentsJoinedByString:@" | "]);
                                }
                                // v66：周期以 indicatorList 的指标 ID 为准，UI 索引只做兜底
                                int curP = periodFromIndicatorList(ivarObjectNamed(ds, "indicatorList"));
                                if (curP < 0 && gPeriodSeg) {
                                    @try { curP = [[gPeriodSeg valueForKey:@"selectedSegmentIndex"] intValue]; }
                                    @catch (NSException *e) {}
                                }
                                if (curP < 0) curP = 0;
                                static NSString *lastDesc = nil;
                                NSMutableString *indStr = [NSMutableString string];
                                id il = ivarObjectNamed(ds, "indicatorList");
                                if ([il isKindOfClass:[NSArray class]])
                                    for (id iv in (NSArray *)il) [indStr appendFormat:@"%@,", stringOfAny(iv)];
                                NSString *desc = [NSString stringWithFormat:@"p=%d ids=[%@] probe=%lu",
                                    curP, indStr, (unsigned long)gProbeIds.count];
                                if (!lastDesc || ![lastDesc isEqualToString:desc]) {
                                    wlog(LOG_CURVE, @"[DSINFO] %@", desc);
                                    lastDesc = [desc copy];
                                }
                                publishIndustryModel(mrows, curP);

                                // v63：按「当前周期」的填充率补订阅（mrows 在本作用域内）
                                NSUInteger fv = 0, tv = 0;
                                for (id rr in mrows) {
                                    if (![rr isKindOfClass:[NSArray class]]) continue;
                                    NSArray *ar = (NSArray *)rr;
                                    tv++;
                                    BOOL hv = NO;
                                    for (NSUInteger i = 3; i < ar.count; i++)
                                        if (stringOfAny(ar[i]).length) { hv = YES; break; }
                                    if (hv) fv++;
                                }
                                if (fv < tv) subscribeAllIndustry(ds);
                            } else if (gModelRowCount == 0) {
                                wlog(LOG_CURVE, @"[MODEL] collectIndustryFromModel 返回 0 行（cellDict 仍为空）");
                            }
                        } @catch (NSException *e) {}
                    }

                    // v58：扫一次分段控件，找周期入口
                    static int segTick = 0;
                    if (!gPeriodSeg || segTick < 2) { if (segTick < 20) dumpSegments(); }
                    segTick++;
                    // v59：找到周期控件后自动 5 个周期轮扫
                    drivePeriodSweep();
                } @catch (NSException *e) {}
            }
        } @catch (NSException *e) {}
    }];
    wlog(LOG_MET, @"v76 tab+dismiss select+back tables+cells /curve 每次重读 + time 为读取时刻");

    startUpdateSuppression();
    wlog(LOG_MET, @"v76 装配完成：12 hook + HTTP:%d", HTTP_PORT);
}

__attribute__((constructor))
static void WindDumpInit(void) {
    @autoreleasepool {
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
