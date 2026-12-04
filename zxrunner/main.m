#import <Foundation/Foundation.h>
#import <unistd.h>
#import <errno.h>
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/types.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <sys/select.h>
#import <sys/time.h>
#import <signal.h>
#import <fcntl.h>
#import <spawn.h>
#import <string.h>
#import <math.h>
#import <pthread.h>
#import <dlfcn.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>

#define ZXRUNNER_SOCKET_PATH "/tmp/zxrunner.sock"
#define ZXRUNNER_VERSION "1.1.0"

#define ZXTESS_MAX_SLOTS 4

typedef struct
{
    char *langs;
    void *api;
} ZXTessSlot;

static ZXTessSlot g_tessSlots[ZXTESS_MAX_SLOTS];
static int g_tessSlotCount = 0;
static pthread_mutex_t g_tessMutex = PTHREAD_MUTEX_INITIALIZER;
static int g_tessLoadState = 0;
static char g_tessError[256] = {0};

static void *(*p_tessCreate)(void);
static int (*p_tessInit3)(void *, const char *, const char *);
static int (*p_tessSetVariable)(void *, const char *, const char *);
static void (*p_tessSetPsm)(void *, int);
static void (*p_tessSetImage2)(void *, void *);
static char *(*p_tessGetText)(void *);
static void (*p_tessDeleteText)(char *);
static void (*p_tessDelete)(void *);
static void *(*p_pixRead)(const char *);
static void (*p_pixDestroy)(void **);
static void *(*p_tessIterator)(void *);
static void (*p_tessIteratorDelete)(void *);
static void *(*p_tessIteratorNext)(void *, int);
static char *(*p_tessIteratorText)(void *, int);
static void (*p_tessIteratorFreeText)(char *);
static int (*p_tessIteratorBox)(void *, int, int *, int *, int *, int *);

/*
Tesseract 这一侧的三个老毛病，全在这里修掉：
1. 库名/目录写死：只认 libtesseract.5.dylib 和 tesseract-ocr/5/tessdata。
   Procursus 上装 4.x / 6.x、或者系统自带 leptonica 的机器直接报「引擎没装」。
2. 语言写死 `chi_sim+eng`：deb 里只打包了 chi_sim.traineddata，
   初始化要 eng 就必然失败，报「cannot load language data chi_sim+eng」。
3. 失败只回一句英文错误，用户看不懂也不知道差什么。
现在：库和语言目录都扫出来，语言按磁盘上真实存在的 .traineddata 过滤，缺什么直接说缺什么。
*/

static NSArray<NSString *> *g_tessLangs = nil;
static NSString *g_tessLibPath = nil;
static NSString *g_tessLeptPath = nil;
static NSString *g_tessDataPath = nil;

static NSString *ZXFirstExistingPath(NSArray<NSString *> *paths)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in paths)
    {
        if ([fm isReadableFileAtPath:path]) return path;
    }
    return nil;
}

// 目录里按前缀找 .dylib，取版本号最大的一个（libtesseract.5 优先于 .4，版本号优先于无版本号）
static NSString *ZXFindLibrary(NSString *dir, NSString *prefix)
{
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray *hits = [NSMutableArray array];
    for (NSString *name in items)
    {
        if (![name hasPrefix:prefix]) continue;
        if (![name hasSuffix:@".dylib"]) continue;
        [hits addObject:name];
    }
    if (hits.count == 0) return nil;
    [hits sortUsingSelector:@selector(compare:)];
    return [dir stringByAppendingPathComponent:hits.lastObject];
}

static NSString *ZXFindLibraryInAnyDir(NSArray<NSString *> *dirs, NSString *prefix)
{
    for (NSString *dir in dirs)
    {
        NSString *hit = ZXFindLibrary(dir, prefix);
        if (hit) return hit;
    }
    return nil;
}

// tessdata 目录候选：/var/jb 与系统根都找，中间层版本号目录（5 / 4.00 / 4 / 6）都扫
static NSArray<NSString *> *ZXTessDataCandidates(void)
{
    NSMutableArray *dirs = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];

    NSArray *roots = @[ @"/var/jb/usr/share", @"/var/jb/usr/local/share", @"/usr/share", @"/usr/local/share" ];
    for (NSString *root in roots)
    {
        NSString *orc = [root stringByAppendingPathComponent:@"tesseract-ocr"];
        NSArray *subs = [fm contentsOfDirectoryAtPath:orc error:NULL];
        for (NSString *sub in subs)
        {
            [dirs addObject:[[orc stringByAppendingPathComponent:sub] stringByAppendingPathComponent:@"tessdata"]];
        }
        [dirs addObject:[root stringByAppendingPathComponent:@"tessdata"]];
    }
    [dirs addObject:@"/var/jb/usr/share/tesseract-ocr/5/tessdata"];
    [dirs addObject:@"/var/jb/usr/share/tesseract-ocr/4.00/tessdata"];
    [dirs addObject:@"/usr/share/tesseract-ocr/5/tessdata"];
    return dirs;
}

static NSArray<NSString *> *ZXTessLanguagesIn(NSString *dir)
{
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:NULL];
    NSMutableArray *langs = [NSMutableArray array];
    for (NSString *name in items)
    {
        if (![name hasSuffix:@".traineddata"]) continue;
        [langs addObject:[name stringByDeletingPathExtension]];
    }
    [langs sortUsingSelector:@selector(compare:)];
    return langs;
}

static NSString *ZXTessDataDir(void)
{
    if (g_tessDataPath) return g_tessDataPath;
    for (NSString *dir in ZXTessDataCandidates())
    {
        if (ZXTessLanguagesIn(dir).count > 0)
        {
            g_tessDataPath = dir;
            break;
        }
    }
    return g_tessDataPath;
}

