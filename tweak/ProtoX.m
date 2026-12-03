//
//  ProtoX.m
//  脚本化协议抓包 / 重发壳（JavaScriptCore）
//
//  设计：
//   1. 原生层只做两件"必须原生"的事——hook socket 读写抓包、按 fd 重发原始字节；
//      业务逻辑（过滤、hex 匹配、定时重发、解析）全在 JS 脚本里，改脚本不用重新编译。
//   2. 脚本从 App 沙盒 Documents/<相对路径> 读取，默认 ProtoX/main.js；
//      运行时可在面板点"重载脚本"立即生效，这就是热更新通道。
//   3. hook 用 __DATA,__interpose（系统自带），原函数一律 syscall 直进内核，不递归；
//      和 QNet 一样只对当前进程生效，不改系统网络设置。
//   4. 面板走 IPATControlShared 通知协议，与 QNet/SoloX/FileBridge 平级。
//
//  JS API（全局对象 ipat）：
//   ipat.log(msg)                    写日志（Documents/ipatool.log + 内存环形缓冲）
//   ipat.toast(msg)                  屏幕短提示
//   ipat.version                     壳版本字符串
//   ipat.captures                    最近抓到的包数组（只读快照）
//      元素: {seq, fd, dir:"up"/"down", len, hex, time}
//   ipat.clearCaptures()             清空抓包缓冲
//   ipat.sendRaw(fd, hex)            按 fd 重发原始字节（复用游戏 socket，自带登录态）
//   ipat.sendRawTo(fd, hex, host, port)  指定地址重发（UDP/无连接 socket）
//   ipat.httpGet(url, cb)            简单 HTTP GET（cb 收到字符串或 null）
//   ipat.setInterval(fn, ms)         定时器（返回 id）；ipat.clearInterval(id)
//   ipat.onPacket                    每抓到一个包调用一次：onPacket(pkt)
//   ipat.onLoad                      脚本加载完成后调用一次
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <netdb.h>
#include <pthread.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>
#import "IPATControlShared.h"

// syscall() 在 iOS 上标了 deprecated，但 interpose 原函数必须直进内核避免递归，
// 这里统一关掉这一项警告（QNet 同理），避免淹没真正的编译问题。
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#ifndef SYS_sendto
#define SYS_sendto 29
#endif
#ifndef SYS_recvfrom
#define SYS_recvfrom 30
#endif
#ifndef SYS_sendmsg
#define SYS_sendmsg 28
#endif
#ifndef SYS_recvmsg
#define SYS_recvmsg 27
#endif

#define IPAT_PROTOX_VERSION @"0.1.0"

#pragma mark - 抓包环形缓冲（纯 C，lock 保护，hook 里不做任何 ObjC 调用）

typedef struct {
    uint64_t seq;
    int      fd;
    int      dir;          // 1 = up(send), 2 = down(recv)
    uint32_t len;
    char     peer[64];
    char     time[24];
    unsigned char data[4096];
} IPATPXCapture;

#define IPAT_PX_CAP_COUNT 300

static IPATPXCapture *gPxCaps = NULL;      // 环形缓冲（每个线程各自访问需持锁）
static NSUInteger gPxCapWrite = 0;
static NSUInteger gPxCapTotal = 0;         // 累计抓包数（含已覆盖的）
static uint64_t  gPxSeq = 0;
static pthread_mutex_t gPxCapLock = PTHREAD_MUTEX_INITIALIZER;

static volatile int gPxEnabled = 0;        // 总开关（hook 里读取，必须 volatile）
static int gPxMaxBytes = 4096;

#pragma mark - 原函数：syscall 直进内核

// iOS 把 syscall() 标成 deprecated，但绕过 libc 符号避免 interpose 递归只有这条路。
// 文件顶部已统一关掉 -Wdeprecated-declarations。

static ssize_t IPATPXRawSend(int fd, const void *buf, size_t n, int flags,
                             const struct sockaddr *addr, socklen_t addrlen) {
    return (ssize_t)syscall(SYS_sendto, fd, buf, n, flags, addr, addrlen);
}
static ssize_t IPATPXRawRecv(int fd, void *buf, size_t n, int flags,
                             struct sockaddr *addr, socklen_t *addrlen) {
    return (ssize_t)syscall(SYS_recvfrom, fd, buf, n, flags, addr, addrlen);
}

