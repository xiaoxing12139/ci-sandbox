#import "VKOcrManager.h"
#import "../Screen.h"
#include "../Common.h"
#import <sys/socket.h>
#import <sys/un.h>
#import <sys/select.h>
#import <sys/time.h>
#import <unistd.h>
#import <errno.h>
#import <stdlib.h>
#import <math.h>

#define ZX_OCR_CONFIG_PATH @"/var/mobile/Library/ZXTouch/config/tweak/config.plist"

static CIContext *ZXOcrCIContext(void)
{
    static CIContext *ctx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ctx = [CIContext contextWithOptions:nil];
    });
    return ctx;
}

static void ZXOcrDebugLog(NSString *text)
{
    NSString *folder = @"/var/mobile/Library/ZXTouch";
    NSString *path = [folder stringByAppendingPathComponent:@"ocr.log"];
    [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path])
    {
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    [handle seekToEndOfFile];

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"MM-dd HH:mm:ss ";
    NSString *line = [NSString stringWithFormat:@"%@%@\n", [fmt stringFromDate:[NSDate date]], text];
    [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
}

#pragma mark - 引擎选择（配置文件，不给默认以外的任何猜测）

NSString *ZXOcrEngineKey(void)
{
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:ZX_OCR_CONFIG_PATH];
    id value = [cfg isKindOfClass:[NSDictionary class]] ? cfg[@"ocr_engine"] : nil;
    NSString *key = [value isKindOfClass:[NSString class]] ? [value lowercaseString] : @"";
    if ([key isEqualToString:ZX_OCR_ENGINE_TESSERACT]) return ZX_OCR_ENGINE_TESSERACT;
    if ([key isEqualToString:ZX_OCR_ENGINE_CLOUD_BAIDU]) return ZX_OCR_ENGINE_CLOUD_BAIDU;
    if ([key isEqualToString:ZX_OCR_ENGINE_CLOUD_TENCENT]) return ZX_OCR_ENGINE_CLOUD_TENCENT;
    if ([key isEqualToString:ZX_OCR_ENGINE_CLOUD_ALIYUN]) return ZX_OCR_ENGINE_CLOUD_ALIYUN;
    return ZX_OCR_ENGINE_VISION;
}

NSString *ZXOcrEngineName(NSString *key)
{
    if ([key isEqualToString:ZX_OCR_ENGINE_TESSERACT]) return @"Tesseract（离线）";
    if ([key isEqualToString:ZX_OCR_ENGINE_CLOUD_BAIDU]) return @"云 OCR（百度）";
    if ([key isEqualToString:ZX_OCR_ENGINE_CLOUD_TENCENT]) return @"云 OCR（腾讯）";
    if ([key isEqualToString:ZX_OCR_ENGINE_CLOUD_ALIYUN]) return @"云 OCR（阿里）";
    return @"系统 Vision";
}

NSDictionary *ZXOcrCloudConfig(NSString *key)
{
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:ZX_OCR_CONFIG_PATH];
    NSDictionary *all = [cfg[@"ocr_cloud"] isKindOfClass:[NSDictionary class]] ? cfg[@"ocr_cloud"] : nil;
    NSDictionary *one = [all[key] isKindOfClass:[NSDictionary class]] ? all[key] : nil;
    return one ?: @{};
}

#pragma mark - zxrunner 通信