static NSArray<NSString *> *ZXTessAvailableLanguages(void)
{
    if (g_tessLangs) return g_tessLangs;
    NSString *dir = ZXTessDataDir();
    g_tessLangs = dir ? ZXTessLanguagesIn(dir) : @[];
    return g_tessLangs;
}

static int zx_tess_load(void)
{
    if (g_tessLoadState == 1) return 0;
    if (g_tessLoadState < 0) return -1;

    NSArray *libDirs = @[ @"/var/jb/usr/lib", @"/var/jb/usr/local/lib", @"/usr/lib", @"/usr/local/lib" ];
    g_tessLeptPath = ZXFindLibraryInAnyDir(libDirs, @"liblept");
    g_tessLibPath = ZXFindLibraryInAnyDir(libDirs, @"libtesseract");
    if (!g_tessLeptPath || !g_tessLibPath)
    {
        snprintf(g_tessError, sizeof(g_tessError),
                 "未安装 Tesseract 运行库（找不到 %s）",
                 !g_tessLeptPath ? "liblept" : "libtesseract");
        g_tessLoadState = -2;
        return -1;
    }

    void *lept = dlopen(g_tessLeptPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!lept)
    {
        snprintf(g_tessError, sizeof(g_tessError), "liblept 加载失败：%s", dlerror());
        g_tessLoadState = -1;
        return -1;
    }
    void *tess = dlopen(g_tessLibPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!tess)
    {
        snprintf(g_tessError, sizeof(g_tessError), "libtesseract 加载失败：%s", dlerror());
        g_tessLoadState = -1;
        return -1;
    }

    p_pixRead = (void *(*)(const char *))dlsym(lept, "pixRead");
    p_pixDestroy = (void (*)(void **))dlsym(lept, "pixDestroy");
    p_tessCreate = (void *(*)(void))dlsym(tess, "TessBaseAPICreate");
    p_tessInit3 = (int (*)(void *, const char *, const char *))dlsym(tess, "TessBaseAPIInit3");
    p_tessSetVariable = (int (*)(void *, const char *, const char *))dlsym(tess, "TessBaseAPISetVariable");
    p_tessSetPsm = (void (*)(void *, int))dlsym(tess, "TessBaseAPISetPageSegMode");
    p_tessSetImage2 = (void (*)(void *, void *))dlsym(tess, "TessBaseAPISetImage2");
    p_tessGetText = (char *(*)(void *))dlsym(tess, "TessBaseAPIGetUTF8Text");
    p_tessDeleteText = (void (*)(char *))dlsym(tess, "TessDeleteText");
    p_tessDelete = (void (*)(void *))dlsym(tess, "TessBaseAPIDelete");
    p_tessIterator = (void *(*)(void *))dlsym(tess, "TessBaseAPIGetIterator");
    p_tessIteratorDelete = (void (*)(void *))dlsym(tess, "TessResultIteratorDelete");
    p_tessIteratorNext = (void *(*)(void *, int))dlsym(tess, "TessResultIteratorNext");
    p_tessIteratorText = (char *(*)(void *, int))dlsym(tess, "TessResultIteratorGetUTF8Text");
    p_tessIteratorFreeText = (void (*)(char *))dlsym(tess, "TessDeleteText");
    p_tessIteratorBox = (int (*)(void *, int, int *, int *, int *, int *))dlsym(tess, "TessResultIteratorGetBoundingBox");

    if (!p_pixRead || !p_pixDestroy || !p_tessCreate || !p_tessInit3 || !p_tessSetPsm ||
        !p_tessSetImage2 || !p_tessGetText || !p_tessDeleteText || !p_tessDelete)
    {
        snprintf(g_tessError, sizeof(g_tessError), "Tesseract 运行库缺少符号（版本不匹配）");
        g_tessLoadState = -1;
        return -1;
    }

    if (!ZXTessDataDir())
    {
        snprintf(g_tessError, sizeof(g_tessError), "没有语言数据（tessdata 目录不存在或为空）");
        g_tessLoadState = -1;
        return -1;
    }

    g_tessLoadState = 1;
    return 0;
}

