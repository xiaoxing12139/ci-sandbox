#include "TextRecognizer.h"
#import "VKOcrManager.h"
#import "../Screen.h"
#include "../Common.h"
#include "../AlertBox.h"

NSArray<NSString *> *ZXSupportedOCRLanguages(void)
{
    // 从高版本往下试：iOS 16 的 revision 3 比 revision 2 多支持一批语种，
    // 一直问 revision 2 会让用户在下拉里选不到本来能用的语言。
    for (NSNumber *rev in @[@3, @2, @1])
    {
        NSError *err = nil;
        NSArray *languages = [VNRecognizeTextRequest supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
                                                                                                 revision:[rev unsignedIntegerValue]
                                                                                                    error:&err];
        if (languages.count > 0) return languages;
    }
    return @[];
}

NSString* performTextRecognizerTextFromRawData(UInt8* eventData, NSError** error)
{
    if (SYSTEM_VERSION_LESS_THAN(@"13.0"))
    {
        *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别（OCR）仅支持 iOS 13 及以上版本，iOS 12 及更低版本未来可能支持。\r\n"}];
        showAlertBox(@"不支持", @"文字识别（OCR）仅支持 iOS 13 及以上版本，iOS 12 及更低版本未来可能支持。", 99);
        return nil;
    }

    NSArray *data = [[NSString stringWithUTF8String:(const char *)eventData] componentsSeparatedByString:@";;"];
    if ([data count] == 0)
    {
        NSLog(@"com.zjx.springboard: Data not in good format.");
        *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;数据格式不正确。\r\n"}];
        return nil;
    }

    int task = [data[0] intValue];

    if (task == TASK_TEXT_FROM_AREA) // format: 1;;x1,y1,x2,y2;;custom_words;;minimum_height;;level;;languages;;correct;;debug_path
    {
        if ([data count] < 8)
        {
            NSLog(@"com.zjx.springboard: Data not in good format. The format should be 1;;x1,,y1,,width,,height;;custom_words;;minimum_height;;level;;languages;;correct;;debug_path.");
            *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;数据格式不正确，格式应为 1;;x1,,y1,,width,,height;;custom_words;;minimum_height;;level;;languages;;correct;;debug_path（1;;x1,,y1,,宽度,,高度;;自定义词汇;;最小高度;;识别级别;;语言;;是否自动纠正;;调试图片路径）\r\n"}];
            return nil;
        }

        VNRequestTextRecognitionLevel level = VNRequestTextRecognitionLevelAccurate;

        NSString* rectData = data[1]; // rect
        NSString* customWordsData = data[2];
        float minimumHeight = [data[3] floatValue];
        int levelData = [data[4] intValue];
        NSString* languagesData = data[5];
        BOOL correct = [data[6] boolValue];
        NSString* debugPath = data[7];

        // parse rect part
        NSArray *rect = [rectData componentsSeparatedByString:@",,"];
        if ([rect count] < 4)
        {
            NSLog(@"com.zjx.springboard: Rect data not in good format. The format should be x1,,y1,,width,,height");
            *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;区域数据格式不正确，格式应为 x1,,y1,,width,,height（x1,,y1,,宽度,,高度）\r\n"}];
            return nil;
        }
    
        CGRect recognizeRect = CGRectMake([rect[0] floatValue], [rect[1] floatValue], [rect[2] floatValue], [rect[3] floatValue]);
        // parse customwords part
        NSArray *customWords = [customWordsData componentsSeparatedByString:@",,"];

        // parse minimum_height part
        if (minimumHeight <= 0)
        {
            minimumHeight = 1.0f / 32.0f;   // 旧版写的 1/32 是整数除法，恒等于 0
        }

        // parse level
        if (levelData == 1)
        {
            level = VNRequestTextRecognitionLevelFast;
        }
        // parse languages part
        NSArray *languages = [languagesData componentsSeparatedByString:@",,"];

        // screen shot
        CGImageRef screenshot = [Screen createScreenShotCGImageRef];
        if (!screenshot)
        {
            *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;文字识别失败：拿不到当前屏幕画面（截图失败），请稍后再试\r\n"}];
            return nil;
        }

        int orientation = [Screen getScreenOrientation];

        // init
        VKOcrManager* ocrManager = [[VKOcrManager alloc] initWithCGImage:screenshot area:recognizeRect orientation:orientation];

        // set properties
        if ([customWords count] > 1 || ![customWords[0] isEqualToString:@""])
        {
            NSLog(@"com.zjx.springboard: custom words set. Count: %d", [customWords count]);
            [ocrManager setCustomWords:customWords];
        }
        [ocrManager setMinimumHeight:minimumHeight];
        [ocrManager setRecognitionLevel:level];
        if ([languages count] > 1 || ![languages[0] isEqualToString:@""])
        {
            NSLog(@"com.zjx.springboard: languages set.");
            [ocrManager setLanguages:languages];
        }
        [ocrManager setCorrection:correct];

        NSString* result = [ocrManager recognize:error];

        if (debugPath && ![debugPath isEqualToString:@""])
        {
            [ocrManager outputDebugImage:debugPath error:error];
        }

        CFRelease(screenshot);
        
        return result;
    }
    else if (task == TASK_GET_SUPPORTED_LANGUAGE_LIST)
    {
        if ([data count] < 2)
        {
            NSLog(@"com.zjx.springboard: Data not in good format. The format should be 2;;level data:%@", data);
            *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;数据格式不正确，格式应为 2;;level（2;;识别级别）\r\n"}];
            return nil;
        }
        VNRequestTextRecognitionLevel level = VNRequestTextRecognitionLevelAccurate;

        int levelData = [data[1] intValue];
        if (levelData == 1)
        {
            level = VNRequestTextRecognitionLevelFast;
        }

        NSArray *supportedLanguage = ZXSupportedOCRLanguages();

        return [supportedLanguage componentsJoinedByString:@";;"];
    }
    else 
    {
        NSLog(@"com.zjx.springboard: Text recognition unknown task type");
        *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;未知的文字识别任务类型\r\n"}];
        return nil;
    }
}