static NSArray *ZXRunnerRequestWithTimeout(NSDictionary *command, NSTimeInterval timeout, NSString **errorText)
{
    if (errorText) *errorText = nil;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
    {
        if (errorText) *errorText = @"无法创建本地套接字";
        return nil;
    }

    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, "/tmp/zxrunner.sock", sizeof(addr.sun_path) - 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0)
    {
        close(fd);
        if (errorText) *errorText = @"无法连接 zxrunner 守护进程（重启设备后重试）";
        return nil;
    }

    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:command options:0 error:NULL];
    if (!jsonData)
    {
        close(fd);
        if (errorText) *errorText = @"无法编码文字识别请求";
        return nil;
    }

    NSMutableData *payload = [NSMutableData dataWithData:jsonData];
    [payload appendBytes:"\r\n" length:2];
    const uint8_t *wp = (const uint8_t *)payload.bytes;
    size_t wleft = payload.length;
    while (wleft > 0)
    {
        ssize_t n = write(fd, wp, wleft);
        if (n <= 0)
        {
            if (errno == EINTR) continue;
            close(fd);
            if (errorText) *errorText = @"向守护进程写入命令失败";
            return nil;
        }
        wp += n;
        wleft -= (size_t)n;
    }

    NSMutableArray *responses = [NSMutableArray array];
    NSMutableData *pending = [NSMutableData data];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    BOOL finished = NO;

    char buf[4096];
    while (!finished)
    {
        if ([deadline timeIntervalSinceNow] < 0)
        {
            if (errorText) *errorText = @"文字识别执行超时";
            break;
        }

        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        struct timeval tv = { 0, 100 * 1000 };
        int ret = select(fd + 1, &rfds, NULL, NULL, &tv);
        if (ret < 0 && errno == EINTR) continue;
        if (ret <= 0) continue;

        ssize_t nr = read(fd, buf, sizeof(buf));
        if (nr <= 0) break;
        [pending appendBytes:buf length:(NSUInteger)nr];

        while (!finished)
        {
            const uint8_t *bytes = (const uint8_t *)pending.bytes;
            NSUInteger len = pending.length;
            NSUInteger cut = 0;
            BOOL found = NO;

            for (NSUInteger i = 0; i < len; i++)
            {
                if (bytes[i] != '\n') continue;
                NSUInteger lineLen = i;
                if (lineLen > 0 && bytes[lineLen - 1] == '\r') lineLen--;
                cut = i + 1;
                found = YES;
                if (lineLen > 0)
                {
                    NSData *lineData = [NSData dataWithBytes:bytes length:lineLen];
                    NSDictionary *resp = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:NULL];
                    if ([resp isKindOfClass:[NSDictionary class]])
                    {
                        [responses addObject:resp];
                        NSString *type = resp[@"type"];
                        if ([type isEqualToString:@"done"] || [type isEqualToString:@"exit"])
                        {
                            finished = YES;
                        }
                        else if ([type isEqualToString:@"error"])
                        {
                            if (errorText) *errorText = resp[@"msg"] ?: @"守护进程返回错误";
                            finished = YES;
                        }
                    }
                }
                break;
            }

            if (found) [pending replaceBytesInRange:NSMakeRange(0, cut) withBytes:NULL length:0];
            else break;
        }
    }

    close(fd);

    if (errorText && (*errorText).length > 0) return nil;
    if (!finished && errorText) *errorText = @"守护进程连接中断";
    if (errorText && (*errorText).length > 0) return nil;
    return responses;
}

NSDictionary *ZXOcrTesseractStatus(void)
{
    NSString *error = nil;
    NSArray *responses = ZXRunnerRequestWithTimeout(@{ @"cmd": @"ocr_status" }, 6.0, &error);
    if (!responses)
    {
        return @{ @"available": @NO,
                  @"error": error.length ? error : @"守护进程没有返回状态" };
    }
    for (NSDictionary *resp in responses)
    {
        if ([resp[@"type"] isEqualToString:@"status"]) return resp;
    }
    return @{ @"available": @NO, @"error": @"守护进程返回格式不认识" };
}

#pragma mark - VKOcrManager

@interface VKOcrManager ()
- (NSString *)recognizeWithVision:(NSError **)error;
- (NSString *)recognizeWithTesseract:(NSError **)error;
- (NSString *)recognizeWithCloud:(NSString *)engine error:(NSError **)error;
- (NSString *)tesseractLanguages;
- (void)prepareVisionRequest;
- (NSString *)prepareImageForEngine:(NSString *)engine scale:(CGFloat *)scaleOut psm:(int *)psmOut error:(NSError **)error;
- (NSString *)joinOcrResponses:(NSArray *)responses scale:(CGFloat)scale;
@end

@implementation VKOcrManager
{
    BOOL inProgress;

    VNRequest *requestResult;
    NSError *errorResult;

    VNImageRequestHandler *requestHandler;
    VNRecognizeTextRequest *request;

    CIImage *sourceImage;      // 已按方向转正的全屏图
    CIImage *workingImage;     // 裁出选区 + 缩放后的图（给 Vision 用）
    CGRect sourceRect;         // 选区，源图左上角坐标
    CGFloat workingScale;      // workingImage 相对源图选区的缩放
    CGSize workingSize;

    NSArray *requestedLanguages;
    float requestedMinimumHeight;
    BOOL didPrepareVision;
}