// 只请求磁盘上真实存在的语言；缺的语言写进 g_tessError 给外面提示
static char *zx_tess_filter_langs(const char *requested)
{
    NSArray *available = ZXTessAvailableLanguages();
    NSMutableArray *picked = [NSMutableArray array];
    NSMutableArray *missing = [NSMutableArray array];

    NSString *raw = [NSString stringWithUTF8String:requested] ?: @"";
    for (NSString *piece in [raw componentsSeparatedByString:@"+"])
    {
        NSString *lang = [piece stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (lang.length == 0) continue;
        if ([available containsObject:lang])
        {
            if (![picked containsObject:lang]) [picked addObject:lang];
        }
        else
        {
            [missing addObject:lang];
        }
    }

    if (picked.count == 0)
    {
        // 一个都没有：优先退回中文，再退回磁盘上的第一个
        if ([available containsObject:@"chi_sim"]) [picked addObject:@"chi_sim"];
        else if (available.count > 0) [picked addObject:available.firstObject];
    }

    if (picked.count == 0)
    {
        snprintf(g_tessError, sizeof(g_tessError), "没有可用的语言数据（tessdata 是空的）");
        return NULL;
    }

    if (missing.count > 0)
    {
        NSLog(@"[zxrunner] ocr missing languages: %@ (available: %@)",
              [missing componentsJoinedByString:@","], [available componentsJoinedByString:@","]);
    }

    return strdup([[picked componentsJoinedByString:@"+"] UTF8String]);
}

static void *zx_tess_api(const char *langs)
{
    for (int i = 0; i < g_tessSlotCount; i++)
    {
        if (strcmp(g_tessSlots[i].langs, langs) == 0) return g_tessSlots[i].api;
    }

    if (g_tessSlotCount >= ZXTESS_MAX_SLOTS)
    {
        p_tessDelete(g_tessSlots[0].api);
        free(g_tessSlots[0].langs);
        for (int i = 1; i < g_tessSlotCount; i++) g_tessSlots[i - 1] = g_tessSlots[i];
        g_tessSlotCount--;
    }

    NSString *dataPath = ZXTessDataDir();
    if (!dataPath)
    {
        snprintf(g_tessError, sizeof(g_tessError), "没有语言数据（tessdata 目录不存在或为空）");
        return NULL;
    }

    void *api = p_tessCreate();
    if (!api)
    {
        snprintf(g_tessError, sizeof(g_tessError), "无法创建 Tesseract 实例");
        return NULL;
    }
    if (p_tessInit3(api, dataPath.fileSystemRepresentation, langs) != 0)
    {
        p_tessDelete(api);
        snprintf(g_tessError, sizeof(g_tessError), "语言数据加载失败（%s），tessdata 里现有：%s",
                 langs, [[ZXTessAvailableLanguages() componentsJoinedByString:@","] UTF8String]);
        return NULL;
    }
    if (p_tessSetVariable) p_tessSetVariable(api, "user_defined_dpi", "300");

    g_tessSlots[g_tessSlotCount].langs = strdup(langs);
    g_tessSlots[g_tessSlotCount].api = api;
    g_tessSlotCount++;
    return api;
}

// 脚本开始跑时才预热，且在后台线程做，不挡 spawn_python / 触摸命令
static void *zx_tess_warmup_thread(void *arg)
{
    (void)arg;
    pthread_mutex_lock(&g_tessMutex);
    if (zx_tess_load() == 0)
    {
        char *picked = zx_tess_filter_langs("chi_sim+eng");
        if (picked)
        {
            void *api = zx_tess_api(picked);
            free(picked);
            if (api) NSLog(@"[zxrunner] ocr warmed up (script)");
            else NSLog(@"[zxrunner] ocr warm up failed: %s", g_tessError);
        }
        else
        {
            NSLog(@"[zxrunner] ocr warm up failed: %s", g_tessError);
        }
    }
    else
    {
        NSLog(@"[zxrunner] ocr engine unavailable: %s", g_tessError);
    }
    pthread_mutex_unlock(&g_tessMutex);
    return NULL;
}

static void zx_tess_warmup_async(void)
{
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&tid, &attr, zx_tess_warmup_thread, NULL) != 0)
    {
        zx_tess_warmup_thread(NULL);
    }
    pthread_attr_destroy(&attr);
}

static int send_json_object(int fd, NSDictionary *obj)
{
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL];
    if (!data) return -1;

    NSMutableData *out = [NSMutableData dataWithData:data];
    [out appendBytes:"\r\n" length:2];

    const uint8_t *p = out.bytes;
    size_t left = out.length;
    int total = 0;
    while (left > 0)
    {
        ssize_t n = write(fd, p, left);
        if (n <= 0)
        {
            if (errno == EINTR) continue;
            return -1;
        }
        p += n;
        left -= (size_t)n;
        total += (int)n;
    }
    return total;
}

static int send_json_line(int fd, const char *type, const char *extra_json)
{
    char line[4096];
    if (extra_json && strlen(extra_json) > 0) {
        snprintf(line, sizeof(line), "{\"type\":\"%s\",%s}\r\n", type, extra_json);
    } else {
        snprintf(line, sizeof(line), "{\"type\":\"%s\"}\r\n", type);
    }
    return (int)write(fd, line, strlen(line));
}

static int send_data(int fd, const char *type, const char *data, size_t len)
{
    NSMutableString *escaped = [NSMutableString stringWithCapacity:len * 2];
    for (size_t i = 0; i < len; i++) {
        char c = data[i];
        switch (c) {
            case '"':  [escaped appendString:@"\\\""]; break;
            case '\\': [escaped appendString:@"\\\\"]; break;
            case '\n': [escaped appendString:@"\\n"]; break;
            case '\r': [escaped appendString:@"\\r"]; break;
            case '\t': [escaped appendString:@"\\t"]; break;
            default:
                if ((unsigned char)c < 0x20) {
                    [escaped appendFormat:@"\\u%04x", c];
                } else {
                    [escaped appendFormat:@"%c", c];
                }
        }
    }
    char line[8192];
    snprintf(line, sizeof(line), "{\"type\":\"%s\",\"data\":\"%s\"}\r\n",
             type, escaped.UTF8String);
    return (int)write(fd, line, strlen(line));
}