/// 是不是 socket fd（文件描述符会被复用，别把文件写入也抓进来）
static BOOL IPATPXIsSocket(int fd) {
    if (fd < 0) return NO;
    int type = 0;
    socklen_t len = sizeof(type);
    if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) != 0) return NO;
    return type == SOCK_STREAM || type == SOCK_DGRAM;
}

/// 抓一个包进环形缓冲。注意：这里绝不能调 JS / UI，hook 可能在任意线程且频繁调用。
static void IPATPXRecord(int dir, int fd, const void *buf, size_t n) {
    if (!buf || n == 0) return;
    // 留 1 字节给下面的 NUL 终止符，避免包长正好 4096 时越界写坏相邻结构体
    size_t limit = sizeof(gPxCaps[0].data) - 1;
    size_t keep = n < (size_t)gPxMaxBytes ? n : (size_t)gPxMaxBytes;
    if (keep > limit) keep = limit;

    pthread_mutex_lock(&gPxCapLock);
    IPATPXCapture *c = &gPxCaps[gPxCapWrite];
    c->seq = ++gPxSeq;
    c->fd = fd;
    c->dir = dir;
    c->len = (uint32_t)n;
    memcpy(c->data, buf, keep);
    // 手动补 NUL：后面按 C 字符串拼 hex，避免末字节未初始化读越界
    c->data[keep] = 0;
    c->peer[0] = 0;
    c->time[0] = 0;
    gPxCapWrite = (gPxCapWrite + 1) % IPAT_PX_CAP_COUNT;
    gPxCapTotal++;
    pthread_mutex_unlock(&gPxCapLock);
}

#pragma mark - interpose 桩

static ssize_t ipat_px_send(int fd, const void *buf, size_t n, int flags) {
    if (gPxEnabled && n > 0 && IPATPXIsSocket(fd)) IPATPXRecord(1, fd, buf, n);
    return IPATPXRawSend(fd, buf, n, flags, NULL, 0);
}
static ssize_t ipat_px_sendto(int fd, const void *buf, size_t n, int flags,
                              const struct sockaddr *addr, socklen_t addrlen) {
    if (gPxEnabled && n > 0 && IPATPXIsSocket(fd)) IPATPXRecord(1, fd, buf, n);
    return IPATPXRawSend(fd, buf, n, flags, addr, addrlen);
}
static ssize_t ipat_px_recv(int fd, void *buf, size_t n, int flags) {
    ssize_t r = IPATPXRawRecv(fd, buf, n, flags, NULL, NULL);
    if (r > 0 && gPxEnabled && IPATPXIsSocket(fd)) IPATPXRecord(2, fd, buf, (size_t)r);
    return r;
}
static ssize_t ipat_px_recvfrom(int fd, void *buf, size_t n, int flags,
                                struct sockaddr *addr, socklen_t *addrlen) {
    ssize_t r = IPATPXRawRecv(fd, buf, n, flags, addr, addrlen);
    if (r > 0 && gPxEnabled && IPATPXIsSocket(fd)) IPATPXRecord(2, fd, buf, (size_t)r);
    return r;
}

#define IPAT_PX_INTERPOSE(replacement, target) \
    __attribute__((used, section("__DATA,__interpose"))) \
    static struct { const void *replacement; const void *replacee; } \
    _ipat_px_interpose_##target = { (const void *)&replacement, (const void *)&target };

IPAT_PX_INTERPOSE(ipat_px_send, send)
IPAT_PX_INTERPOSE(ipat_px_sendto, sendto)
IPAT_PX_INTERPOSE(ipat_px_recv, recv)
IPAT_PX_INTERPOSE(ipat_px_recvfrom, recvfrom)

#pragma mark - JS 桥