- (id)initWithCIImage:(CIImage*)image area:(CGRect)aarea orientation:(int)orientation {
    self = [super init];
    if (self)
    {
        int after = kCGImagePropertyOrientationUp;
        if (orientation == 4)
        {
            after = kCGImagePropertyOrientationRight;
        }
        else if (orientation == 3)
        {
            after = kCGImagePropertyOrientationLeft;
        }
        else if (orientation == 2)
        {
            after = kCGImagePropertyOrientationDown;
        }

        image = [image imageByApplyingOrientation:after];

        sourceImage = image;

        CGRect area = aarea;
        CGFloat sourceWidth = sourceImage.extent.size.width;
        CGFloat sourceHeight = sourceImage.extent.size.height;
        if (area.size.width <= 0 || area.size.height <= 0)
        {
            area = CGRectMake(0, 0, sourceWidth, sourceHeight);
        }
        // 夹到画面内，避免越界裁出空图
        if (area.origin.x < 0) area.origin.x = 0;
        if (area.origin.y < 0) area.origin.y = 0;
        if (area.origin.x > sourceWidth - 1) area.origin.x = MAX(sourceWidth - 1, 0);
        if (area.origin.y > sourceHeight - 1) area.origin.y = MAX(sourceHeight - 1, 0);
        area.size.width = MIN(area.size.width, sourceWidth - area.origin.x);
        area.size.height = MIN(area.size.height, sourceHeight - area.origin.y);
        if (area.size.width < 1) area.size.width = sourceWidth - area.origin.x;
        if (area.size.height < 1) area.size.height = sourceHeight - area.origin.y;
        sourceRect = area;

        workingScale = 1.0;
        workingSize = area.size;
        workingImage = nil;
        didPrepareVision = NO;

        requestedMinimumHeight = 0;
        requestedLanguages = nil;

        request = [[VNRecognizeTextRequest alloc] initWithCompletionHandler:^(VNRequest *r, NSError *error){
            requestResult = r;
            errorResult = error;
        }];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;

        // may cause crash
        if (SYSTEM_VERSION_LESS_THAN(@"14.0"))
        {
            request.revision = 1;
        }
        else if (SYSTEM_VERSION_LESS_THAN(@"16.0"))
        {
            request.revision = 2;
        }
        else
        {
            request.revision = 3;
        }
    }
    return self;
}

- (id)initWithImagePath:(NSString*)path area:(CGRect)aarea orientation:(int)orientation {
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    CIImage *image = [CIImage imageWithContentsOfURL:fileURL];
    return [self initWithCIImage:image area:aarea orientation:orientation];
}

- (id)initWithCGImage:(CGImageRef)cgimage area:(CGRect)aarea orientation:(int)orientation {
    CIImage *image = [[CIImage alloc] initWithCGImage:cgimage];
    return [self initWithCIImage:image area:aarea orientation:orientation];
}

/*
先裁剪、再缩放。旧版反着来（整屏缩到 1600 长边再裁），用户框选的小字先被缩掉一半，
12pt 中文从 36px 变成 24px，正好掉到识别能力的临界值以下 —— 这是「框一小块就识别不出来」
的主要原因之一。
*/
- (void)prepareVisionRequest
{
    if (didPrepareVision) return;
    didPrepareVision = YES;

    if (!sourceImage || sourceRect.size.width < 1 || sourceRect.size.height < 1)
    {
        workingImage = nil;
        return;
    }

    CGFloat w = sourceRect.size.width;
    CGFloat h = sourceRect.size.height;
    CGFloat sourceHeight = sourceImage.extent.size.height;

    // CIImage 原点在左下，选区用左上角坐标描述
    CGFloat cropY = sourceHeight - sourceRect.origin.y - h;
    CIImage *cropped = [sourceImage imageByCroppingToRect:CGRectMake(sourceRect.origin.x, cropY, w, h)];
    cropped = [cropped imageByApplyingTransform:CGAffineTransformMakeTranslation(-sourceRect.origin.x, -cropY)];

    CGFloat longSide = MAX(w, h);
    CGFloat shortSide = MIN(w, h);
    CGFloat scale = 1.0;
    if (longSide > 1600.0)
    {
        scale = 1600.0 / longSide;
    }
    else if (shortSide < 80.0)
    {
        scale = 4.0;
    }
    else if (shortSide < 160.0)
    {
        scale = 3.0;
    }
    else if (shortSide < 320.0)
    {
        scale = 2.0;
    }
    if (scale != 1.0)
    {
        cropped = [cropped imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    }

    workingScale = scale;
    workingSize = CGSizeMake(w * scale, h * scale);
    workingImage = cropped;
    requestHandler = [[VNImageRequestHandler alloc] initWithCIImage:cropped options:nil];
}

- (void)setMinimumHeight:(float)height
{
    requestedMinimumHeight = height;
}

- (void)setLanguages:(NSArray*)languages
{
    requestedLanguages = [languages copy];
}

- (void)setCustomWords:(NSArray*)customWords
{
    request.customWords = customWords;
}

- (void)setRecognitionLevel:(VNRequestTextRecognitionLevel)level
{
    request.recognitionLevel = level;
}

- (void)setCorrection:(BOOL)correct
{
    request.usesLanguageCorrection = correct;
}

- (NSString*)recognize:(NSError**)error
{
    if (inProgress)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;上一次文字识别还没结束，请稍后再试\r\n"}];
        return nil;
    }
    inProgress = YES;

    NSString *engine = ZXOcrEngineKey();
    NSString *text = nil;
    NSError *engineError = nil;

    @try
    {
        if ([engine isEqualToString:ZX_OCR_ENGINE_TESSERACT])
        {
            text = [self recognizeWithTesseract:&engineError];
        }
        else if ([engine isEqualToString:ZX_OCR_ENGINE_VISION])
        {
            text = [self recognizeWithVision:&engineError];
        }
        else
        {
            text = [self recognizeWithCloud:engine error:&engineError];
        }
    }
    @catch (NSException *e)
    {
        text = nil;
        engineError = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                      userInfo:@{NSLocalizedDescriptionKey:
                                                     [NSString stringWithFormat:@"-1;;文字识别引擎（%@）抛出异常：%@\r\n",
                                                      ZXOcrEngineName(engine), e.reason ?: e.name]}];
    }

    ZXOcrDebugLog([NSString stringWithFormat:@"engine=%@ ok=%d err=%@", engine, text != nil, engineError]);

    if (text == nil)
    {
        NSString *detail = engineError.localizedDescription;
        if (detail.length == 0)
        {
            detail = [NSString stringWithFormat:@"-1;;文字识别（%@）没有返回结果\r\n", ZXOcrEngineName(engine)];
        }
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey: detail}];
    }

    inProgress = NO;
    return text;
}