static int handle_spawn_python(int client, NSDictionary *cmd)
{
    NSString *pythonPath = cmd[@"path"];
    NSString *scriptPath = cmd[@"script"];
    NSArray  *args = cmd[@"args"] ?: @[];
    NSDictionary *envDict = cmd[@"env"] ?: @{};
    NSString *cwd = cmd[@"cwd"];

    if (!pythonPath || pythonPath.length == 0) {
        send_json_line(client, "error", "\"msg\":\"missing path\"");
        return -1;
    }

    if (cwd.length > 0) chdir(cwd.UTF8String);

    int envCount = (int)envDict.count;
    char **envp = malloc(sizeof(char *) * (envCount + 1));
    int i = 0;
    for (NSString *key in envDict) {
        NSString *val = envDict[key];
        char *pair = malloc(strlen(key.UTF8String) + strlen(val.UTF8String) + 2);
        sprintf(pair, "%s=%s", key.UTF8String, val.UTF8String);
        envp[i++] = pair;
    }
    envp[i] = NULL;

    int argc = 2 + (int)args.count;
    char **argv = malloc(sizeof(char *) * argc);
    argv[0] = (char *)pythonPath.UTF8String;
    int ai = 1;
    if (scriptPath.length > 0) argv[ai++] = (char *)scriptPath.UTF8String;
    for (NSString *a in args) argv[ai++] = (char *)a.UTF8String;
    argv[ai] = NULL;

    int pipefd[2];
    if (pipe(pipefd) != 0) {
        send_json_line(client, "error", "\"msg\":\"pipe failed\"");
        free(envp); free(argv);
        return -1;
    }

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, pipefd[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, pipefd[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&fa, pipefd[0]);
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    sigset_t empty; sigemptyset(&empty);
    posix_spawnattr_setsigmask(&attr, &empty);
    posix_spawnattr_setpgroup(&attr, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP);

    pid_t pid = 0;
    int err = posix_spawn(&pid, pythonPath.UTF8String, &fa, &attr, argv, envp);

    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    close(pipefd[1]);
    free(envp); free(argv);

    if (err != 0) {
        char errbuf[256];
        snprintf(errbuf, sizeof(errbuf), "\"msg\":\"posix_spawn: %s (%d)\"", strerror(err), err);
        send_json_line(client, "error", errbuf);
        return -1;
    }

    char started[64];
    snprintf(started, sizeof(started), "\"pid\":%d", pid);
    if (send_json_line(client, "started", started) < 0) {
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
        return -1;
    }

    char buf[4096];
    int pipefd_local = pipefd[0];
    int died = 0;
    while (1) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(pipefd_local, &rfds);
        FD_SET(client, &rfds);
        int maxfd = pipefd_local > client ? pipefd_local : client;

        struct timeval tv = { 0, 50 * 1000 };
        int ret = select(maxfd + 1, &rfds, NULL, NULL, &tv);
        if (ret < 0 && errno == EINTR) continue;
        if (ret <= 0) continue;

        if (FD_ISSET(client, &rfds)) {
            char dummy;
            ssize_t nr = read(client, &dummy, 1);
            if (nr <= 0) {
                kill(pid, SIGKILL);
                died = 1;
                break;
            }
        }

        if (FD_ISSET(pipefd_local, &rfds)) {
            ssize_t n = read(pipefd_local, buf, sizeof(buf));
            if (n <= 0) break;
            if (send_data(client, "stdout", buf, n) < 0) {
                kill(pid, SIGKILL);
                died = 1;
                break;
            }
        }
    }
    close(pipefd_local);

    int st = 0;
    waitpid(pid, &st, 0);
    if (died) return 0;
    int code = WIFEXITED(st) ? WEXITSTATUS(st) : (WIFSIGNALED(st) ? 128 + WTERMSIG(st) : -1);
    char exit[64];
    snprintf(exit, sizeof(exit), "\"code\":%d", code);
    send_json_line(client, "exit", exit);

    return 0;
}

static int handle_ocr(int client, NSDictionary *cmd)
{
    NSString *path = cmd[@"path"];
    NSArray *langs = [cmd[@"langs"] isKindOfClass:[NSArray class]] ? cmd[@"langs"] : @[@"zh-Hans", @"en-US"];
    NSNumber *rev = [cmd[@"revision"] isKindOfClass:[NSNumber class]] ? cmd[@"revision"] : @2;
    if (path.length == 0) {
        send_json_line(client, "error", "\"msg\":\"missing path\"");
        return -1;
    }

    NSError *err = nil;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithURL:[NSURL fileURLWithPath:path]
                                                                      options:@{}];
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc] init];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    req.usesLanguageCorrection = YES;
    @try {
        req.revision = (NSUInteger)rev.integerValue;
        req.recognitionLanguages = langs;
    } @catch (NSException *e) {
        send_json_line(client, "error", "\"msg\":\"revision or languages not supported\"");
        return -1;
    }

    [handler performRequests:@[req] error:&err];
    if (err) {
        NSString *msg = [err.localizedDescription stringByReplacingOccurrencesOfString:@"\"" withString:@"'"];
        NSString *detail = [NSString stringWithFormat:@"\"msg\":\"perform failed\",\"detail\":\"%@\"", msg];
        send_json_line(client, "error", detail.UTF8String);
        return -1;
    }

    NSMutableString *result = [NSMutableString string];
    for (VNRecognizedTextObservation *obs in req.results) {
        VNRecognizedText *text = [[obs topCandidates:1] firstObject];
        if (text.string.length > 0) {
            [result appendFormat:@"%@,,%f,,%f\n", text.string, obs.boundingBox.origin.x, obs.boundingBox.origin.y];
        }
    }
    send_data(client, "result", result.UTF8String, strlen(result.UTF8String));
    send_json_line(client, "done", NULL);
    return 0;
}

static int handle_ocr_status(int client)
{
    pthread_mutex_lock(&g_tessMutex);
    int loaded = zx_tess_load();
    NSString *error = (loaded == 0) ? @"" : ([NSString stringWithUTF8String:g_tessError] ?: @"未知错误");
    NSString *libTess = g_tessLibPath ?: @"";
    NSString *libLept = g_tessLeptPath ?: @"";
    NSString *dataDir = ZXTessDataDir() ?: @"";
    NSArray *langs = ZXTessAvailableLanguages() ?: @[];
    pthread_mutex_unlock(&g_tessMutex);

    send_json_object(client, @{
        @"type": @"status",
        @"available": @(loaded == 0),
        @"lib_tesseract": libTess,
        @"lib_lept": libLept,
        @"tessdata": dataDir,
        @"langs": langs,
        @"error": error
    });
    send_json_line(client, "done", NULL);
    return 0;
}

