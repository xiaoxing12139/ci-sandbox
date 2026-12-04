#ifndef VKOcrManager_H
#define VKOcrManager_H

#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <UIKit/UIKit.h>

#define ZX_OCR_ENGINE_VISION       @"vision"
#define ZX_OCR_ENGINE_TESSERACT    @"tesseract"
#define ZX_OCR_ENGINE_CLOUD_BAIDU  @"cloud_baidu"
#define ZX_OCR_ENGINE_CLOUD_TENCENT @"cloud_tencent"
#define ZX_OCR_ENGINE_CLOUD_ALIYUN @"cloud_aliyun"

NSString *ZXOcrEngineKey(void);
NSString *ZXOcrEngineName(NSString *key);
NSDictionary *ZXOcrCloudConfig(NSString *key);
NSDictionary *ZXOcrTesseractStatus(void);
NSDictionary *ZXOcrRunDiagnosis(void);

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