#pragma mark 系统 Vision

- (NSArray *)supportedLanguagesForRevision:(NSUInteger)revision level:(VNRequestTextRecognitionLevel)level
{
    NSError *err = nil;
    NSArray *langs = [VNRecognizeTextRequest supportedRecognitionLanguagesForTextRecognitionLevel:level
                                                                                         revision:revision
                                                                                            error:&err];
    if (err) ZXOcrDebugLog([NSString stringWithFormat:@"vision langs rev=%d err=%@", (int)revision, err]);
    return [langs isKindOfClass:[NSArray class]] ? langs : nil;
}

- (NSString*)recognizeWithVision:(NSError**)error
{
    Class requestClass = NSClassFromString(@"VNRecognizeTextRequest");
    if (!requestClass)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;本机系统没有 Vision 文字识别（iOS 13 以下不支持）。请到 设置 → 文字识别引擎 自行改用 Tesseract 或云 OCR（不会自动切换）。\r\n"}];
        return nil;
    }

    [self prepareVisionRequest];
    if (!workingImage)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别（系统 Vision）失败：无法获取屏幕图像\r\n"}];
        return nil;
    }

    NSMutableArray<NSNumber *> *revisions = [NSMutableArray array];
    for (NSNumber *rev in @[@(request.revision), @2, @1])
    {
        if (![revisions containsObject:rev]) [revisions addObject:rev];
    }

    NSError *err = nil;
    NSMutableArray *attemptErrors = [NSMutableArray array];

    for (NSNumber *rev in revisions)
    {
        @try
        {
            request.revision = (NSUInteger)[rev integerValue];
        }
        @catch (NSException *e)
        {
            continue;
        }

        // 只请求这一版真的支持的语种，避免「选了日文 → performRequests 报错」
        NSArray *supported = [self supportedLanguagesForRevision:request.revision level:request.recognitionLevel];
        NSMutableArray *usable = [NSMutableArray array];
        for (NSString *language in requestedLanguages)
        {
            BOOL hit = NO;
            for (NSString *s in supported)
            {
                if ([s caseInsensitiveCompare:language] == NSOrderedSame) { hit = YES; break; }
            }
            if (hit) [usable addObject:language];
        }
        if (usable.count)
        {
            if ([request respondsToSelector:NSSelectorFromString(@"setAutomaticallyDetectsLanguage:")])
            {
                [request setValue:@NO forKey:@"automaticallyDetectsLanguage"];
            }
            request.recognitionLanguages = usable;
        }
        else if (supported.count)
        {
            if ([request respondsToSelector:NSSelectorFromString(@"setAutomaticallyDetectsLanguage:")])
            {
                [request setValue:@NO forKey:@"automaticallyDetectsLanguage"];
            }
            for (NSString *s in supported)
            {
                if ([s hasPrefix:@"zh"]) { request.recognitionLanguages = @[s]; break; }
            }
        }
        if (requestedMinimumHeight > 0 && requestedMinimumHeight < 1.0f)
        {
            request.minimumTextHeight = requestedMinimumHeight;
        }

        id autoValue = [request respondsToSelector:NSSelectorFromString(@"automaticallyDetectsLanguage")]
                           ? [request valueForKey:@"automaticallyDetectsLanguage"] : @"n/a";
        ZXOcrDebugLog([NSString stringWithFormat:@"vision before rev=%d level=%d minH=%.4f auto=%@ langs=%@ area=%@",
                       (int)request.revision, (int)request.recognitionLevel, request.minimumTextHeight,
                       autoValue, request.recognitionLanguages, NSStringFromCGRect(sourceRect)]);

        requestResult = nil;
        err = nil;
        [requestHandler performRequests:@[request] error:&err];

        ZXOcrDebugLog([NSString stringWithFormat:@"vision after err=%@ rev=%d count=%d",
                       err, (int)request.revision, (int)requestResult.results.count]);

        if (!err) break;
        [attemptErrors addObject:[NSString stringWithFormat:@"rev %d: %@", (int)[rev integerValue], err.localizedDescription ?: @"未知错误"]];
        NSLog(@"com.zjx.springboard: ocr revision %d failed. %@", (int)[rev integerValue], err);
    }

    if (err)
    {
        NSString *detail = [attemptErrors componentsJoinedByString:@" | "];
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                           [NSString stringWithFormat:@"-1;;系统 Vision 识别失败：%@。请到 设置 → 文字识别引擎 自行改用 Tesseract 或云 OCR（不会自动切换）。\r\n", detail]}];
        return nil;
    }

    NSMutableArray<NSString*>* stringList = [[NSMutableArray alloc] init];
    CGFloat invScale = workingScale > 0 ? (1.0 / workingScale) : 1.0;

    for (VNRecognizedTextObservation* i in requestResult.results)
    {
        NSArray *candidates = [i topCandidates:1];
        if (candidates.count == 0) continue;
        VNRecognizedText* text = candidates[0];
        NSString* textString = [text string];
        if (textString.length == 0) continue;

        VNRectangleObservation* box = [text boundingBoxForRange:NSMakeRange(0, [textString length]) error:nil];
        if (!box) continue;

        float rectWidth = (box.topRight.x - box.topLeft.x) * workingSize.width * invScale;
        float rectHeight = fabs(box.topLeft.y - box.bottomLeft.y) * workingSize.height * invScale;
        float rectx = sourceRect.origin.x + box.topLeft.x * workingSize.width * invScale;
        float recty = sourceRect.origin.y + (1 - box.topLeft.y) * workingSize.height * invScale;

        NSString* outputString = [NSString stringWithFormat:@"%@,,%d,,%d,,%d,,%d",
                                  textString, (int)lroundf(rectx), (int)lroundf(recty),
                                  (int)lroundf(rectWidth), (int)lroundf(rectHeight)];
        [stringList addObject:outputString];
    }

    return [stringList componentsJoinedByString:@";;"];
}

