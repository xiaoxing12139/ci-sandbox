#ifndef VKOcrManager_H
#define VKOcrManager_H

#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <UIKit/UIKit.h>

/*
引擎由用户在「设置 → 文字识别引擎」里选，取值只认这两个：
  vision    系统 Vision（默认）
  tesseract Tesseract（离线，走 zxrunner 守护进程）

**不做自动切换**：选了哪个就只用哪个，失败就把失败原因原样报出来。
之前的「Vision 抛一次错就永久降级到 tesseract」是「部分用户识字全废」的根因
（进程级静态变量，只有注销/重启才恢复），已删。
*/
#define ZX_OCR_ENGINE_VISION     @"vision"
#define ZX_OCR_ENGINE_TESSERACT  @"tesseract"

NSString *ZXOcrEngineKey(void);              // 当前选中的引擎，无效值按 vision
NSString *ZXOcrEngineName(NSString *key);    // 显示名
NSDictionary *ZXOcrTesseractStatus(void);    // 查 zxrunner：库 / 语言数据 / 可用语言
NSDictionary *ZXOcrRunDiagnosis(void);        // 自检：引擎可用性 + 真识别一帧当前屏幕

@interface VKOcrManager : NSObject
- (id)initWithCIImage:(CIImage*)image area:(CGRect)aarea orientation:(int)orientation;
- (id)initWithImagePath:(NSString*)path area:(CGRect)aarea orientation:(int)orientation;
- (id)initWithCGImage:(CGImageRef)cgimage area:(CGRect)aarea orientation:(int)orientation;

- (NSString*)recognize:(NSError**)error;
- (NSArray*)areasOfText;
- (void)outputDebugImage:(NSString*)imagePath error:(NSError**)error;

- (void)setMinimumHeight:(float)height;
- (void)setCustomWords:(NSArray*)customWords;
- (void)setRecognitionLevel:(VNRequestTextRecognitionLevel)level;
- (void)setLanguages:(NSArray*)languages;
- (void)setCorrection:(BOOL)correct;

@end

#endif