@protocol IPATPXBridgeJS <JSExport>
- (void)log:(NSString *)msg;
- (void)toast:(NSString *)msg;
- (NSArray<NSDictionary *> *)captures;
- (void)clearCaptures;
- (BOOL)sendRaw:(int)fd hex:(NSString *)hex;
- (BOOL)sendRawTo:(int)fd hex:(NSString *)hex host:(NSString *)host port:(int)port;
- (void)httpGet:(NSString *)url callback:(JSValue *)cb;
- (NSNumber *)setInterval:(JSValue *)fn ms:(int)ms;
- (void)clearInterval:(NSNumber *)tid;
- (void)reloadScript;
@end

@interface IPATPXEngine : NSObject <IPATPXBridgeJS>
@property (nonatomic, strong) JSContext *ctx;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, dispatch_source_t> *timers;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, JSValue *> *timerCallbacks;
@property (nonatomic, strong) NSString *scriptRelPath;
@property (nonatomic, assign) NSUInteger lastDeliveredSeq;
@property (nonatomic, strong) NSString *remoteVersion;   // 检查更新拿到的远端版本
@property (nonatomic, strong) NSString *remoteScript;    // 待安装的脚本原文
@property (nonatomic, assign) NSInteger updateStatus;    // 0=未检查 1=有更新 2=已是最新 -1=失败
+ (instancetype)shared;
- (void)start;
- (void)stop;
- (void)reload;
- (void)panelRegister;
- (void)deliverNewCaptures;
@end

static NSString *IPATPXHexFromBytes(const unsigned char *data, size_t len) {
    if (!data || len == 0) return @"";
    NSMutableString *s = [NSMutableString stringWithCapacity:len * 2];
    for (size_t i = 0; i < len; i++) [s appendFormat:@"%02x", data[i]];
    return s;
}

static NSData *IPATPXBytesFromHex(NSString *hex) {
    NSString *h = [[hex lowercaseString] stringByReplacingOccurrencesOfString:@" " withString:@""];
    h = [h stringByReplacingOccurrencesOfString:@"0x" withString:@""];
    if (h.length % 2 != 0) return nil;
    NSMutableData *out = [NSMutableData dataWithCapacity:h.length / 2];
    for (NSUInteger i = 0; i < h.length; i += 2) {
        unichar c1 = [h characterAtIndex:i], c2 = [h characterAtIndex:i + 1];
        int v1 = -1, v2 = -1;
        if (c1 >= '0' && c1 <= '9') v1 = c1 - '0'; else if (c1 >= 'a' && c1 <= 'f') v1 = c1 - 'a' + 10;
        if (c2 >= '0' && c2 <= '9') v2 = c2 - '0'; else if (c2 >= 'a' && c2 <= 'f') v2 = c2 - 'a' + 10;
        if (v1 < 0 || v2 < 0) return nil;
        unsigned char b = (unsigned char)((v1 << 4) | v2);
        [out appendBytes:&b length:1];
    }
    return out;
}

@implementation IPATPXEngine

+ (instancetype)shared {
    static IPATPXEngine *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [[self alloc] init];
        s.timers = [NSMutableDictionary dictionary];
        s.timerCallbacks = [NSMutableDictionary dictionary];
        if (!gPxCaps) {
            gPxCaps = calloc(IPAT_PX_CAP_COUNT, sizeof(IPATPXCapture));
        }
    });
    return s;
}

#pragma mark 配置

- (BOOL)masterEnabled {
    NSNumber *v = [[NSUserDefaults standardUserDefaults] objectForKey:IPATKeyProtoXEnabled];
    if (v) return v.boolValue;
    NSString *plist = [[NSBundle mainBundle].infoDictionary objectForKey:IPATKeyProtoXEnabled];
    return plist ? plist.boolValue : NO;   // 默认关，避免误插桩影响游戏
}

- (NSString *)scriptPath {
    NSString *rel = [[NSUserDefaults standardUserDefaults] stringForKey:IPATKeyProtoXScript];
    if (rel.length == 0) rel = [[NSBundle mainBundle].infoDictionary objectForKey:IPATKeyProtoXScript];
    if (rel.length == 0) rel = @"ProtoX/main.js";
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:rel];
}