#pragma mark Tesseract

- (NSString *)tesseractLanguages
{
    NSMutableArray *mapped = [NSMutableArray array];
    for (NSString *language in requestedLanguages)
    {
        NSString *lower = [language lowercaseString];
        NSString *code = nil;
        if ([lower hasPrefix:@"zh-hant"] || [lower hasPrefix:@"zh-tw"] || [lower hasPrefix:@"zh-hk"]) code = @"chi_tra";
        else if ([lower hasPrefix:@"zh"]) code = @"chi_sim";
        else if ([lower hasPrefix:@"en"]) code = @"eng";
        else if ([lower hasPrefix:@"ja"]) code = @"jpn";
        else if ([lower hasPrefix:@"ko"]) code = @"kor";
        else if ([lower hasPrefix:@"ru"]) code = @"rus";
        else if ([lower hasPrefix:@"fr"]) code = @"fra";
        else if ([lower hasPrefix:@"de"]) code = @"deu";
        else if ([lower hasPrefix:@"es"]) code = @"spa";
        else if ([lower hasPrefix:@"it"]) code = @"ita";
        else if ([lower hasPrefix:@"pt"]) code = @"por";
        if (code && ![mapped containsObject:code]) [mapped addObject:code];
    }
    // 不硬塞 eng：包里只有 chi_sim 时「chi_sim+eng」会让初始化直接失败。
    // 语言数据是否真的存在由 zxrunner 过滤，这里只给出偏好。
    if (mapped.count == 0) [mapped addObject:@"chi_sim"];
    return [mapped componentsJoinedByString:@"+"];
}