static int handle_ocr_tess_locked(int client, NSDictionary *cmd)
{
    NSString *path = cmd[@"path"];
    NSString *langs = [cmd[@"langs"] isKindOfClass:[NSString class]] ? cmd[@"langs"] : @"";
    int psm = [cmd[@"psm"] isKindOfClass:[NSNumber class]] ? [cmd[@"psm"] intValue] : 6;

    if (path.length == 0)
    {
        send_json_object(client, @{ @"type": @"error", @"msg": @"缺图片路径" });
        return -1;
    }
    if (langs.length == 0) langs = @"chi_sim";

    if (zx_tess_load() != 0)
    {
        send_json_object(client, @{ @"type": @"error",
                                    @"msg": [NSString stringWithUTF8String:g_tessError] });
        return -1;
    }

    char *picked = zx_tess_filter_langs(langs.UTF8String);
    if (!picked)
    {
        send_json_object(client, @{ @"type": @"error",
                                    @"msg": [NSString stringWithUTF8String:g_tessError] });
        return -1;
    }

    void *api = zx_tess_api(picked);
    free(picked);
    if (!api)
    {
        send_json_object(client, @{ @"type": @"error",
                                    @"msg": [NSString stringWithUTF8String:g_tessError] });
        return -1;
    }

    void *pix = p_pixRead(path.fileSystemRepresentation);
    if (!pix)
    {
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path];
        NSString *msg = exists
            ? [NSString stringWithFormat:@"图片读取失败（文件存在但解码失败）：%@", path]
            : [NSString stringWithFormat:@"图片不存在：%@", path];
        send_json_object(client, @{ @"type": @"error", @"msg": msg });
        return -1;
    }

    double scale = [cmd[@"scale"] doubleValue];
    if (scale <= 0) scale = 1;

    p_tessSetPsm(api, psm);
    p_tessSetImage2(api, pix);
    char *text = p_tessGetText(api);
    p_pixDestroy(&pix);

    if (!text)
    {
        send_json_object(client, @{ @"type": @"error", @"msg": @"Tesseract 没有返回文本" });
        return -1;
    }

    NSString *utf8 = [NSString stringWithUTF8String:text] ?: @"";
    p_tessDeleteText(text);

    NSMutableArray *lines = [NSMutableArray array];
    if (p_tessIterator && p_tessIteratorNext && p_tessIteratorText && p_tessIteratorBox && p_tessIteratorDelete)
    {
        void *iterator = p_tessIterator(api);
        void *it = iterator;
        while (it)
        {
            char *raw = p_tessIteratorText(it, 2);
            NSString *line = raw ? [NSString stringWithUTF8String:raw] : nil;
            if (raw) p_tessIteratorFreeText(raw);
            NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length)
            {
                int l = 0, t = 0, r = 0, b = 0;
                p_tessIteratorBox(it, 2, &l, &t, &r, &b);
                [lines addObject:@{ @"text": trimmed,
                                    @"x": @((int)lround(l / scale)),
                                    @"y": @((int)lround(t / scale)),
                                    @"w": @((int)lround((r - l) / scale)),
                                    @"h": @((int)lround((b - t) / scale)) }];
            }
            it = p_tessIteratorNext(it, 2);
        }
        if (iterator) p_tessIteratorDelete(iterator);
    }
    if (lines.count == 0)
    {
        for (NSString *line in [utf8 componentsSeparatedByString:@"\n"])
        {
            NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length) [lines addObject:@{ @"text": trimmed, @"x": @0, @"y": @0, @"w": @0, @"h": @0 }];
        }
    }

    send_json_object(client, @{ @"type": @"lines", @"data": lines });
    send_json_object(client, @{ @"type": @"done" });
    return 0;
}

static int handle_ocr_tess(int client, NSDictionary *cmd)
{
    pthread_mutex_lock(&g_tessMutex);
    int ret = handle_ocr_tess_locked(client, cmd);
    pthread_mutex_unlock(&g_tessMutex);
    return ret;
}

static NSString *ZXCloudHex(NSData *data)
{
    const unsigned char *bytes = data.bytes;
    NSMutableString *out = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) [out appendFormat:@"%02x", bytes[i]];
    return out;
}

static NSData *ZXCloudHMAC(NSData *key, NSData *message, CCAlgorithm algorithm)
{
    size_t length = algorithm == kCCHmacAlgSHA1 ? CC_SHA1_DIGEST_LENGTH : CC_SHA256_DIGEST_LENGTH;
    NSMutableData *mac = [NSMutableData dataWithLength:length];
    CCHmac(algorithm, key.bytes, key.length, message.bytes, message.length, mac.mutableBytes);
    return mac;
}

static NSString *ZXCloudSHA256Hex(NSData *data)
{
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return ZXCloudHex([NSData dataWithBytes:digest length:CC_SHA256_DIGEST_LENGTH]);
}

static NSString *ZXCloudEncode(NSString *value)
{
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet alphanumericCharacterSet];
    [allowed addCharactersInString:@"-_.~"];
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static NSData *ZXCloudHTTPRequest(NSURLRequest *request, NSString **errorText)
{
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSHTTPURLResponse *response = nil;
    __block NSError *transportError = nil;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *error) {
            body = data;
            response = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)resp : nil;
            transportError = error;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC)) != 0)
    {
        [task cancel];
        if (errorText) *errorText = @"云服务请求超时";
        return nil;
    }
    if (transportError)
    {
        if (errorText) *errorText = transportError.localizedDescription ?: @"云服务网络错误";
        return nil;
    }
    NSInteger status = response ? response.statusCode : 0;
    if (status >= 400)
    {
        NSString *snippet = [[NSString alloc] initWithData:body ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
        if (snippet.length > 160) snippet = [snippet substringToIndex:160];
        if (errorText) *errorText = [NSString stringWithFormat:@"云服务返回 HTTP %ld：%@", (long)status, snippet];
        return nil;
    }
    return body;
}

static NSError *ZXCloudAPIError(NSDictionary *json, NSString *fallback)
{
    if (![json isKindOfClass:[NSDictionary class]])
    {
        return [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:fallback}];
    }
    NSString *message = json[@"error_msg"] ?: json[@"error_description"] ?: json[@"message"] ?: json[@"Message"];
    NSString *code = json[@"error_code"] ?: json[@"code"] ?: json[@"Code"];
    NSDictionary *response = [json[@"Response"] isKindOfClass:[NSDictionary class]] ? json[@"Response"] : nil;
    NSDictionary *inner = [response[@"Error"] isKindOfClass:[NSDictionary class]] ? response[@"Error"] : nil;
    if (inner)
    {
        message = inner[@"Message"] ?: message;
        code = inner[@"Code"] ?: code;
    }
    if (!message.length) return nil;
    NSString *text = code ? [NSString stringWithFormat:@"%@：%@", code, message] : message;
    return [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:text.length ? text : fallback}];
}