#pragma mark 生命周期

- (void)start {
    gPxMaxBytes = 4096;
    NSNumber *maxB = [[NSUserDefaults standardUserDefaults] objectForKey:IPATKeyProtoXMaxBytes];
    if (!maxB) maxB = [[NSBundle mainBundle].infoDictionary objectForKey:IPATKeyProtoXMaxBytes];
    if (maxB && maxB.intValue > 0) gPxMaxBytes = MIN(maxB.intValue, 4096);

    gPxEnabled = [self masterEnabled] ? 1 : 0;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onPanelChange:)
                                                 name:IPATControlDidChangeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onDiscover:)
                                                 name:IPATControlDiscoverNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onAction:)
                                                 name:IPATControlActionNotification object:nil];

    [self reload];
    // 每 100ms 把新包喂给 JS（onPacket）；JS 自己在脚本里做过滤/重发
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 0);
    __weak typeof(self) weak = self;
    dispatch_source_set_event_handler(timer, ^{
        [weak deliverNewCaptures];
    });
    dispatch_resume(timer);
    self.timers[@(-1)] = timer;

    [self panelRegister];
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] started, script=%@", [self scriptPath]]);
}

- (void)stop {
    gPxEnabled = 0;
    for (NSNumber *key in self.timers.allKeys) {
        dispatch_source_t t = self.timers[key];
        if (t) dispatch_source_cancel(t);
    }
    [self.timers removeAllObjects];
}

#pragma mark 面板

- (void)panelRegister {
    NSDictionary *reg = @{
        IPATRegId: IPATFeatureProtoX,
        IPATRegTitle: @"协议抓包/重发 (脚本)",
        IPATRegDetail: [NSString stringWithFormat:@"v%@ · %@ · 脚本 %@", IPAT_PROTOX_VERSION,
                        gPxEnabled ? @"抓包中" : @"已关闭", [self localScriptVersion]],
        IPATRegMasterKey: IPATKeyProtoXEnabled,
        IPATRegEnabled: @(gPxEnabled),
        IPATRegRows: @[
            @{ IPATRowKey: IPATKeyProtoXUpdateURL, IPATRowTitle: @"更新服务器",
               IPATRowKind: IPATRowKindText,
               IPATRowValue: [self updateURL] ?: @"http://192.168.1.100:8765",
               IPATRowNote: @"桌面端「更新服务」页显示的 http://IP:端口" },
            @{ IPATRowKey: @"protox.check", IPATRowTitle: @"检查更新",
               IPATRowKind: IPATRowKindAction,
               IPATRowNote: [self updateStatusText] },
            @{ IPATRowKey: @"protox.install", IPATRowTitle: @"安装更新",
               IPATRowKind: IPATRowKindAction,
               IPATRowNote: @"检查到新版本后再点；直接下载并重载脚本" },
            @{ IPATRowKey: @"protox.reload", IPATRowTitle: @"重载脚本",
               IPATRowKind: IPATRowKindAction,
               IPATRowNote: @"改完 Documents/ProtoX/main.js 后点这里立即生效" },
            @{ IPATRowKey: @"protox.clear", IPATRowTitle: @"清空抓包缓冲",
               IPATRowKind: IPATRowKindAction },
        ],
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:IPATControlRegisterNotification
                                                        object:nil userInfo:reg];
}

- (void)onDiscover:(NSNotification *)n {
    [self panelRegister];
}

- (void)onPanelChange:(NSNotification *)n {
    NSDictionary *ui = n.userInfo;
    if (![ui[IPATChgId] isEqualToString:IPATFeatureProtoX]) return;
    NSDictionary *values = ui[IPATChgValues];
    if ([values isKindOfClass:[NSDictionary class]] && values[IPATKeyProtoXUpdateURL]) {
        [[NSUserDefaults standardUserDefaults] setObject:values[IPATKeyProtoXUpdateURL]
                                                  forKey:IPATKeyProtoXUpdateURL];
        [self toast:@"更新服务器已保存"];
    }
    NSNumber *en = ui[IPATChgEnabled];
    if (en) gPxEnabled = en.boolValue ? 1 : 0;
    if (!gPxEnabled) {
        pthread_mutex_lock(&gPxCapLock);
        gPxCapWrite = 0;
        pthread_mutex_unlock(&gPxCapLock);
    }
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] capture %@", gPxEnabled ? @"ON" : @"OFF"]);
    [self panelRegister];
}