- (NSString *)prepareImageForEngine:(NSString *)engine scale:(CGFloat *)scaleOut psm:(int *)psmOut error:(NSError **)error
{
    if (!sourceImage)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别失败：无法获取屏幕图像\r\n"}];
        return nil;
    }

    CGRect area = sourceRect;
    if (area.size.width <= 0 || area.size.height <= 0)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别失败：识别区域为空\r\n"}];
        return nil;
    }

    CGFloat sourceHeight = sourceImage.extent.size.height;
    CGFloat cropY = sourceHeight - area.origin.y - area.size.height;
    CIImage *cropped = [sourceImage imageByCroppingToRect:CGRectMake(area.origin.x, cropY, area.size.width, area.size.height)];
    cropped = [cropped imageByApplyingTransform:CGAffineTransformMakeTranslation(-area.origin.x, -cropY)];

    CGFloat longSide = MAX(area.size.width, area.size.height);
    CGFloat shortSide = MIN(area.size.width, area.size.height);
    CGFloat scale = 1.0;
    if (longSide > 1600.0) scale = 1600.0 / longSide;
    else if (shortSide < 60.0) scale = 3.0;
    else if (shortSide < 160.0) scale = 2.0;
    if (scale != 1.0)
    {
        cropped = [cropped imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    }

    CGImageRef cgImage = [ZXOcrCIContext() createCGImage:cropped fromRect:cropped.extent];
    if (!cgImage)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别失败：无法生成识别用图片\r\n"}];
        return nil;
    }
    CGFloat quality = [engine hasPrefix:@"cloud_"] ? 0.75 : 0.88;
    NSData *imageData = UIImageJPEGRepresentation([[UIImage alloc] initWithCGImage:cgImage], quality);
    CGImageRelease(cgImage);

    NSString *folder = @"/var/mobile/Library/ZXTouch/cache";
    [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *name = [NSString stringWithFormat:@"ocr_%d_%u.jpg", (int)getpid(), arc4random()];
    NSString *imagePath = [folder stringByAppendingPathComponent:name];
    if (!imageData || ![imageData writeToFile:imagePath atomically:YES])
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别失败：无法写入临时图片\r\n"}];
        return nil;
    }

    if (scaleOut) *scaleOut = scale;
    if (psmOut) *psmOut = (longSide / MAX(shortSide, 1.0) > 4.0 || shortSide < 40.0) ? 7 : 6;
    return imagePath;
}

- (NSString *)joinOcrResponses:(NSArray *)responses scale:(CGFloat)scale
{
    NSMutableArray *result = [NSMutableArray array];
    for (NSDictionary *resp in responses)
    {
        if (![resp[@"type"] isEqualToString:@"lines"]) continue;
        NSArray *lines = resp[@"data"];
        if (![lines isKindOfClass:[NSArray class]]) continue;
        for (id item in lines)
        {
            NSString *text = nil;
            CGFloat x = 0, y = 0, w = 0, h = 0;
            if ([item isKindOfClass:[NSString class]])
            {
                text = item;
            }
            else if ([item isKindOfClass:[NSDictionary class]])
            {
                text = item[@"text"];
                x = [item[@"x"] floatValue] / scale;
                y = [item[@"y"] floatValue] / scale;
                w = [item[@"w"] floatValue] / scale;
                h = [item[@"h"] floatValue] / scale;
            }
            if (text.length == 0) continue;
            [result addObject:[NSString stringWithFormat:@"%@,,%d,,%d,,%d,,%d",
                               text, (int)lroundf(x), (int)lroundf(y), (int)lroundf(w), (int)lroundf(h)]];
        }
    }
    return [result componentsJoinedByString:@";;"];
}