static NSArray *ZXCloudBaidu(NSString *path, NSString *key, NSString *secret, NSError **error)
{
    static NSString *token = nil;
    static NSDate *tokenExpire = nil;
    if (!token.length || [tokenExpire timeIntervalSinceNow] < 60)
    {
        NSString *url = [NSString stringWithFormat:@"https://aip.baidubce.com/oauth/2.0/token?grant_type=client_credentials&client_id=%@&client_secret=%@", ZXCloudEncode(key), ZXCloudEncode(secret)];
        NSString *requestError = nil;
        NSData *body = ZXCloudHTTPRequest([NSURLRequest requestWithURL:[NSURL URLWithString:url]], &requestError);
        if (!body)
        {
            if (error) *error = [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:requestError ?: @"百度获取令牌失败"}];
            return nil;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
        NSError *apiError = ZXCloudAPIError(json, @"百度获取令牌失败");
        if (apiError) { if (error) *error = apiError; return nil; }
        NSString *fresh = json[@"access_token"];
        if (![fresh isKindOfClass:[NSString class]] || !fresh.length)
        {
            if (error) *error = [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"百度没有返回 access_token"}];
            return nil;
        }
        token = [fresh copy];
        double expires = [json[@"expires_in"] doubleValue];
        tokenExpire = [NSDate dateWithTimeIntervalSinceNow:expires > 0 ? expires : 2592000];
    }

    NSString *base64 = [[NSData dataWithContentsOfFile:path] base64EncodedStringWithOptions:0];
    NSString *form = [NSString stringWithFormat:@"image=%@&language_type=CHN_ENG&detect_direction=false", ZXCloudEncode(base64)];
    NSString *url = [NSString stringWithFormat:@"https://aip.baidubce.com/rest/2.0/ocr/v1/general?access_token=%@", ZXCloudEncode(token)];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [form dataUsingEncoding:NSUTF8StringEncoding];
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    NSString *requestError = nil;
    NSData *body = ZXCloudHTTPRequest(request, &requestError);
    if (!body)
    {
        if (error) *error = [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:requestError ?: @"百度识别请求失败"}];
        return nil;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    NSError *apiError = ZXCloudAPIError(json, @"百度识别失败");
    if (apiError) { if (error) *error = apiError; return nil; }

    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *item in json[@"words_result"])
    {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = item[@"words"];
        if (![text isKindOfClass:[NSString class]] || !text.length) continue;
        NSDictionary *location = [item[@"location"] isKindOfClass:[NSDictionary class]] ? item[@"location"] : nil;
        [lines addObject:@{ @"text": text,
                            @"x": location[@"left"] ?: @0,
                            @"y": location[@"top"] ?: @0,
                            @"w": location[@"width"] ?: @0,
                            @"h": location[@"height"] ?: @0 }];
    }
    return lines;
}

static NSArray *ZXCloudTencent(NSString *path, NSString *secretId, NSString *secretKey, NSString *region, NSError **error)
{
    NSString *base64 = [[NSData dataWithContentsOfFile:path] base64EncodedStringWithOptions:0];
    NSString *bodyString = [NSString stringWithFormat:@"{\"ImageBase64\":\"%@\",\"LanguageType\":\"zh\"}", base64];
    NSData *body = [bodyString dataUsingEncoding:NSUTF8StringEncoding];

    time_t now = time(NULL);
    struct tm gmt;
    gmtime_r(&now, &gmt);
    char dateBuffer[16] = {0};
    strftime(dateBuffer, sizeof(dateBuffer), "%Y-%m-%d", &gmt);
    NSString *date = [NSString stringWithUTF8String:dateBuffer];
    NSString *timestamp = [NSString stringWithFormat:@"%ld", (long)now];
    NSString *host = @"ocr.tencentcloudapi.com";
    NSString *canonical = [NSString stringWithFormat:@"POST\n/\n\ncontent-type:application/json; charset=utf-8\nhost:%@\n\ncontent-type;host\n%@", host, ZXCloudSHA256Hex(body)];
    NSString *stringToSign = [NSString stringWithFormat:@"TC3-HMAC-SHA256\n%@\n%@/ocr/tc3_request\n%@", timestamp, date, ZXCloudSHA256Hex([canonical dataUsingEncoding:NSUTF8StringEncoding])];
    NSData *secretDate = ZXCloudHMAC([[@"TC3" stringByAppendingString:secretKey] dataUsingEncoding:NSUTF8StringEncoding], [date dataUsingEncoding:NSUTF8StringEncoding], kCCHmacAlgSHA256);
    NSData *secretService = ZXCloudHMAC(secretDate, [@"ocr" dataUsingEncoding:NSUTF8StringEncoding], kCCHmacAlgSHA256);
    NSData *secretSigning = ZXCloudHMAC(secretService, [@"tc3_request" dataUsingEncoding:NSUTF8StringEncoding], kCCHmacAlgSHA256);
    NSString *signature = ZXCloudHex(ZXCloudHMAC(secretSigning, [stringToSign dataUsingEncoding:NSUTF8StringEncoding], kCCHmacAlgSHA256));

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"https://%@", host]] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
    request.HTTPMethod = @"POST";
    request.HTTPBody = body;
    [request setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    [request setValue:host forHTTPHeaderField:@"Host"];
    [request setValue:[NSString stringWithFormat:@"TC3-HMAC-SHA256 Credential=%@/%@/ocr/tc3_request, SignedHeaders=content-type;host, Signature=%@", secretId, date, signature] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"GeneralBasicOCR" forHTTPHeaderField:@"X-TC-Action"];
    [request setValue:timestamp forHTTPHeaderField:@"X-TC-Timestamp"];
    [request setValue:@"2018-11-19" forHTTPHeaderField:@"X-TC-Version"];
    [request setValue:region.length ? region : @"ap-guangzhou" forHTTPHeaderField:@"X-TC-Region"];

    NSString *requestError = nil;
    NSData *responseBody = ZXCloudHTTPRequest(request, &requestError);
    if (!responseBody)
    {
        if (error) *error = [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:requestError ?: @"腾讯识别请求失败"}];
        return nil;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:responseBody options:0 error:NULL];
    NSError *apiError = ZXCloudAPIError(json, @"腾讯识别失败");
    if (apiError) { if (error) *error = apiError; return nil; }

    NSMutableArray *lines = [NSMutableArray array];
    NSArray *detections = json[@"Response"][@"TextDetections"];
    for (NSDictionary *item in detections)
    {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = item[@"DetectedText"];
        if (![text isKindOfClass:[NSString class]] || !text.length) continue;
        NSDictionary *box = [item[@"ItemPolygon"] isKindOfClass:[NSDictionary class]] ? item[@"ItemPolygon"] : nil;
        [lines addObject:@{ @"text": text,
                            @"x": box[@"X"] ?: @0,
                            @"y": box[@"Y"] ?: @0,
                            @"w": box[@"Width"] ?: @0,
                            @"h": box[@"Height"] ?: @0 }];
    }
    return lines;
}