- (void)onAction:(NSNotification *)n {
    NSString *key = n.userInfo[IPATActKey];
    if ([key isEqualToString:@"protox.reload"]) {
        [self reload];
        [self toast:@"脚本已重载"];
    } else if ([key isEqualToString:@"protox.clear"]) {
        [self clearCaptures];
        [self toast:@"抓包已清空"];
    } else if ([key isEqualToString:@"protox.check"]) {
        [self checkUpdate];
    } else if ([key isEqualToString:@"protox.install"]) {
        [self installUpdate];
    }
}

#pragma mark 脚本更新（本地 HTTP 服务）

- (NSString *)updateURL {
    NSString *u = [[NSUserDefaults standardUserDefaults] stringForKey:IPATKeyProtoXUpdateURL];
    if (u.length == 0) u = [[NSBundle mainBundle].infoDictionary objectForKey:IPATKeyProtoXUpdateURL];
    return u.length ? u : nil;
}

/// 本地脚本版本 = 文件 sha256 前 12 位（和桌面端 UpdateServer 的算法一致）
- (NSString *)localScriptVersion {
    NSString *path = [self scriptPath];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @"内置";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:12];
    for (int i = 0; i < 6; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

- (NSString *)updateStatusText {
    switch (self.updateStatus) {
        case 1:  return [NSString stringWithFormat:@"发现新版本 %@，点「安装更新」", self.remoteVersion ?: @"?"];
        case 2:  return @"已是最新版本";
        case -1: return @"检查失败：检查地址/服务是否可达";
        default: return @"点这里检查桌面端更新服务";
    }
}

- (void)checkUpdate {
    NSString *base = [self updateURL];
    if (!base) {
        self.updateStatus = -1;
        [self toast:@"请先填更新服务器地址"];
        [self panelRegister];
        return;
    }
    base = [base stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
    NSString *url = [NSString stringWithFormat:@"%@/version", base];
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] check update: %@", url]);

    NSURLRequest *req = [NSURLRequest requestWithURL:[NSURL URLWithString:url]
                                        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                    timeoutInterval:8];
    __weak typeof(self) weak = self;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weak handleCheckResponse:data error:error];
            });
        }];
    [task resume];
}

- (void)handleCheckResponse:(NSData *)data error:(NSError *)error {
    if (error || !data) {
        self.updateStatus = -1;
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] check failed: %@",
                           error.localizedDescription ?: @"no data"]);
        [self toast:@"检查更新失败"];
        [self panelRegister];
        return;
    }
    NSDictionary *info = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSString *remote = info[@"version"];
    if (![remote isKindOfClass:[NSString class]] || remote.length == 0) {
        self.updateStatus = -1;
        [self toast:@"更新服务返回格式不对"];
        [self panelRegister];
        return;
    }
    self.remoteVersion = remote;
    NSString *local = [self localScriptVersion];
    if ([remote isEqualToString:local]) {
        self.updateStatus = 2;
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] script up to date (%@)", local]);
        [self toast:@"已是最新版本"];
    } else {
        self.updateStatus = 1;
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] update available %@ -> %@", local, remote]);
        [self toast:[NSString stringWithFormat:@"发现新版本 %@", remote]];
    }
    [self panelRegister];
}

- (void)installUpdate {
    if (self.updateStatus != 1 || !self.remoteVersion) {
        [self toast:@"请先点「检查更新」确认有新版本"];
        return;
    }
    NSString *base = [[self updateURL] stringByTrimmingCharactersInSet:
                      [NSCharacterSet characterSetWithCharactersInString:@"/"]];
    NSString *url = [NSString stringWithFormat:@"%@/script", base];
    __weak typeof(self) weak = self;
    NSURLRequest *req = [NSURLRequest requestWithURL:[NSURL URLWithString:url]
                                        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                    timeoutInterval:10];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weak handleInstallResponse:data error:error];
            });
        }];
    [task resume];
}