- (NSString *)recognizeWithTesseract:(NSError **)error
{
    CGFloat scale = 1.0;
    int psm = 6;
    NSString *imagePath = [self prepareImageForEngine:ZX_OCR_ENGINE_TESSERACT scale:&scale psm:&psm error:error];
    if (!imagePath) return nil;

    NSString *execError = nil;
    NSArray *responses = ZXRunnerRequestWithTimeout(@{
        @"cmd": @"ocr_tess",
        @"path": imagePath,
        @"langs": [self tesseractLanguages],
        @"psm": @(psm),
        @"scale": @(scale)
    }, 30.0, &execError);

    [[NSFileManager defaultManager] removeItemAtPath:imagePath error:NULL];

    if (!responses)
    {
        NSString *reason = execError.length ? execError : @"未获得识别结果";
        ZXOcrDebugLog([NSString stringWithFormat:@"tesseract failed reason=%@", reason]);
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                           [NSString stringWithFormat:@"-1;;文字识别（Tesseract）失败：%@。请到 设置 → 文字识别引擎 自行改用系统 Vision 或云 OCR（不会自动切换）。\r\n", reason]}];
        return nil;
    }
    return [self joinOcrResponses:responses scale:scale];
}

- (NSString *)recognizeWithCloud:(NSString *)engine error:(NSError **)error
{
    NSDictionary *cfg = ZXOcrCloudConfig(engine);
    NSString *key = cfg[@"key"];
    NSString *secret = cfg[@"secret"];
    if (![key isKindOfClass:[NSString class]] || !key.length ||
        ![secret isKindOfClass:[NSString class]] || !secret.length)
    {
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                           [NSString stringWithFormat:@"-1;;%@没填密钥。请到 设置 → 云 OCR 配置 填写 API Key 和 Secret Key（不会自动切换引擎）。\r\n", ZXOcrEngineName(engine)]}];
        return nil;
    }

    CGFloat scale = 1.0;
    int psm = 6;
    NSString *imagePath = [self prepareImageForEngine:engine scale:&scale psm:&psm error:error];
    if (!imagePath) return nil;

    NSMutableDictionary *command = [@{@"cmd": @"ocr_cloud",
                                      @"provider": engine,
                                      @"path": imagePath,
                                      @"key": key,
                                      @"secret": secret} mutableCopy];
    if ([cfg[@"region"] isKindOfClass:[NSString class]] && [cfg[@"region"] length]) command[@"region"] = cfg[@"region"];
    if ([cfg[@"language"] isKindOfClass:[NSString class]] && [cfg[@"language"] length]) command[@"language"] = cfg[@"language"];

    NSString *execError = nil;
    NSArray *responses = ZXRunnerRequestWithTimeout(command, 30.0, &execError);
    [[NSFileManager defaultManager] removeItemAtPath:imagePath error:NULL];

    if (!responses)
    {
        NSString *reason = execError.length ? execError : @"未获得识别结果";
        ZXOcrDebugLog([NSString stringWithFormat:@"cloud %@ failed reason=%@", engine, reason]);
        if (error) *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999
                                            userInfo:@{NSLocalizedDescriptionKey:
                                                           [NSString stringWithFormat:@"-1;;%@识别失败：%@。请到 设置 → 文字识别引擎 自行改用其他引擎（不会自动切换）。\r\n", ZXOcrEngineName(engine), reason]}];
        return nil;
    }
    return [self joinOcrResponses:responses scale:scale];
}

- (NSArray*)areasOfText {
    return nil;
}

#pragma mark 调试图

- (void)drawRectangle:(CGRect)rect inContext:(CGContextRef)ctx withColor:(UIColor*)color {
    CGContextSetStrokeColorWithColor(ctx, color.CGColor);
    CGContextStrokeRect(ctx, rect);
}