static NSArray *ZXCloudAliyun(NSString *path, NSString *accessId, NSString *accessSecret, NSString *region, NSError **error)
{
    time_t now = time(NULL);
    struct tm gmt;
    gmtime_r(&now, &gmt);
    char stamp[32] = {0};
    strftime(stamp, sizeof(stamp), "%Y-%m-%dT%H:%M:%SZ", &gmt);

    NSDictionary *parameters = @{ @"AccessKeyId": accessId,
                                  @"Action": @"RecognizeGeneral",
                                  @"Format": @"JSON",
                                  @"RegionId": region.length ? region : @"cn-shanghai",
                                  @"SignatureMethod": @"HMAC-SHA1",
                                  @"SignatureNonce": [[NSUUID UUID] UUIDString],
                                  @"SignatureVersion": @"1.0",
                                  @"Timestamp": [NSString stringWithUTF8String:stamp],
                                  @"Version": @"2019-12-30" };
    NSArray *keys = [[parameters allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *key in keys) [pairs addObject:[NSString stringWithFormat:@"%@=%@", ZXCloudEncode(key), ZXCloudEncode(parameters[key])]];
    NSString *canonical = [pairs componentsJoinedByString:@"&"];
    NSString *stringToSign = [NSString stringWithFormat:@"POST&%@&%@", ZXCloudEncode(@"/"), ZXCloudEncode(canonical)];
    NSData *signature = ZXCloudHMAC([[accessSecret stringByAppendingString:@"&"] dataUsingEncoding:NSUTF8StringEncoding], [stringToSign dataUsingEncoding:NSUTF8StringEncoding], kCCHmacAlgSHA1);
    NSString *url = [NSString stringWithFormat:@"https://ocr.%@.aliyuncs.com/?%@&Signature=%@", region.length ? region : @"cn-shanghai", canonical, ZXCloudEncode([signature base64EncodedStringWithOptions:0])];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
    request.HTTPMethod = @"POST";
    request.HTTPBody = [NSData dataWithContentsOfFile:path];
    [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
    NSString *requestError = nil;
    NSData *body = ZXCloudHTTPRequest(request, &requestError);
    if (!body)
    {
        if (error) *error = [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:requestError ?: @"阿里识别请求失败"}];
        return nil;
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    NSError *apiError = ZXCloudAPIError(json, @"阿里识别失败");
    if (apiError) { if (error) *error = apiError; return nil; }

    id dataValue = json[@"Data"];
    NSDictionary *inner = nil;
    if ([dataValue isKindOfClass:[NSDictionary class]]) inner = dataValue;
    else if ([dataValue isKindOfClass:[NSString class]])
    {
        NSData *innerData = [dataValue dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = [NSJSONSerialization JSONObjectWithData:innerData options:0 error:NULL];
        if ([parsed isKindOfClass:[NSDictionary class]]) inner = parsed;
    }
    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *item in inner[@"prism_wordsInfo"])
    {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = item[@"word"];
        if (![text isKindOfClass:[NSString class]] || !text.length) continue;
        [lines addObject:@{ @"text": text,
                            @"x": item[@"x"] ?: @0,
                            @"y": item[@"y"] ?: @0,
                            @"w": item[@"width"] ?: @0,
                            @"h": item[@"height"] ?: @0 }];
    }
    return lines;
}

static int handle_ocr_cloud(int client, NSDictionary *cmd)
{
    NSString *provider = cmd[@"provider"];
    NSString *path = cmd[@"path"];
    NSString *key = cmd[@"key"];
    NSString *secret = cmd[@"secret"];
    NSString *region = cmd[@"region"];
    if (![path isKindOfClass:[NSString class]] || !path.length)
    {
        send_json_object(client, @{ @"type": @"error", @"msg": @"缺图片路径" });
        return -1;
    }

    NSError *error = nil;
    NSArray *lines = nil;
    if ([provider isEqualToString:@"cloud_baidu"]) lines = ZXCloudBaidu(path, key, secret, &error);
    else if ([provider isEqualToString:@"cloud_tencent"]) lines = ZXCloudTencent(path, key, secret, region, &error);
    else if ([provider isEqualToString:@"cloud_aliyun"]) lines = ZXCloudAliyun(path, key, secret, region, &error);
    else error = [NSError errorWithDomain:@"zxcloud" code:-1 userInfo:@{NSLocalizedDescriptionKey:@"未知的云服务"}];

    if (error)
    {
        send_json_object(client, @{ @"type": @"error", @"msg": error.localizedDescription ?: @"云服务识别失败" });
        return -1;
    }
    send_json_object(client, @{ @"type": @"lines", @"data": lines ?: @[] });
    send_json_object(client, @{ @"type": @"done" });
    return 0;
}

static void handle_client(int client)
{
    char linebuf[8192];
    int  linepos = 0;

    while (1) {
        char ch;
        ssize_t nr = read(client, &ch, 1);
        if (nr <= 0) break;

        if (ch == '\n') {
            if (linepos == 0) continue;
            linebuf[linepos] = '\0';

            NSData *data = [NSData dataWithBytes:linebuf length:linepos];
            NSError *jsonErr = nil;
            NSDictionary *cmd = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];

            if (jsonErr || ![cmd isKindOfClass:[NSDictionary class]]) {
                send_json_line(client, "error", "\"msg\":\"invalid JSON\"");
            } else {
                NSString *c = cmd[@"cmd"];
                if ([c isEqualToString:@"spawn_python"]) {
                    handle_spawn_python(client, cmd);
                } else if ([c isEqualToString:@"ocr"]) {
                    handle_ocr(client, cmd);
                } else if ([c isEqualToString:@"ocr_tess"]) {
                    handle_ocr_tess(client, cmd);
                } else if ([c isEqualToString:@"ocr_cloud"]) {
                    handle_ocr_cloud(client, cmd);
                } else if ([c isEqualToString:@"ocr_status"]) {
                    handle_ocr_status(client);
                } else if ([c isEqualToString:@"ocr_warmup"]) {
                    zx_tess_warmup_async();
                    send_json_line(client, "done", NULL);
                } else if ([c isEqualToString:@"ping"]) {
                    send_json_line(client, "pong", "\"v\":\"" ZXRUNNER_VERSION "\"");
                } else {
                    send_json_line(client, "error", "\"msg\":\"unknown cmd\"");
                }
            }
            linepos = 0;
        } else if (linepos < (int)sizeof(linebuf) - 1) {
            linebuf[linepos++] = ch;
        }
    }
    close(client);
}

static int run_server(void)
{
    int server = socket(AF_UNIX, SOCK_STREAM, 0);
    if (server < 0) { perror("zxrunner: socket"); return 1; }

    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, ZXRUNNER_SOCKET_PATH, sizeof(addr.sun_path) - 1);

    {
        int probe = socket(AF_UNIX, SOCK_STREAM, 0);
        if (probe >= 0) {
            struct timeval tv = { 0, 300 * 1000 };
            setsockopt(probe, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
            int alive = (connect(probe, (struct sockaddr *)&addr, sizeof(addr)) == 0);
            close(probe);
            if (alive) {
                fprintf(stderr, "zxrunner: another instance is alive, exiting\n");
                close(server);
                return 2;
            }
        }
    }
    unlink(ZXRUNNER_SOCKET_PATH);

    if (bind(server, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "zxrunner: bind: %s\n", strerror(errno));
        close(server);
        return 3;
    }
    chmod(ZXRUNNER_SOCKET_PATH, 0666);

    if (listen(server, 5) < 0) {
        perror("zxrunner: listen");
        close(server);
        return 4;
    }

    NSLog(@"[zxrunner] listening on %s (uid=%d)", ZXRUNNER_SOCKET_PATH, getuid());

    while (1) {
        int client = accept(server, NULL, NULL);
        if (client >= 0) {
            handle_client(client);
        }
    }
}

// launchd 会给自己的服务进程套一个很小的 jetsam 内存上限，
// tesseract 一加载就被 JETSAM_REASON_MEMORY_PERPROCESSLIMIT 杀掉。
// 所以由 launchd 启动的这一份只当看门狗，真正的服务进程以子进程身份起，
// 子进程不归 launchd 管，内存不受限制。
static int run_supervisor(const char *selfPath)
{
    while (1) {
        posix_spawn_file_actions_t fa;
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/tmp/zxrunner_stdout.log",
                                         O_WRONLY | O_CREAT | O_APPEND, 0644);
        posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/tmp/zxrunner_stderr.log",
                                         O_WRONLY | O_CREAT | O_APPEND, 0644);
        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        char *envp[] = { "ZXRUNNER_WORKER=1", "HOME=/var/mobile",
                         "PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL };
        char *argv[] = { (char *)selfPath, NULL };

        pid_t pid = 0;
        int err = posix_spawn(&pid, selfPath, &fa, &attr, argv, envp);
        posix_spawn_file_actions_destroy(&fa);
        posix_spawnattr_destroy(&attr);

        if (err == 0 && pid > 0) {
            int status = 0;
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
            }
            sleep(2);
        } else {
            sleep(5);
        }
    }
    return 0;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        signal(SIGCHLD, SIG_DFL);
        signal(SIGPIPE, SIG_IGN);

        NSDictionary *env = [[NSProcessInfo processInfo] environment];
        if (env[@"XPC_SERVICE_NAME"] && !env[@"ZXRUNNER_WORKER"]) {
            return run_supervisor(argv[0]);
        }

        // LaunchDaemon 以 root 启动（rootless 上 system 域不能用 UserName），
        // 这里主动降到 mobile：python / socket 都必须以手机用户身份跑
        if (geteuid() == 0) {
            unlink(ZXRUNNER_SOCKET_PATH);
            setenv("HOME", "/var/mobile", 1);
            chdir("/var/mobile");
            setgid(501);
            setuid(501);
            if (getuid() != 501) {
                fprintf(stderr, "zxrunner: failed to drop privileges\n");
                return 5;
            }
        }

        return run_server();
    }
}