- (void)handleInstallResponse:(NSData *)data error:(NSError *)error {
    if (error || !data || data.length == 0) {
        [self toast:@"下载脚本失败"];
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] download script failed: %@",
                           error.localizedDescription ?: @"empty"]);
        return;
    }
    NSString *src = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!src) {
        [self toast:@"脚本不是 UTF-8 文本"];
        return;
    }
    // 写之前先验证语法，坏脚本不落盘，避免把能用的版本弄坏
    JSContext *test = [[JSContext alloc] init];
    test[@"ipat"] = self;
    [test evaluateScript:src];
    if (test.exception) {
        [self toast:@"新脚本语法错误，已取消更新"];
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] script syntax error: %@", test.exception]);
        return;
    }

    NSString *path = [self scriptPath];
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *writeErr = nil;
    [src writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&writeErr];
    if (writeErr) {
        [self toast:@"脚本写入失败"];
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] write script failed: %@", writeErr]);
        return;
    }
    self.updateStatus = 2;
    [self reload];
    [self toast:@"脚本已更新并重载"];
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] script updated -> %@", self.remoteVersion]);
    [self panelRegister];
}

#pragma mark 脚本加载

- (NSString *)builtinScript {
    return @""
    "// ===== ProtoX 默认脚本：抓包 + 按规则重发 =====\n"
    "ipat.log('[ProtoX JS] onLoad, ver=' + ipat.version);\n"
    "\n"
    "// 规则：{ name, match(hex前缀或包含), dir:'up'/'down'/'any', delayMs, times }\n"
    "// 留空则只记录不重发；按需修改后保存，面板点「重载脚本」即可\n"
    "var rules = [];\n"
    "\n"
    "var replayCount = 0;\n"
    "function replay(p, rule) {\n"
    "  if (rule.times != null && replayCount >= rule.times) return;\n"
    "  function fire() {\n"
    "    var ok = ipat.sendRaw(p.fd, p.hex);\n"
    "    replayCount++;\n"
    "    ipat.log('[replay] ' + rule.name + ' fd=' + p.fd + ' ' + (ok?'OK':'FAIL'));\n"
    "  }\n"
    "  if (rule.delayMs > 0) {\n"
    "    var tid = ipat.setInterval(function(){ ipat.clearInterval(tid); fire(); }, rule.delayMs);\n"
    "  } else fire();\n"
    "}\n"
    "\n"
    "ipat.onPacket = function(p) {\n"
    "  // 只打印前 120 个 hex 字符，避免刷屏\n"
    "  var preview = p.hex.length > 120 ? p.hex.substring(0,120) + '...' : p.hex;\n"
    "  ipat.log('[' + p.dir + '] fd=' + p.fd + ' len=' + p.len + ' ' + preview);\n"
    "  for (var i=0; i<rules.length; i++) {\n"
    "    var r = rules[i];\n"
    "    if (r.dir && r.dir !== 'any' && r.dir !== p.dir) continue;\n"
    "    if (r.match && p.hex.indexOf(r.match.toLowerCase()) < 0) continue;\n"
    "    replay(p, r);\n"
    "  }\n"
    "};\n"
    "ipat.onLoad && ipat.onLoad();\n";
}