- (void)outputDebugImage:(NSString*)imagePath error:(NSError**)error{
    inProgress = true;

    [self prepareVisionRequest];
    if (!workingImage)
    {
        inProgress = false;
        return;
    }

    UIImage *image = [[UIImage alloc] initWithCIImage:workingImage];
    if (!image)
    {
        inProgress = false;
        return;
    }

    UIGraphicsBeginImageContextWithOptions(image.size, NO, 0);
    [image drawInRect:CGRectMake(0, 0, image.size.width, image.size.height)];
    CGContextRef ctx = UIGraphicsGetCurrentContext();

    for (VNRecognizedTextObservation* i in requestResult.results)
    {
        NSArray *candidates = [i topCandidates:1];
        if (candidates.count == 0) continue;
        VNRecognizedText* text = candidates[0];
        NSString* textString = [text string];
        VNRectangleObservation* box = [text boundingBoxForRange:NSMakeRange(0, [textString length]) error:NULL];
        if (!box) continue;

        float rectWidth = (box.topRight.x - box.topLeft.x) * workingSize.width;
        float rectHeight = fabs(box.topLeft.y - box.bottomLeft.y) * workingSize.height;
        float rectx = box.topLeft.x * workingSize.width;
        float recty = (1 - box.topLeft.y) * workingSize.height;

        CGRect rect = CGRectMake(rectx, recty, rectWidth, rectHeight);
        [self drawRectangle:rect inContext:ctx withColor:[UIColor greenColor]];

        CGContextSetFillColorWithColor(ctx, [[UIColor redColor] colorWithAlphaComponent:0.3].CGColor);
        CGContextFillRect(ctx, rect);

        [[UIColor redColor] setFill];
        [textString drawInRect:CGRectIntegral(rect) withAttributes:@{
            NSFontAttributeName: [UIFont boldSystemFontOfSize:20],
            NSForegroundColorAttributeName: [UIColor redColor]
        }];
    }

    UIImage *retImage = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    [[NSFileManager defaultManager] createDirectoryAtPath:[imagePath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [UIImageJPEGRepresentation(retImage, 0.7) writeToFile:imagePath atomically:YES];
    inProgress = false;
}

@end

#pragma mark - 自检

// 自检结果直接上屏给用户看，去掉内部协议前缀
static NSString *ZXOcrCleanMessage(NSString *message)
{
    NSString *text = [message stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([text hasPrefix:@"-1;;"]) text = [text substringFromIndex:4];
    return text;
}

static NSDictionary *ZXOcrVisionStatus(void)
{
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"available"] = @NO;

    if (!NSClassFromString(@"VNRecognizeTextRequest"))
    {
        info[@"error"] = @"系统没有 Vision 文字识别（iOS 13 以下不支持）";
        return info;
    }

    NSMutableArray *languages = [NSMutableArray array];
    NSMutableArray *errors = [NSMutableArray array];
    for (NSNumber *rev in @[@3, @2, @1])
    {
        NSError *err = nil;
        NSArray *langs = [VNRecognizeTextRequest supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
                                                                                             revision:[rev unsignedIntegerValue]
                                                                                                error:&err];
        if (langs.count)
        {
            languages = [langs mutableCopy];
            info[@"revision"] = rev;
            break;
        }
        if (err) [errors addObject:[NSString stringWithFormat:@"rev %d: %@", [rev intValue], err.localizedDescription]];
    }

    if (languages.count)
    {
        info[@"available"] = @YES;
        info[@"language_count"] = @(languages.count);
        info[@"languages"] = languages;
        info[@"supports_zh"] = @([languages containsObject:@"zh-Hans"] || [languages containsObject:@"zh-Hant"]);
    }
    else
    {
        info[@"errors"] = errors;
        info[@"error"] = errors.count ? [errors componentsJoinedByString:@" | "] : @"没有返回可用语言";
    }
    return info;
}

NSDictionary *ZXOcrRunDiagnosis(void)
{
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *engine = ZXOcrEngineKey();

    out[@"engine"] = engine;
    out[@"engine_name"] = ZXOcrEngineName(engine);
    out[@"config_path"] = ZX_OCR_CONFIG_PATH;
    out[@"vision"] = ZXOcrVisionStatus();
    out[@"tesseract"] = ZXOcrTesseractStatus();

    CGImageRef screenshot = [Screen createScreenShotCGImageRef];
    if (!screenshot)
    {
        out[@"ok"] = @NO;
        out[@"error"] = @"截图失败：拿不到当前屏幕画面";
        return out;
    }

    int orientation = [Screen getScreenOrientation];
    out[@"orientation"] = @(orientation);

    NSDate *start = [NSDate date];
    NSError *error = nil;
    VKOcrManager *manager = [[VKOcrManager alloc] initWithCGImage:screenshot area:CGRectZero orientation:orientation];
    [manager setLanguages:@[@"zh-Hans", @"en-US"]];
    [manager setMinimumHeight:1.0f / 32.0f];
    NSString *text = [manager recognize:&error];
    CFRelease(screenshot);

    double elapsed = -[start timeIntervalSinceNow] * 1000.0;
    out[@"elapsed_ms"] = @((int)lround(elapsed));

    if (text == nil)
    {
        out[@"ok"] = @NO;
        out[@"error"] = ZXOcrCleanMessage(error.localizedDescription ?: @"识别失败（没有错误信息）");
        return out;
    }

    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *item in [text componentsSeparatedByString:@";;"])
    {
        NSString *piece = [[item componentsSeparatedByString:@",,"] firstObject];
        piece = [piece stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (piece.length) [lines addObject:piece];
    }

    out[@"ok"] = @YES;
    out[@"line_count"] = @(lines.count);
    out[@"lines"] = lines;
    return out;
}