- (void)reload {
    // 清掉旧脚本注册的定时器（-1 是抓包投递，保留）
    for (NSNumber *key in self.timers.allKeys) {
        if (key.intValue == -1) continue;
        dispatch_source_t t = self.timers[key];
        if (t) dispatch_source_cancel(t);
    }
    NSMutableArray *old = [NSMutableArray array];
    for (NSNumber *key in self.timerCallbacks.allKeys) {
        if (key.intValue != -1) [old addObject:key];
    }
    [self.timers removeObjectsForKeys:old];
    [self.timerCallbacks removeObjectsForKeys:old];

    NSString *path = [self scriptPath];
    NSString *src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    BOOL usingBuiltin = NO;
    if (src.length == 0) {
        src = [self builtinScript];
        usingBuiltin = YES;
    }
    JSContext *ctx = [[JSContext alloc] init];
    __weak typeof(self) weak = self;
    ctx.exceptionHandler = ^(JSContext *c, JSValue *e) {
        IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX JS error] %@ at %@",
                           e.toString, [e objectForKeyedSubscript:@"stack"]]);
    };
    ctx[@"ipat"] = self;
    ctx[@"IPAT_VERSION"] = IPAT_PROTOX_VERSION;
    self.ctx = ctx;
    [ctx evaluateScript:src];
    JSValue *onLoad = ctx[@"onLoad"];
    if (onLoad && !onLoad.isUndefined && !onLoad.isNull) [onLoad callWithArguments:@[]];
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] script loaded (%@, %lu bytes)%@",
                       usingBuiltin ? @"builtin" : @"file",
                       (unsigned long)src.length,
                       usingBuiltin ? @" — put main.js in Documents/ProtoX/" : @""]);
}

#pragma mark 把新包喂给 JS

- (void)deliverNewCaptures {
    if (!gPxEnabled || !self.ctx) return;
    // 找到 seq > lastDeliveredSeq 的包。缓冲是环形且可能覆盖，按 seq 升序取；
    // 若目标 seq 已被覆盖，则从当前最老的一条开始。
    pthread_mutex_lock(&gPxCapLock);
    NSUInteger total = gPxCapTotal;
    NSUInteger count = MIN(total, (NSUInteger)IPAT_PX_CAP_COUNT);
    NSUInteger start = (gPxCapWrite + IPAT_PX_CAP_COUNT - count) % IPAT_PX_CAP_COUNT;
    NSMutableArray *batch = [NSMutableArray array];
    uint64_t last = self.lastDeliveredSeq;
    for (NSUInteger i = 0; i < count; i++) {
        IPATPXCapture *c = &gPxCaps[(start + i) % IPAT_PX_CAP_COUNT];
        if (c->seq <= last) continue;
        NSString *hex = IPATPXHexFromBytes(c->data, c->len > sizeof(c->data) ? sizeof(c->data) : c->len);
        [batch addObject:@{
            @"seq": @(c->seq), @"fd": @(c->fd),
            @"dir": c->dir == 1 ? @"up" : @"down",
            @"len": @(c->len), @"hex": hex,
        }];
    }
    uint64_t maxSeq = self.lastDeliveredSeq;
    for (NSUInteger i = 0; i < count; i++) {
        IPATPXCapture *c = &gPxCaps[(start + i) % IPAT_PX_CAP_COUNT];
        if (c->seq > maxSeq) maxSeq = c->seq;
    }
    self.lastDeliveredSeq = maxSeq;
    pthread_mutex_unlock(&gPxCapLock);

    if (batch.count == 0) return;
    JSValue *fn = self.ctx[@"onPacket"];
    if (!fn || fn.isUndefined || fn.isNull) return;
    for (NSDictionary *p in batch) {
        [fn callWithArguments:@[p]];
    }
}

#pragma mark JSExport 实现

- (void)log:(NSString *)msg {
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX JS] %@", msg ?: @""]);
}
- (void)toast:(NSString *)msg {
    [[NSNotificationCenter defaultCenter] postNotificationName:IPATControlToastNotification
                                                        object:nil userInfo:@{IPATToastText: msg ?: @""}];
}
- (NSArray<NSDictionary *> *)captures {
    pthread_mutex_lock(&gPxCapLock);
    NSUInteger count = MIN(gPxCapTotal, (NSUInteger)IPAT_PX_CAP_COUNT);
    NSUInteger start = (gPxCapWrite + IPAT_PX_CAP_COUNT - count) % IPAT_PX_CAP_COUNT;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        IPATPXCapture *c = &gPxCaps[(start + i) % IPAT_PX_CAP_COUNT];
        [out addObject:@{
            @"seq": @(c->seq), @"fd": @(c->fd),
            @"dir": c->dir == 1 ? @"up" : @"down",
            @"len": @(c->len),
            @"hex": IPATPXHexFromBytes(c->data, c->len > sizeof(c->data) ? sizeof(c->data) : c->len),
        }];
    }
    pthread_mutex_unlock(&gPxCapLock);
    return out;
}
- (void)clearCaptures {
    pthread_mutex_lock(&gPxCapLock);
    gPxCapWrite = 0;
    gPxCapTotal = 0;
    pthread_mutex_unlock(&gPxCapLock);
    self.lastDeliveredSeq = 0;
}
- (BOOL)sendRaw:(int)fd hex:(NSString *)hex {
    NSData *data = IPATPXBytesFromHex(hex);
    if (!data || data.length == 0 || fd < 0) return NO;
    if (!IPATPXIsSocket(fd)) return NO;
    // 直接调内核：复用游戏 socket，登录态/Cookie/序号上下文都在，跟 Frida 的 SYS_sendto 重发一致
    ssize_t r = syscall(SYS_sendto, fd, data.bytes, data.length, 0, NULL, 0);
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] sendRaw fd=%d len=%lu -> %zd",
                       fd, (unsigned long)data.length, r]);
    return r == (ssize_t)data.length;
}
- (BOOL)sendRawTo:(int)fd hex:(NSString *)hex host:(NSString *)host port:(int)port {
    NSData *data = IPATPXBytesFromHex(hex);
    if (!data || data.length == 0 || fd < 0 || host.length == 0 || port <= 0) return NO;
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    const char *hostc = [host UTF8String];
    if (inet_pton(AF_INET, hostc, &addr.sin_addr) != 1) {
        struct hostent *he = gethostbyname(hostc);
        if (!he || !he->h_addr_list[0]) return NO;
        memcpy(&addr.sin_addr, he->h_addr_list[0], (size_t)he->h_length);
    }
    ssize_t r = syscall(SYS_sendto, fd, data.bytes, data.length, 0,
                        (const struct sockaddr *)&addr, sizeof(addr));
    IPATAppendLogLine([NSString stringWithFormat:@"[ProtoX] sendRawTo fd=%d %@:%d len=%lu -> %zd",
                       fd, host, port, (unsigned long)data.length, r]);
    return r == (ssize_t)data.length;
}
- (void)httpGet:(NSString *)url callback:(JSValue *)cb {
    if (!cb || cb.isUndefined) return;
    NSURL *u = [NSURL URLWithString:url];
    if (!u) { [cb callWithArguments:@[[NSNull null]]]; return; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.timeoutInterval = 10;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            NSString *text = nil;
            if (!error && data) text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            dispatch_async(dispatch_get_main_queue(), ^{
                [cb callWithArguments:@[text ?: [NSNull null]]];
            });
        }];
    [task resume];
}
- (NSNumber *)setInterval:(JSValue *)fn ms:(int)ms {
    if (!fn || fn.isUndefined) return @0;
    static int counter = 0;
    int tid = ++counter;
    self.timerCallbacks[@(tid)] = fn;   // JSValue 必须强持有，否则回调会被释放
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_get_main_queue());
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, (uint64_t)MAX(ms, 50) * NSEC_PER_MSEC, 0);
    __weak typeof(self) weak = self;
    dispatch_source_set_event_handler(t, ^{
        JSValue *cb = weak.timerCallbacks[@(tid)];
        if (cb) [cb callWithArguments:@[]];
    });
    dispatch_resume(t);
    self.timers[@(tid)] = t;
    return @(tid);
}
- (void)clearInterval:(NSNumber *)tid {
    if (!tid) return;
    dispatch_source_t t = self.timers[tid];
    if (t) dispatch_source_cancel(t);
    [self.timers removeObjectForKey:tid];
    [self.timerCallbacks removeObjectForKey:tid];
}
- (void)reloadScript {
    [self reload];
}

@end

#pragma mark - 注入入口

__attribute__((constructor)) static void IPATPXInit(void) {
    signal(SIGPIPE, SIG_IGN);   // 重发时 fd 可能已被关闭，别让 SIGPIPE 杀掉游戏
    [[IPATPXEngine shared] start];
}
