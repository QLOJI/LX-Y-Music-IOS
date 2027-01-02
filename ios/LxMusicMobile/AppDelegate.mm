#import "AppDelegate.h"
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <React/RCTBridgeModule.h>
#import <React/RCTBridge.h>
#import <React/RCTBundleURLProvider.h>
#import <React/RCTEventEmitter.h>
#import <React/RCTLinkingManager.h>
#import <React/RCTScrollView.h>
#import <React/RCTViewManager.h>
#import <React/RCTView.h>
#import <React/RCTComponent.h>
#import <React/RCTConvert.h>
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#import <ReactNativeNavigation/ReactNativeNavigation.h>
// 【第 66 轮第 1 条】玻璃「冻结前」的回调口：vendored LiquidGlassKit 在把渲染循环暂停
// 之前同步回调进来（注册在文件下方的 LXGlassFreezeSettleSetup，+load 早于 main）。
#import <LiquidGlassKit/LXGlassFreezeHook.h>
// 【第 126 轮】Kit 桥的本地前置声明（与 LXGlassFreezeHook.h 同签名）。
// CocoaPods 的公开头是 pod install 时拷进 Pods/Headers 的；CI 若命中了旧 Pods 缓存，
// 头里可能还没有这条桥，App 侧会报「undeclared identifier」。这里重复声明一次，
// 编译不再依赖缓存头的新旧；真正的实现仍由 Kit 的 .mm / Swift 提供。
extern "C" void LXGlassNotifyRefreshFrozenFrames(void);
// 【第 153 轮】同口径的本地声明（Pod 头缓存旧了也能编过）。
extern "C" BOOL LXGlassNotifyWillFreeze(void);
extern "C" void LXGlassNotifyFreezeInView(void *view, int recapture);
extern "C" void LXGlassNotifyScreenSettled(void *view);
extern "C" void LXGlassNotifyNavTransition(int active);
// 【第 268 轮】背景内容变了（动态背景 / 主题切换）：放开玻璃「返回后保持冻结帧」，立刻重采当前画面。
extern "C" void LXGlassNotifyContentChanged(void);

@class SceneDelegate;
#import <Security/Security.h>
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <MediaPlayer/MediaPlayer.h>
// 【第 21 轮·优化 2】保存图片到系统相册（PHPhotoLibrary）。系统框架靠 modules 自动链接，
// 同时在工程 Frameworks 里显式挂了 Photos.framework（与 CoreMotion.framework 同样处理）。
#import <Photos/Photos.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <math.h>
#include <alloca.h>
#include <atomic>
#include <algorithm>
#include <memory>
#include <utility>
#include <vector>
#include "LXSharedIRConvolutionKernel.hpp"
// 【第 310 轮】整曲预加载的本机只读流式服务（LXPreloadServer）用的 POSIX socket / 文件 API
#include <sys/socket.h>
#include <sys/types.h>
#include <stdint.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>

#if __has_include(<FLAC/stream_decoder.h>)
#import <FLAC/stream_decoder.h>
#import <FLAC/metadata.h>
#define LX_HAS_LIBFLAC 1
#else
#define LX_HAS_LIBFLAC 0
#endif

static NSData *LXBase64Decode(NSString *value) {
  if (value == nil) return [NSData data];
  return [[NSData alloc] initWithBase64EncodedString:value options:NSDataBase64DecodingIgnoreUnknownCharacters] ?: [NSData data];
}

static NSString *LXBase64Encode(NSData *value) {
  if (value == nil || value.length == 0) return @"";
  return [value base64EncodedStringWithOptions:0];
}

static NSData *LXDERLength(NSUInteger length) {
  if (length < 0x80) {
    uint8_t value = (uint8_t)length;
    return [NSData dataWithBytes:&value length:1];
  }

  uint8_t lengthBytes[sizeof(NSUInteger)] = { 0 };
  NSUInteger index = sizeof(NSUInteger);
  NSUInteger value = length;
  while (value > 0) {
    index -= 1;
    lengthBytes[index] = (uint8_t)(value & 0xFF);
    value >>= 8;
  }

  uint8_t prefix = (uint8_t)(0x80 | (sizeof(NSUInteger) - index));
  NSMutableData *data = [NSMutableData dataWithBytes:&prefix length:1];
  [data appendBytes:&lengthBytes[index] length:sizeof(NSUInteger) - index];
  return data;
}

static NSData *LXDERWrap(uint8_t tag, NSData *value) {
  NSMutableData *data = [NSMutableData dataWithBytes:&tag length:1];
  [data appendData:LXDERLength(value.length)];
  [data appendData:value];
  return data;
}

static BOOL LXReadASN1Length(NSData *data, NSUInteger *index, NSUInteger *length) {
  if (*index >= data.length) return NO;

  const uint8_t *bytes = (const uint8_t *)data.bytes;
  uint8_t byte = bytes[*index];
  *index += 1;

  if ((byte & 0x80) == 0) {
    *length = byte;
    return *index + *length <= data.length;
  }

  NSUInteger byteCount = byte & 0x7F;
  if (byteCount == 0 || *index + byteCount > data.length) return NO;

  NSUInteger value = 0;
  for (NSUInteger i = 0; i < byteCount; i++) {
    value = (value << 8) | bytes[*index + i];
  }
  *index += byteCount;
  *length = value;
  return *index + *length <= data.length;
}

static NSData *LXRSAPublicKeyAlgorithmIdentifier(void) {
  static const uint8_t bytes[] = {
    0x30, 0x0D,
    0x06, 0x09,
    0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01,
    0x05, 0x00,
  };
  return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static NSData *LXWrapRSAPublicKey(NSData *publicKeyData) {
  NSMutableData *bitStringValue = [NSMutableData dataWithBytes:"\x00" length:1];
  [bitStringValue appendData:publicKeyData];

  NSMutableData *sequence = [NSMutableData dataWithData:LXRSAPublicKeyAlgorithmIdentifier()];
  [sequence appendData:LXDERWrap(0x03, bitStringValue)];
  return LXDERWrap(0x30, sequence);
}

static NSData *LXWrapRSAPrivateKey(NSData *privateKeyData) {
  static const uint8_t versionBytes[] = { 0x02, 0x01, 0x00 };
  NSData *version = [NSData dataWithBytes:versionBytes length:sizeof(versionBytes)];

  NSMutableData *sequence = [NSMutableData dataWithData:version];
  [sequence appendData:LXRSAPublicKeyAlgorithmIdentifier()];
  [sequence appendData:LXDERWrap(0x04, privateKeyData)];
  return LXDERWrap(0x30, sequence);
}

static NSData *LXStripPublicKeyHeader(NSData *data) {
  if (data.length < 1) return data;

  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSUInteger index = 0;
  NSUInteger length = 0;

  if (bytes[index] != 0x30) return data;
  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  if (index >= data.length) return data;
  if (bytes[index] == 0x02) return data;

  if (bytes[index] != 0x30) return data;
  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  index += length;
  if (index >= data.length || bytes[index] != 0x03) return data;

  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  if (index >= data.length || bytes[index] != 0x00) return data;
  index += 1;
  if (index > data.length) return data;

  return [data subdataWithRange:NSMakeRange(index, data.length - index)];
}

static NSData *LXStripPrivateKeyHeader(NSData *data) {
  if (data.length < 1) return data;

  const uint8_t *bytes = (const uint8_t *)data.bytes;
  NSUInteger index = 0;
  NSUInteger length = 0;

  if (bytes[index] != 0x30) return data;
  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  if (index >= data.length || bytes[index] != 0x02) return data;

  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  index += length;
  if (index >= data.length) return data;
  if (bytes[index] == 0x02) return data;
  if (bytes[index] != 0x30) return data;

  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  index += length;
  if (index >= data.length || bytes[index] != 0x04) return data;

  index += 1;
  if (!LXReadASN1Length(data, &index, &length)) return data;
  if (index + length > data.length) return data;

  return [data subdataWithRange:NSMakeRange(index, length)];
}

static NSError *LXError(NSString *code, NSString *message) {
  return [NSError errorWithDomain:@"CryptoModule" code:0 userInfo:@{
    NSLocalizedDescriptionKey: message,
    @"code": code,
  }];
}

static double LXClampDouble(double value, double minValue, double maxValue) {
  if (value < minValue) return minValue;
  if (value > maxValue) return maxValue;
  return value;
}

static UIColor *LXColorFromString(NSString *value, UIColor *fallback) {
  if (![value isKindOfClass:[NSString class]] || value.length == 0) return fallback;
  NSString *text = [[value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];

  if ([text hasPrefix:@"#"]) {
    NSString *hex = [text substringFromIndex:1];
    unsigned long long hexValue = 0;
    if (![[NSScanner scannerWithString:hex] scanHexLongLong:&hexValue]) return fallback;

    if (hex.length == 6) {
      return [UIColor colorWithRed:((hexValue >> 16) & 0xFF) / 255.0
                             green:((hexValue >> 8) & 0xFF) / 255.0
                              blue:(hexValue & 0xFF) / 255.0
                             alpha:1];
    }
    if (hex.length == 8) {
      return [UIColor colorWithRed:((hexValue >> 24) & 0xFF) / 255.0
                             green:((hexValue >> 16) & 0xFF) / 255.0
                              blue:((hexValue >> 8) & 0xFF) / 255.0
                             alpha:(hexValue & 0xFF) / 255.0];
    }
    return fallback;
  }

  NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"rgba?\\s*\\(([^\\)]+)\\)" options:0 error:nil];
  NSTextCheckingResult *match = [regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
  if (match == nil || match.numberOfRanges < 2) return fallback;

  NSString *params = [text substringWithRange:[match rangeAtIndex:1]];
  NSArray<NSString *> *parts = [params componentsSeparatedByString:@","];
  if (parts.count < 3) return fallback;

  CGFloat rgba[4] = { 0, 0, 0, 1 };
  for (NSInteger i = 0; i < MIN(parts.count, 4); i++) {
    NSString *component = [parts[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    rgba[i] = i == 3 ? MAX(MIN(component.doubleValue, 1), 0) : MAX(MIN(component.doubleValue / 255.0, 1), 0);
  }
  return [UIColor colorWithRed:rgba[0] green:rgba[1] blue:rgba[2] alpha:rgba[3]];
}

static BOOL LXColorNeedsDarkText(UIColor *color) {
  CGFloat red = 0;
  CGFloat green = 0;
  CGFloat blue = 0;
  CGFloat alpha = 0;
  if (![color getRed:&red green:&green blue:&blue alpha:&alpha]) return YES;
  CGFloat luminance = 0.2126 * red + 0.7152 * green + 0.0722 * blue;
  return luminance > 0.62;
}

static SecKeyRef LXCreateRSAKey(NSData *data, CFTypeRef keyClass, NSError **error) {
  NSData *normalizedData = CFEqual(keyClass, kSecAttrKeyClassPublic)
    ? LXStripPublicKeyHeader(data)
    : LXStripPrivateKeyHeader(data);

  NSDictionary *attributes = @{
    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
    (__bridge id)kSecAttrKeyClass: (__bridge id)keyClass,
  };

  CFErrorRef cfError = NULL;
  SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)normalizedData, (__bridge CFDictionaryRef)attributes, &cfError);
  if (cfError != NULL) {
    if (error != NULL) *error = CFBridgingRelease(cfError);
    else CFRelease(cfError);
  }
  return key;
}

static SecKeyAlgorithm LXRSAAlgorithm(NSString *padding) {
  if ([padding isEqualToString:@"RSA/ECB/OAEPWithSHA1AndMGF1Padding"]) {
    return kSecKeyAlgorithmRSAEncryptionOAEPSHA1;
  }
  return kSecKeyAlgorithmRSAEncryptionRaw;
}

static NSDictionary *LXGenerateRSAKeyPair(NSError **error) {
  CFErrorRef cfError = NULL;
  NSDictionary *attributes = @{
    (__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeRSA,
    (__bridge id)kSecAttrKeySizeInBits: @2048,
  };

  SecKeyRef privateKey = SecKeyCreateRandomKey((__bridge CFDictionaryRef)attributes, &cfError);
  if (privateKey == NULL) {
    if (error != NULL && cfError != NULL) *error = CFBridgingRelease(cfError);
    return nil;
  }

  SecKeyRef publicKey = SecKeyCopyPublicKey(privateKey);
  NSData *publicKeyData = (__bridge_transfer NSData *)SecKeyCopyExternalRepresentation(publicKey, &cfError);
  if (publicKeyData == nil) {
    if (error != NULL && cfError != NULL) *error = CFBridgingRelease(cfError);
    if (publicKey != NULL) CFRelease(publicKey);
    CFRelease(privateKey);
    return nil;
  }

  NSData *privateKeyData = (__bridge_transfer NSData *)SecKeyCopyExternalRepresentation(privateKey, &cfError);
  if (privateKeyData == nil) {
    if (error != NULL && cfError != NULL) *error = CFBridgingRelease(cfError);
    if (publicKey != NULL) CFRelease(publicKey);
    CFRelease(privateKey);
    return nil;
  }

  NSDictionary *result = @{
    @"publicKey": LXBase64Encode(LXWrapRSAPublicKey(publicKeyData)),
    @"privateKey": LXBase64Encode(LXWrapRSAPrivateKey(privateKeyData)),
  };

  if (publicKey != NULL) CFRelease(publicKey);
  CFRelease(privateKey);
  return result;
}

static NSString *LXRSAEncrypt(NSString *decryptedBase64, NSString *publicKeyBase64, NSString *padding, NSError **error) {
  SecKeyRef key = LXCreateRSAKey(LXBase64Decode(publicKeyBase64), kSecAttrKeyClassPublic, error);
  if (key == NULL) return nil;

  NSData *plainData = LXBase64Decode(decryptedBase64);
  SecKeyAlgorithm algorithm = LXRSAAlgorithm(padding);
  if (!SecKeyIsAlgorithmSupported(key, kSecKeyOperationTypeEncrypt, algorithm)) {
    if (error != NULL) *error = LXError(@"rsa_encrypt", @"Unsupported RSA encryption algorithm");
    CFRelease(key);
    return nil;
  }

  CFErrorRef cfError = NULL;
  NSData *encryptedData = (__bridge_transfer NSData *)SecKeyCreateEncryptedData(key, algorithm, (__bridge CFDataRef)plainData, &cfError);
  CFRelease(key);

  if (encryptedData == nil) {
    if (error != NULL && cfError != NULL) *error = CFBridgingRelease(cfError);
    return nil;
  }

  return LXBase64Encode(encryptedData);
}

static NSString *LXRSADecrypt(NSString *encryptedBase64, NSString *privateKeyBase64, NSString *padding, NSError **error) {
  SecKeyRef key = LXCreateRSAKey(LXBase64Decode(privateKeyBase64), kSecAttrKeyClassPrivate, error);
  if (key == NULL) return nil;

  NSData *encryptedData = LXBase64Decode(encryptedBase64);
  SecKeyAlgorithm algorithm = LXRSAAlgorithm(padding);
  if (!SecKeyIsAlgorithmSupported(key, kSecKeyOperationTypeDecrypt, algorithm)) {
    if (error != NULL) *error = LXError(@"rsa_decrypt", @"Unsupported RSA decryption algorithm");
    CFRelease(key);
    return nil;
  }

  CFErrorRef cfError = NULL;
  NSData *decryptedData = (__bridge_transfer NSData *)SecKeyCreateDecryptedData(key, algorithm, (__bridge CFDataRef)encryptedData, &cfError);
  CFRelease(key);

  if (decryptedData == nil) {
    if (error != NULL && cfError != NULL) *error = CFBridgingRelease(cfError);
    return nil;
  }

  NSString *result = [[NSString alloc] initWithData:decryptedData encoding:NSUTF8StringEncoding];
  return result ?: @"";
}

static NSString *LXAES(NSString *dataBase64, NSString *keyBase64, NSString *ivBase64, NSString *mode, CCOperation operation, NSError **error) {
  NSData *data = LXBase64Decode(dataBase64);
  NSData *key = LXBase64Decode(keyBase64);
  NSData *iv = LXBase64Decode(ivBase64);

  if (key.length == 0) {
    if (error != NULL) *error = LXError(@"aes_key", @"Missing AES key");
    return nil;
  }

  BOOL isCBC = [mode isEqualToString:@"AES/CBC/PKCS7Padding"];
  // Android uses Cipher.getInstance("AES") for this mode, which applies ECB with PKCS padding.
  // Match that behavior on iOS so encrypted requests produce the same payloads cross-platform.
  BOOL usesAndroidCompatibleECBPadding = [mode isEqualToString:@"AES"];
  CCOptions options = 0;
  if (isCBC || usesAndroidCompatibleECBPadding) options |= kCCOptionPKCS7Padding;
  if (!isCBC) options |= kCCOptionECBMode;

  char ivBuffer[kCCBlockSizeAES128] = { 0 };
  if (isCBC && iv.length > 0) {
    [iv getBytes:ivBuffer length:MIN(iv.length, sizeof(ivBuffer))];
  }

  size_t outputLength = data.length + kCCBlockSizeAES128;
  NSMutableData *output = [NSMutableData dataWithLength:outputLength];
  size_t moved = 0;

  CCCryptorStatus status = CCCrypt(
    operation,
    kCCAlgorithmAES,
    options,
    key.bytes,
    key.length,
    isCBC ? ivBuffer : NULL,
    data.bytes,
    data.length,
    output.mutableBytes,
    output.length,
    &moved
  );

  if (status != kCCSuccess) {
    if (error != NULL) *error = LXError(@"aes", [NSString stringWithFormat:@"AES operation failed: %d", status]);
    return nil;
  }

  output.length = moved;
  if (operation == kCCEncrypt) return LXBase64Encode(output);

  NSString *result = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
  return result ?: @"";
}

static NSString *LXSHA1(NSString *value) {
  NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
  unsigned char digest[CC_SHA1_DIGEST_LENGTH];
  CC_SHA1(data.bytes, (CC_LONG)data.length, digest);

  NSMutableString *hash = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
  for (NSInteger i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
    [hash appendFormat:@"%02x", digest[i]];
  }
  return hash;
}

static NSString *LXJSONString(id value) {
  if (value == nil || value == (id)kCFNull) return nil;
  if ([value isKindOfClass:[NSString class]]) return value;
  NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingFragmentsAllowed error:nil];
  if (!data) return nil;
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *LXJoinJSArguments(NSArray<JSValue *> *arguments) {
  NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:arguments.count];
  for (JSValue *value in arguments) {
    if (value.isUndefined || value.isNull) {
      [parts addObject:@"null"];
      continue;
    }
    NSString *text = value.toString;
    [parts addObject:text ?: @"null"];
  }
  return [parts componentsJoinedByString:@" "];
}

static NSArray<NSString *> *LXCacheDirectories(void) {
  NSMutableArray<NSString *> *paths = [NSMutableArray array];
  NSString *cachePath = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
  if (cachePath.length) [paths addObject:cachePath];
  NSString *tempPath = NSTemporaryDirectory();
  if (tempPath.length && ![paths containsObject:tempPath]) [paths addObject:tempPath];
  return paths;
}

static BOOL LXShouldSkipManagedCacheEntry(NSString *relativePath) {
  if (!relativePath.length) return NO;
  return [relativePath isEqualToString:@"TrackPlayer"] || [relativePath hasPrefix:@"TrackPlayer/"];
}

static unsigned long long LXDirectorySize(NSString *directoryPath) {
  if (!directoryPath.length) return 0;

  NSFileManager *fileManager = [NSFileManager defaultManager];
  BOOL isDirectory = NO;
  if (![fileManager fileExistsAtPath:directoryPath isDirectory:&isDirectory] || !isDirectory) return 0;

  unsigned long long total = 0;
  NSDirectoryEnumerator *enumerator = [fileManager enumeratorAtPath:directoryPath];
  for (NSString *itemPath in enumerator) {
    if (LXShouldSkipManagedCacheEntry(itemPath)) {
      [enumerator skipDescendants];
      continue;
    }
    NSString *fullPath = [directoryPath stringByAppendingPathComponent:itemPath];
    NSDictionary *attributes = [fileManager attributesOfItemAtPath:fullPath error:nil];
    if ([attributes[NSFileType] isEqualToString:NSFileTypeDirectory]) continue;
    total += [attributes[NSFileSize] unsignedLongLongValue];
  }
  return total;
}

static BOOL LXClearDirectoryContents(NSString *directoryPath, NSError **error) {
  if (!directoryPath.length) return YES;

  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSArray<NSString *> *contents = [fileManager contentsOfDirectoryAtPath:directoryPath error:error];
  if (contents == nil) return NO;

  for (NSString *name in contents) {
    if (LXShouldSkipManagedCacheEntry(name)) continue;
    NSString *fullPath = [directoryPath stringByAppendingPathComponent:name];
    if (![fileManager removeItemAtPath:fullPath error:error]) return NO;
  }
  return YES;
}

// 背景图模糊：与 RN 的 Image blurRadius 用完全相同的算法（Accelerate vImage 三次 box convolve ≈ 高斯），
// 保证缓存出来的图与原来每次挂载重算 blurRadius 的结果观感一致，只是「算一次、落盘复用」。
// 背景（动态背景 = 整屏封面 / 自定义背景图）是整屏大图，原先每次进入页面都要重新解码 + 模糊一遍，
// 这几十毫秒里页面只有底色（浅色主题是纯白）= 进入页面「闪一下白色」。缓存后页面首帧直接画本地图。
static UIImage *LXBlurredBackgroundImage(UIImage *inputImage, CGFloat radius) {
  // 算法移植自 RN Libraries/Image/RCTImageBlurUtils.mm 的 RCTBlurredImageWithRadius
  CGImageRef imageRef = inputImage.CGImage;
  CGFloat imageScale = inputImage.scale;
  UIImageOrientation imageOrientation = inputImage.imageOrientation;

  if (imageRef == NULL || CGImageGetWidth(imageRef) * CGImageGetHeight(imageRef) == 0) return inputImage;

  // 转成 32 位带 alpha 位图，vImage 只接受这种格式
  if (CGImageGetBitsPerPixel(imageRef) != 32 || !((CGImageGetBitmapInfo(imageRef) & kCGBitmapAlphaInfoMask))) {
    UIGraphicsImageRendererFormat *const rendererFormat = [UIGraphicsImageRendererFormat defaultFormat];
    rendererFormat.scale = inputImage.scale;
    UIGraphicsImageRenderer *const renderer = [[UIGraphicsImageRenderer alloc] initWithSize:inputImage.size
                                                                                    format:rendererFormat];
    imageRef = [renderer imageWithActions:^(UIGraphicsImageRendererContext *_Nonnull context) {
                 [inputImage drawAtPoint:CGPointZero];
               }].CGImage;
    if (imageRef == NULL) return inputImage;
  }

  vImage_Buffer buffer1, buffer2;
  buffer1.width = buffer2.width = CGImageGetWidth(imageRef);
  buffer1.height = buffer2.height = CGImageGetHeight(imageRef);
  buffer1.rowBytes = buffer2.rowBytes = CGImageGetBytesPerRow(imageRef);
  size_t bytes = buffer1.rowBytes * buffer1.height;
  buffer1.data = malloc(bytes);
  if (!buffer1.data) return inputImage;
  buffer2.data = malloc(bytes);
  if (!buffer2.data) {
    free(buffer1.data);
    return inputImage;
  }

  // 由高斯半径换算 box kernel 宽度（见 SVG spec 注释），与 RN 保持一致
  uint32_t boxSize = floor((radius * imageScale * 3 * sqrt(2 * M_PI) / 4 + 0.5) / 2);
  boxSize |= 1; // 保证为奇数

  vImage_Error tempBufferSize = vImageBoxConvolve_ARGB8888(
      &buffer1, &buffer2, NULL, 0, 0, boxSize, boxSize, NULL, kvImageGetTempBufferSize | kvImageEdgeExtend);
  if (tempBufferSize <= 0) {
    free(buffer1.data);
    free(buffer2.data);
    return inputImage;
  }
  void *tempBuffer = malloc(tempBufferSize);
  if (!tempBuffer) {
    free(buffer1.data);
    free(buffer2.data);
    return inputImage;
  }

  CFDataRef dataSource = CGDataProviderCopyData(CGImageGetDataProvider(imageRef));
  if (dataSource == NULL) {
    free(buffer1.data);
    free(buffer2.data);
    free(tempBuffer);
    return inputImage;
  }
  memcpy(buffer1.data, CFDataGetBytePtr(dataSource), bytes);
  CFRelease(dataSource);

  vImageBoxConvolve_ARGB8888(&buffer1, &buffer2, tempBuffer, 0, 0, boxSize, boxSize, NULL, kvImageEdgeExtend);
  vImageBoxConvolve_ARGB8888(&buffer2, &buffer1, tempBuffer, 0, 0, boxSize, boxSize, NULL, kvImageEdgeExtend);
  vImageBoxConvolve_ARGB8888(&buffer1, &buffer2, tempBuffer, 0, 0, boxSize, boxSize, NULL, kvImageEdgeExtend);

  free(buffer2.data);
  free(tempBuffer);

  CGContextRef ctx = CGBitmapContextCreate(buffer1.data,
                                          buffer1.width,
                                          buffer1.height,
                                          8,
                                          buffer1.rowBytes,
                                          CGImageGetColorSpace(imageRef),
                                          CGImageGetBitmapInfo(imageRef));
  if (ctx == NULL) {
    free(buffer1.data);
    return inputImage;
  }
  CGImageRef blurredRef = CGBitmapContextCreateImage(ctx);
  UIImage *outputImage = blurredRef
      ? [UIImage imageWithCGImage:blurredRef scale:imageScale orientation:imageOrientation]
      : inputImage;
  if (blurredRef) CGImageRelease(blurredRef);
  CGContextRelease(ctx);
  free(buffer1.data);
  return outputImage;
}

// 背景模糊图缓存路径：Caches/lx_bg_blur/v1_<地址哈希>_<半径>.jpg
// 半径不同视为不同图；v1 用于将来改动算法时整体失效旧缓存。
static NSString *LXBlurredBackgroundCachePath(NSString *uri, CGFloat radius) {
  unsigned long long hash = 1469598103934665603ULL; // FNV-1a 64
  NSUInteger length = uri.length;
  for (NSUInteger i = 0; i < length; i++) {
    unsigned int ch = (unsigned int)[uri characterAtIndex:i];
    hash ^= (unsigned long long)(ch & 0xFF);
    hash *= 1099511628211ULL;
    hash ^= (unsigned long long)((ch >> 8) & 0xFF);
    hash *= 1099511628211ULL;
  }
  NSString *name = [NSString stringWithFormat:@"v1_%016llx_%d.jpg", hash, (int)lround(radius)];
  NSString *cacheRoot = LXCacheDirectories().firstObject;
  if (cacheRoot.length == 0) return nil;
  NSString *dir = [cacheRoot stringByAppendingPathComponent:@"lx_bg_blur"];
  [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
  return [dir stringByAppendingPathComponent:name];
}

// 背景模糊图「平均色」文件路径：与模糊图同名，后缀换成 .color（内容是 #RRGGBB 文本，几十字节）。
// 用于 JS 侧的 push 转场背景色与页面首帧底色：转场期间页面内容还没画出来，原生容器只有一块纯色，
// 浅色主题的 c-content-background 是纯白，与「整屏模糊封面」的实际背景形成明显色差 = 转场闪白。
// 用该图的平均色代替纯色后，转场底色与目的页背景接近，观感上不再有白色块跳动。
static NSString *LXBlurredBackgroundColorPath(NSString *blurredPath) {
  if (blurredPath.length == 0) return nil;
  return [[blurredPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"color"];
}

// 计算图片平均色，返回 #RRGGBB；无法计算时返回 nil。
// 做法：把整图直接画进 1x1 的 8bit RGBA 位图上下文，Core Graphics 会插值下采样，
// 读出的那一个像素即为整图平均色（模糊图本身是整屏大图，一次绘制约几毫秒）。
static NSString *LXAverageColorHexOfImage(UIImage *image) {
  CGImageRef imageRef = image.CGImage;
  if (imageRef == NULL) return nil;
  CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
  if (colorSpace == NULL) return nil;
  unsigned char pixel[4] = {0, 0, 0, 0};
  CGContextRef ctx = CGBitmapContextCreate(pixel, 1, 1, 8, 4, colorSpace,
                                           kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
  CGColorSpaceRelease(colorSpace);
  if (ctx == NULL) return nil;
  CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
  CGContextDrawImage(ctx, CGRectMake(0, 0, 1, 1), imageRef);
  CGContextRelease(ctx);
  // 显式转 unsigned int：变参提升下若直接传 unsigned char 会与 %X 的类型不匹配（-Wformat）
  return [NSString stringWithFormat:@"#%02X%02X%02X",
                                    (unsigned int)pixel[0], (unsigned int)pixel[1], (unsigned int)pixel[2]];
}

// 控制背景模糊图缓存的规模：只保留最近生成的几张，其余按修改时间最旧优先删除。
// 背景图随歌曲变化，一张约 1MB；而「缓存上限」默认是「不限制」，若无节制落盘会持续占用空间。
static void LXTrimBlurredBackgroundCache(NSString *cachePath, NSUInteger keepCount) {
  NSString *dir = [cachePath stringByDeletingLastPathComponent];
  if (dir.length == 0) return;
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSArray<NSString *> *names = [fileManager contentsOfDirectoryAtPath:dir error:nil];
  if (names.count <= keepCount) return;

  NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
  for (NSString *name in names) {
    if (![name hasPrefix:@"v1_"] || ![name hasSuffix:@".jpg"]) continue;
    NSString *fullPath = [dir stringByAppendingPathComponent:name];
    NSDictionary *attributes = [fileManager attributesOfItemAtPath:fullPath error:nil];
    if (attributes == nil) continue;
    [files addObject:@{
      @"path": fullPath,
      @"date": attributes[NSFileModificationDate] ?: [NSDate distantPast],
    }];
  }
  if (files.count <= keepCount) return;

  [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
    return [b[@"date"] compare:a[@"date"]]; // 新 → 旧
  }];
  for (NSUInteger i = keepCount; i < files.count; i++) {
    NSString *expiredPath = files[i][@"path"];
    [fileManager removeItemAtPath:expiredPath error:nil];
    // 平均色文件与该模糊图同生共死：一并删除，避免留下孤儿文件
    NSString *expiredColorPath = LXBlurredBackgroundColorPath(expiredPath);
    if (expiredColorPath.length > 0) [fileManager removeItemAtPath:expiredColorPath error:nil];
  }
}

static NSURLSessionDataTask *LXNowPlayingArtworkTask = nil;
static NSMutableDictionary *LXNowPlayingInfoCache = nil;
static NSString *LXNowPlayingArtworkPath = nil;
static NSUInteger LXNowPlayingArtworkRequestId = 0;
// 【第 67 轮】锁屏 / 灵动岛封面的失败重试账本。
//   · LXNowPlayingArtworkRetryPath = 正在按退避重试的那个封面 URL（nil = 没有待重试的封面）
//   · LXNowPlayingArtworkAttempt   = 同一路径的连续失败次数，退避台阶由
//     LXR67NowPlayingArtworkRetryDelay 折算（3s→6s→…→60s 封顶）
// 为什么非有不可：用户第 67 轮报「网络不太好时封面没加载出来，换回好网络后封面再也不会
// 自动加载了」。原生这条链路原本**没有任何重试**，而且下载失败时还不清「在途请求」账本
// —— 一个已结束的 task 对象非 nil，入口去重门（`hasArtwork || task != nil`）就永久焊死，
// 同一个封面 URL 此后一律被挡（详见 LXSetNowPlayingArtwork 的完成回调注释）。
static NSString *LXNowPlayingArtworkRetryPath = nil;
static NSInteger LXNowPlayingArtworkAttempt = 0;
static MPNowPlayingPlaybackState LXNowPlayingState = MPNowPlayingPlaybackStateStopped;
// 【第 119 轮·追加】当前卡片的歌曲 id（JS 随元数据透传，不进系统 info）。
// 换歌判定只认 id：标题是展示字符串（歌手缺失时「名称 - Unknow」与「名称」两种格式），
// 拿标题猜换歌会把同一首的歌词时间轴误清，首行随即消失。
static NSString *LXNowPlayingMusicId = nil;
static BOOL LXIsReceivingRemoteControlEvents = NO;
static NSString * const LXTrackPlayerLifecycleNotificationName = @"LXTrackPlayerLifecycle";
static id LXTrackPlayerLifecycleObserver = nil;
static id LXNowPlayingApplicationObserver = nil;
// 【第 188 轮】锁屏/切后台时把原生歌词钟降频（前台 20Hz / 后台 10Hz）。
static id LXNowPlayingResignObserver = nil;
// 【第 23 轮】屏幕亮度观察者（锁屏卡片歌词时钟的「亮度证据」熄屏门，见文件后部时钟区块）
static id LXScreenBrightnessObserver = nil;
static NSString * const LXRemoteCommandNotificationName = @"LXRemoteCommand";
// 【第 49 轮·幂等自愈安装（2026-10-10）】装到 MPRemoteCommandCenter 上的六个 target 的 token。
// 第 20~48 轮这里是一个一次性守卫（BOOL，装上就再也不管）；两个事实合起来会让通路永久死亡：
//   · RNTP 的 SwiftAudioEx 会重配同一批共享命令的 target（社区实现里常见做法是
//     removeTarget:nil 清空再挂自己的）——它不认识本工程的 token，也没义务保留；
//   · 一旦被清掉，一次性守卫又让本工程**永不重装** ⇒ 'remote-command' 通知链永久静默。
// 这正是用户第 43~49 轮反复报的「前几次能点，用一段时间后按键彻底没反应」的形状：
// 第 49 轮用户环境 iOS 18.4 / iPhone 16 Pro Max。
// 守卫因此换成「每次同步都幂等地确认自己那一份还在」：先只删**自己上一轮的 token**
//（token 精确删除；绝不用 removeTarget:nil —— 那会把 RNTP 的 target 一起抹掉，等于亲手
// 打死另一条通路），再重挂六块。iOS 会把命令投递给**所有** target，重装不会顶掉 RNTP 的
// 那一份；两条通路同时投递的重复命令由 JS 侧漏斗（src/plugins/player/service.ts 的
// dispatchRemoteCommand）窗口去重兜住。重装本身很轻（六个空 target 的摘除与重挂），
// 且 LXSyncRemoteCommandAvailability 只在主线程跑，不会与命令投递交错。
static id LXRemoteCommandTargetTokens[6] = { nil, nil, nil, nil, nil, nil };
// 本工程自己的 handler 正在执行时为 YES：此间跳过一次重装（removeTarget 掉此刻正在跑的
// 那个 target 是未定义行为）。下一次发布（≤1s 内的状态同步）就会补上，不会漏装。
static BOOL LXInsideRemoteCommandHandler = NO;
static void LXBeginReceivingRemoteControlEvents(void);
// 歌词行时钟：锚点刷新 / 清行（定义在文件后部歌词驱动区块，此处前置声明）
static void LXRefreshNowPlayingLyricAnchor(void);
static void LXClearNowPlayingLyricLines(void);
static void LXReanchorNowPlayingLyric(double elapsedMs, double snapshotAtMs, double ageMs);
static void LXNowPlayingLyricStep(void);
static void LXStartNowPlayingLyricTimer(void);
static void LXUpdateNowPlayingLyricTickRate(void);
static void LXSyncNowPlayingLyricTimer(void);
// PagerView 持续激活扫描（定义在文件后部 Phone Scene 区块；UtilsModule 直通）
static void LXPagerHealTick(void);
static void LXPagerHealOneView(UIView *view);
static UIView *LXPagerFindPagerView(UIView *view);
static NSArray *LXPagerControllers(UIView *pager);
// 【第 23 轮】亮度证据记录（定义在文件后部时钟区块；亮度观察者 / 回前台两处调用）
static void LXRememberScreenBrightness(void);
static void LXQueueNowPlayingLyricRedraw(void);
static void LXForceNowPlayingCardRepaint(void);
// 【第 50 轮】卡片歌词区「状态文案覆盖」与「逐行快速通路」（定义在文件后部歌词驱动区块）。
// 状态文案：非空 = 歌词区显示「歌曲链接获取中 / 歌曲加载中 / 缓存中…」（优先于时间轴行），
// 空 = 撤销覆盖并立即把当前行仲裁回来；逐行快速通路：JS 逐行钩子（与详情页大歌词同一个
// onLyricPlay 事件）把当前行直接写进歌词区，取消换行延迟。
static NSString *LXNowPlayingStatusText = nil;
static void LXSetNowPlayingStatusText(NSString *text);
static void LXSetNowPlayingCurrentLine(NSString *text);
// 锁屏/蓝牙歌词显示位置：NO = 歌手处（artist，默认）；YES = 歌名处（title，上方歌词下方演唱者）
static BOOL LXNowPlayingLyricInTitle = NO;
static NSString *LXNowPlayingLyricFieldKey(void) {
  return LXNowPlayingLyricInTitle ? MPMediaItemPropertyTitle : MPMediaItemPropertyArtist;
}
// 【第 45 轮】前置声明：遥控命令处理器（LXHandleRemoteCommandEvent，定义在本文件前面）
// 的「按下即对表」要调用它，而它的定义在更下面（唯一写入口，见 LXApplyNowPlayingInfo）。
static void LXApplyNowPlayingInfo(void);
static NSObject *LXLyricLock(void);
// 播放位置事件（原生 4Hz 外推位置广播给 JS，驱动进度条等 UI，替代 JS 侧桥接轮询）
static NSNotificationName const LXPlayerPositionNotificationName = @"LXPlayerPosition";
// 【第 125 轮】最后 10 秒预取触发（原生 → JS，每首一次）。JS 的 playProgressChanged
// 只在 App active 时发布（锁屏 / 灵动岛 / 后台都没有进度拍），预取在那些场景整条失联；
// 这条事件由原生歌词时钟跨过门槛时发，与前后台无关。
static NSNotificationName const LXPlayerPreloadNextNotificationName = @"LXPreloadNext";
// 时钟冻结标志：RNTP state 事件报告 loading/暂停等非播放态时置 YES——网络流
// 微缓冲会让音频走走停停，墙钟外推持续超前（表现为控制中心歌词"同步一句、
// 停一会、隔几句又同步"）；冻结在最后已知位置才能与音频保持一致。
// 定义在文件前部：生命周期通知处理器（歌词驱动区块之前）即需读写。
static BOOL LXNowPlayingClockHold = NO;
// 【第 188 轮】起播冻结：JS 在引擎**确认出声前**发布的元数据/状态速率是 0。
// 它与普通 state 事件的 hold 分开存，避免后续一次「Playing」状态发布把起播冻结清掉
// （那会让原生时钟在取链/缓冲期按墙钟外推，锁屏时间先跑到 0:05 再回退）。
// 只有正速率发布（= JS 已确认在播）才把它清掉。
static BOOL LXNowPlayingStartupHold = NO;
// 【第 58 轮第 4 条】Now Playing 抑制闸门。勾选「与其他应用同时播放」时期望**当场撤下**锁屏 /
// 灵动岛的媒体卡（用户原话「勾选上『与其他应用同时播放』选项……立即取消锁屏和灵动岛界面，
// 取消勾选后再次播放音乐，继续占用锁屏和灵动岛界面」）。闸门落在唯一的发布出口
// LXApplyNowPlayingInfo 里：只把「对外发布」这一步拦成空卡片 + Stopped，缓存 / 播放态变量 /
// 歌词时钟 / 六个命令的 enabled 全部照旧维护 —— 第 56 轮之后 JS 侧的切换路径本来就会补一次
// 元数据发布（updateMetaData），取消勾选时闸门一放，下一次发布就把卡片原样装回去。
// 为什么不走 JS 的 clearNowPlayingInfo：它会清缓存、停 20Hz 歌词时钟，而
// LXNowPlayingLyricStep 是本机「前台位置事件 → JS 进度条」的唯一驱动源，播放中撤卡会把
// 进度条一起冻住。定义必须在本文件首个使用点（LXApplyNowPlayingInfo，见下）之前，也不能
// 复用 LXPlayWithOthersEnabled —— 那个定义在后面（setPlayWithOthers 一带），.mm 按 C++
// 规则编译，不给「先用后定义」。
static BOOL LXSuppressNowPlayingCard = NO;
// JS 发布元数据/播放态时 elapsedTime 对应的原生时钟戳（CACurrentMediaTime 毫秒，
// 由 JS 透传 elapsedTimeSnapshotAt / elapsedTimeAgeMs 换算，见
// LXResolveElapsedSnapshotAtMs）。0 = 无戳（退回「锚点钉在现在」的旧行为）。
// 修「灵动岛/控制中心歌词恒定慢半拍」：JS 回传的位置是「过去时刻」的快照，
// 旧逻辑把快照位置钉在「现在」→ 歌词时钟回拨一个桥接往返（~100-300ms），
// 每秒校准/每次换行都回拨一次 → 恒定滞后。带戳回放后外推与真实播放对齐。
static double LXNowPlayingElapsedSnapshotAtMs = 0;
// 快照戳/年龄 → 原生时钟戳（CACurrentMediaTime 毫秒）。snapshotAt 优先（精确）；
// ageMs（JS Date.now 往返年龄）换算为「now − 年龄」的等价戳；都无 → 0。
static double LXResolveElapsedSnapshotAtMs(NSDictionary *payload, double nowMs);
static void LXEndReceivingRemoteControlEvents(void);

static void LXPostRemoteCommandNotification(NSString *command, NSDictionary *extra) {
  NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithDictionary:extra ?: @{}];
  if (command.length) userInfo[@"command"] = command;
  [[NSNotificationCenter defaultCenter] postNotificationName:LXRemoteCommandNotificationName object:nil userInfo:userInfo];
}

// 【第 48 轮】遥控命令处理器回到「只发通知」，与参考工程
// lx-music-mobile-ios-adaptation 1:1（它的处理器只有 LXPostRemoteCommandNotification
// 一句 + return Success，全文件没有任何会话操作的辅助函数）。
//
// 第 43 轮曾在这里加过「播放 / 合并键按下即抢回音频会话」
// （static void LXActivateAudioSessionForRemotePlay，本轮删除）：那是因为本工程的
// pause 会主动 setActive:NO 让出会话（第 16 轮第 9 条），让出之后必须有人把会话夺回来，
// 否则卡片永远停在 ▶（第 43/44/45 轮的「点一次就不能再点」「用一会儿就点不动」）。
//
// 本轮用户原话：「锁屏界面和灵动岛界面还是不行，无法点击控制，无法拖动进度条调节播放
// 时间，需要修复，请参考 lx-music-mobile-ios-adaptation 项目，这个项目的锁屏界面和
// 灵动岛界面都可以控制，如果还是不行就一比一复制它的」。
//
// 病根按这条授权从源头拔掉了（见 LXStreamingFlacPlayer 的 pause：不再让出会话），
// 这个补丁于是失去意义：会话常驻时 setActive:YES 是空操作，白搭一次主线程往返；
// 更关键的是它只覆盖 play / toggle 两个键 —— 用户这一轮点名的「拖动进度条」
// 以及上一首 / 下一首压根不在它的保护范围里。删掉它，处理器与参考工程对齐：
// 发通知 → JS 执行动作 → JS 按真实结果重新发布状态。
//
// 第 45 轮的「按下即对表」(LXApplyNowPlayingInfo) 保留：它只把缓存按**当前**播放态
// 重写一遍显示层（不改播放态、不写速率、不碰会话），按下任何一键都把卡片拉回与
// 播放态同源，代价是一次字典拷贝；与「抢会话」无关，不违背 1:1 的对齐目标
//（参考工程没有「点不动」的症状，是因为它压根没有过会话让出）。
static MPRemoteCommandHandlerStatus LXHandleRemoteCommandEvent(NSString *command) {
  // 【第 45 轮】按下即对表。用户原话（第 45 轮第 1 条）：「还是一样，锁屏和灵动岛界面
  // 上一首、下一首、播放/暂停按钮点击无反应」。第 43/44 轮已把「显示态 = 启停态」收口到
  // 唯一写入口（LXApplyNowPlayingInfo）的主线程闸门；但外界仍有两个本工程控制之外的写入者
  // 可以把卡片拉离正轨：
  //   · RNTP 在 iOS 上仍会按 updateOptions 的 capabilities 配置原生遥控命令
  //     （src/plugins/player/utils.ts 的 defaultUpdateOptions 在 iOS 分支照传 capabilities，
  //      src/plugins/player/index.ts 的 initial/reloadConfig 都会走一次）
  //   · 系统侧在后台 / 会话仲裁 / 控制中心展开时改写或丢弃媒体会话
  //     （本文件 DidBecomeActive 观察者的注释记过 iOS 27 Beta 的这条行为）
  // 一旦分叉，用户点的那个键就会被 enabled = NO 静默吞掉，而此刻**没有任何周期性重发**
  // 去纠正它：第 43 轮已按参考工程删掉 1s 看门狗，熄屏 / 非播放时歌词时钟也不在跑。
  // 这一句让每一次**被投递到**的按键都成为一次全量对表：把缓存里的最新状态按当前播放态
  // 重新写一遍 info（速率第 44 轮归一）/ playbackState / 六个 enabled。上一首、下一首、
  // 拖动进度三个命令在任何播放态下都是 enabled = YES（见 LXSyncRemoteCommandAvailability）
  // ——用户点它们任意一次，显示层与启停层就回到与播放态同源；随后 JS 按通知执行的动作
  // 会在新状态上再发布一次（后写的仍是动作结果，这一句只纠正显示层，不改变播放）。
  // 放在 LXPostRemoteCommandNotification 之前：先把卡片纠正过来，再让动作发生。
  // 只对「按键」做，不碰 seek（拖动进度条会以极高频连续投递事件，逐条全量重发没有意义）。
  // 【第 49 轮】执行期间置位 LXInsideRemoteCommandHandler：上面的 LXApplyNowPlayingInfo → ... →
  // LXSyncRemoteCommandAvailability → LXInstallRemoteCommandHandlers 这条链会走到幂等重装，
  // 必须跳过 —— 不能把此刻正在跑的这个 target 从命令上摘下来。
  LXInsideRemoteCommandHandler = YES;
  LXApplyNowPlayingInfo();
  LXPostRemoteCommandNotification(command, nil);
  LXInsideRemoteCommandHandler = NO;
  return MPRemoteCommandHandlerStatusSuccess;
}

static MPRemoteCommandHandlerStatus LXHandleRemoteChangePlaybackPositionEvent(MPChangePlaybackPositionCommandEvent *event) {
  // 【第 49 轮】同 LXHandleRemoteCommandEvent：执行期间不许重装（本函数虽不再调
  // LXApplyNowPlayingInfo，但下面一行会同步走到 JS，往后再有 native → apply 的调用时
  // 这个标记同样兜住；置位/复位成对，任何路径都不会把它留在 YES）。
  LXInsideRemoteCommandHandler = YES;
  // 【第 89 轮·回退】第 88 轮在这里把落点从末尾回收 1 秒 —— **用户现场判为更糟**：落点贴着
  // 结束点（拖到右端就等于「最后一秒」），而「落盘记录的也是这个位置」，于是杀 App 再进来
  // 进度条停在最后一秒、歌其实没播完。这里恢复原样（落点 = 用户拖到哪就是哪）。
  // 「拖完自动跳歌」改在 JS 侧按「seek 之后的窗口内不吃 ended」处理。
  LXPostRemoteCommandNotification(@"seek", @{
    @"position": @(event.positionTime),
  });
  LXInsideRemoteCommandHandler = NO;
  return MPRemoteCommandHandlerStatusSuccess;
}

static NSMutableDictionary *LXNowPlayingMutableInfo(void) {
  if (LXNowPlayingInfoCache == nil) LXNowPlayingInfoCache = [NSMutableDictionary dictionary];
  return LXNowPlayingInfoCache;
}

static void LXInstallRemoteCommandHandlers(void) {
  // 【第 49 轮·幂等自愈安装（2026-10-10）】不再是「装上就走」的一次性安装：每次调用都
  // 先摘掉自己上一轮装的那六个 target（token 精确删除），再重挂一遍。说明见
  // LXRemoteCommandTargetTokens 处的长注释 —— 目的只有一个：哪怕 RNTP 的
  // SwiftAudioEx 在某次重配里把共享命令的 target 清了，本工程的通路也会在下一次同步
  // （≤1s）自愈回位，而不是像一次性守卫那样永久死亡。
  // 正在执行本工程 handler 时跳过（不能摘掉此刻正在跑的那个 target）。
  if (LXInsideRemoteCommandHandler) return;

  MPRemoteCommandCenter *commandCenter = [MPRemoteCommandCenter sharedCommandCenter];
  // 摘自己上一轮的那六个。绝不能写 removeTarget:nil —— 那会连 RNTP 的 target 一起清掉，
  // 等于亲手把另一条通路打死（而「另一条通路」正是参考工程锁屏可用的承载者）。
  if (LXRemoteCommandTargetTokens[0] != nil) {
    [commandCenter.playCommand removeTarget:LXRemoteCommandTargetTokens[0]];
    LXRemoteCommandTargetTokens[0] = nil;
  }
  if (LXRemoteCommandTargetTokens[1] != nil) {
    [commandCenter.pauseCommand removeTarget:LXRemoteCommandTargetTokens[1]];
    LXRemoteCommandTargetTokens[1] = nil;
  }
  if (LXRemoteCommandTargetTokens[2] != nil) {
    [commandCenter.togglePlayPauseCommand removeTarget:LXRemoteCommandTargetTokens[2]];
    LXRemoteCommandTargetTokens[2] = nil;
  }
  if (LXRemoteCommandTargetTokens[3] != nil) {
    [commandCenter.nextTrackCommand removeTarget:LXRemoteCommandTargetTokens[3]];
    LXRemoteCommandTargetTokens[3] = nil;
  }
  if (LXRemoteCommandTargetTokens[4] != nil) {
    [commandCenter.previousTrackCommand removeTarget:LXRemoteCommandTargetTokens[4]];
    LXRemoteCommandTargetTokens[4] = nil;
  }
  if (LXRemoteCommandTargetTokens[5] != nil) {
    [commandCenter.changePlaybackPositionCommand removeTarget:LXRemoteCommandTargetTokens[5]];
    LXRemoteCommandTargetTokens[5] = nil;
  }

  LXRemoteCommandTargetTokens[0] = [commandCenter.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent * _Nonnull event) {
    return LXHandleRemoteCommandEvent(@"play");
  }];
  LXRemoteCommandTargetTokens[1] = [commandCenter.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent * _Nonnull event) {
    return LXHandleRemoteCommandEvent(@"pause");
  }];
  LXRemoteCommandTargetTokens[2] = [commandCenter.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent * _Nonnull event) {
    return LXHandleRemoteCommandEvent(@"toggle");
  }];
  LXRemoteCommandTargetTokens[3] = [commandCenter.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent * _Nonnull event) {
    return LXHandleRemoteCommandEvent(@"next");
  }];
  LXRemoteCommandTargetTokens[4] = [commandCenter.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent * _Nonnull event) {
    return LXHandleRemoteCommandEvent(@"previous");
  }];
  LXRemoteCommandTargetTokens[5] = [commandCenter.changePlaybackPositionCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent * _Nonnull event) {
    if (![event isKindOfClass:[MPChangePlaybackPositionCommandEvent class]]) return MPRemoteCommandHandlerStatusCommandFailed;
    return LXHandleRemoteChangePlaybackPositionEvent((MPChangePlaybackPositionCommandEvent *)event);
  }];
}

// 【第 262 轮】自愈重装的节拍：1Hz 心跳每拍都 removeTarget×6 + addTargetWithHandler×6
// （六次 block 分配）纯属稳态开销。保留自愈、但最多 2s 重装一次 —— 通路被 RNTP 意外
// 清掉时最坏 2s 内恢复，不再每秒重建。enabled 的写入仍是每拍（显示态/启停态同源不变）。
static double LXLastRemoteCommandInstallAtMs = -1.0e9;

static void LXSyncRemoteCommandAvailability(void) {
  // 【第 49 轮】幂等重装一次（自愈）：见 LXRemoteCommandTargetTokens 的说明 ——
  // 只摘自己上一轮的 token 再重挂，不碰 RNTP 的那一份；没有一次性守卫会把通路锁死。
  // 【第 262 轮】节拍从「每次 apply 都重装」放宽到 2s 一次：通路被 RNTP 意外清掉时
  // 最坏 2s 内自愈，稳态不再每秒 6 次 removeTarget + 6 次 addTarget（六次 block 分配）。
  double installNowMs = CACurrentMediaTime() * 1000.0;
  if (installNowMs - LXLastRemoteCommandInstallAtMs >= 2000.0) {
    LXInstallRemoteCommandHandlers();
    LXLastRemoteCommandInstallAtMs = installNowMs;
  }

  MPRemoteCommandCenter *commandCenter = [MPRemoteCommandCenter sharedCommandCenter];
  // 【第 60 轮第 2 条】抑制期（勾选「与其他应用同时播放」）里 Now Playing 缓存**照旧维护**
  // ——拦截的只是「发布」那一步，字典本身在，于是这一句原样为真 ⇒ 六个命令全开、卡片上的
  // ⏮ ⏸ ⏭ 与进度条整条留在锁屏 / 灵动岛上，用户第 60 轮图二抓到的就是这张「漏网的卡」，
  // 原话「目前锁屏界面还是未完全取消」。
  // 按本函数既有的「显示态与启停态同源」口径，抑制期要连**可用性**一起收：把抑制闸门折进
  // 判据，直接走下面「无信息」那一支（六命令全 NO + LXEndReceivingRemoteControlEvents）
  // ⇒ 锁屏 / 灵动岛的整卡（按钮、进度条、封面块）一并消失。取消勾选后，下一次
  // LXApplyNowPlayingInfo 发布就会回到「有卡」分支（setPlayWithOthers /
  // applyPlayWithOthersNow 两条桥都会当场重发一次，见它们的第 58/56 轮注释）。
  // 顺序契约：判据里抑制闸门在前 —— sim-r60-nowplaying-suppress-card 按这个字面量做搬迁。
  BOOL hasInfo = !LXSuppressNowPlayingCard && LXNowPlayingInfoCache.count > 0;

  if (!hasInfo) {
    commandCenter.playCommand.enabled = NO;
    commandCenter.pauseCommand.enabled = NO;
    commandCenter.togglePlayPauseCommand.enabled = NO;
    commandCenter.nextTrackCommand.enabled = NO;
    commandCenter.previousTrackCommand.enabled = NO;
    commandCenter.changePlaybackPositionCommand.enabled = NO;
    LXEndReceivingRemoteControlEvents();
    return;
  }


  // 【第 36 轮第 5 条】判据 1:1 照抄参考工程 lx-music-mobile-ios-adaptation
  // （它的锁屏 / 灵动岛按钮在本机型上是好用的，本工程不是），用户原话
  // 「请参考 lx-music-mobile-ios-adaptation 项目，恢复按钮功能」。
  //
  // 参考工程的做法：**显示的播放态与命令的启停同源**——两者都读 LXNowPlayingState。
  //   播放中（isPlaying）：显示「⏸」+ pauseCommand 可用、playCommand 关；
  //   暂停/停止：显示「▶」+ playCommand 可用、pauseCommand 关；
  //   合并按钮 togglePlayPauseCommand 一律 **NO**（参考工程就是 NO：它一旦与
  //   play/pause 同时启用，iOS 17/18 对这个合并按钮的投递归属会变得不确定）；
  //   上一首 / 下一首 / 拖动进度一律 **YES**（与播放态无关）。
  // 系统只会按「显示出来的那个按钮」投递对应的命令，而显示的按钮由 playbackState 决定
  // —— 所以只要「显示的态」和「启停的态」是同一个变量，就永远不会出现「按钮在、点了没反应」。
  //
  // 第 35 轮这里曾是「六个一律 YES（把判据收敛成『有没有歌曲信息』）」，方向错了：
  // 上面那条「显示态 / 启停态同源」才是参考工程可用的原因；而「一律 YES」既不改变
  // 系统按显示态投递命令的规则，也没能修好点击无反应（用户第 36 轮原样复现）。
  //
  // 配套（同一轮）：① 两处**故意把 playbackState 切成相反值**的「强制重绘」已删除
  // （LXForceNowPlayingCardRepaint / LXApplyNowPlayingArtwork）——只要还会说谎，
  // 「同源」就不成立。
  // 【第 43 轮】原配套 ②「1s 重申的可用性看门狗」已**整条删除**（声明 / 安装时的
  // 调用 / 定义三处全无），理由：
  //   · 它只重写六个 enabled，**不**重发 nowPlayingInfo / playbackState。一旦显示态
  //     落在后面（状态变量已改、apply 因故没发），它就把「卡片上显示 ⏸ 而 pauseCommand
  //     已被关掉」这类显示态/启停态分叉**钉死**，用户随后的点击被 enabled = NO 静默吞掉
  //     —— 正是用户报的「点击一次后不能点击第二次」；
  //   · 参考工程 lx-music-mobile-ios-adaptation 没有看门狗，它的模型是「状态变化时写
  //     一次，显示态与启停态同源同刻」——本轮 1:1 回到这个模型；
  //   · 顺带去掉一个 1s 周期的后台唤醒（用户第 42 轮就在要求降耗电）。
  // 真正致命的跨线程写入由 LXApplyNowPlayingInfo() 的主线程闸门收口（见其长注释），
  // 不需要再用每秒轮询去「纠正」任何东西。
  BOOL isPlaying = LXNowPlayingState == MPNowPlayingPlaybackStatePlaying;
  commandCenter.playCommand.enabled = !isPlaying;
  commandCenter.pauseCommand.enabled = isPlaying;
  commandCenter.togglePlayPauseCommand.enabled = NO;
  commandCenter.nextTrackCommand.enabled = YES;
  commandCenter.previousTrackCommand.enabled = YES;
  commandCenter.changePlaybackPositionCommand.enabled = YES;
  LXBeginReceivingRemoteControlEvents();
}

// 【第 43 轮】这里原本是第 36 轮加的「可用性重申看门狗」（1s 周期的 dispatch source，
// 每拍调一次 LXSyncRemoteCommandAvailability）。整条已删除，删除理由见
// LXSyncRemoteCommandAvailability() 上的第 43 轮注释（摘要：它只重写 enabled、
// 不重发显示态 ⇒ 把显示态/启停态的分叉钉死，正是「点击一次后不能点击第二次」；
// 参考工程没有它；顺带去一个 1s 后台唤醒）。

// 【第 43 轮】Now Playing 的唯一写入口，**一律在主线程执行**。
//
// 用户原话（第 43 轮）：「锁屏界面和灵动岛播放器界面，前几次点击播放/暂停和上一首、
// 下一首还可以操作，用了一段时间后就不行了，而且点击一次后不能点击第二次，
// 请一比一使用 lx-music-mobile-ios-adaptation 项目中的锁屏界面和灵动岛播放器界面
// 代码，修复这些问题。」
//
// 参考工程 lx-music-mobile-ios-adaptation 这条链路上**每一次**写入都在主线程
// （NowPlayingModule 每个方法都 dispatch 主队列 → LXSetNowPlayingInfo /
// LXSetNowPlayingPlaybackState → LXApplyNowPlayingInfo → 命令 enabled），而且它
// 没有歌词时钟、没有可用性看门狗、从不把 nowPlayingInfo 置空 —— 它的锁屏 / 灵动岛
// 按钮在本机型上是好用的。
//
// 本工程多了一条跑在专用串行队列（com.lxmusic.nowplaying.lyric）上的 20Hz 歌词时钟：
// 换行时 LXNowPlayingLyricStep 直接经本函数**跨线程**改写 MPRemoteCommandCenter 的
// enabled 与 MPNowPlayingInfoCenter 的 nowPlayingInfo / playbackState。这两个对象都是
// 主线程亲和的，后台线程改写属于未定义行为：系统内部的遥控命令状态机
// （「卡片上显示的按钮」↔「会投递哪条命令」的对应关系）会逐次累积地失步，表现正是
// 用户报的「点几次还行、播一会儿就全都不灵」「点一次之后再点就没反应」，
// 而且原生侧不留任何异常（不崩溃、不打日志），单线程复现不出来。
//
// 修法：非主线程一律 marshal 回主队列再写 —— 与参考工程同源（主线程 + 状态变化时写一次）。
// 锁照旧持有：缓存 LXNowPlayingInfoCache 仍由歌词时钟线程写，读侧必须与它互斥；
// @synchronized 可重入，主线程内已持锁的嵌套调用（LXSetNowPlayingInfo 等）不受影响。
static void LXApplyNowPlayingInfo(void) {
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      LXApplyNowPlayingInfo();
    });
    return;
  }
  @synchronized (LXLyricLock()) {
    MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];

    // 【第 44 轮】发布前把「速率」钉在播放态上。
    // 现场（用户第 44 轮的锁屏截图）：卡片显示 ▶ 并且那个 ▶ 是**灰的**，点了一点反应都没有。
    //   · 卡片上显示 ▶ 还是 ⏸，系统看的是这条 info 里的 PlaybackRate（0 = 没在播），
    //     进度条也按它外推（截图里进度冻结在 0:10、右侧 -3:16 不再走，就是 rate 被写成了 0）；
    //   · 六个命令的 enabled，看的是 LXNowPlayingState（唯一写入口下面 LXSyncRemoteCommandAvailability
    //     刚同步过）。iOS 对 enabled = NO 的命令**不投递**。
    //   ⇒ 一旦「info 里的速率」与「LXNowPlayingState」分叉，就会出现「卡片画着 ▶（用户以为能按）
    //     而 playCommand 已被关掉」的灰按钮，点击凭空消失；反过来（非播放态却带着正速率）
    //     会画出 ⏸ 而 pauseCommand 是关的，同样点不动。
    //   这条速率在三个写者之间漏过：播放态发布（LXSetNowPlayingPlaybackState）/
    //   元数据发布（LXSetNowPlayingInfo 里 JS 传的 playbackRate，取值是 JS 的 playerState.isPlay）/
    //   歌词步进兜底（LXNowPlayingLyricStep 内）。只要有一次元数据发布带着「JS 认为没在播」的 0
    //   落进缓存（换歌 / 起播瞬间 JS 的 isPlay 还没翻过来就会发生），缓存速率就与原生播放态分叉。
    //   修法与第 43 轮同一原则（显示态与启停态必须同源同刻）：谁先谁后都不影响 ——
    //   发布前的最后一刻按 LXNowPlayingState 归一，与下面的 playbackState / enabled 同源：
    //     播放中 ⇒ 速率必须 > 0（已有正速率 = 倍速，原样保留；只有 0 / 缺失才补 1）；
    //     非播放 ⇒ 速率必须为 0（只纠正非 0 的冲突值，不新增键）。
    if (LXNowPlayingInfoCache.count) {
      NSNumber *cachedRate = [LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] isKindOfClass:[NSNumber class]]
        ? LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate]
        : nil;
      if (LXNowPlayingState == MPNowPlayingPlaybackStatePlaying) {
        if (cachedRate == nil || cachedRate.doubleValue <= 0) {
          LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = @1;
        }
      } else if (cachedRate != nil && cachedRate.doubleValue != 0) {
        LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = @0;
      }
    }

    // 【第 58 轮第 4 条】混音抑制：勾选「与其他应用同时播放」期间不对外发布卡片 ——
    // 这一条按「缓存为空」处理（信息置空），锁屏 / 灵动岛的媒体卡当场撤下（第 33 轮实测过
    // 这条机制本身有效：置空后锁屏与灵动岛一起消失）。
    // 为什么折进这一个三元式、而不另起一段早退：本文件的两条硬约束 ——「center.nowPlayingInfo
    // 赋值恰一处」「LXSyncRemoteCommandAvailability() 恰一处」，以及「不许出现整条信息置空的
    // 独立语句」（那形状被防的是换封面链路的会话拆除，见 sim-remote-command-lockscreen-tap）。
    // 只挡「发布」这一步：缓存、LXNowPlayingState、歌词时钟、命令的 enabled 全部照旧维护
    //（下面的可用性同步仍按缓存判断），所以播放中的进度不冻、取消勾选后下一次元数据发布就把
    // 卡片原样装回来 —— 这正是用户要的「取消勾选后继续占用锁屏和灵动岛界面」。
    // 【第 59 轮第 2 条】抑制期间连「启停态」一起收（判据同一个 LXSuppressNowPlayingCard、
    // 同一处赋值点、同一刻写出，「显示态与启停态同源同刻」不变）：第 58 轮只把信息置空、
    // 下一行照旧写 Playing，结果系统留下了一张**空壳卡** —— 灰色封面块、无标题、无进度条，
    // 只剩上一首/暂停/下一首/发送四个按钮（用户第 59 轮的锁屏截图正是这个形态，即「锁屏
    // 界面未完全取消」）。信息字典与启停态必须一起收，卡片才真正撤下。
    center.nowPlayingInfo = (!LXSuppressNowPlayingCard && LXNowPlayingInfoCache.count) ? [LXNowPlayingInfoCache copy] : nil;
    if (@available(iOS 13.0, *)) {
      center.playbackState = LXSuppressNowPlayingCard ? MPNowPlayingPlaybackStateStopped : LXNowPlayingState;
    }
    LXSyncRemoteCommandAvailability();
  }
}

static void LXBeginReceivingRemoteControlEvents(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (LXIsReceivingRemoteControlEvents) return;
    [UIApplication.sharedApplication beginReceivingRemoteControlEvents];
    LXIsReceivingRemoteControlEvents = YES;
  });
}

static void LXEndReceivingRemoteControlEvents(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!LXIsReceivingRemoteControlEvents) return;
    [UIApplication.sharedApplication endReceivingRemoteControlEvents];
    LXIsReceivingRemoteControlEvents = NO;
  });
}

static void LXCancelNowPlayingArtworkTask(void) {
  if (LXNowPlayingArtworkTask != nil) {
    [LXNowPlayingArtworkTask cancel];
    LXNowPlayingArtworkTask = nil;
  }
}

static void LXApplyNowPlayingArtwork(UIImage *image, NSUInteger requestId) {
  if (image == nil) return;

  dispatch_async(dispatch_get_main_queue(), ^{
    if (requestId != LXNowPlayingArtworkRequestId) return;
    NSMutableDictionary *info = LXNowPlayingMutableInfo();
    MPMediaItemArtwork *artwork = [[MPMediaItemArtwork alloc] initWithBoundsSize:image.size requestHandler:^UIImage * _Nonnull(CGSize size) {
      return image;
    }];
    info[MPMediaItemPropertyArtwork] = artwork;
    // 【第 43 轮】这里原本有一句 `center.nowPlayingInfo = nil;`（想靠「置空 + 延迟一帧
    // 重发」逼系统重画整张媒体卡片来刷封面）。**已删除**，理由三条：
    //   · 置空 = 主动把媒体会话拆掉一瞬间。iOS 里卡片消失 / 重新出现会重走一次
    //     now-playing 归属仲裁，这段时间投递到本 App 的遥控命令可能丢失 —— 而换封面
    //     发生在每次切歌，用一段时间后累积成「锁屏 / 灵动岛按钮全都不灵」；
    //   · 参考工程 lx-music-mobile-ios-adaptation **从不置空**：它只在本文件
    //     LXApplyNowPlayingInfo 里按「缓存有没有内容」决定写 copy 还是 nil，
    //     封面照常刷新（用户第 43 轮要求的正是 1:1 对齐它）；
    //   · 真正负责把封面推上去的是下面两次延迟重发（0.05s / 0.3s），它们都还在。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (requestId != LXNowPlayingArtworkRequestId) return;
      LXApplyNowPlayingInfo();
    });
    // 【第 36 轮第 5 条】这里原本还有一次「把 playbackState 切到相反值、80ms 后再
    // 切回」的强制重绘（用来逼系统重画封面），已删除。原因见
    // LXSyncRemoteCommandAvailability() 的长注释：切反的那 150ms 里，
    // 「锁屏/灵动岛显示出来的按钮」与「命令的 enabled」会互相矛盾，而
    // MPRemoteCommandCenter 对 enabled = NO 的命令**不投递** —— 用户在这段窗口里
    // 点的每一次都凭空消失（第 35 轮 / 第 36 轮稳定复现的「点了没反应」）。
    // 代价：封面在「信息已发布过、仅追加 artwork」这一条路径上可能需要多一次
    // nowPlayingInfo 重发才显示（下面 0.05s / 0.3s 两次重发保留，通常足够）；
    // 与参考工程 lx-music-mobile-ios-adaptation 的做法一致 —— 它全程只有一处
    // playbackState 赋值（apply 时写真实态），没有任何翻转。
    // 异步下载的封面可能被随后到达的元数据刷新短暂覆盖，这里延迟再应用一次，
    // 确保封面在控制中心/锁屏稳定显示（对齐 pauseNowPlaying 的 0.15s 重应用策略）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (requestId != LXNowPlayingArtworkRequestId) return;
      LXApplyNowPlayingInfo();
    });
  });
}

/// 【第 67 轮】封面下载失败的退避台阶：3s → 6s → 12s → 24s → 48s → 60s，此后恒定 60s。
/// 不设次数上限 —— 用户报的正是「换了网络之后封面再也不回来」，而这条路唯一的停止条件是
/// 换歌 / 换封面（requestId 变，见 LXSetNowPlayingArtwork 的完成回调）。一首歌的封面 URL
/// 真的是死链时，代价只是「每分钟一次很小的图片 GET」，比「封面永远空着」划算得多。
static NSTimeInterval LXR67NowPlayingArtworkRetryDelay(NSInteger attempt) {
  NSTimeInterval delay = 3.0;
  for (NSInteger i = 1; i < attempt && delay < 60.0; i++) delay *= 2.0;
  return delay > 60.0 ? 60.0 : delay;
}

static void LXSetNowPlayingArtwork(NSString *artworkPath) {
  NSMutableDictionary *info = LXNowPlayingMutableInfo();
  BOOL hasArtwork = info[MPMediaItemPropertyArtwork] != nil;
  if (!artworkPath.length && LXNowPlayingArtworkPath == nil && !hasArtwork) return;
  if (artworkPath.length && [artworkPath isEqualToString:LXNowPlayingArtworkPath] && (hasArtwork || LXNowPlayingArtworkTask != nil)) return;

  // 【第 67 轮】重试账本的清零时机（必须放在去重门**之后**）：路径变了（换歌 / 换了封面）
  // 或这次是「清空封面」⇒ 连续失败计数从头算；路径**没变**（= 正按退避重试同一个 URL 的
  // 那次重入）⇒ 保留计数，否则每次重试都退回第一台阶、退避永远停在 3s。
  // 放在去重门之后是必须的：门因为「正在下载 / 已有封面」而早退时，不该动这份账本。
  // 前半段单独判 retryPath 是否为 nil，不把 nil 交给 isEqualToString:（它的参数按文档不该
  // 为 nil）；语义上「没有待重试路径」本来就等于「路径变了」。
  if (!artworkPath.length || LXNowPlayingArtworkRetryPath == nil ||
      ![artworkPath isEqualToString:LXNowPlayingArtworkRetryPath]) {
    LXNowPlayingArtworkAttempt = 0;
    LXNowPlayingArtworkRetryPath = nil;
  }

  @synchronized (LXLyricLock()) {
    LXCancelNowPlayingArtworkTask();
    LXNowPlayingArtworkRequestId += 1;
    [info removeObjectForKey:MPMediaItemPropertyArtwork];
    LXNowPlayingArtworkPath = artworkPath.length ? [artworkPath copy] : nil;
    LXApplyNowPlayingInfo();
  }

  if (!artworkPath.length) return;

  NSUInteger requestId = LXNowPlayingArtworkRequestId;
  void (^setArtwork)(UIImage *) = ^(UIImage *image) {
    LXApplyNowPlayingArtwork(image, requestId);
  };

  if ([artworkPath hasPrefix:@"http://"] || [artworkPath hasPrefix:@"https://"]) {
    NSURL *url = [NSURL URLWithString:artworkPath];
    if (url == nil) return;
    // 与 JS 侧 FastImage 的 defaultHeaders 保持一致：部分音源封面 CDN 对
    // 无 User-Agent 的裸请求会返回 403，导致控制中心封面下载失败（播放详情页
    // 用 FastImage 带 UA 能正常显示）。这里补上浏览器 UA，保证同一 URL 在
    // 控制中心/锁屏也能下载成功。
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:@"Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36" forHTTPHeaderField:@"User-Agent"];
    LXNowPlayingArtworkTask = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
      // 【第 67 轮·病根】成败都要回主线程结账。原实现失败时直接
      // `if (error != nil || data.length == 0) return;`：LXNowPlayingArtworkTask 被永久
      // 留在「非 nil」，而入口去重门判的是 `(hasArtwork || LXNowPlayingArtworkTask != nil)`
      // —— 一个**已经结束**的 task 对象照样非 nil，于是同一个封面 URL 之后再也进不来。
      // 这就是用户报的「网络不好时封面没加载出来，换回好网络后封面再也不自动加载」：
      // 失败一次即永久。修法两条：① 结账时摘掉在途标记；② 失败后按退避重试。
      UIImage *image = (error == nil && data.length > 0) ? [UIImage imageWithData:data] : nil;
      dispatch_async(dispatch_get_main_queue(), ^{
        // requestId 变了 = 已经换歌 / 换了别的封面：本次结果作废，账本归新请求所有
        // （新请求失败时会排它自己的重试），这里一个字都不动。
        if (requestId != LXNowPlayingArtworkRequestId) return;
        if (image != nil) {
          LXNowPlayingArtworkAttempt = 0;
          LXNowPlayingArtworkRetryPath = nil;
          setArtwork(image);
          // 摘在途标记放到**下一拍**：setArtwork 内部也是 dispatch_async(main)，
          // 主队列 FIFO ⇒ 这里排的块一定在「info[artwork] 已写好」之后才跑。
          // 那时重复请求由去重门的 hasArtwork 挡住；若提前到这一行摘，
          // 会留出一个「没有封面 + 没有在途标记」的窗口（同路径的元数据发布撞进去
          // 就会白下一次、并把刚落地的封面挤掉一瞬）。
          dispatch_async(dispatch_get_main_queue(), ^{
            if (requestId != LXNowPlayingArtworkRequestId) return;
            LXNowPlayingArtworkTask = nil;
          });
          return;
        }
        // 失败：先摘掉在途标记（门必须重新放行同一个 URL），再记账 + 排一次退避重试。
        // 重试是一次**重入本函数**的调用，会走上面「路径没变 ⇒ 保留计数」那条分支，
        // 台阶因此一路往上走；换歌时 requestId 变，这个定时器自动作废。
        LXNowPlayingArtworkTask = nil;
        LXNowPlayingArtworkRetryPath = artworkPath.length ? [artworkPath copy] : nil;
        LXNowPlayingArtworkAttempt += 1;
        NSTimeInterval retryDelay = LXR67NowPlayingArtworkRetryDelay(LXNowPlayingArtworkAttempt);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(retryDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          if (requestId != LXNowPlayingArtworkRequestId) return;
          LXSetNowPlayingArtwork(artworkPath);
        });
      });
    }];
    [LXNowPlayingArtworkTask resume];
    return;
  }

  UIImage *image = [UIImage imageWithContentsOfFile:artworkPath];
  setArtwork(image);
}

static NSNumber *LXDefaultNowPlayingRate(void) {
  switch (LXNowPlayingState) {
    case MPNowPlayingPlaybackStatePlaying:
      return @1;
    case MPNowPlayingPlaybackStatePaused:
    case MPNowPlayingPlaybackStateStopped:
    default:
      return @0;
  }
}

static NSNumber *LXCurrentNowPlayingRate(void) {
  NSNumber *rate = [LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] isKindOfClass:[NSNumber class]] ? LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] : nil;
  return rate ?: LXDefaultNowPlayingRate();
}

static NSNumber *LXNowPlayingDefaultPlaybackRateValue(void) {
  return @1;
}

// elapsedTime 快照戳解析：JS 发布元数据/播放态时可携带
// - elapsedTimeSnapshotAt：快照的原生时钟戳（nativeFlac 路径，getPositionStamped 打点）；
// - elapsedTimeAgeMs：快照墙钟年龄（AVPlayer 路径，JS Date.now 往返中点估计）。
// 换算为统一的 CACurrentMediaTime 毫秒戳（年龄形态在读到 payload 的当下换算，
// 主队列排队延迟天然被覆盖）；两者都无 → 0（LXRefreshNowPlayingLyricAnchor 退回
// 「锚点钉在现在」的旧行为）。见 LXReanchorNowPlayingLyric 的滞后补偿说明。
static double LXResolveElapsedSnapshotAtMs(NSDictionary *payload, double nowMs) {
  NSNumber *snapshotAt = [payload[@"elapsedTimeSnapshotAt"] isKindOfClass:[NSNumber class]]
    ? payload[@"elapsedTimeSnapshotAt"] : nil;
  if (snapshotAt != nil && snapshotAt.doubleValue > 0) return MIN(snapshotAt.doubleValue, nowMs);
  NSNumber *ageMs = [payload[@"elapsedTimeAgeMs"] isKindOfClass:[NSNumber class]]
    ? payload[@"elapsedTimeAgeMs"] : nil;
  if (ageMs != nil && ageMs.doubleValue > 0) return nowMs - MIN(ageMs.doubleValue, 1000.0);
  return 0;
}

// 把快照 elapsed 推进到「发布时刻」的现在值：系统进度条从每次发布的
// ElapsedPlaybackTime 基线 + rate 外推，写快照时刻的过去值会让基线每次发布都
// 回拨一个快照年龄（控制中心进度条后跳、左侧时间倒退）。暂停中（rate ≤ 0）
// 位置不随时间变化，不推进；无戳（snapshotAtMs ≤ 0，nativeFlac/AVPlayer 都没
// 带戳的旧链路）保持旧行为不推进。
static double LXAdvanceElapsedToNowSec(double elapsedSec, double snapshotAtMs, double rate, double nowMs) {
  if (snapshotAtMs <= 0 || rate <= 0) return elapsedSec;
  double dtMs = nowMs - snapshotAtMs;
  if (dtMs <= 0) return elapsedSec; // 未来值钳制（快照时刻不可能晚于现在）
  if (dtMs > 1000.0) dtMs = 1000.0; // 异常年龄钳制（正常 < 300ms）
  return elapsedSec + rate * dtMs / 1000.0;
}

static void LXSetNowPlayingPlaybackState(MPNowPlayingPlaybackState state, NSDictionary *options) {
  LXNowPlayingState = state;

  // 时钟冻结标志与 Now Playing 播放态联动：nativeFlac 驱动下 TrackPlayer 已
  // reset，不再产生 state 生命周期事件，hold 只会停留在 reset 时的 YES ——
  // 原生歌词时钟在控制中心/锁屏永远冻结在锚点行（歌词不实时同步）。
  // 以 play/pause 发布为准解除/置位冻结；TrackPlayer 路径的 state 事件携带
  // 同一引擎状态，仍会照常更新该标志，两条路径一致不冲突。
  // 【第 188 轮】状态发布也带速率：Playing + 0 = JS 未确认出声（取链/缓冲），
  // Playing + 正速率 = 已确认。起播冻结必须由这里维护，不能只靠元数据 ——
  // playStatus 在 UI 一按播放就会先发一次 Playing(rate 0)。
  NSNumber *preflightRate = [options[@"playbackRate"] isKindOfClass:[NSNumber class]] ? options[@"playbackRate"] : nil;
  if (state == MPNowPlayingPlaybackStatePlaying && preflightRate != nil) {
    LXNowPlayingStartupHold = preflightRate.doubleValue <= 0;
  }
  LXNowPlayingClockHold = (state != MPNowPlayingPlaybackStatePlaying) || LXNowPlayingStartupHold;

  // 播放/暂停/停止切换时同步时钟生命周期：暂停/停止即停钟（20Hz 在非播放态是
  // 净唤醒，锁屏后台耗电），恢复播放时重建。放在早退（无标题）之前——即使元数据
  // 尚未到达，暂停已成立，时钟就不该继续跑。
  LXSyncNowPlayingLyricTimer();

  // 播放事件可能早于歌曲元数据到达。不要把只有 playbackRate、没有标题的
  // 空字典发布给 MPNowPlayingInfoCenter：iOS 27 Beta 7 会把它识别成“未在播放”，
  // 且后续补写元数据不一定重新显示控制中心媒体卡片。先缓存状态，等
  // LXSetNowPlayingInfo 写入有效标题后再统一发布。
  NSString *existingTitle = [LXNowPlayingInfoCache[MPMediaItemPropertyTitle] isKindOfClass:[NSString class]]
    ? LXNowPlayingInfoCache[MPMediaItemPropertyTitle]
    : nil;
  if (existingTitle.length == 0) return;

  @synchronized (LXLyricLock()) {
    NSMutableDictionary *info = LXNowPlayingMutableInfo();
    NSDictionary *stateOptions = options ?: @{};
    NSNumber *elapsedTime = [stateOptions[@"elapsedTime"] isKindOfClass:[NSNumber class]] ? stateOptions[@"elapsedTime"] : nil;
    NSNumber *playbackRate = [stateOptions[@"playbackRate"] isKindOfClass:[NSNumber class]] ? stateOptions[@"playbackRate"] : nil;

    // 推进用速率与随后写入 info 的保持一致（nil → 按播放态兜底，见下方 PlaybackRate 写入）
    double rateForAdvance = (playbackRate ?: LXDefaultNowPlayingRate()).doubleValue;
    double nowMs = CACurrentMediaTime() * 1000.0;
    if (elapsedTime != nil) {
      double snapshotAtMs = LXResolveElapsedSnapshotAtMs(stateOptions, nowMs);
      // 系统进度基线必须写「发布时刻」的值：把快照位置推进到现在，否则每次状态
      // 发布（播放/暂停/seek）进度条都回拨一个快照年龄
      // 【第 102 轮第 3 条】开头几秒**不许回退**：用户现场「0:01→0:05→0:04→0:05」。
      // 只在「缓存里的位置还没走出前 6 秒」时钳（那就是用户报的那一段）；向后 seek 落在
      // 更靠后的位置时不受影响（那时 cached ≥ 6 秒）。
      double advancedElapsed = LXAdvanceElapsedToNowSec(elapsedTime.doubleValue, snapshotAtMs, rateForAdvance, nowMs);
      NSNumber *cachedElapsedState = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
      if ([cachedElapsedState isKindOfClass:[NSNumber class]] && cachedElapsedState.doubleValue < 6.0 &&
          advancedElapsed < cachedElapsedState.doubleValue) {
        advancedElapsed = cachedElapsedState.doubleValue;
      }
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(advancedElapsed);
      // 位置缓存对（值, 戳）成对更新：推进后的基线对应「现在」——歌词锚点重锚
      // 读同一缓存对，若值推进而戳仍留在快照时刻，歌词时钟会被推超前
      LXNowPlayingElapsedSnapshotAtMs = (snapshotAtMs > 0) ? nowMs : 0;
    }
    else if (state == MPNowPlayingPlaybackStateStopped) {
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @0;
      LXNowPlayingElapsedSnapshotAtMs = 0;
    }

    info[MPNowPlayingInfoPropertyPlaybackRate] = playbackRate ?: LXDefaultNowPlayingRate();
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = LXNowPlayingDefaultPlaybackRateValue();
    // 控制中心遥控（播放/暂停/上一首下一首）的播放状态变化同样重锚歌词时钟
    LXRefreshNowPlayingLyricAnchor();

    // 【第 42 轮·去冗余】这里本来还有**第二道** `if (existingTitle.length == 0) return;`
    // ——它与函数开头（进锁之前）那道判据读的是同一个变量、同一个表达式，中间只隔了
    // 锚点重算（LXRefreshNowPlayingLyricAnchor 不碰标题），永远不会单独命中，是纯死代码，
    // 已删。此处直接发布：标题为空的情形在开头就已返回，走不到这一行。
    LXApplyNowPlayingInfo();
  }
}

static void LXClearNowPlayingInfo(void) {
  @synchronized (LXLyricLock()) {
    LXCancelNowPlayingArtworkTask();
    LXNowPlayingArtworkRequestId += 1;
    LXNowPlayingArtworkPath = nil;
    // 【第 67 轮】整卡片清空 = 封面这一轮的会话结束：把失败重试账本一起清掉。
    // 不清的话，同一首歌再次播放（同一个封面 URL）会被当成「同一次重试的重入」而沿用旧台阶
    // —— 一首歌本来第一拍 3s 就能试，却可能一上来就等 60s；顺带也把那个 URL 字符串放掉。
    // （清账后仍在途的退避定时器不会乱来：清空时 requestId 已经变了，定时器醒来自会作废。）
    LXNowPlayingArtworkAttempt = 0;
    LXNowPlayingArtworkRetryPath = nil;
    LXNowPlayingInfoCache = nil;
    LXNowPlayingState = MPNowPlayingPlaybackStateStopped;
    LXNowPlayingStartupHold = NO;
    LXNowPlayingMusicId = nil;
    LXNowPlayingElapsedSnapshotAtMs = 0;
    // 【第 50 轮】整卡片清空时一并撤销状态文案覆盖：停止 / 退出后残留的「缓存中…」
    // 不能在下一次发布时凭空复活（JS 侧 statusText 清空也会推一次空串，这里是双保险）。
    LXNowPlayingStatusText = nil;
    LXClearNowPlayingLyricLines();
    LXApplyNowPlayingInfo();
  }
  // 停止 / 销毁播放会话：停掉 20Hz 歌词时钟（state=Stopped，守卫会停钟）。
  // 放在锁外调用——LXSyncNowPlayingLyricTimer 内部走 LXLyricLock 保护的启动路径，
  // 避免与本处已持有的同一把锁重入（NSObject @synchronized 可重入但没必要嵌套持有）。
  LXSyncNowPlayingLyricTimer();
}

static void LXHandleTrackPlayerLifecycleNotification(NSNotification *notification) {
  NSDictionary *userInfo = [notification.userInfo isKindOfClass:[NSDictionary class]] ? notification.userInfo : @{};
  NSString *event = [userInfo[@"event"] isKindOfClass:[NSString class]] ? userInfo[@"event"] : @"";
  NSNumber *position = [userInfo[@"position"] isKindOfClass:[NSNumber class]] ? userInfo[@"position"] : nil;

  if ([event isEqualToString:@"destroy"]) {
    LXClearNowPlayingInfo();
    return;
  }
  if ([event isEqualToString:@"reset"]) {
    // 【第 176 轮】reset 是每次装载新曲前的例行停止（RNTP 的 reset 方法），不是会话
    // 结束。旧写法走整卡清空：主线程忙时这条通知会晚于「歌词时间轴 + 首行」到达，
    // 把刚显示的首行连同整条时间轴一起抹掉 —— 用户看到「首行显示约 1 秒后变空白」。
    // 这里只把播放态与位置归零，标题 / 歌词时间轴 / 卡片内容保留；真正的换歌清理由
    // 随后元数据里的 musicId 归属判定负责，会话销毁（destroy）仍整卡清空。
    LXSetNowPlayingPlaybackState(MPNowPlayingPlaybackStateStopped, @{
      @"elapsedTime": @0,
      @"playbackRate": @0,
    });
    return;
  }

  if (LXNowPlayingInfoCache.count == 0) return;

  // "seeked"：AVPlayer seek completion（引擎真正到达落点，非请求目标）——同一重锚语义
  if ([event isEqualToString:@"seek"] || [event isEqualToString:@"seeked"]) {
    LXSetNowPlayingPlaybackState(LXNowPlayingState, @{
      @"elapsedTime": position ?: @0,
      @"playbackRate": LXCurrentNowPlayingRate(),
    });
    return;
  }

  // 状态变化（原生事件携带引擎真实位置 + 真实速率）：重锚歌词时钟并修正缓存速率。
  // 缓冲起停 / 暂停恢复 / 倍速变化若发生在外推期间，线性外推会漂移（表现为控制
  // 中心歌词超前或滞后音乐），这里用引擎真实位置 + 真实速率把时钟拉回正轨，
  // 控制中心拖动进度条的 seek 事件同样经此链路重锚（见上分支）。
  if ([event isEqualToString:@"state"]) {
    if (position != nil) {
      // 原生侧事件自带引擎位置（无桥接滞后），快照即当下 → 不带戳补偿
      LXReanchorNowPlayingLyric(position.doubleValue * 1000.0, 0, 0);
    }
    NSNumber *rate = [userInfo[@"rate"] isKindOfClass:[NSNumber class]] ? userInfo[@"rate"] : nil;
    if (rate != nil && LXNowPlayingInfoCache.count > 0) {
      LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = rate;
    }
    // 时钟冻结判定：非播放态（加载/缓冲/暂停等）冻结外推，歌词与音频一同
    // 停走——音频微缓冲会反复发生，外推持续超前正是"同步一句停一会"的根因
    NSString *lifecycleState = [userInfo[@"state"] isKindOfClass:[NSString class]] ? userInfo[@"state"] : nil;
    LXNowPlayingClockHold = !(lifecycleState.length && ([lifecycleState isEqualToString:@"playing"] || [lifecycleState isEqualToString:@"ready"]));
    return;
  }
}

static void LXRegisterTrackPlayerLifecycleObserver(void) {
  if (LXTrackPlayerLifecycleObserver == nil) {
    LXTrackPlayerLifecycleObserver = [[NSNotificationCenter defaultCenter] addObserverForName:LXTrackPlayerLifecycleNotificationName object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
      LXHandleTrackPlayerLifecycleNotification(note);
    }];
  }

  if (LXNowPlayingApplicationObserver == nil) {
    LXNowPlayingApplicationObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
      // 【第 23 轮】回前台是亮度证据的兜底取证点（最低亮度下屏幕亮/灭可能连亮度变化
      // 通知都不发）；先记录、再按证据重评熄屏门——熄屏期间停掉的歌词时钟在这里补建。
      LXRememberScreenBrightness();
      LXSyncNowPlayingLyricTimer();
      // 【第 188 轮】回前台恢复 20Hz；锁屏/后台 10Hz（见 LXUpdateNowPlayingLyricTickRate）。
      LXUpdateNowPlayingLyricTickRate();
      if (LXNowPlayingInfoCache.count == 0) return;
      // 【用户第 16 轮第 9 条】只有**真的在播放**时才重新激活音频会话。
      // 旧实现在这里无条件 setActive:YES：LX 手动暂停着（或已被其他音频打断、停着）时，
      // 用户每次切回 LX 都会把会话抢回来 —— 后台还在播的其他音频当场被压成无声，
      // 正是用户报的「其他音频没有声音，应该是没有卸载占用音频」。
      // 暂停态不碰会话（会话在 pause / 打断 Began 时已经交还系统），只重新提交一次
      // 歌曲信息，锁屏 / 控制中心的卡片与按钮照旧。
      if (LXNowPlayingState == MPNowPlayingPlaybackStatePlaying) {
        // iOS 27 Beta 7 可能在应用切换/控制中心展开后丢弃当前媒体会话；
        // 重新激活音频会话并重新提交缓存，可让 iPad 控制中心/锁屏恢复歌曲信息和播放按钮。
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
      }
      LXApplyNowPlayingInfo();
    }];
  }

  // 【第 188 轮】锁屏/切后台：把原生歌词钟从 20Hz 降到 10Hz（原 40Hz 的重复定时器
  // 在锁屏/灵动岛场景是持续唤醒源）。前台回到 20Hz 由上面的 active 观察者负责。
  if (LXNowPlayingResignObserver == nil) {
    LXNowPlayingResignObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
      LXUpdateNowPlayingLyricTickRate();
    }];
  }

  if (LXScreenBrightnessObserver == nil) {
    LXScreenBrightnessObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIScreenBrightnessDidChangeNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
      // 【第 23 轮】亮度 0 有两种含义（最低亮度 / 熄屏），判定必须带证据。
      // 先记录再判定，顺序不能反——从亮屏硬关屏那一次通知，是拿到
      // 「刚才明显亮过」的唯一机会（熄屏后 brightness 恒为 0、可能不再发通知）。
      LXRememberScreenBrightness();
      LXSyncNowPlayingLyricTimer();
    }];
  }
}

// 歌词行时钟：锚点刷新 / 清行（定义在文件后部歌词驱动区块，此处前置声明）
static void LXRefreshNowPlayingLyricAnchor(void);
static void LXClearNowPlayingLyricLines(void);
static void LXReanchorNowPlayingLyric(double elapsedMs, double snapshotAtMs, double ageMs);
static NSObject *LXLyricLock(void);
static BOOL LXNowPlayingHasLyricTimeline(void);
// 【第 124 轮】当前歌词时间轴所属的歌曲 id（JS 在 setNowPlayingLyrics 之前单独下发）。
// 为什么需要它：换歌判定只看 metadata 的 musicId，而歌词（尤其缓存命中的歌）常常在
// 「新歌的首个元数据发布」之前就已装载完成。首次发布看到 isNewSong = YES 就清时间轴，
// 会把刚显示的首行连同整条时间轴一起抹掉；lyricUpdated 只发一次，不会再来补 ——
// 锁屏/灵动岛歌词区从此空白。有了归属 id，只有时间轴确实属于上一首时才清。
// 定义必须放在 LXSetNowPlayingInfo 之前（.mm 按 C++ 规则编译，C++ 不允许先 tentative
// 定义再带初值定义；只能前置真实定义）。
static NSString *LXNowPlayingLyricMusicId = nil;
// 【第 125 轮】最后 10 秒预取「本首已触发」标记：按 musicId 记，一首只发一次；
// 起播 / 单曲循环重播时 elapsed < 5s 会清空（见 LXSetNowPlayingInfo）。
static NSString *LXNowPlayingPreloadFiredMusicId = nil;

static void LXSetNowPlayingInfo(NSDictionary *metadata) {
  @synchronized (LXLyricLock()) {
    NSMutableDictionary *info = LXNowPlayingMutableInfo();

    NSString *title = [metadata[@"title"] isKindOfClass:[NSString class]] ? metadata[@"title"] : nil;
    NSString *artist = [metadata[@"artist"] isKindOfClass:[NSString class]] ? metadata[@"artist"] : nil;
    NSString *album = [metadata[@"album"] isKindOfClass:[NSString class]] ? metadata[@"album"] : nil;
    if ([metadata objectForKey:@"lyricInTitle"] != nil) {
      LXNowPlayingLyricInTitle = [metadata[@"lyricInTitle"] boolValue];
    }
    NSNumber *duration = [metadata[@"duration"] isKindOfClass:[NSNumber class]] ? metadata[@"duration"] : nil;
    NSNumber *elapsedTime = [metadata[@"elapsedTime"] isKindOfClass:[NSNumber class]] ? metadata[@"elapsedTime"] : nil;
    NSNumber *playbackRate = [metadata[@"playbackRate"] isKindOfClass:[NSNumber class]] ? metadata[@"playbackRate"] : nil;

    // 【第 125 轮】起播 / 单曲循环重播：elapsed 很小 ⇒ 允许本首再触发一次最后 10 秒预取。
    // 换歌时 musicId 比较本身就会放行，这里主要覆盖 loop 同一首的情况。
    if (elapsedTime != nil && elapsedTime.doubleValue < 5.0) {
      LXNowPlayingPreloadFiredMusicId = nil;
    }

    // 歌词时间轴归属判定：标题变化 = 换歌 → 清掉旧歌时间轴（新歌歌词经
    // lyricUpdated 重新注入）。不能用"artist 为空"判定换歌——封面图等后到的
    // 元数据发布时 artist 也为空，会把已注入的时间轴误清（真机实测表现为
    // 控制中心歌词整首歌不显示，诊断模式显示"无时间轴"）。
    NSString *previousTitle = [LXNowPlayingInfoCache[MPMediaItemPropertyTitle] isKindOfClass:[NSString class]]
      ? LXNowPlayingInfoCache[MPMediaItemPropertyTitle]
      : nil;
    // 【第 119 轮·追加】换歌判定优先认歌曲 id；没有 id 的老调用退回标题比较。
    // 标题只是展示字符串：`ensureCurrentTrackMetadata` 的补发与 `updateMetaInfo` 在歌手
    // 缺失时一个给「名称 - Unknow」、一个给「名称」，同曲不同标题 ⇒ 旧的纯标题判据会
    // 在同一次播放里把歌词时间轴清掉，锁屏/灵动岛首行随即消失。
    NSString *musicId = [metadata[@"musicId"] isKindOfClass:[NSString class]] ? metadata[@"musicId"] : nil;
    BOOL isNewSong = title != nil && previousTitle != nil && ![title isEqualToString:previousTitle];
    if (musicId.length > 0 && LXNowPlayingMusicId.length > 0) {
      isNewSong = ![musicId isEqualToString:LXNowPlayingMusicId];
    }
    // 【第 176 轮】无 id 的音源（部分平台 id 就是 null）不得用标题推断换歌：
    // 「名称 - 歌手」与「名称」两种格式在同一次播放里会互相翻转，一次误判就把
    // 已装载的歌词时间轴清掉、把 artist 擦成空 —— 锁屏/灵动岛首行消失或显示约
    // 1 秒后变空白（本轮用户现场）。时间轴在时一律不认标题换歌；真正的换歌由
    // 新歌词的 setNowPlayingLyrics 整条替换（无歌词则传空数组清掉）。
    if (musicId.length == 0 && LXNowPlayingHasLyricTimeline()) isNewSong = NO;
    if (musicId.length > 0) LXNowPlayingMusicId = [musicId copy];

    if (title != nil) {
      // 歌词显示在歌名处且状态文案覆盖期间，不让元数据发布把状态文案顶掉
      if (!(LXNowPlayingLyricInTitle && LXNowPlayingStatusText.length > 0)) info[MPMediaItemPropertyTitle] = title;
    }
    // 【第 119 轮·追加】空 artist 不清已装载的歌词行：`ensureCurrentTrackMetadata` 在
    // 起播后的 0/160/420/900ms 会补发一次不带歌词的元数据（artist 恒为空串），旧写法
    // 把刚写上去的第一行擦掉，之后要等下一行歌词事件才恢复 —— 现场就是「第一行只显示
    // 1 秒 / 有些歌干脆没有」。时间轴在时歌词区归原生时钟仲裁；关闭蓝牙歌词与换歌两条
    // 真正要清行的路都会先把时间轴清空。
    if (artist != nil) {
      // isNewSong 必须放行空 artist：换歌要立刻擦掉上一首留在歌词区的句子。
      if (artist.length > 0 || isNewSong || !LXNowPlayingHasLyricTimeline()) info[MPMediaItemPropertyArtist] = artist;
    }
    if (album != nil) info[MPMediaItemPropertyAlbumTitle] = album;
    // 【第 48 轮】时长只进不退：已知的正时长不得被一次 duration = 0 的发布抹掉。
    // 用户原话：「歌曲刚开始播放时，锁屏界面的歌曲进度、歌词、歌曲时间显示都不显示，
    // 要等到第一句歌词加载时，直接就跳到了 0:14 位置，请修复这个问题，确保锁屏界面的
    // 歌曲进度、歌词、歌曲时间实时显示没有延迟」。
    // 病根：系统进度条必须先知道**总时长**才画得出来 ——
    // MPMediaItemPropertyPlaybackDuration 缺省或为 0 时，锁屏/控制中心左右两侧都渲染成
    // -:--（67.jpg 的 -:-- / -:--），而且整条进度条不可拖动（第 48 轮第 2 条的
    // 「无法拖动进度条调节播放时间」有它一半）。起播瞬间 JS 侧的时长还没解析出来
    //（nativeFlac 流式路径的引擎时长恒为 0），先到的几次发布带的就是 duration = 0；
    // 等第一句歌词（这首歌是 0:14）随行发布时真实时长才到 —— 于是「到 0:14 才整块跳出来」。
    // 本轮 JS 侧已在源头改用元数据时长兜底（playList.ts 的 updateMetaInfo /
    // engine/resourceLoader.ts 的首发），这里再加一道同源守卫：**换歌**（标题变化，
    // 新歌时长必须重新学）与缓存里还没有这个键（nil）时照写，其余情况只接受正时长，
    // 0 / 负值一律丢弃，已画出来的进度条不会被一次迟到的 0 打回 -:--。
    BOOL durationIsUsable = duration != nil &&
      (duration.doubleValue > 0 || isNewSong || info[MPMediaItemPropertyPlaybackDuration] == nil);
    if (durationIsUsable) info[MPMediaItemPropertyPlaybackDuration] = duration;
    double nowMs = CACurrentMediaTime() * 1000.0;
    if (elapsedTime != nil) {
      double snapshotAtMs = LXResolveElapsedSnapshotAtMs(metadata, nowMs);
      // 推进用速率与随后写入 info 的一致（nil → 沿用缓存 → 播放态兜底）
      NSNumber *advanceRate = playbackRate;
      if (advanceRate == nil && [info[MPNowPlayingInfoPropertyPlaybackRate] isKindOfClass:[NSNumber class]]) {
        advanceRate = info[MPNowPlayingInfoPropertyPlaybackRate];
      }
      if (advanceRate == nil) advanceRate = LXDefaultNowPlayingRate();
      // 系统进度基线必须写「发布时刻」的值：把快照位置推进到现在，否则逐行
      // 元数据每次发布（前台每行一次）进度条都回拨一个快照年龄
      // 【第 102 轮第 3 条】同上一处（播放态发布）：开头 6 秒内不许回退。
      double advancedElapsedInfo = LXAdvanceElapsedToNowSec(elapsedTime.doubleValue, snapshotAtMs, advanceRate.doubleValue, nowMs);
      NSNumber *cachedElapsedInfo = info[MPNowPlayingInfoPropertyElapsedPlaybackTime];
      // 【第 189 轮】换歌必须允许 elapsed 归零/回到恢复点：上一首在 <6 秒时留下的
      // 缓存值不该把新歌首发的 0 顶回 0:03（用户报「有概率不从 0:00 开始」）。
      // 同曲内的开头 6 秒防回退保持不变。
      if (!isNewSong && [cachedElapsedInfo isKindOfClass:[NSNumber class]] && cachedElapsedInfo.doubleValue < 6.0 &&
          advancedElapsedInfo < cachedElapsedInfo.doubleValue) {
        advancedElapsedInfo = cachedElapsedInfo.doubleValue;
      }
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(advancedElapsedInfo);
      // 位置缓存对（值, 戳）成对更新：推进后的基线对应「现在」——歌词锚点重锚
      // 读同一缓存对，若值推进而戳仍留在快照时刻，歌词时钟会被推超前
      LXNowPlayingElapsedSnapshotAtMs = (snapshotAtMs > 0) ? nowMs : 0;
    }
    info[MPNowPlayingInfoPropertyPlaybackRate] = playbackRate ?: info[MPNowPlayingInfoPropertyPlaybackRate] ?: LXDefaultNowPlayingRate();
    info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = info[MPNowPlayingInfoPropertyDefaultPlaybackRate] ?: LXNowPlayingDefaultPlaybackRateValue();
    // JS 以正速率发布 = 断言「当前正在播放」：解除可能残留的时钟冻结（hold）。
    // nativeFlac 驱动下 TrackPlayer 已 reset、不再产生 state 生命周期事件，hold 若
    // 停留在 reset 时的 YES，原生歌词时钟会永久冻在锚点行（控制中心歌词不实时同步）。
    // 逐行歌词元数据现在携带正速率，任何一次换行都能把时钟自愈回正常外推。
    if (playbackRate != nil && playbackRate.doubleValue > 0) {
      LXNowPlayingClockHold = NO;
      LXNowPlayingStartupHold = NO;
      // 【第 47 轮】播放态同源补齐（**单向** Stopped → Playing）。
      // 用户原话：「现在存在播放开始了但是歌词和进度条和时间都没有加载出来的问题」。
      // 病根：队列 reset / 引擎切换会走 LXClearNowPlayingInfo，把 LXNowPlayingState 置成
      // Stopped；而 reset 之后 nativeFlac 驱动不再产生任何 TrackPlayer 生命周期事件
      // （AppDelegate 顶部注释：已 reset，不再发 state 事件）。若这次起播恰好是**元数据
      // 先到、状态发布后到**（或状态发布被上面那行 `existingTitle.length == 0` 早退吞掉），
      // Stopped 就会一直挂着，于是：
      //   ① LXApplyNowPlayingInfo 按播放态归一速率（非 Playing ⇒ 0）⇒ 卡片进度条冻在 0、
      //      时间不走 —— 用户看到的「进度条和时间没加载出来」；
      //   ② LXSyncNowPlayingLyricTimer 的守卫要求 Playing ⇒ 原生歌词时钟压根不启动
      //      （下一行的 LXSyncNowPlayingLyricTimer() 是空转），锁屏/灵动岛歌词停在上一行
      //      —— 用户看到的「歌词没加载出来」。
      // JS 只在**确实在播**时才带正速率发布（playList.ts 的 updateMetaInfo：
      // `playbackRate: isPlaying ? 用户速率 : 0`），所以「正速率 = 当前在播」这个断言是可信的。
      // 只提升 Stopped：Paused 一律不碰 —— 那是用户按下 ⏸ 的状态，必须由引擎的
      // 'playing' 事件（LXSetNowPlayingPlaybackState）来翻转，绝不能被一次迟到的元数据
      // 发布复活（否则「点暂停后卡片自己跳回播放中」这个更坏的 bug 会回来）。
      if (LXNowPlayingState == MPNowPlayingPlaybackStateStopped) {
        LXNowPlayingState = MPNowPlayingPlaybackStatePlaying;
      }
    } else if (playbackRate != nil) {
      // 【第 188 轮】JS 明确发 0 速率：引擎还没确认出声（取链/缓冲）或用户暂停。
      // 冻结时钟与 1Hz 对表，锁屏时间停在最后确认的位置，不随墙钟外推超前。
      LXNowPlayingStartupHold = YES;
      LXNowPlayingClockHold = YES;
    }

    // 【第 124 轮】换歌清时间轴之前先看归属：歌词（缓存命中的歌尤其快）可能已经在新歌的
    // **首个**元数据发布之前装载完成。此时 isNewSong 仍为真（LXNowPlayingMusicId 还是上一首），
    // 直接清=把刚显示的首行和整条时间轴抹掉，而 lyricUpdated 不会再来第二次 —— 歌词区从此
    // 空白（用户报的「有些歌不显示第一行」）。只有时间轴不属于这首新歌时才清。
    BOOL lyricTimelineForIncoming = musicId != nil && LXNowPlayingLyricMusicId != nil &&
      [LXNowPlayingLyricMusicId isEqualToString:musicId];
    if (isNewSong && !lyricTimelineForIncoming) LXClearNowPlayingLyricLines();
    // 歌词时钟锚点：以本次发布的引擎真实位置（elapsedTime）为基准外推；
    // 前台 JS 每行歌词都会发布一次，锚点随之持续校准
    LXRefreshNowPlayingLyricAnchor();
    // 位置事件枢纽不依赖歌词存在：无歌词的歌也要有时钟（驱动 JS 进度 UI）。
    // 但只在播放中运行——暂停/停止/空闲时停钟，避免 20Hz 净唤醒（锁屏后台耗电）。
    LXSyncNowPlayingLyricTimer();

    // JS 逐行通路刚写下的 artist **同一次调用内就仲裁**（原生时钟是行权威）：
    // 逐行回调可能带着空行（onSetLyric 的 (-1,'')）或装载窗口的旧行触发，原样留在
    // 缓存里就会先画到卡片上、等下一个 0.05s 拍才纠正——即「锁屏/灵动岛歌词短暂
    // 显示错行，随后才跳到当前行」。仲裁放在这里（而不是等 tick）有两层好处：
    //   1) 纠正发生在 LXApplyNowPlayingInfo() 之前 → 系统一次都没看到过错的文本；
    //   2) 不必等 0.05s 的拍，前台/后台都不会有中间帧。
    // 无时间轴、暂停、与前一行一致等情形在 step 内自行早退，开销可忽略。
    if (artist != nil) LXNowPlayingLyricStep();

    // 仅当调用方显式携带 artwork 字段时才更新封面。蓝牙歌词 / 逐行歌词更新只传
    // { artist: 歌词 }（不含 artwork 键），若仍触发 LXSetNowPlayingArtwork(@"") 会把
    // 控制中心 / 锁屏封面擦除，表现为“播放中封面闪烁/消失”。不携带时仅重应用信息即可。
    if (metadata[@"artwork"] != nil) {
      NSString *artworkPath = [metadata[@"artwork"] isKindOfClass:[NSString class]] ? metadata[@"artwork"] : @"";
      LXSetNowPlayingArtwork(artworkPath);
    } else {
      LXApplyNowPlayingInfo();
    }

    // 卡片可见（App 非 active = 控制中心/锁屏已打开）时，JS 侧写入的歌词行同样
    // 需要重发一次信息，否则系统可能不刷新媒体卡片。前台无卡片时整体跳过。
    // 【第 36 轮第 5 条】这里以前是「每次换行切一次假的 playbackState」，
    // 已改成与 LXApplyNowPlayingInfo 同源的普通重发，详见 LXForceNowPlayingCardRepaint()。
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
      LXForceNowPlayingCardRepaint();
    }
  }
}

// ============================================================================
// Now Playing 歌词原生驱动：JS 在歌词加载后把整条时间轴（time/text）交给原生，
// 原生 GCD 时钟（专用串行队列）按「锚点外推」的播放位置直接查行并写入控制
// 中心（artist 字段）。不用任何主线程 RunLoop 定时器：下拉控制中心 / 通知中心
// 时 App 进入 inactive，主 RunLoop 退入非 common 模式、主线程定时器（JS
// BackgroundTimer 与 NSTimer 同）全部停摆，控制中心歌词会冻结在打开前的那一行；
// GCD 队列时钟不受 RunLoop 模式影响。锚点：JS 每次发布 Now Playing 元数据都
// 携带引擎真实位置（elapsedTime），以此为基础、按 playbackRate 线性外推；前台
// JS 路径先行写入同一行文本时，tick 检测到 artist 已是最新行则静默跳过。
static NSMutableArray<NSDictionary<NSString *, id> *> *LXNowPlayingLyricLines = nil;
static dispatch_source_t LXNowPlayingLyricTimer = nil;
static dispatch_queue_t LXNowPlayingLyricQueue = nil;
static double LXNowPlayingLyricAnchorSystemMs = 0;  // CACurrentMediaTime() 毫秒
static double LXNowPlayingLyricAnchorElapsedMs = 0; // 锚点对应的播放位置（ms）
static NSInteger LXNowPlayingLyricIndex = -1;
// 【第 77 轮】artist 文本 → 行号的查表缓存：那一拍原本每拍都把整张表线性扫一遍找 artistLine
//（40Hz × 行数），而 artist 文本只在我们自己写卡片时才变。文本没变就复用上次的行号。
// 时间轴被换掉（换歌 / 清空）时必须作废 —— 见 LXSetNowPlayingLyricLines。
static NSString *LXNowPlayingArtistLineText = nil;
static NSInteger LXNowPlayingArtistLineIndex = -1;

static BOOL LXNowPlayingHasLyricTimeline(void) {
  @synchronized (LXLyricLock()) {
    return LXNowPlayingLyricLines.count > 0;
  }
}
// 【第 46 轮】上一次「每秒对表」（把外推位置写回 ElapsedPlaybackTime 并全量重发）的
// 原生时钟戳（CACurrentMediaTime 毫秒）。0 = 还没对过表（起播后第一拍立即对一次）。
// 见 LXNowPlayingLyricStep 里的 1Hz 心跳：只把已有 tick 拿来计数，不新建定时器。
static double LXNowPlayingElapsedRefreshAtMs = 0;
// 【第 101 轮】原生落盘的相邻两拍下限（与 1Hz 对表同档：每拍写一次 NSUserDefaults 足够，
// 不跟 25ms 的歌词钟同频）—— 独立成块，避免动到上面那段被契约逐字钉住的 1Hz 心跳。
static double LXNowPlayingProgressSavedAtMs = 0;
// 【第 57 轮】上一次「前台位置事件」（LXPlayerPosition → JS）发出的原生时钟戳（毫秒）。
// 0 = 还没发过（起播后第一拍立即发一次）。见 LXNowPlayingLyricStep 里的 250ms 节流：
// 时钟本身 20Hz（第 47 轮，为歌词换行延迟服务），位置事件按注释口径只发 4Hz。
static double LXNowPlayingPositionBroadcastAtMs = 0;

// 临时诊断（定位控制中心歌词冻结，定位后置 0 关闭）：非前台时把时钟内部状态
// 写进媒体卡片 artist 字段——D+计数前进=时钟运行且卡片可重绘；计数冻结=时钟
// 未运行或卡片不重绘；文案（无时间轴/无锚点/已暂停/歌词行）指示命中的分支。
#ifndef LX_LYRIC_DEBUG
#define LX_LYRIC_DEBUG 0
#endif

// 时钟状态锁：tick 运行在专用串行队列，而 JS 元数据发布 / 清行 / 重锚发生在主线程，
// 两侧都会读写锚点与行集，统一用该锁串行化。GCD 时钟不受 RunLoop 模式影响——
// 控制中心盖住 App 时主线程 RunLoop 退入非 common 模式、主线程定时器停摆
// （JS BackgroundTimer 与原生 NSTimer 同停），这正是控制中心歌词冻结的根因。
static NSObject *LXLyricLock(void) {
  static NSObject *lock = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{ lock = [NSObject new]; });
  return lock;
}

static void LXRefreshNowPlayingLyricAnchor(void) {
  NSNumber *elapsed = [LXNowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime] isKindOfClass:[NSNumber class]]
    ? LXNowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime]
    : nil;
  if (elapsed == nil) return;
  // 带元数据发布链路解析出的快照戳回放锚点（无戳时退回旧行为）
  LXReanchorNowPlayingLyric(elapsed.doubleValue * 1000.0, LXNowPlayingElapsedSnapshotAtMs, 0);
}

// 以显式的引擎位置（ms）重锚歌词时钟（seek / state 事件携带的真实位置）。
// snapshotAtMs：快照的原生时钟戳（StreamingFlacPlayerModule.getPositionStamped
// 打点，经 JS 校准链路/元数据透传回传）；ageMs：快照墙钟年龄（AVPlayer 路径
// 无原生戳时的 JS Date.now 中点估计）。两者都有效时优先 snapshotAt（绝对单调
// 时间、零估计误差），把锚点系统时间回放到快照时刻——外推与真实播放位置对齐，
// 消除「快照位置被钉在现在」造成的歌词恒定滞后（灵动岛/控制中心慢半拍根因）。
static void LXReanchorNowPlayingLyric(double elapsedMs, double snapshotAtMs, double ageMs) {
  @synchronized (LXLyricLock()) {
    LXNowPlayingLyricAnchorElapsedMs = elapsedMs;
    double nowMs = CACurrentMediaTime() * 1000.0;
    double anchorSystemMs = nowMs;
    if (snapshotAtMs > 0) {
      // 钳制防未来值（快照时刻不可能晚于重锚时刻，防御桥序异常）
      anchorSystemMs = MIN(snapshotAtMs, nowMs);
    } else if (ageMs > 0) {
      // 年龄含完整桥接往返与主队列排队；超过 1s 视为异常（正常 <300ms）不补偿
      anchorSystemMs = nowMs - MIN(ageMs, 1000.0);
    }
    LXNowPlayingLyricAnchorSystemMs = anchorSystemMs;
  }
}

static void LXClearNowPlayingLyricLines(void) {
  @synchronized (LXLyricLock()) {
    LXNowPlayingLyricLines = nil;
    LXNowPlayingLyricIndex = -1;
    LXNowPlayingLyricMusicId = nil;
  }
  // 【第 262 轮】时间轴清空后按「无歌词」降档（20/10Hz → 10/2Hz）
  LXUpdateNowPlayingLyricTickRate();
}

// 【第 124 轮】记录当前时间轴属于哪首歌。JS 在 setNowPlayingLyrics 之前单独调用，
// 目的与理由见 LXNowPlayingLyricMusicId 的声明处。空串/未知 = 归属不明（换歌时照常清）。
static void LXSetNowPlayingLyricMusicId(NSString *musicId) {
  @synchronized (LXLyricLock()) {
    NSString *incoming = [musicId isKindOfClass:[NSString class]] ? musicId : @"";
    // 归属 id 变了 = 这条时间轴属于上一首：先清掉，别在「声明归属」与「交出时间轴」
    // 两次桥调用之间把上一首的行挂在新歌标题下。同 id（开关切换 / 歌词重载）不丢时间轴。
    BOOL sameOwner = (incoming.length == 0 && LXNowPlayingLyricMusicId == nil) ||
      (incoming.length > 0 && LXNowPlayingLyricMusicId != nil && [LXNowPlayingLyricMusicId isEqualToString:incoming]);
    if (!sameOwner) {
      LXNowPlayingLyricLines = nil;
      LXNowPlayingLyricIndex = -1;
      LXNowPlayingArtistLineText = nil;
      LXNowPlayingArtistLineIndex = -1;
    }
    LXNowPlayingLyricMusicId = incoming.length > 0 ? [incoming copy] : nil;
  }
}

// 【第 50 轮】卡片歌词区「状态文案覆盖」。用户原话（第 50 轮第 1 条）：「锁屏和灵动岛
// 界面在歌词区域增加歌曲链接获取中、歌曲加载中、缓存中等状态显示，因为我发现刚开始播放
// 歌曲时，歌词区域是空白显示的，实际播放详情页的大歌词已经有歌词显示了或者歌曲还在加载，
// 这个需要实时反馈到歌词区域」。
// 病根：详情页底部的状态条（player__getting_url / player__loading / player__caching）只画
// 在应用内，从不进 artist（卡片歌词区唯一字段）——起播放曲目时卡片歌词区就是一片空白，
// 而详情页已经有歌词 / 状态在动。这里把状态文案接到同一条字段上：
//   非空 → 立即覆盖 artist（并重发 + 重绘），此后 0.05s 时钟与 JS 逐行通路都让位
//        （见 LXNowPlayingLyricStep 的状态分支与 LXSetNowPlayingCurrentLine 的守卫）；
//   空   → 撤销覆盖，并立即把当前行仲裁回来：有时间轴与锚点走 LXNowPlayingLyricStep
//        （与行改写同一条路径），否则只在「卡片上还留着这条状态文案」时才清掉自己写的那份
//        （避免误伤歌名 / 歌手这类非歌词文本）。
// 与行仲裁同一把锁：写入 / 撤销与 20Hz 时钟、JS 逐行通路互斥，不会交错出中间帧。
static void LXSetNowPlayingStatusText(NSString *text) {
  @synchronized (LXLyricLock()) {
    NSString *incoming = [text isKindOfClass:[NSString class]] ? text : @"";
    NSString *trimmed = [incoming stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *previous = LXNowPlayingStatusText;
    LXNowPlayingStatusText = trimmed.length > 0 ? [trimmed copy] : nil;
    if (LXNowPlayingStatusText != nil) {
      NSString *lyricFieldKey = LXNowPlayingLyricFieldKey();
      NSString *statusArtist = [LXNowPlayingInfoCache[lyricFieldKey] isKindOfClass:[NSString class]]
        ? LXNowPlayingInfoCache[lyricFieldKey]
        : nil;
      if ([statusArtist isEqualToString:LXNowPlayingStatusText]) return;
      if (LXNowPlayingLyricInTitle) {
        LXNowPlayingInfoCache[MPMediaItemPropertyTitle] = LXNowPlayingStatusText;
      } else {
        LXNowPlayingInfoCache[MPMediaItemPropertyArtist] = LXNowPlayingStatusText;
      }
      LXApplyNowPlayingInfo();
      LXForceNowPlayingCardRepaint();
      return;
    }
    if (LXNowPlayingLyricLines.count > 0 && LXNowPlayingLyricAnchorSystemMs > 0) {
      LXNowPlayingLyricStep();
      return;
    }
    // 【第 176 轮】时间轴在、锚点还没就绪：step 会按「无锚点」早退，撤销状态文案后
    // 卡片就空着。这里直接落到第一条有文本的行（与时间轴装载时的兜底同口径）。
    if (LXNowPlayingLyricLines.count > 0) {
      NSString *firstText = nil;
      for (NSDictionary *item in LXNowPlayingLyricLines) {
        NSString *lineText = [item[@"text"] isKindOfClass:[NSString class]] ? item[@"text"] : nil;
        if (lineText.length > 0) { firstText = lineText; break; }
      }
      NSString *lyricFieldKey = LXNowPlayingLyricFieldKey();
      NSString *currentArtist = [LXNowPlayingInfoCache[lyricFieldKey] isKindOfClass:[NSString class]]
        ? LXNowPlayingInfoCache[lyricFieldKey]
        : nil;
      if (firstText.length > 0 && ![currentArtist isEqualToString:firstText]) {
        LXNowPlayingInfoCache[lyricFieldKey] = firstText;
        LXApplyNowPlayingInfo();
        LXForceNowPlayingCardRepaint();
      }
      return;
    }
    NSString *lyricFieldKey = LXNowPlayingLyricFieldKey();
    NSString *statusArtist = [LXNowPlayingInfoCache[lyricFieldKey] isKindOfClass:[NSString class]]
      ? LXNowPlayingInfoCache[lyricFieldKey]
      : nil;
    if (previous.length > 0 && [statusArtist isEqualToString:previous]) {
      LXNowPlayingInfoCache[lyricFieldKey] = @"";
      LXApplyNowPlayingInfo();
      LXForceNowPlayingCardRepaint();
    }
  }
}

// 【第 50 轮】逐行「快速通路」：把 JS 逐行钩子的当前行直接写进卡片歌词区。
// 用户原话（第 50 轮第 1 条）：「我发现歌曲在播放过程中，锁屏和灵动岛界面的歌词换行
// 延迟太高了，取消延迟换行」。
// 之前逐行文本要经 updateMetaData（发布前先取一次引擎位置快照 = 一次桥往返）→ 500ms
// 发布冷却合并 → updateNowPlayingInfo → 发布前仲裁，卡片换行比详情页大歌词（同一个
// onLyricPlay 事件）慢一截；这条通路把同一事件的文本一次轻量桥调用直接落到 artist 上，
// 详情页换行的那一刻卡片就换行，也不再依赖原生时钟的锚点健康度（冻结 / 停钟期间逐行
// 通路照样准时）。原生时钟仍是行权威：0.05s 内按「绝不回退」的仲裁把游标对齐，锚点
// 漂移 / seek 后的纠偏口径一字未改。
// 状态文案覆盖期间一律忽略（状态优先）；文本与当前一致不重发（幂等）。
static void LXSetNowPlayingCurrentLine(NSString *text) {
  @synchronized (LXLyricLock()) {
    if (LXNowPlayingStatusText.length > 0) return;
    NSString *line = [text isKindOfClass:[NSString class]] ? text : @"";
    // 【第 176 轮】空串不得覆盖已显示的时间轴行：LRC 里的空白行 / 解析器重置会把
    // artist 刷成空，卡片要等下一句有文本的行才恢复（用户报的「显示约 1 秒后变空白」）。
    // 真正要清行的两条路（关闭蓝牙歌词 / 清空时间轴）都走 setNowPlayingLyrics([])，
    // 空时间轴时这里不会拦。
    if (line.length == 0 && LXNowPlayingHasLyricTimeline()) return;
    NSString *lyricFieldKey = LXNowPlayingLyricFieldKey();
    NSString *currentArtist = [LXNowPlayingInfoCache[lyricFieldKey] isKindOfClass:[NSString class]]
      ? LXNowPlayingInfoCache[lyricFieldKey]
      : nil;
    if ([currentArtist isEqualToString:line]) return;
    if (LXNowPlayingLyricInTitle) {
      LXNowPlayingInfoCache[MPMediaItemPropertyTitle] = line;
    } else {
      LXNowPlayingInfoCache[MPMediaItemPropertyArtist] = line;
    }
    LXApplyNowPlayingInfo();
    LXForceNowPlayingCardRepaint();
  }
}

// 【第 101 轮】原生持有的「最后播放进度」：写在喂**锁屏进度条**的同一处（1Hz 心跳），所以它
// 与用户在锁屏看到的值严格同源；而且这个心跳在后台照样跑 —— 强杀前最后一次写入必然是接近
// 真实位置的。JS 侧那几次落盘之所以时好时坏，是因为「暂停后退出 / 强杀」那一刻 JS 已经停了；
// 让原生记，才是这件事的正确主人。
// 【第 105 轮·删除第 104 轮】`LXBufferingSilenced` 停声模型整条删除。现场：**倒退 seek（甚至拖到
// 0:00）必然触发引擎补货 → 那一刻静音 ⇒ 位置冻住、看门狗卡住、拖动无效、暂停键没反应**。
// 结论（这一条写死，别再试「旗子静音」）：本引擎的环形缓冲决定了「缓冲期静音」必然与 seek /
// 位置时钟 / 看门狗打架。**真正的断流本来就没数据、自然无声**，不需要旗子；而「seek 引起的
// 补货」根本不该对外宣告 buffering —— 修在 JS 侧（controller 的 buffering 分支按 seek 宽限忽略）。

static void LXSavePlaybackProgress(double positionSeconds, double durationSeconds) {
  if (!(positionSeconds >= 0) || !(durationSeconds > 0)) return;
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  [defaults setDouble:positionSeconds forKey:@"LXSavedProgressTime"];
  [defaults setDouble:durationSeconds forKey:@"LXSavedProgressDuration"];
  [defaults setDouble:[[NSDate date] timeIntervalSince1970] forKey:@"LXSavedProgressAt"];
}

static void LXNowPlayingLyricStep(void) {
  @synchronized (LXLyricLock()) {
    NSNumber *cachedRate = [LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] isKindOfClass:[NSNumber class]]
      ? LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate]
      : nil;
    double rate = cachedRate.doubleValue;
    // 速率缓存为 0、但控制中心播放态是「播放中」：缓存被一次 pause 发布写成 0，
    // 而此前的逐行歌词元数据不带 playbackRate，缓存永远不会被恢复——此时若按
    // 「暂停」处理，歌词时钟会永久冻结在锚点行，表现为控制中心歌词不再实时同步。
    // 这里以播放态兜底恢复速率（LXDefaultNowPlayingRate 在 Playing 时返回 1、
    // 否则返回 0），并把恢复值写回缓存，避免系统也按 rate=0 停止外推。
    // 真·暂停/停止：时钟不外推（歌词不自行前进）。但**行仲裁仍要走完**——暂停中
    // 切歌、或重新装载时间轴时，锁屏/灵动岛必须显示暂停点对应的那一行，而不是上一首
    // 残留的句子（旧行为直接 return，卡片会一直留着旧行，直到恢复播放才跳过来）。
    // 注意时钟本身在非 Playing 时已被 LXSyncNowPlayingLyricTimer 停掉，所以这里
    // 只服务于显式调用（元数据发布 / 时间轴装载 / 下拉重绘），不产生净唤醒。
    BOOL paused = NO;
    if (rate <= 0) {
      NSNumber *fallbackRate = LXDefaultNowPlayingRate();
      if (fallbackRate.doubleValue <= 0) paused = YES;
      else {
        rate = fallbackRate.doubleValue;
        LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] = fallbackRate;
      }
    }
    BOOL appActive = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;

#if LX_LYRIC_DEBUG
    // 诊断模式：非前台时每 tick 把时钟状态写入卡片（普通链路停用）
    if (!appActive) {
      static NSInteger dbgTick = 0;
      dbgTick += 1;
      NSString *mark;
      if (LXNowPlayingLyricLines.count == 0) {
        mark = @"无时间轴";
      } else if (LXNowPlayingLyricAnchorSystemMs <= 0) {
        mark = @"无锚点";
      } else {
        double positionMs = LXNowPlayingClockHold
          ? LXNowPlayingLyricAnchorElapsedMs
          : LXNowPlayingLyricAnchorElapsedMs + ((CACurrentMediaTime() * 1000.0) - LXNowPlayingLyricAnchorSystemMs) * rate;
        NSUInteger lo = 0, hi = LXNowPlayingLyricLines.count - 1;
        NSInteger found = -1;
        while (lo <= hi) {
          NSUInteger mid = lo + (hi - lo) / 2;
          double lineTime = [LXNowPlayingLyricLines[mid][@"time"] doubleValue];
          if (lineTime <= positionMs) { found = (NSInteger)mid; lo = mid + 1; }
          else { if (mid == 0) break; hi = mid - 1; }
        }
        NSString *text = found >= 0 ? LXNowPlayingLyricLines[(NSUInteger)found][@"text"] : nil;
        mark = (text.length > 12 ? [text substringToIndex:12] : text) ?: @"无行";
        // 前缀带冻结标志与速率：区别「时钟被 hold 冻结」（冻:，文本不再前进但 D 计数
        // 前进）与「时钟行走但卡片不重绘」（走:，文本与 D 同停时=不重绘）。
        mark = [NSString stringWithFormat:@"%@R%.1f %@",
                LXNowPlayingClockHold ? @"冻:" : @"走:", rate, mark];
        }
        LXNowPlayingInfoCache[LXNowPlayingLyricFieldKey()] = [NSString stringWithFormat:@"D%ld %@", (long)dbgTick, mark ?: @""];
      LXApplyNowPlayingInfo();
      return;
    }
#endif

    if (LXNowPlayingLyricAnchorSystemMs <= 0) return;
    // 时钟冻结（缓冲/暂停等非播放态，由 RNTP state 事件置位）：停在最后已知的
    // 引擎位置，不随墙钟外推——音频微缓冲走走停停时，外推持续超前正是
    // "同步一句停一会、隔几句又同步"的根因
    double positionMs = paused
      ? LXNowPlayingLyricAnchorElapsedMs // 暂停：停在锚点位置（不外推），仅用于行仲裁
      : (LXNowPlayingClockHold
        ? LXNowPlayingLyricAnchorElapsedMs
        : LXNowPlayingLyricAnchorElapsedMs + ((CACurrentMediaTime() * 1000.0) - LXNowPlayingLyricAnchorSystemMs) * rate);

    // 【第 188 轮】开局前 6 秒自动位置不回退（与元数据/JS 同口径）：原生时钟在起播
    // 窗口可能先外推到前面，引擎重锚后位置变低；直接把低值写回卡片就是
    // 0:05 → 0:02。保持缓存里的较大值，等音频追上。用户 seek 走状态/元数据发布
    // （那两条有自己的通道），不靠这一拍降值。
    if (!paused) {
      NSNumber *cachedElapsedForHold = LXNowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime];
      if ([cachedElapsedForHold isKindOfClass:[NSNumber class]]) {
        double cachedSec = cachedElapsedForHold.doubleValue;
        double positionSec = positionMs / 1000.0;
        if (cachedSec > 0.5 && cachedSec < 6.0 && positionSec >= 1.0 && positionSec < cachedSec - 0.3) {
          positionMs = cachedSec * 1000.0;
        }
      }
    }

    // 【第 125 轮】最后 10 秒 URL 预取的原生触发点（每首一次，与前后台无关）。
    // JS 的 playProgressChanged 只在 App active 时发布：锁屏 / 灵动岛 / 切后台时
    // 一条进度拍都没有，预取整条失联（用户实测：只有主界面进度条在时才预取）。
    // 放在状态文案与「无时间轴」两个早退之前：无歌词的歌、显示状态文案时也要预取。
    if (!paused) {
      double totalDurationSeconds = [LXNowPlayingInfoCache[MPMediaItemPropertyPlaybackDuration] doubleValue];
      double positionSeconds = positionMs / 1000.0;
      double remainingSeconds = totalDurationSeconds - positionSeconds;
      NSString *currentMusicId = LXNowPlayingMusicId;
      if (totalDurationSeconds > 10.0 && remainingSeconds > 0.0 && remainingSeconds <= 10.0 &&
          currentMusicId.length > 0 &&
          ![LXNowPlayingPreloadFiredMusicId isEqualToString:currentMusicId]) {
        LXNowPlayingPreloadFiredMusicId = [currentMusicId copy];
        [[NSNotificationCenter defaultCenter] postNotificationName:LXPlayerPreloadNextNotificationName
                                                            object:nil
                                                            userInfo:@{ @"position": @(positionSeconds), @"musicId": currentMusicId }];
      }
    }

    // 【第 46 轮】锁屏 / 灵动岛「每秒对表」（用户第 46 轮第 1 条：「进度时间没有按秒加载，
    // 而是按歌词换行才跳转……确保锁屏和灵动岛界面的所有功能正常刷新显示，按钮，音频可视化，
    // 歌词，进度条等，按照每秒刷新」）。
    //
    // 卡片左侧的已播放时间与右侧倒计时由 info 里的 ElapsedPlaybackTime + PlaybackRate 决定。
    // 本函数此前**只在歌词换行时**才把外推位置写回缓存并重发（见下面「重发前刷新系统进度
    // 基线」那一段），而 4Hz 位置事件只在前台发（下一段）、熄屏时歌词时钟还会被
    // LXIsScreenTrustedOff 停掉 —— 于是锁屏期间卡片的进度基线只随歌词换行前进，用户看到的
    // 就是「按歌词换行才跳转」；没有歌词的歌更是一整首都不动（下面 lines.count == 0 会早退，
    // 根本走不到换行那一段）。
    //
    // 这里补一条 ~1Hz 的心跳：把当前外推位置写回缓存、走唯一写入口全量重发一次
    // （info / playbackState / 六个 enabled 同源同刻），位置与快照戳成对更新 —— 歌词锚点读的
    // 就是这一对（与换行段同一条约定，值推进而戳不动会把歌词时钟推超前）。
    //
    // 与第 43 轮删掉的「1s 可用性看门狗」的区别（关键，别混为一谈）：那条**只重写六个
    // enabled**、不重发 info / playbackState，显示态一旦落在后面，它就把「卡片显示 ⏸ 而
    // pauseCommand 已被关掉」这类分叉**钉死**；本心跳写的是**外推位置**、且走的是唯一写入口，
    // 显示层与启停层在同一次主线程写入里一起对齐 —— 它只会让卡片更接近真相，钉不死任何分叉。
    //
    // 只在「真在播放」且「没有外推冻结」时跳：LXNowPlayingClockHold（缓冲 / 暂停停走）时
    // 位置被冻结，每秒把冻结值写回去会让进度条每秒往回跳一格。周期按现有 tick 计数达成
    // （时钟 0.05s，20 拍 = 1.0s）：不新建定时器、不新增唤醒源（第 42 轮省电口径）。
    double elapsedRefreshNowMs = CACurrentMediaTime() * 1000.0;
    if (!paused && !LXNowPlayingClockHold && elapsedRefreshNowMs - LXNowPlayingElapsedRefreshAtMs >= 1000.0) {
      LXNowPlayingElapsedRefreshAtMs = elapsedRefreshNowMs;
      LXNowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(positionMs / 1000.0);
      LXNowPlayingElapsedSnapshotAtMs = elapsedRefreshNowMs;
      LXApplyNowPlayingInfo();
    }

    // 【第 101 轮】原生落盘「最后播放进度」：与喂锁屏的 `ElapsedPlaybackTime` **同值同源**、只在
    // 「真在播放且没有外推冻结」时写（与上面 1Hz 对表同一组闸门），每拍下限 5s（第 216 轮：
    // 强杀兜底不需要秒级精度，JS 的 pause/stop 边沿另有立即落盘；锁屏亮屏时唤醒减 80%）。
    // 独立成块而不并进上面那段心跳：那一段被契约逐字钉住（lockscreen-tap 的 g1/g3/g7）。
    // 【第 262 轮】原生落盘 5s → 15s：强杀兜底不需要秒级精度，JS 的 pause/stop 边沿
  // 另有立即落盘；锁屏播放时少 2/3 的 CFPreferences 周期 I/O 唤醒。
  if (!paused && !LXNowPlayingClockHold && elapsedRefreshNowMs - LXNowPlayingProgressSavedAtMs >= 15000.0) {
      LXNowPlayingProgressSavedAtMs = elapsedRefreshNowMs;
      // 本函数是 **C 函数**（没有 self）：时长从 Now Playing 缓存取（与喂锁屏同一份）
      double totalDurationSeconds = [LXNowPlayingInfoCache[MPMediaItemPropertyPlaybackDuration] doubleValue];
      LXSavePlaybackProgress(positionMs / 1000.0, totalDurationSeconds);
    }

    // 位置事件枢纽：前台播放时把外推位置广播给 JS，驱动进度条等 UI。后台/熄屏不发
    // （无 UI 需要更新）；暂停也不发（位置不变，JS 自己知道暂停点）。
    // 【第 57 轮】节流到 250ms：时钟是 20Hz（第 47 轮，为歌词换行延迟服务），原先每拍都
    // 发 ⇒ 20Hz 桥接事件（桥接 → JS 处理器 → store 派发 → 进度组件重渲染）。250ms 与 JS
    // 侧既有设计同档（慢校准 1s、seek 收敛 2s、进度条 tick 不挂过渡），观感无差异；歌词
    // 换行仍走 20Hz。**单独嵌套一层**、不并进上面的闸门条件：那一行是契约脚本
    // （lockscreen-tap 的 g7 反例、lyric-arbitration ⑥）逐字钉住的锚点，换行即锚点漂移。
    if (!paused && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
      if (elapsedRefreshNowMs - LXNowPlayingPositionBroadcastAtMs >= 250.0) {
        LXNowPlayingPositionBroadcastAtMs = elapsedRefreshNowMs;
        [[NSNotificationCenter defaultCenter] postNotificationName:LXPlayerPositionNotificationName
                                                            object:nil
                                                            userInfo:@{ @"position": @(positionMs / 1000.0), @"rate": @(rate) }];
      }
    }
    // 【第 50 轮】状态文案覆盖：非空时歌词区显示状态（歌曲链接获取中 / 歌曲加载中 /
    // 缓存中…），整段行仲裁让位（状态优先于时间轴行与 JS 逐行通路）。放在这一拍的理由：
    // 上面 ~1Hz 心跳（每秒对表）与前台位置事件照常跑 —— 状态期间进度不失联；暂停 /
    // 冻结（LXNowPlayingClockHold）的计时口径不变。文本未变的重复拍不重发（幂等）。
    if (LXNowPlayingStatusText.length > 0) {
      NSString *lyricFieldKey = LXNowPlayingLyricFieldKey();
      NSString *statusArtist = [LXNowPlayingInfoCache[lyricFieldKey] isKindOfClass:[NSString class]]
        ? LXNowPlayingInfoCache[lyricFieldKey]
        : nil;
      if (![statusArtist isEqualToString:LXNowPlayingStatusText]) {
        if (LXNowPlayingLyricInTitle) {
          LXNowPlayingInfoCache[MPMediaItemPropertyTitle] = LXNowPlayingStatusText;
        } else {
          LXNowPlayingInfoCache[MPMediaItemPropertyArtist] = LXNowPlayingStatusText;
        }
        LXApplyNowPlayingInfo();
        LXForceNowPlayingCardRepaint();
      }
      return;
    }
    if (LXNowPlayingLyricLines.count == 0) return;
    // 二分查找当前行（lines 按 time 升序）
    NSUInteger lo = 0, hi = LXNowPlayingLyricLines.count - 1;
    NSInteger found = -1;
    while (lo <= hi) {
      NSUInteger mid = lo + (hi - lo) / 2;
      double lineTime = [LXNowPlayingLyricLines[mid][@"time"] doubleValue];
      if (lineTime <= positionMs) { found = (NSInteger)mid; lo = mid + 1; }
      else { if (mid == 0) break; hi = mid - 1; }
    }
    // ---- 行仲裁（2026-10-02「锁屏/灵动岛歌词短暂显示错行，随后才跳到当前行」）----
    // 游标 LXNowPlayingLyricIndex 只记录「原生时钟上次写入的行」，而前台 JS 逐行
    // 通路（onLyricPlay → updateMetaData → artist）直接写缓存、不经过这里，两条
    // 通路可能不同步。旧实现按「found == 游标」短路返回：JS 刚写下的错行（后台
    // 期间排队的陈旧行事件、装载窗口的空行、debounce 合并后的错行）会一直留在
    // 卡片上，直到下一次真实换行才被纠正——这正是「短暂不一致，然后跳转」。
    // 现在改为**以 artist 实际文本为准**仲裁，目标只有一个：卡片文本在任何时刻
    // 都等于当前外推位置（found）对应的行。
    NSString *lyricFieldKey = LXNowPlayingLyricFieldKey();
    NSString *currentArtist = [LXNowPlayingInfoCache[lyricFieldKey] isKindOfClass:[NSString class]]
      ? LXNowPlayingInfoCache[lyricFieldKey]
      : nil;
    // artist 命中时间轴的哪一行（-1 = 空 / 不是任何一行：上一首残留、歌手名…）
    NSInteger artistLine = -1;
    if (currentArtist.length > 0) {
      // 【第 77 轮】文本没变就走缓存（那一拍不再线性扫表）；变了才重扫并记下结果
      if (LXNowPlayingArtistLineText != nil && [LXNowPlayingArtistLineText isEqualToString:currentArtist]) {
        artistLine = LXNowPlayingArtistLineIndex;
      } else {
        for (NSUInteger i = 0; i < LXNowPlayingLyricLines.count; i++) {
          NSString *lineText = LXNowPlayingLyricLines[i][@"text"];
          if ([lineText isKindOfClass:[NSString class]] && [currentArtist isEqualToString:lineText]) {
            artistLine = (NSInteger)i;
            break;
          }
        }
        LXNowPlayingArtistLineText = currentArtist;
        LXNowPlayingArtistLineIndex = artistLine;
      }
    }
    // 【第 103 轮·回退第 100 轮】第 100 轮把「前奏钳位」提到「JS 领先」判断之前、并用
    // `introClamped` 屏蔽 JS 文本 —— 现场变成「歌词只显示几秒又变空白」，比原来的「首行缺一下」
    // 严重得多。这里退回第 97 轮的排列：先认 JS 领先（不倒退文本），再在前奏段钳到首行。
    // 「显示几秒又空白」的下一步是查「谁把 artist 清掉」（时间轴被清 / 空行分支），不再动闸位。
    // 时钟落后于 JS（artist 是更靠后的一行，含前奏窗口的 found < 0）：保留 JS 文本、
    // 只把游标推上去。**绝不回退文本**——回退就是用户看到的「跳回上一句」。
    // 典型来源：updateMetaData 有 500ms 发布冷却，JS 已换行而锚点尚未推进。
    // 【第 116 轮】「领先」只认「该行时间已经到」：JS 逐行通路在前奏段写下的下一行
    // （时间还没到）不算领先 —— 否则首行（「歌手 - 歌名」这条头行）永远没机会显示。
    // 【第 175 轮】容差 500ms → 150ms：JS 引擎按 offset 100ms 提前换行，150ms 足够
    // 接纳它的领先；500ms 则会把「离下一行还有半秒」的前奏/短头行直接跳过去，
    // 用户看到的就是第一行不显示、换行也像被提前吞掉。
    BOOL artistLineTimeReached = artistLine >= 0 &&
      [[LXNowPlayingLyricLines[(NSUInteger)artistLine] objectForKey:@"time"] doubleValue] <= positionMs + 150.0;
    if (artistLine >= 0 && artistLine > found) {
      if (artistLineTimeReached) {
        LXNowPlayingLyricIndex = artistLine;
        return;
      }
    }
    if (found < 0) {
      // 列表非空 ⇒ 钳到第 0 行（首行本来就在，只是还没到它的时间）；列表为空（真没歌词）
      // 才保留原来的「清空残留文本」口径。
      if (LXNowPlayingLyricLines.count > 0) {
        found = 0;
      } else {
        LXNowPlayingLyricIndex = -1;
        if (artistLine >= 0 || currentArtist.length == 0) return;
        LXNowPlayingInfoCache[lyricFieldKey] = @"";
        LXApplyNowPlayingInfo();
        LXForceNowPlayingCardRepaint();
        return;
      }
    }
    NSString *text = LXNowPlayingLyricLines[(NSUInteger)found][@"text"];
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return;
    if (artistLine == found) {
      // 已是当前行（JS 通路先写对）：只对齐游标，静默跳过，避免重复发布
      LXNowPlayingLyricIndex = found;
      return;
    }
    // 其余（空 / 上一首残留 / JS 落后于时钟的陈旧行）：立即改写为当前行 + 刷新
    // 系统进度基线 + 重绘。陈旧行不能等下一拍——用户第一眼就会看到它。
    LXNowPlayingLyricIndex = found;
    // 重发前刷新系统进度基线：缓存里的 ElapsedPlaybackTime 是上次发布时的值，
    // 直接重发会把系统进度外推基线拉回旧值（每次换行进度条后跳、左侧时间倒退）。
    // 改写为当前外推位置（行变化只在播放中发生，positionMs 即「现在」的位置），
    // 并与快照戳成对更新为现在（歌词锚点重锚读同一缓存对，值/戳错配会推超前）
    LXNowPlayingInfoCache[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(positionMs / 1000.0);
    LXNowPlayingElapsedSnapshotAtMs = CACurrentMediaTime() * 1000.0;
    if (LXNowPlayingLyricInTitle) {
      LXNowPlayingInfoCache[MPMediaItemPropertyTitle] = text;
    } else
    LXNowPlayingInfoCache[MPMediaItemPropertyArtist] = text;
    // 热路径（每次换行）不得写 NSLog：NSLog 同步写 Apple System Log，锁屏后台期间
    // 每次换行都会唤醒 I/O，是后台耗电的可观来源之一。需要诊断时用
    // LX_LYRIC_DEBUG 分支（写卡片 artist）而非日志。
    LXApplyNowPlayingInfo();
    // 行变化后立即重发一次媒体卡片信息（把刚写入的歌词行推给系统）。
    // 【第 36 轮第 5 条】这里以前额外把 playbackState 切反 60ms 来「逼」系统重绘 ——
    // 那 60ms 内显示出来的按钮与命令 enabled 互相矛盾，用户的点击会被静默吞掉，
    // 已删除；现在只做与 LXApplyNowPlayingInfo 同源的重发。
    LXForceNowPlayingCardRepaint();
  }
}

// 【第 78 轮第 3 条 → 第 81 轮第 1 条回退】这里曾有一套「按下一行边界重挂的一次性拍」
// （上下限常量 + 距下一行边界的计算 + 重挂入口），已被整体删除：那版被用户现场判为回归
// （「锁屏和灵动岛的歌词不会更新了」）。现在的口径是**固定周期 0.025s 的重复定时器**，
// 见下面的 LXStartNowPlayingLyricTimer。

static void LXStartNowPlayingLyricTimer(void) {
  if (LXNowPlayingLyricTimer != nil) return;
  LXNowPlayingLyricQueue = dispatch_queue_create("com.lxmusic.nowplaying.lyric", DISPATCH_QUEUE_SERIAL);
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, LXNowPlayingLyricQueue);
  // 【第 81 轮第 1 条·回退】退回**固定周期 0.025s（40Hz）的重复定时器** —— 第 77 轮那版、已验证
  // 可用（锁屏 / 灵动岛歌词正常更新）的形态。第 78 轮改成「按下一行边界重挂的一次性拍」之后，
  // 用户报「锁屏和灵动岛的歌词不会更新了，而且和声音不同步」：一次性链一旦在哪一处断掉
  // （重挂没生效 / 源被取消后没人重建）就是**永久停更**，重复定时器天然不会。25ms 的换行延迟与
  // 用户可感知差别极小，「更快」这条路不值得拿「可能停更」去换。
  // 每拍只做一次二分查找 + 一次「artist 文本没变就跳过扫行」的比对（第 77 轮的缓存）。
  // 省电口径（第 42 轮）不受影响：时钟只在「播放中且屏幕可信为亮」时存在，暂停/熄屏/无歌词停钟。
  dispatch_source_set_timer(timer,
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.025 * NSEC_PER_SEC)),
                            (uint64_t)(0.025 * NSEC_PER_SEC),
                            (uint64_t)(0.01 * NSEC_PER_SEC));
  dispatch_source_set_event_handler(timer, ^{ LXNowPlayingLyricStep(); });
  dispatch_resume(timer);
  LXNowPlayingLyricTimer = timer;
  // 【第 188 轮】创建行保留 0.025（契约锚点），实际稳态由下面按前后台重设：
  // 前台 20Hz（换行 ≤50ms，肉眼无差）、锁屏/后台 10Hz。原 40Hz 在锁屏/灵动岛
  // 场景是持续唤醒源，且行级歌词并不需要 40Hz。
  LXUpdateNowPlayingLyricTickRate();
}

static void LXUpdateNowPlayingLyricTickRate(void) {
  if (LXNowPlayingLyricTimer == nil) return;
  BOOL active = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
  // 【第 262 轮】没有歌词时间轴时不需要 20/10Hz：前台位置广播只要 ≥4Hz（250ms 节流），
  // 锁屏那边只剩 1Hz 对表 + 5s 落盘。无歌词降到前台 10Hz / 后台 2Hz，
  // 有歌词仍保持 20Hz / 10Hz（换行延迟与灵动岛观感不变）。
  BOOL hasLyrics = NO;
  @synchronized (LXLyricLock()) {
    hasLyrics = LXNowPlayingLyricLines.count > 0;
  }
  double interval = active
    ? (hasLyrics ? 0.05 : 0.1)
    : (hasLyrics ? 0.1 : 0.5);
  dispatch_source_set_timer(LXNowPlayingLyricTimer,
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)),
                            (uint64_t)(interval * NSEC_PER_SEC),
                            (uint64_t)(0.01 * NSEC_PER_SEC));
}

// 停止歌词时钟（无歌词 / 停播 / 蓝牙歌词关闭时调用）。
// 为什么必须能停：该时钟是 20Hz（0.05s）的原生 GCD 定时器，设计上「不依赖主
// RunLoop」以便控制中心盖住 App 时仍刷新歌词——代价是**创建后永不停止**。此前
// 只在歌词非空时启动、从不停钟：切到一首无歌词的歌、停止播放、或清空时间轴后，
// 它仍会按 20Hz 永久唤醒 CPU（锁屏后台期间 CPU 本应深度睡眠），是「播放 1 小时
// 掉 10% 电」的主要后台耗电源之一。停钟后 dispatch_source_cancel 释放内核定时器，
// 再次 setNowPlayingLyrics 非空时会经 LXStartNowPlayingLyricTimer 重建。
static void LXStopNowPlayingLyricTimer(void) {
  if (LXNowPlayingLyricTimer == nil) return;
  dispatch_source_cancel(LXNowPlayingLyricTimer);
  LXNowPlayingLyricTimer = nil;
  LXNowPlayingLyricQueue = nil;
}

// 【第 23 轮】锁屏卡片歌词时钟的「亮度证据」熄屏门。
// 用户现象：亮度调到最低后看锁屏卡片，歌词不再滚动（20Hz 时钟被停）。
// 根因：UIScreen.brightness 的 0.0 同时是「最低亮度（minimum brightness）」与「熄屏」；
// 用 brightness > 0 判「亮屏」会把最低亮度误判成熄屏；且最低亮度下屏幕亮/灭时亮度值
// 恒为 0（可能连亮度变化通知都不发），误判后无法自愈。
// 口径（不确定一律按亮处理，宁可不省电也不冻歌词）：亮度 0 时，只有「刚才明显亮过
// （>= LXScreenOffTrustBrightness）」才认定熄屏（= 从亮屏硬关屏）；最低亮度 / 暗环境
// 自动亮度 / 渐暗到 0 / 从未观测到非零亮度，全部按亮处理。
// 证据只在读到非零亮度时更新（0 不能当证据，它就是被怀疑的那一侧）；记录点两处：
// 亮度变化通知（先记录再判定）与回前台（兜底取证）。
// 可见性门控其余部分与「不降频」结论不变（0.05s 原速，方案 a 仍否决）。
static double LXLastNonZeroBrightness = 0;
static const double LXScreenOffTrustBrightness = 0.3;

// 记录亮度证据：只在非零时更新（0 覆盖会把「刚才是亮的」抹掉）。
static void LXRememberScreenBrightness(void) {
  CGFloat brightness = UIScreen.mainScreen.brightness;
  if (brightness > 0) LXLastNonZeroBrightness = brightness;
}

// 熄屏判定：亮度非零 → 按亮；亮度 0 → 只有「刚才明显亮过」才可信（从亮屏硬关屏）。
static BOOL LXIsScreenTrustedOff(void) {
  if (UIScreen.mainScreen.brightness > 0) return NO;
  return LXLastNonZeroBrightness >= LXScreenOffTrustBrightness;
}

// 时钟生命周期守卫：只在「正在播放」时才让 20Hz 时钟运行。
// 暂停 / 停止 / 空闲时停钟——这些状态下 tick 里 rate ≤ 0 会立刻早退（不做任何事），
// 但 20Hz 的唤醒本身仍在阻止 CPU 深度睡眠，是锁屏后台的净耗电。播放态恢复时
// （LXNowPlayingState 由 JS 的 play 发布置为 Playing，或元数据发布触发同步）重建。
// 注意：时钟同时承担「前台 4Hz 位置事件 → JS 进度条」的枢纽职责，故只要在播放
// 就必须运行（不能只在有歌词时运行，否则无歌词的歌在前台进度条失去平滑驱动，
// 退化为 1s 慢校准的跳变）。
static void LXSyncNowPlayingLyricTimer(void) {
  // 【第 23 轮】熄屏（亮度证据可信）时也走停钟：卡片不可见，20Hz 是净唤醒；
  // 判定一律走 LXIsScreenTrustedOff——不确定按亮，绝不因亮度误判冻结歌词。
  // 【第 83 轮第 1 条】再加一道**前台豁免**：亮度证据在「暗环境自动亮度 / 手动拉到最暗」时
  // 也会落到 0，而那时 App 明明是前台可见的 —— 光按亮度停钟会把前台 4Hz 位置事件一起停掉
  //（时钟同时是进度条位置事件的唯一源），用户看到的是「进度条变成一秒一格」。所以：
  // 只要 App 是前台 active，就**不认**熄屏判断；只有退到后台 / inactive 时才允许按亮度停钟。
  // 【第 188 轮】外推冻结（起播未确认 / 缓冲 / 暂停）时不跑时钟：它此刻既不推进
  // 位置也不做 1Hz 对表，留着只是纯唤醒。解除冻结的那一拍（正速率元数据或
  // Playing+正速率状态发布）会重新调用本函数把钟起回来。
  BOOL foregroundActive = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
  if (LXNowPlayingState == MPNowPlayingPlaybackStatePlaying && !LXNowPlayingClockHold && (foregroundActive || !LXIsScreenTrustedOff())) {
    LXStartNowPlayingLyricTimer();
  } else {
    LXStopNowPlayingLyricTimer();
  }
}

// 歌词时间轴变化（新歌加载 / 换行集）：整组替换并重置行游标。
// positionMs/snapshotAtMs/ageMs（可空，2026-10-02 装载原子化）：JS 在 setLyric
// 完成时把当时的引擎位置快照随行一起回传，原生在**同一次调用内**重锚 + 仲裁出
// 当前行，不留「时间轴已换、卡片仍是旧行/空行，要等下一拍（最坏 0.05s 时钟 +
// 60ms 重绘翻转）」的窗口——锁屏/灵动岛在换歌、切歌词页面时会看到的那段错行。
// 只传 lines 的老调用仍兼容：退回按缓存里的 (elapsed, 戳) 重锚。
static void LXSetNowPlayingLyricLines(NSArray<NSDictionary *> *lines, NSNumber *positionMs, NSNumber *snapshotAtMs, NSNumber *ageMs) {
  NSMutableArray<NSDictionary<NSString *, id> *> *merged = [NSMutableArray array];
  for (NSDictionary *item in lines) {
    NSNumber *time = [item[@"time"] isKindOfClass:[NSNumber class]] ? item[@"time"] : nil;
    NSString *text = [item[@"text"] isKindOfClass:[NSString class]] ? item[@"text"] : nil;
    if (time == nil || time.doubleValue < 0 || text.length == 0) continue;
    [merged addObject:@{ @"time": time, @"text": text }];
  }
  @synchronized (LXLyricLock()) {
    LXNowPlayingLyricLines = merged.count ? merged : nil;
    LXNowPlayingLyricIndex = -1;
    // 【第 77 轮】时间轴换了 ⇒ artist→行号 的查表缓存作废
    LXNowPlayingArtistLineText = nil;
    LXNowPlayingArtistLineIndex = -1;
  }
  if (positionMs != nil) {
    LXReanchorNowPlayingLyric(positionMs.doubleValue,
                             snapshotAtMs ? snapshotAtMs.doubleValue : 0,
                             ageMs ? ageMs.doubleValue : 0);
  } else if (LXNowPlayingLyricAnchorSystemMs <= 0) {
    // 【第 124 轮】没有任何位置快照、也还没有旧锚点（起播最早期）：按 0 锚定一次。
    // 不锚的话 LXNowPlayingLyricStep 会在「无锚点」处早退，前奏首行永远没机会显示，
    // 歌词区就是用户报的那段空白。
    LXReanchorNowPlayingLyric(0, 0, 0);
  } else {
    LXRefreshNowPlayingLyricAnchor();
  }
  // 时间轴非空 → 装载同刻仲裁一次：卡片在第一帧就是当前位置对应的行。
  // 无歌词不仲裁（step 内自行早退），时钟照旧交给下面的统一守卫。
  if (LXNowPlayingLyricLines.count > 0) LXNowPlayingLyricStep();
  // 时钟生命周期交给统一守卫：仅播放中运行时（暂停/停止即停钟，避免 20Hz 净唤醒）。
  // 无歌词不影响时钟——时钟还承担前台 4Hz 位置事件（驱动 JS 进度条）。
  LXSyncNowPlayingLyricTimer();
  // 【第 262 轮】时间轴从「有」变「无」/反过来时，按 hasLyrics 重新选 tick 档
  LXUpdateNowPlayingLyricTickRate();
}

// App 转入 inactive（下拉控制中心 / 通知中心 / 锁屏）时补一次强制重绘：
// 媒体卡片在下拉瞬间只渲染一次快照（下拉前已提交的行），若不在打开时补一次
// 重绘，用户第一眼看到的歌词停留在下拉前，直到下一个换行点才前进。
// 由 AppDelegate 的 UIApplicationWillResignActiveNotification 观察者调用。
static void LXQueueNowPlayingLyricRedraw(void) {
  @synchronized (LXLyricLock()) {
    if (LXNowPlayingLyricLines.count == 0) return;
  }
  // 先仲裁到当前行、再重绘：卡片在下拉瞬间只渲染一次快照，若先重绘后仲裁，
  // 用户第一眼看到的仍是旧行（要等下一拍才纠正）。（仲裁若改写了文本，
  // LXNowPlayingLyricStep 内部已强制重绘一次。）
  LXNowPlayingLyricStep();
  LXForceNowPlayingCardRepaint();
}

// 重发 Now Playing 信息（歌词换行 / 歌词清空时调用，让系统按最新内容重画卡片）。
//
// 【第 36 轮第 5 条】本函数原本会在主队列上把 playbackState **切成相反值**、
// 60ms 后再切回，靠这次「假的暂停→播放」逼系统重绘整张媒体卡片。已删除：
//   · 那 60ms 里锁屏/灵动岛显示的是**相反**的按钮（例如真在播放却显示 ▶），
//     而命令的 enabled 来自真实播放态 —— 系统只对「显示出来的那个按钮」投递，
//     且对 enabled = NO 的命令**不投递**：用户在这段窗口里的点击被静默吞掉，
//     正是「点了没反应 / 要点两次」的直接成因；
//   · 参考工程 lx-music-mobile-ios-adaptation 全程不翻转 playbackState，它的
//     锁屏/灵动岛按钮在本机型上是好用的（用户第 36 轮原话「请参考……恢复按钮功能」）。
// 现在只做「把最新缓存原样重发一次」，与 LXApplyNowPlayingInfo() 同源同真。
// 单飞/待办两级保护（LXNowPlayingCardRepaintInFlight / Queued）也随之删除：
// 重发本身是同步的，主队列上不存在重入，不需要排队。
static void LXForceNowPlayingCardRepaint(void) {
  if (![NSThread isMainThread]) {
    dispatch_async(dispatch_get_main_queue(), ^{ LXForceNowPlayingCardRepaint(); });
    return;
  }
  // 与歌词时钟（专用串行队列）共享同一把锁读缓存：时钟线程可能在写
  BOOL hasInfo = NO;
  @synchronized (LXLyricLock()) {
    hasInfo = LXNowPlayingInfoCache.count > 0;
  }
  if (!hasInfo) return;
  LXApplyNowPlayingInfo();
}

static UIViewController *LXTopViewController(void) {
  UIWindow *window = nil;
  if (@available(iOS 13.0, *)) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
      if (![scene isKindOfClass:[UIWindowScene class]]) continue;
      UIWindowScene *windowScene = (UIWindowScene *)scene;
      for (UIWindow *sceneWindow in windowScene.windows) {
        if (sceneWindow.isKeyWindow) {
          window = sceneWindow;
          break;
        }
      }
      if (window != nil) break;
    }
  }
  if (window == nil) {
    for (UIWindow *appWindow in UIApplication.sharedApplication.windows) {
      if (appWindow.isKeyWindow) {
        window = appWindow;
        break;
      }
    }
  }
  if (window == nil) window = UIApplication.sharedApplication.windows.firstObject;

  UIViewController *controller = window.rootViewController;
  if (controller == nil) return nil;
  while (controller.presentedViewController != nil) controller = controller.presentedViewController;
  return controller;
}

// 检测是否仍有 React Native 的 Modal 独立 window 残留（部分 RN 版本把 Modal 渲染在独立 UIWindow 上，
// 其 rootViewController 为 RCTModalHostViewController）。在原生文件选择器 present 之前需要等它彻底消失，
// 否则 picker 会被遮挡或 present 到正在释放的 VC 上，表现为“点了没反应”。
static BOOL LXAnotherRNModalWindowPresent(void) {
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    for (UIWindow *win in windowScene.windows) {
      if (win.rootViewController != nil &&
          [NSStringFromClass([win.rootViewController class]) isEqualToString:@"RCTModalHostViewController"]) {
        return YES;
      }
    }
  }
  return NO;
}

// 识别 react-native-navigation 的浮层窗口（Toast / 自定义 overlay）。
//
// 背景（2026-10-02 用户第 6 条）：RNN 的 Toast 浮层不是普通视图，而是独立 UIWindow
// （RNNOverlayManager → RNNOverlayWindow），windowLevel 与 App 主窗口**同为
// UIWindowLevelNormal**。同级窗口按「后建者在上」排序，因此只要主窗口被
// makeKeyAndVisible（例如原生文件面板关闭后的 LXEnsureKeyWindow），或出现后建的原生
// 面板窗口，浮层就被压到下面 —— 现象是「点了下载没有任何反馈（浮层其实已创建，只是看不见）」。
//
// 工程内没有 Pods 源码（node_modules / Pods 均不入库），无法引用 RNN 的类声明，
// 只能按运行时类名字符串判定，与 LXAnotherRNModalWindowPresent 的做法一致。
static BOOL LXWindowIsRNNOverlay(UIWindow *window) {
  if (window == nil) return NO;
  NSString *className = NSStringFromClass([window class]);
  if (className == nil) return NO;
  return [className containsString:@"RNNOverlayWindow"];
}

// 把所有 RNN 浮层窗口统一提到 UIWindowLevelAlert + 1，使其稳定压在主窗口与
// 原生面板窗口之上（Toast 才看得见）。同一 level 下多个浮层的先后由创建顺序决定，
// 天然稳定；这里仅在 level 不等于目标值时才写，避免每次提层都触发一次窗口重排。
static void LXRaiseOverlayWindows(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    NSMutableArray<UIWindow *> *overlayWindows = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
      if (![scene isKindOfClass:[UIWindowScene class]]) continue;
      UIWindowScene *windowScene = (UIWindowScene *)scene;
      for (UIWindow *win in windowScene.windows) {
        if (LXWindowIsRNNOverlay(win)) [overlayWindows addObject:win];
      }
    }
    // 与 LXTopViewController 同样的兜底：场景遍历取不到时退回 UIApplication.windows。
    if (overlayWindows.count == 0) {
      for (UIWindow *win in UIApplication.sharedApplication.windows) {
        if (LXWindowIsRNNOverlay(win)) [overlayWindows addObject:win];
      }
    }
    for (UIWindow *win in overlayWindows) {
      if (win.windowLevel != UIWindowLevelAlert + 1) win.windowLevel = UIWindowLevelAlert + 1;
    }
  });
}

// UIDocumentPickerViewController 以独立进程运行。选中/取消并关闭后，应用主窗口可能
// 不再是 keyWindow，或其 userInteractionEnabled 未被系统恢复，导致整屏无响应（只能重启）。
// 在关闭完成后显式恢复主窗口为 key 并重新开启交互。
// 注意：此处仅作为兜底。真正的修复是 JS 侧在调起原生面板前先完整卸载底层 RN Modal
// （见 UserApiEditModal），使原生面板不会覆盖在仍存在的 RN Modal 之上。
static void LXEnsureKeyWindow(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIWindow *mainWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
      if (![scene isKindOfClass:[UIWindowScene class]]) continue;
      UIWindowScene *windowScene = (UIWindowScene *)scene;
      for (UIWindow *win in windowScene.windows) {
        // 对所有窗口恢复交互，避免某个窗口的交互被系统遗留为关闭状态。
        win.userInteractionEnabled = YES;
        if (win.rootViewController != nil && win.rootViewController.view != nil) {
          win.rootViewController.view.userInteractionEnabled = YES;
        }
        // 记录首个带 rootViewController 的窗口作为主窗口候选。
        // 2026-10-02（用户第 6 条）：必须**跳过 RNN 浮层窗口**。它同样是带
        // rootViewController 的独立 UIWindow，若被选成「主窗口」并 makeKey，
        // 后果有两个：① 浮层窗口变成 keyWindow，后续背景捕获 / LXTopViewController
        // 会取错窗口；② 浮层被 dismiss 之后主窗口不再是 keyWindow，整屏交互可能失效。
        if (mainWindow == nil && !LXWindowIsRNNOverlay(win)) mainWindow = win;
      }
    }
    // 仅当主窗口当前不是 keyWindow 时才切换，避免不必要的 window 层级抖动。
    if (mainWindow != nil && !mainWindow.isKeyWindow) {
      [mainWindow makeKeyAndVisible];
    }
    // 主窗口被重新 makeKey 的一瞬间会盖到同级浮层之上（用户第 6 条描述的
    // 「原生文件面板关闭后 Toast 就看不见了」正是这条路径），顺手把浮层提回去。
    LXRaiseOverlayWindows();
  });
}

static NSDictionary *LXFileInfoFromPath(NSString *path) {
  NSFileManager *fileManager = [NSFileManager defaultManager];
  BOOL isDirectory = NO;
  [fileManager fileExistsAtPath:path isDirectory:&isDirectory];
  NSDictionary *attributes = [fileManager attributesOfItemAtPath:path error:nil] ?: @{};
  NSDate *modifiedDate = attributes[NSFileModificationDate] ?: [NSDate date];
  NSString *name = path.lastPathComponent ?: @"";
  return @{
    @"name": name,
    @"path": path ?: @"",
    @"size": attributes[NSFileSize] ?: @0,
    @"isDirectory": @(isDirectory),
    @"isFile": @(!isDirectory),
    @"lastModified": @((long long)(modifiedDate.timeIntervalSince1970 * 1000)),
    @"mimeType": [NSNull null],
    @"canRead": @([fileManager isReadableFileAtPath:path ?: @""]),
  };
}

static NSString *LXPrepareImportedFilePath(NSString *targetPath, NSURL *sourceURL, NSError **error) {
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSString *basePath = targetPath.length ? targetPath : NSTemporaryDirectory();
  BOOL isDirectory = NO;
  BOOL exists = [fileManager fileExistsAtPath:basePath isDirectory:&isDirectory];

  if (!exists || isDirectory || basePath.pathExtension.length == 0) {
    if (![fileManager fileExistsAtPath:basePath]) {
      if (![fileManager createDirectoryAtPath:basePath withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    }
    NSString *fileName = sourceURL.lastPathComponent.length ? sourceURL.lastPathComponent : [NSString stringWithFormat:@"%@.tmp", NSUUID.UUID.UUIDString];
    return [basePath stringByAppendingPathComponent:fileName];
  }

  NSString *parentPath = [basePath stringByDeletingLastPathComponent];
  if (parentPath.length && ![fileManager fileExistsAtPath:parentPath]) {
    if (![fileManager createDirectoryAtPath:parentPath withIntermediateDirectories:YES attributes:nil error:error]) return nil;
  }
  return basePath;
}

static NSArray<NSString *> *LXDocumentTypesForExtensions(id extTypes) {
  if (![extTypes isKindOfClass:[NSArray class]]) return @[ @"public.data", @"public.item" ];

  NSMutableOrderedSet<NSString *> *types = [NSMutableOrderedSet orderedSet];
  BOOL needsGenericDataType = NO;
  for (id item in (NSArray *)extTypes) {
    if (![item isKindOfClass:[NSString class]]) continue;
    NSString *ext = ((NSString *)item).lowercaseString;
    if (!ext.length) continue;

    if ([ext isEqualToString:@"js"]) {
      [types addObject:@"public.javascript"];
      [types addObject:@"public.source-code"];
      [types addObject:@"com.netscape.javascript-source"];
      [types addObject:@"public.text"];
      [types addObject:@"public.data"];
      continue;
    }
    if ([ext isEqualToString:@"json"]) {
      [types addObject:@"public.json"];
      continue;
    }
    if ([ext isEqualToString:@"lxmc"]) {
      needsGenericDataType = YES;
      continue;
    }
    if ([ext isEqualToString:@"bin"]) {
      needsGenericDataType = YES;
      continue;
    }
    if ([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"jpeg"]) {
      [types addObject:@"public.jpeg"];
      continue;
    }
    if ([ext isEqualToString:@"png"]) {
      [types addObject:@"public.png"];
      continue;
    }
    if ([ext isEqualToString:@"gif"]) {
      [types addObject:@"com.compuserve.gif"];
      continue;
    }
    if ([ext isEqualToString:@"txt"] || [ext isEqualToString:@"lrc"]) {
      [types addObject:@"public.plain-text"];
      continue;
    }
    if ([ext isEqualToString:@"mp3"]) {
      [types addObject:@"public.mp3"];
      continue;
    }
    if ([ext isEqualToString:@"m4a"] || [ext isEqualToString:@"aac"]) {
      [types addObject:@"public.audio"];
      continue;
    }
    if ([ext isEqualToString:@"wav"]) {
      [types addObject:@"com.microsoft.waveform-audio"];
      continue;
    }
    if ([ext isEqualToString:@"flac"] || [ext isEqualToString:@"ogg"]) {
      [types addObject:@"public.audio"];
      continue;
    }

    needsGenericDataType = YES;
  }

  if (needsGenericDataType) {
    [types addObject:@"public.data"];
    [types addObject:@"public.item"];
  }

  return types.count ? types.array : @[ @"public.data", @"public.item" ];
}

static NSString * const LXSoundEffectConfigDidChangeNotification = @"LXSoundEffectConfigDidChangeNotification";

static NSArray<NSNumber *> *LXSoundEffectEqualizerFrequencies(void) {
  static NSArray<NSNumber *> *frequencies = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    frequencies = @[ @31, @62, @125, @250, @500, @1000, @2000, @4000, @8000, @16000 ];
  });
  return frequencies;
}

static NSArray<NSNumber *> *LXSoundEffectDefaultEqualizerGains(void) {
  static NSArray<NSNumber *> *gains = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    gains = @[ @0, @0, @0, @0, @0, @0, @0, @0, @0, @0 ];
  });
  return gains;
}

static BOOL LXSoundEffectEqualizerEnabled = NO;
static NSArray<NSNumber *> *LXSoundEffectEqualizerGains = nil;
static NSString *LXSoundEffectConvolutionFileName = @"";
static NSString *LXSoundEffectConvolutionAssetUri = @"";
static float LXSoundEffectConvolutionMainGain = 10.0f;
static float LXSoundEffectConvolutionSendGain = 0.0f;
static BOOL LXSoundEffectPannerEnabled = NO;
static float LXSoundEffectPannerSoundR = 5.0f;
static float LXSoundEffectPannerSpeed = 25.0f;
static float LXSoundEffectPitchShifterPlaybackRate = 1.0f;

static float LXSoundEffectClampFloatValue(id value, float defaultValue, float minValue, float maxValue) {
  float result = [value respondsToSelector:@selector(floatValue)] ? [value floatValue] : defaultValue;
  if (result < minValue) return minValue;
  if (result > maxValue) return maxValue;
  return result;
}

static uint16_t LXReadLE16(const uint8_t *bytes) {
  return (uint16_t)bytes[0] | ((uint16_t)bytes[1] << 8);
}

static uint32_t LXReadLE32(const uint8_t *bytes) {
  return (uint32_t)bytes[0] |
    ((uint32_t)bytes[1] << 8) |
    ((uint32_t)bytes[2] << 16) |
    ((uint32_t)bytes[3] << 24);
}

static NSURL *LXSoundEffectResolveAssetURL(NSString *assetUri, NSString *fileName) {
  if ([assetUri isKindOfClass:[NSString class]] && assetUri.length) {
    NSURL *url = [NSURL URLWithString:assetUri];
    if (url != nil && url.scheme.length) return url;
    if ([assetUri hasPrefix:@"/"]) return [NSURL fileURLWithPath:assetUri];
  }

  if (![fileName isKindOfClass:[NSString class]] || !fileName.length) return nil;
  NSString *resource = [fileName stringByDeletingPathExtension];
  NSString *ext = [fileName pathExtension];
  return [NSBundle.mainBundle URLForResource:resource withExtension:ext.length ? ext : nil];
}

struct LXImpulseResponseData {
  double sampleRate = 0;
  std::vector<std::vector<float>> channels;
};

static std::vector<float> LXResampleLinear(const std::vector<float> &input, double inputSampleRate, double outputSampleRate) {
  if (input.empty() || inputSampleRate <= 0 || outputSampleRate <= 0 || fabs(inputSampleRate - outputSampleRate) <= 0.5) return input;

  double ratio = outputSampleRate / inputSampleRate;
  size_t outputLength = std::max<size_t>(1, (size_t)llround((double)input.size() * ratio));
  if (outputLength == input.size()) return input;

  std::vector<float> output(outputLength, 0);
  size_t maxIndex = input.size() - 1;
  for (size_t index = 0; index < outputLength; index++) {
    double position = (double)index / ratio;
    size_t lower = std::min<size_t>((size_t)floor(position), maxIndex);
    size_t upper = std::min<size_t>(lower + 1, maxIndex);
    float fraction = (float)(position - (double)lower);
    output[index] = lower == upper
      ? input[lower]
      : input[lower] * (1.0f - fraction) + input[upper] * fraction;
  }
  return output;
}

static float LXCalculateImpulseNormalizationScale(const std::vector<std::vector<float>> &channels, double sampleRate) {
  const float gainCalibration = 0.00125f;
  const float gainCalibrationSampleRate = 44100.0f;
  const float minPower = 0.000125f;
  if (channels.empty()) return 1.0f;

  size_t channelCount = channels.size();
  size_t length = 0;
  for (const auto &channel : channels) {
    length = std::max(length, channel.size());
  }
  if (!length) return 1.0f;

  double power = 0;
  for (const auto &channel : channels) {
    for (float sample : channel) power += sample * sample;
  }
  power = sqrt(power / (double)(channelCount * length));
  if (!isfinite(power) || power < minPower) power = minPower;

  float scale = (float)((1.0 / power) * gainCalibration);
  scale *= gainCalibrationSampleRate / (float)sampleRate;
  if (channelCount == 4) scale *= 0.5f;
  return scale;
}

static LXImpulseResponseData LXLoadImpulseResponse(NSURL *url, double targetSampleRate) {
  LXImpulseResponseData result;
  if (url == nil) return result;

  NSData *data = [NSData dataWithContentsOfURL:url];
  if (data.length < 44) return result;

  const uint8_t *bytes = (const uint8_t *)data.bytes;
  if (memcmp(bytes, "RIFF", 4) != 0 || memcmp(bytes + 8, "WAVE", 4) != 0) return result;

  uint16_t audioFormat = 0;
  uint16_t channelCount = 0;
  uint32_t sampleRate = 0;
  uint16_t bitsPerSample = 0;
  const uint8_t *pcmData = NULL;
  uint32_t pcmDataSize = 0;

  NSUInteger offset = 12;
  while (offset + 8 <= data.length) {
    const uint8_t *chunk = bytes + offset;
    uint32_t chunkSize = LXReadLE32(chunk + 4);
    NSUInteger nextOffset = offset + 8 + chunkSize + (chunkSize & 1u);
    if (nextOffset > data.length) break;

    if (memcmp(chunk, "fmt ", 4) == 0 && chunkSize >= 16) {
      audioFormat = LXReadLE16(chunk + 8);
      channelCount = LXReadLE16(chunk + 10);
      sampleRate = LXReadLE32(chunk + 12);
      bitsPerSample = LXReadLE16(chunk + 22);
    } else if (memcmp(chunk, "data", 4) == 0) {
      pcmData = chunk + 8;
      pcmDataSize = chunkSize;
    }
    offset = nextOffset;
  }

  if (audioFormat != 1 || channelCount == 0 || sampleRate == 0 || bitsPerSample != 16 || pcmData == NULL || pcmDataSize == 0) {
    return result;
  }

  size_t frameCount = pcmDataSize / (channelCount * sizeof(int16_t));
  if (!frameCount) return result;

  result.sampleRate = (double)sampleRate;
  result.channels.assign(channelCount, std::vector<float>(frameCount, 0));
  const int16_t *samples = (const int16_t *)pcmData;
  const float scale = (float)INT16_MAX;
  for (size_t frame = 0; frame < frameCount; frame++) {
    for (uint16_t channel = 0; channel < channelCount; channel++) {
      result.channels[channel][frame] = (float)samples[frame * channelCount + channel] / scale;
    }
  }

  if (fabs(result.sampleRate - targetSampleRate) > 0.5) {
    for (auto &channel : result.channels) channel = LXResampleLinear(channel, result.sampleRate, targetSampleRate);
    result.sampleRate = targetSampleRate;
  }

  float normalizationScale = LXCalculateImpulseNormalizationScale(result.channels, result.sampleRate);
  if (normalizationScale != 1.0f) {
    for (auto &channel : result.channels) {
      for (float &sample : channel) sample *= normalizationScale;
    }
  }

  return result;
}

class LXStreamingPlanarPCMBuffer {
public:
  void reset(size_t channelCount, size_t frameCapacity) {
    channelCount_ = std::max<size_t>(1, channelCount);
    frameCapacity_ = std::max<size_t>(1, frameCapacity);
    channels_.assign(channelCount_, std::vector<float>(frameCapacity_, 0));
    readCursor_.store(0, std::memory_order_release);
    writeCursor_.store(0, std::memory_order_release);
  }

  size_t availableToRead() const {
    uint64_t writeCursor = writeCursor_.load(std::memory_order_acquire);
    uint64_t readCursor = readCursor_.load(std::memory_order_acquire);
    return (size_t)std::min<uint64_t>(writeCursor - readCursor, frameCapacity_);
  }

  size_t availableToWrite() const {
    return frameCapacity_ - availableToRead();
  }

  void clear() {
    uint64_t writeCursor = writeCursor_.load(std::memory_order_acquire);
    readCursor_.store(writeCursor, std::memory_order_release);
  }

  size_t write(float *const *inputChannels, size_t frameCount, size_t activeChannels) {
    if (channels_.empty() || frameCount == 0) return 0;

    uint64_t writeCursor = writeCursor_.load(std::memory_order_relaxed);
    uint64_t readCursor = readCursor_.load(std::memory_order_acquire);
    size_t writableFrames = (size_t)std::min<uint64_t>(frameCount, frameCapacity_ - std::min<uint64_t>(writeCursor - readCursor, frameCapacity_));
    if (!writableFrames) return 0;

    size_t activeCount = std::min(activeChannels, channelCount_);
    size_t startIndex = (size_t)(writeCursor % frameCapacity_);
    size_t firstPart = std::min(writableFrames, frameCapacity_ - startIndex);
    size_t secondPart = writableFrames - firstPart;

    for (size_t channel = 0; channel < channelCount_; channel++) {
      std::vector<float> &buffer = channels_[channel];
      if (channel < activeCount && inputChannels != NULL && inputChannels[channel] != NULL) {
        memcpy(buffer.data() + startIndex, inputChannels[channel], firstPart * sizeof(float));
        if (secondPart) memcpy(buffer.data(), inputChannels[channel] + firstPart, secondPart * sizeof(float));
      } else {
        memset(buffer.data() + startIndex, 0, firstPart * sizeof(float));
        if (secondPart) memset(buffer.data(), 0, secondPart * sizeof(float));
      }
    }

    writeCursor_.store(writeCursor + writableFrames, std::memory_order_release);
    return writableFrames;
  }

  size_t read(float *const *outputChannels, size_t frameCount, size_t activeChannels) {
    if (channels_.empty() || frameCount == 0 || outputChannels == NULL) return 0;

    uint64_t readCursor = readCursor_.load(std::memory_order_relaxed);
    uint64_t writeCursor = writeCursor_.load(std::memory_order_acquire);
    size_t readableFrames = (size_t)std::min<uint64_t>(frameCount, writeCursor - readCursor);
    if (!readableFrames) return 0;

    size_t activeCount = std::min(activeChannels, channelCount_);
    size_t startIndex = (size_t)(readCursor % frameCapacity_);
    size_t firstPart = std::min(readableFrames, frameCapacity_ - startIndex);
    size_t secondPart = readableFrames - firstPart;

    for (size_t channel = 0; channel < activeCount; channel++) {
      const std::vector<float> &buffer = channels_[channel];
      memcpy(outputChannels[channel], buffer.data() + startIndex, firstPart * sizeof(float));
      if (secondPart) memcpy(outputChannels[channel] + firstPart, buffer.data(), secondPart * sizeof(float));
    }

    readCursor_.store(readCursor + readableFrames, std::memory_order_release);
    return readableFrames;
  }

private:
  size_t channelCount_ = 0;
  size_t frameCapacity_ = 0;
  std::vector<std::vector<float>> channels_;
  std::atomic<uint64_t> readCursor_ { 0 };
  std::atomic<uint64_t> writeCursor_ { 0 };
};

struct LXRealtimePannerDelayLine {
  std::vector<float> buffer;
  NSUInteger writeIndex = 0;

  LXRealtimePannerDelayLine() : buffer(1, 0), writeIndex(0) {}
  explicit LXRealtimePannerDelayLine(NSUInteger size) : buffer(MAX(size, (NSUInteger)1), 0), writeIndex(0) {}

  float pushAndRead(float input, NSUInteger delaySamples) {
    NSUInteger bufferCount = (NSUInteger)buffer.size();
    NSUInteger clampedDelay = MIN(delaySamples, bufferCount > 0 ? bufferCount - 1 : 0);
    buffer[writeIndex] = input;
    NSUInteger readIndex = (writeIndex + bufferCount - clampedDelay) % bufferCount;
    float output = buffer[readIndex];
    writeIndex += 1;
    if (writeIndex >= bufferCount) writeIndex = 0;
    return output;
  }
};

struct LXRealtimePhaseVocoderChannelState {
  std::vector<float> inputBuffer;
  std::vector<float> outputBuffer;
  std::vector<float> hopInput;
  std::vector<float> outputQueue;
};

class LXRealtimeConvolutionProcessor {
public:
  LXRealtimeConvolutionProcessor(const LXImpulseResponseData &impulse, NSUInteger inputChannels, NSUInteger outputChannels, float dryGain, float wetGain) {
    _kernel = std::make_unique<LXSharedDSP::IRConvolutionKernel>(impulse.channels, inputChannels, outputChannels, dryGain, wetGain);
  }

  bool isReady() const {
    return _kernel != nullptr && _kernel->isReady();
  }

  void updateDryGain(float dryGain, float wetGain) {
    if (_kernel == nullptr) return;
    _kernel->updateGains(dryGain, wetGain);
  }

  void processPCMChannels(float *const *channels, NSUInteger frameCount, NSUInteger activeChannels) {
    if (_kernel == nullptr) return;
    _kernel->processPCMChannels(channels, frameCount, activeChannels);
  }

private:
  std::unique_ptr<LXSharedDSP::IRConvolutionKernel> _kernel;
};

class LXRealtimeSpatialPannerProcessor {
public:
  LXRealtimeSpatialPannerProcessor(double sampleRate, float soundR, float speed) {
    _sampleRate = sampleRate;
    _processedSamples = 0;
    _maxDelaySamples = std::max((NSUInteger)llround(sampleRate * 0.00075), (NSUInteger)1);
    _leftDelay = LXRealtimePannerDelayLine(_maxDelaySamples + 2);
    _rightDelay = LXRealtimePannerDelayLine(_maxDelaySamples + 2);
    updateSoundR(soundR, speed);
  }

  void updateSoundR(float soundR, float speed) {
    _soundR.store(fmaxf(0.1f, fminf(soundR / 10.0f, 3.0f)), std::memory_order_release);
    _speed.store(fmaxf(1.0f, fminf(speed, 50.0f)), std::memory_order_release);
  }

  void processPCMChannels(float *const *channels, NSUInteger frameCount, NSUInteger activeChannels) {
    if (channels == NULL || activeChannels < 2 || _sampleRate <= 0) return;

    float soundR = _soundR.load(std::memory_order_acquire);
    float speed = _speed.load(std::memory_order_acquire);
    // speed 按「圈/分钟」解释：1 最慢 60s/圈，50 最快 1.2s/圈。
    // 旧算式把 25 算成约 90s 才转一圈，用户听到的就是「速度不可用」。
    double phaseStep = (2.0 * M_PI * (MAX((double)speed, 1.0) / 60.0)) / _sampleRate;
    for (NSUInteger frame = 0; frame < frameCount; frame++) {
      float angle = (float)(_processedSamples * phaseStep);
      float x = sinf(angle) * soundR;
      float y = cosf(angle) * soundR;
      float z = cosf(angle) * soundR;
      float distance = sqrtf(x * x + y * y + z * z);
      // 距离要能听出来：近场约 0.96、远场约 0.43，配合后向衰减形成明显环绕。
      float attenuation = 1.0f / (1.0f + 0.45f * distance);
      float normalizedX = fmaxf(-1.0f, fminf(1.0f, x / fmaxf(soundR, 0.0001f)));
      float leftGain = attenuation * sqrtf(0.5f * (1.0f - normalizedX));
      float rightGain = attenuation * sqrtf(0.5f * (1.0f + normalizedX));
      float backFactor = z > 0 ? fmaxf(0.55f, 1.0f - 0.22f * z) : 1.0f;
      float sidePreserve = 0.28f * attenuation;
      NSUInteger itdSamples = (NSUInteger)llroundf(fabsf(normalizedX) * (float)_maxDelaySamples);

      float inputLeft = channels[0][frame];
      float inputRight = channels[1][frame];
      float mid = 0.5f * (inputLeft + inputRight);
      float side = 0.5f * (inputLeft - inputRight);

      float delayedLeft = _leftDelay.pushAndRead(mid * leftGain * backFactor, normalizedX > 0 ? itdSamples : 0);
      float delayedRight = _rightDelay.pushAndRead(mid * rightGain * backFactor, normalizedX < 0 ? itdSamples : 0);

      channels[0][frame] = fmaxf(fminf(delayedLeft + side * sidePreserve, 1.0f), -1.0f);
      channels[1][frame] = fmaxf(fminf(delayedRight - side * sidePreserve, 1.0f), -1.0f);
      _processedSamples += 1.0;
    }
  }

private:
  double _sampleRate = 0;
  double _processedSamples = 0;
  NSUInteger _maxDelaySamples = 0;
  LXRealtimePannerDelayLine _leftDelay;
  LXRealtimePannerDelayLine _rightDelay;
  std::atomic<float> _soundR { 0.5f };
  std::atomic<float> _speed { 25.0f };
};

class LXRealtimePhaseVocoderPitchShifter {
public:
  explicit LXRealtimePhaseVocoderPitchShifter(NSUInteger channelCount) {
    _blockSize = 4096;
    _hopSize = 128;
    _overlapCount = (float)(_blockSize / _hopSize);
    _channelCount = std::max((NSUInteger)1, channelCount);

    NSUInteger log2Value = (NSUInteger)llround(log2((double)_blockSize));
    if (((NSUInteger)1 << log2Value) != _blockSize) return;
    _log2n = (vDSP_Length)log2Value;
    _fftSetup = vDSP_create_fftsetup(_log2n, FFTRadix(kFFTRadix2));
    if (_fftSetup == NULL) return;

    _hannWindow.resize(_blockSize);
    for (NSUInteger index = 0; index < _blockSize; index++) {
      _hannWindow[index] = (float)(0.8 * (1.0 - cos(2.0 * M_PI * (double)index / (double)_blockSize)));
    }

    _channels.resize(_channelCount);
    for (NSUInteger channel = 0; channel < _channelCount; channel++) {
      _channels[channel].inputBuffer.assign(_blockSize, 0);
      _channels[channel].outputBuffer.assign(_blockSize, 0);
      _channels[channel].hopInput.assign(_hopSize, 0);
      _channels[channel].outputQueue.assign(_hopSize, 0);
    }
    _isReady = true;
  }

  ~LXRealtimePhaseVocoderPitchShifter() {
    if (_fftSetup != NULL) vDSP_destroy_fftsetup(_fftSetup);
  }

  bool isReady() const {
    return _isReady;
  }

  void processPCMChannels(float *const *channels, NSUInteger frameCount, NSUInteger activeChannels, float pitchFactor) {
    if (!_isReady) return;
    NSUInteger usedChannels = MIN(activeChannels, _channelCount);
    if (!channels || usedChannels == 0) return;
    if (fabsf(pitchFactor - 1.0f) < 0.01f) return;

    for (NSUInteger frame = 0; frame < frameCount; frame++) {
      for (NSUInteger channel = 0; channel < usedChannels; channel++) {
        _channels[channel].hopInput[_hopFill] = channels[channel][frame];
      }
      _hopFill += 1;

      if (_outputReadIndex < _hopSize) {
        for (NSUInteger channel = 0; channel < usedChannels; channel++) {
          channels[channel][frame] = _channels[channel].outputQueue[_outputReadIndex];
        }
        _outputReadIndex += 1;
      } else {
        for (NSUInteger channel = 0; channel < usedChannels; channel++) channels[channel][frame] = 0;
      }

      if (_hopFill >= _hopSize) {
        processHopWithPitchFactor(pitchFactor, usedChannels);
        _hopFill = 0;
        _outputReadIndex = 0;
        _timeCursor += _hopSize;
      }
    }
  }

private:
  void applyWindow(std::vector<float> &values) {
    for (NSUInteger index = 0; index < MIN(values.size(), _hannWindow.size()); index++) {
      values[index] *= _hannWindow[index];
    }
  }

  void performFFT(std::vector<float> &real, std::vector<float> &imag, FFTDirection direction) {
    DSPSplitComplex split = {
      .realp = real.data(),
      .imagp = imag.data(),
    };
    vDSP_fft_zip(_fftSetup, &split, 1, _log2n, direction);
  }

  std::vector<float> computeMagnitudes(const std::vector<float> &real, const std::vector<float> &imag, NSUInteger count) {
    std::vector<float> magnitudes(count, 0);
    for (NSUInteger index = 0; index < count; index++) {
      magnitudes[index] = real[index] * real[index] + imag[index] * imag[index];
    }
    return magnitudes;
  }

  std::vector<NSUInteger> findPeaks(const std::vector<float> &magnitudes) {
    std::vector<NSUInteger> peaks;
    if (magnitudes.size() <= 4) return peaks;

    NSUInteger index = 2;
    NSUInteger end = (NSUInteger)magnitudes.size() - 2;
    while (index < end) {
      float magnitude = magnitudes[index];
      if (magnitudes[index - 1] >= magnitude || magnitudes[index - 2] >= magnitude) {
        index += 1;
        continue;
      }
      if (magnitudes[index + 1] >= magnitude || magnitudes[index + 2] >= magnitude) {
        index += 1;
        continue;
      }
      peaks.push_back(index);
      index += 2;
    }
    return peaks;
  }

  void completeSpectrum(std::vector<float> &real, std::vector<float> &imag) {
    NSUInteger half = _blockSize / 2;
    if (half <= 1) return;
    for (NSUInteger index = 1; index < half; index++) {
      real[_blockSize - index] = real[index];
      imag[_blockSize - index] = -imag[index];
    }
  }

  void shiftSpectrum(const std::vector<float> &real, const std::vector<float> &imag, std::vector<float> &shiftedReal, std::vector<float> &shiftedImag, float pitchFactor) {
    NSUInteger halfCount = _blockSize / 2;
    if (halfCount <= 2) return;

    std::vector<float> magnitudes = computeMagnitudes(real, imag, halfCount + 1);
    std::vector<NSUInteger> peaks = findPeaks(magnitudes);

    for (NSUInteger peakIndex = 0; peakIndex < peaks.size(); peakIndex++) {
      NSInteger currentPeak = (NSInteger)peaks[peakIndex];
      NSInteger shiftedPeak = (NSInteger)llround((double)currentPeak * pitchFactor);
      if (shiftedPeak > (NSInteger)halfCount) break;

      NSInteger startIndex = peakIndex > 0
        ? currentPeak - (NSInteger)floor((double)(currentPeak - (NSInteger)peaks[peakIndex - 1]) / 2.0)
        : 0;
      NSInteger endIndex = peakIndex < peaks.size() - 1
        ? currentPeak + (NSInteger)ceil((double)((NSInteger)peaks[peakIndex + 1] - currentPeak) / 2.0)
        : (NSInteger)halfCount + 1;

      for (NSInteger offset = startIndex - currentPeak; offset < endIndex - currentPeak; offset++) {
        NSInteger binIndex = currentPeak + offset;
        NSInteger shiftedIndex = shiftedPeak + offset;
        if (shiftedIndex < 0 || shiftedIndex > (NSInteger)halfCount || binIndex < 0 || binIndex > (NSInteger)halfCount) continue;

        float omegaDelta = 2.0f * (float)M_PI * (float)(shiftedIndex - binIndex) / (float)_blockSize;
        float phase = omegaDelta * (float)_timeCursor;
        float phaseShiftReal = cosf(phase);
        float phaseShiftImag = sinf(phase);
        float valueReal = real[(NSUInteger)binIndex];
        float valueImag = imag[(NSUInteger)binIndex];

        float shiftedValueReal = valueReal * phaseShiftReal - valueImag * phaseShiftImag;
        float shiftedValueImag = valueReal * phaseShiftImag + valueImag * phaseShiftReal;
        shiftedReal[(NSUInteger)shiftedIndex] += shiftedValueReal;
        shiftedImag[(NSUInteger)shiftedIndex] += shiftedValueImag;
      }
    }
  }

  void processHopWithPitchFactor(float pitchFactor, NSUInteger usedChannels) {
    for (NSUInteger channel = 0; channel < usedChannels; channel++) {
      LXRealtimePhaseVocoderChannelState &state = _channels[channel];
      std::copy(state.inputBuffer.begin() + _hopSize, state.inputBuffer.end(), state.inputBuffer.begin());
      std::copy(state.hopInput.begin(), state.hopInput.end(), state.inputBuffer.begin() + (_blockSize - _hopSize));

      std::vector<float> windowedInput = state.inputBuffer;
      applyWindow(windowedInput);

      std::vector<float> spectrumReal = windowedInput;
      std::vector<float> spectrumImag(_blockSize, 0);
      performFFT(spectrumReal, spectrumImag, FFTDirection(FFT_FORWARD));

      std::vector<float> shiftedReal(_blockSize, 0);
      std::vector<float> shiftedImag(_blockSize, 0);
      shiftSpectrum(spectrumReal, spectrumImag, shiftedReal, shiftedImag, pitchFactor);
      completeSpectrum(shiftedReal, shiftedImag);

      performFFT(shiftedReal, shiftedImag, FFTDirection(FFT_INVERSE));
      std::vector<float> timeDomain(_blockSize, 0);
      for (NSUInteger index = 0; index < _blockSize; index++) timeDomain[index] = shiftedReal[index] / (float)_blockSize;
      applyWindow(timeDomain);

      for (NSUInteger index = 0; index < _blockSize; index++) {
        state.outputBuffer[index] += timeDomain[index] / _overlapCount;
      }

      std::copy(state.outputBuffer.begin(), state.outputBuffer.begin() + _hopSize, state.outputQueue.begin());
      std::copy(state.outputBuffer.begin() + _hopSize, state.outputBuffer.end(), state.outputBuffer.begin());
      std::fill(state.outputBuffer.begin() + (_blockSize - _hopSize), state.outputBuffer.end(), 0.0f);
    }
  }

  NSUInteger _blockSize = 0;
  NSUInteger _hopSize = 0;
  float _overlapCount = 0;
  NSUInteger _channelCount = 0;
  FFTSetup _fftSetup = NULL;
  vDSP_Length _log2n = 0;
  std::vector<float> _hannWindow;
  std::vector<LXRealtimePhaseVocoderChannelState> _channels;
  NSUInteger _hopFill = 0;
  NSUInteger _outputReadIndex = 0;
  NSUInteger _timeCursor = 0;
  bool _isReady = false;
};

struct LXBiquadCoefficients {
  float b0 = 1.0f;
  float b1 = 0.0f;
  float b2 = 0.0f;
  float a1 = 0.0f;
  float a2 = 0.0f;

  bool isBypass() const {
    return b0 == 1.0f && b1 == 0.0f && b2 == 0.0f && a1 == 0.0f && a2 == 0.0f;
  }
};

struct LXBiquadState {
  float z1 = 0.0f;
  float z2 = 0.0f;
};

class LXRealtimeEqualizerProcessor {
public:
  LXRealtimeEqualizerProcessor(double sampleRate, NSUInteger channelCount, const std::vector<float> &gains) {
    _sampleRate = sampleRate;
    _channelCount = std::max((NSUInteger)1, channelCount);
    _coefficients = makeCoefficients(sampleRate, gains);
    _headroomGain = makeHeadroomGain(gains);
    _states.assign(_channelCount, std::vector<LXBiquadState>(_coefficients.size()));
    _isReady = !_coefficients.empty();
  }

  bool isReady() const {
    return _isReady;
  }

  void processPCMChannels(float *const *channels, NSUInteger frameCount, NSUInteger activeChannels) {
    if (!_isReady || channels == NULL) return;
    NSUInteger usedChannels = MIN(activeChannels, _channelCount);
    if (usedChannels == 0) return;

    for (NSUInteger frame = 0; frame < frameCount; frame++) {
      for (NSUInteger channel = 0; channel < usedChannels; channel++) {
        float output = channels[channel][frame];
        for (NSUInteger bandIndex = 0; bandIndex < _coefficients.size(); bandIndex++) {
          const LXBiquadCoefficients &coeff = _coefficients[bandIndex];
          if (coeff.isBypass()) continue;

          LXBiquadState &state = _states[channel][bandIndex];
          float filtered = coeff.b0 * output + state.z1;
          state.z1 = coeff.b1 * output - coeff.a1 * filtered + state.z2;
          state.z2 = coeff.b2 * output - coeff.a2 * filtered;
          output = filtered;
        }
        channels[channel][frame] = output * _headroomGain;
      }
    }
  }

private:
  static std::vector<LXBiquadCoefficients> makeCoefficients(double sampleRate, const std::vector<float> &gains) {
    static const std::vector<float> frequencies = { 31.0f, 62.0f, 125.0f, 250.0f, 500.0f, 1000.0f, 2000.0f, 4000.0f, 8000.0f, 16000.0f };
    std::vector<LXBiquadCoefficients> coefficients(frequencies.size());
    if (sampleRate <= 0) return coefficients;

    const float q = 1.41f;
    for (NSUInteger index = 0; index < frequencies.size(); index++) {
      float gain = index < gains.size() ? gains[index] : 0.0f;
      if (fabsf(gain) < 0.01f) continue;

      float amplitude = powf(10.0f, gain / 40.0f);
      float omega = 2.0f * (float)M_PI * frequencies[index] / (float)sampleRate;
      float cosOmega = cosf(omega);
      float sinOmega = sinf(omega);
      float alpha = sinOmega / (2.0f * q);

      float b0 = 1.0f + alpha * amplitude;
      float b1 = -2.0f * cosOmega;
      float b2 = 1.0f - alpha * amplitude;
      float a0 = 1.0f + alpha / amplitude;
      float a1 = -2.0f * cosOmega;
      float a2 = 1.0f - alpha / amplitude;

      LXBiquadCoefficients coeff;
      coeff.b0 = b0 / a0;
      coeff.b1 = b1 / a0;
      coeff.b2 = b2 / a0;
      coeff.a1 = a1 / a0;
      coeff.a2 = a2 / a0;
      coefficients[index] = coeff;
    }
    return coefficients;
  }

  static float makeHeadroomGain(const std::vector<float> &gains) {
    (void)gains;
    return 1.0f;
  }

  double _sampleRate = 0;
  NSUInteger _channelCount = 0;
  std::vector<LXBiquadCoefficients> _coefficients;
  std::vector<std::vector<LXBiquadState>> _states;
  float _headroomGain = 1.0f;
  bool _isReady = false;
};

class LXRealtimeDynamicsProcessor {
public:
  explicit LXRealtimeDynamicsProcessor(double sampleRate) {
    if (sampleRate <= 0) return;
    _attackCoeff = expf(-1.0f / (0.001f * (float)sampleRate));
    _releaseCoeff = expf(-1.0f / (0.08f * (float)sampleRate));
    _isReady = true;
  }

  bool isReady() const {
    return _isReady;
  }

  void processPCMChannels(float *const *channels, NSUInteger frameCount, NSUInteger activeChannels) {
    if (!_isReady || channels == NULL || activeChannels == 0) return;

    for (NSUInteger frame = 0; frame < frameCount; frame++) {
      float peak = 0.0f;
      for (NSUInteger channel = 0; channel < activeChannels; channel++) {
        peak = fmaxf(peak, fabsf(channels[channel][frame]));
      }

      float targetGain = 1.0f;
      if (peak > _limiterThreshold) {
        targetGain = _limiterThreshold / peak;
      }

      float coeff = targetGain < _currentGain ? _attackCoeff : _releaseCoeff;
      _currentGain = coeff * _currentGain + (1.0f - coeff) * targetGain;
      _currentGain = fmaxf(0.0f, fminf(_currentGain, 1.0f));

      for (NSUInteger channel = 0; channel < activeChannels; channel++) {
        channels[channel][frame] *= _currentGain;
      }
    }
  }

private:
  float _attackCoeff = 0.0f;
  float _releaseCoeff = 0.0f;
  float _limiterThreshold = 0.98f;
  float _currentGain = 1.0f;
  bool _isReady = false;
};

@interface LXStreamingConvolutionEngine : NSObject
- (instancetype)initWithAssetURL:(NSURL *)assetURL
                       sampleRate:(double)sampleRate
                    inputChannels:(NSUInteger)inputChannels
                   outputChannels:(NSUInteger)outputChannels
                          dryGain:(float)dryGain
                          wetGain:(float)wetGain;
- (void)updateDryGain:(float)dryGain wetGain:(float)wetGain;
- (void)processPCMChannels:(float *const *)channels frameCount:(NSUInteger)frameCount activeChannels:(NSUInteger)activeChannels;
@end

@interface LXStreamingPhaseVocoderPitchShifter : NSObject
- (instancetype)initWithChannelCount:(NSUInteger)channelCount;
- (void)processPCMChannels:(float *const *)channels frameCount:(NSUInteger)frameCount activeChannels:(NSUInteger)activeChannels pitchFactor:(float)pitchFactor;
@end

@interface LXStreamingSpatialPannerEngine : NSObject
- (instancetype)initWithSampleRate:(double)sampleRate soundR:(float)soundR speed:(float)speed;
- (void)updateSoundR:(float)soundR speed:(float)speed;
- (void)processPCMChannels:(float *const *)channels frameCount:(NSUInteger)frameCount activeChannels:(NSUInteger)activeChannels;
@end

@implementation LXStreamingConvolutionEngine {
  NSUInteger _blockSize;
  NSUInteger _fftSize;
  NSUInteger _partitionCount;
  NSUInteger _inputChannels;
  NSUInteger _outputChannels;
  vDSP_Length _log2n;
  FFTSetup _fftSetup;
  std::vector<std::vector<std::vector<float>>> _filterReal;
  std::vector<std::vector<std::vector<float>>> _filterImag;
  std::vector<std::vector<std::vector<float>>> _historyReal;
  std::vector<std::vector<std::vector<float>>> _historyImag;
  std::vector<std::vector<float>> _overlaps;
  std::vector<std::vector<float>> _inputBuffer;
  std::vector<std::vector<float>> _outputQueue;
  NSUInteger _inputFill;
  NSUInteger _outputReadIndex;
  float _dryGain;
  float _wetGain;
}

+ (std::vector<std::pair<NSUInteger, NSUInteger>>)routeMappingWithIRChannelCount:(NSUInteger)irChannelCount inputChannels:(NSUInteger)inputChannels outputChannels:(NSUInteger)outputChannels {
  if (inputChannels >= 2 && outputChannels >= 2 && irChannelCount >= 4) {
    return {
      { 0 * inputChannels + 0, 0 },
      { 0 * inputChannels + 1, 2 },
      { 1 * inputChannels + 0, 1 },
      { 1 * inputChannels + 1, 3 },
    };
  }
  if (outputChannels >= 2 && irChannelCount >= 2 && inputChannels == 1) {
    return { { 0, 0 }, { 1, 1 } };
  }
  if (inputChannels >= 2 && outputChannels >= 2 && irChannelCount >= 2) {
    return {
      { 0 * inputChannels + 0, 0 },
      { 1 * inputChannels + 1, 1 },
    };
  }
  if (inputChannels >= 2 && outputChannels >= 2) {
    return {
      { 0 * inputChannels + 0, 0 },
      { 1 * inputChannels + 1, 0 },
    };
  }
  return { { 0, 0 } };
}

+ (void)performFFTWithSetup:(FFTSetup)setup log2n:(vDSP_Length)log2n real:(std::vector<float> &)real imag:(std::vector<float> &)imag direction:(FFTDirection)direction {
  DSPSplitComplex split = {
    .realp = real.data(),
    .imagp = imag.data(),
  };
  vDSP_fft_zip(setup, &split, 1, log2n, direction);
}

- (instancetype)initWithAssetURL:(NSURL *)assetURL
                       sampleRate:(double)sampleRate
                    inputChannels:(NSUInteger)inputChannels
                   outputChannels:(NSUInteger)outputChannels
                          dryGain:(float)dryGain
                          wetGain:(float)wetGain {
  self = [super init];
  if (self == nil) return nil;

  LXImpulseResponseData impulse = LXLoadImpulseResponse(assetURL, sampleRate);
  if (impulse.channels.empty()) return nil;

  _blockSize = 512;
  _fftSize = _blockSize * 2;
  _inputChannels = MAX((NSUInteger)1, inputChannels);
  _outputChannels = MAX((NSUInteger)1, outputChannels);
  _dryGain = dryGain;
  _wetGain = wetGain;
  _inputFill = 0;
  _outputReadIndex = 0;

  size_t impulseLength = 0;
  for (const auto &channel : impulse.channels) impulseLength = std::max(impulseLength, channel.size());
  _partitionCount = MAX((NSUInteger)1, (NSUInteger)ceil((double)impulseLength / (double)_blockSize));

  NSUInteger log2Value = (NSUInteger)llround(log2((double)_fftSize));
  if (((NSUInteger)1 << log2Value) != _fftSize) return nil;
  _log2n = (vDSP_Length)log2Value;
  _fftSetup = vDSP_create_fftsetup(_log2n, FFTRadix(kFFTRadix2));
  if (_fftSetup == NULL) return nil;

  NSUInteger routeCount = _inputChannels * _outputChannels;
  _filterReal.assign(routeCount, std::vector<std::vector<float>>(_partitionCount, std::vector<float>(_fftSize, 0)));
  _filterImag.assign(routeCount, std::vector<std::vector<float>>(_partitionCount, std::vector<float>(_fftSize, 0)));
  _historyReal.assign(_inputChannels, std::vector<std::vector<float>>(_partitionCount, std::vector<float>(_fftSize, 0)));
  _historyImag.assign(_inputChannels, std::vector<std::vector<float>>(_partitionCount, std::vector<float>(_fftSize, 0)));
  _overlaps.assign(_outputChannels, std::vector<float>(_blockSize, 0));
  _inputBuffer.assign(_inputChannels, std::vector<float>(_blockSize, 0));
  _outputQueue.assign(_outputChannels, std::vector<float>());

  auto routeMapping = [LXStreamingConvolutionEngine routeMappingWithIRChannelCount:impulse.channels.size() inputChannels:_inputChannels outputChannels:_outputChannels];
  for (const auto &route : routeMapping) {
    const auto &impulseChannel = impulse.channels[std::min((size_t)route.second, impulse.channels.size() - 1)];
    for (NSUInteger partition = 0; partition < _partitionCount; partition++) {
      NSUInteger start = partition * _blockSize;
      NSUInteger end = MIN(start + _blockSize, (NSUInteger)impulseChannel.size());
      std::vector<float> real(_fftSize, 0);
      if (start < end) std::copy(impulseChannel.begin() + start, impulseChannel.begin() + end, real.begin());
      std::vector<float> imag(_fftSize, 0);
      [LXStreamingConvolutionEngine performFFTWithSetup:_fftSetup log2n:_log2n real:real imag:imag direction:FFTDirection(FFT_FORWARD)];
      _filterReal[route.first][partition] = std::move(real);
      _filterImag[route.first][partition] = std::move(imag);
    }
  }

  return self;
}

- (void)dealloc {
  if (_fftSetup != NULL) vDSP_destroy_fftsetup(_fftSetup);
}

- (void)updateDryGain:(float)dryGain wetGain:(float)wetGain {
  _dryGain = dryGain;
  _wetGain = wetGain;
}

- (void)processBufferedBlock {
  std::vector<std::vector<float>> wetOutputs(_outputChannels, std::vector<float>(_blockSize, 0));

  for (NSUInteger inputChannel = 0; inputChannel < _inputChannels; inputChannel++) {
    std::vector<float> real(_fftSize, 0);
    std::copy(_inputBuffer[inputChannel].begin(), _inputBuffer[inputChannel].end(), real.begin());
    std::vector<float> imag(_fftSize, 0);
    [LXStreamingConvolutionEngine performFFTWithSetup:_fftSetup log2n:_log2n real:real imag:imag direction:FFTDirection(FFT_FORWARD)];
    _historyReal[inputChannel].insert(_historyReal[inputChannel].begin(), real);
    _historyImag[inputChannel].insert(_historyImag[inputChannel].begin(), imag);
    if (_historyReal[inputChannel].size() > _partitionCount) {
      _historyReal[inputChannel].pop_back();
      _historyImag[inputChannel].pop_back();
    }
  }

  for (NSUInteger outputChannel = 0; outputChannel < _outputChannels; outputChannel++) {
    std::vector<float> sumReal(_fftSize, 0);
    std::vector<float> sumImag(_fftSize, 0);

    for (NSUInteger inputChannel = 0; inputChannel < _inputChannels; inputChannel++) {
      NSUInteger routeIndex = outputChannel * _inputChannels + inputChannel;
      for (NSUInteger partition = 0; partition < _partitionCount; partition++) {
        const auto &inputReal = _historyReal[inputChannel][partition];
        const auto &inputImag = _historyImag[inputChannel][partition];
        const auto &filterReal = _filterReal[routeIndex][partition];
        const auto &filterImag = _filterImag[routeIndex][partition];
        for (NSUInteger index = 0; index < _fftSize; index++) {
          float real = filterReal[index] * inputReal[index] - filterImag[index] * inputImag[index];
          float imag = filterReal[index] * inputImag[index] + filterImag[index] * inputReal[index];
          sumReal[index] += real;
          sumImag[index] += imag;
        }
      }
    }

    [LXStreamingConvolutionEngine performFFTWithSetup:_fftSetup log2n:_log2n real:sumReal imag:sumImag direction:FFTDirection(FFT_INVERSE)];
    float scale = 1.0f / (float)_fftSize;
    for (NSUInteger index = 0; index < _fftSize; index++) sumReal[index] *= scale;

    for (NSUInteger index = 0; index < _blockSize; index++) {
      wetOutputs[outputChannel][index] = sumReal[index] + _overlaps[outputChannel][index];
    }
    _overlaps[outputChannel].assign(sumReal.begin() + _blockSize, sumReal.end());
  }

  _outputQueue.assign(_outputChannels, std::vector<float>(_blockSize, 0));
  _outputReadIndex = 0;
  for (NSUInteger outputChannel = 0; outputChannel < _outputChannels; outputChannel++) {
    for (NSUInteger index = 0; index < _blockSize; index++) {
      float dry = outputChannel < _inputBuffer.size() ? _inputBuffer[outputChannel][index] * _dryGain : 0;
      float wet = wetOutputs[outputChannel][index] * _wetGain;
      _outputQueue[outputChannel][index] = dry + wet;
    }
  }
}

- (void)processPCMChannels:(float *const *)channels frameCount:(NSUInteger)frameCount activeChannels:(NSUInteger)activeChannels {
  NSUInteger usedChannels = MIN(activeChannels, _inputChannels);
  if (usedChannels == 0 || channels == NULL) return;

  for (NSUInteger frame = 0; frame < frameCount; frame++) {
    for (NSUInteger channel = 0; channel < usedChannels; channel++) {
      _inputBuffer[channel][_inputFill] = channels[channel][frame];
    }
    _inputFill += 1;
    if (_inputFill >= _blockSize) {
      [self processBufferedBlock];
      _inputFill = 0;
    }

    if (!_outputQueue.empty() && _outputReadIndex < _outputQueue[0].size()) {
      for (NSUInteger channel = 0; channel < usedChannels; channel++) {
        channels[channel][frame] = channel < _outputChannels ? _outputQueue[channel][_outputReadIndex] : 0;
      }
      _outputReadIndex += 1;
      if (_outputReadIndex >= _outputQueue[0].size()) {
        _outputQueue.assign(_outputChannels, std::vector<float>());
        _outputReadIndex = 0;
      }
    } else {
      for (NSUInteger channel = 0; channel < usedChannels; channel++) channels[channel][frame] = 0;
    }
  }
}
@end

struct LXStreamingPannerDelayLine {
  std::vector<float> buffer;
  NSUInteger writeIndex = 0;

  LXStreamingPannerDelayLine() : buffer(1, 0), writeIndex(0) {}
  explicit LXStreamingPannerDelayLine(NSUInteger size) : buffer(MAX(size, (NSUInteger)1), 0), writeIndex(0) {}

  float pushAndRead(float input, NSUInteger delaySamples) {
    NSUInteger bufferCount = (NSUInteger)buffer.size();
    NSUInteger clampedDelay = MIN(delaySamples, bufferCount > 0 ? bufferCount - 1 : 0);
    buffer[writeIndex] = input;
    NSUInteger readIndex = (writeIndex + bufferCount - clampedDelay) % bufferCount;
    float output = buffer[readIndex];
    writeIndex += 1;
    if (writeIndex >= bufferCount) writeIndex = 0;
    return output;
  }
};

@implementation LXStreamingSpatialPannerEngine {
  double _sampleRate;
  double _processedSamples;
  NSUInteger _maxDelaySamples;
  LXStreamingPannerDelayLine _leftDelay;
  LXStreamingPannerDelayLine _rightDelay;
  float _soundR;
  float _speed;
}

- (instancetype)initWithSampleRate:(double)sampleRate soundR:(float)soundR speed:(float)speed {
  self = [super init];
  if (self == nil) return nil;
  _sampleRate = sampleRate;
  _processedSamples = 0;
  _maxDelaySamples = MAX((NSUInteger)llround(sampleRate * 0.00075), (NSUInteger)1);
  _leftDelay = LXStreamingPannerDelayLine(_maxDelaySamples + 2);
  _rightDelay = LXStreamingPannerDelayLine(_maxDelaySamples + 2);
  [self updateSoundR:soundR speed:speed];
  return self;
}

- (void)updateSoundR:(float)soundR speed:(float)speed {
  _soundR = fmaxf(0.1f, fminf(soundR / 10.0f, 3.0f));
  _speed = fmaxf(1.0f, fminf(speed, 50.0f));
}

- (void)processPCMChannels:(float *const *)channels frameCount:(NSUInteger)frameCount activeChannels:(NSUInteger)activeChannels {
  if (channels == NULL || activeChannels < 2 || _sampleRate <= 0) return;

  double phaseStep = (2.0 * M_PI * (MAX((double)_speed, 1.0) / 60.0)) / _sampleRate;
  for (NSUInteger frame = 0; frame < frameCount; frame++) {
    float angle = (float)(_processedSamples * phaseStep);
    float x = sinf(angle) * _soundR;
    float y = cosf(angle) * _soundR;
    float z = cosf(angle) * _soundR;
    float distance = sqrtf(x * x + y * y + z * z);
    float attenuation = 1.0f / (1.0f + 0.45f * distance);
    float normalizedX = fmaxf(-1.0f, fminf(1.0f, x / fmaxf(_soundR, 0.0001f)));
    float leftGain = attenuation * sqrtf(0.5f * (1.0f - normalizedX));
    float rightGain = attenuation * sqrtf(0.5f * (1.0f + normalizedX));
    float backFactor = z > 0 ? fmaxf(0.55f, 1.0f - 0.22f * z) : 1.0f;
    float sidePreserve = 0.28f * attenuation;
    NSUInteger itdSamples = (NSUInteger)llroundf(fabsf(normalizedX) * (float)_maxDelaySamples);

    float inputLeft = channels[0][frame];
    float inputRight = channels[1][frame];
    float mid = 0.5f * (inputLeft + inputRight);
    float side = 0.5f * (inputLeft - inputRight);

    float delayedLeft = _leftDelay.pushAndRead(mid * leftGain * backFactor, normalizedX > 0 ? itdSamples : 0);
    float delayedRight = _rightDelay.pushAndRead(mid * rightGain * backFactor, normalizedX < 0 ? itdSamples : 0);

    channels[0][frame] = fmaxf(fminf(delayedLeft + side * sidePreserve, 1.0f), -1.0f);
    channels[1][frame] = fmaxf(fminf(delayedRight - side * sidePreserve, 1.0f), -1.0f);
    _processedSamples += 1.0;
  }
}
@end

struct LXPhaseVocoderChannelState {
  std::vector<float> inputBuffer;
  std::vector<float> outputBuffer;
  std::vector<float> hopInput;
  std::vector<float> outputQueue;
};

@implementation LXStreamingPhaseVocoderPitchShifter {
  NSUInteger _blockSize;
  NSUInteger _hopSize;
  float _overlapCount;
  NSUInteger _channelCount;
  FFTSetup _fftSetup;
  vDSP_Length _log2n;
  std::vector<float> _hannWindow;
  std::vector<LXPhaseVocoderChannelState> _channels;
  NSUInteger _hopFill;
  NSUInteger _outputReadIndex;
  NSUInteger _timeCursor;
}

- (instancetype)initWithChannelCount:(NSUInteger)channelCount {
  self = [super init];
  if (self == nil) return nil;

  _blockSize = 4096;
  _hopSize = 128;
  _overlapCount = (float)(_blockSize / _hopSize);
  _channelCount = MAX((NSUInteger)1, channelCount);

  NSUInteger log2Value = (NSUInteger)llround(log2((double)_blockSize));
  if (((NSUInteger)1 << log2Value) != _blockSize) return nil;
  _log2n = (vDSP_Length)log2Value;
  _fftSetup = vDSP_create_fftsetup(_log2n, FFTRadix(kFFTRadix2));
  if (_fftSetup == NULL) return nil;

  _hannWindow.resize(_blockSize);
  for (NSUInteger index = 0; index < _blockSize; index++) {
    _hannWindow[index] = (float)(0.8 * (1.0 - cos(2.0 * M_PI * (double)index / (double)_blockSize)));
  }

  _channels.resize(_channelCount);
  for (NSUInteger channel = 0; channel < _channelCount; channel++) {
    _channels[channel].inputBuffer.assign(_blockSize, 0);
    _channels[channel].outputBuffer.assign(_blockSize, 0);
    _channels[channel].hopInput.assign(_hopSize, 0);
    _channels[channel].outputQueue.assign(_hopSize, 0);
  }

  _hopFill = 0;
  _outputReadIndex = 0;
  _timeCursor = 0;
  return self;
}

- (void)dealloc {
  if (_fftSetup != NULL) vDSP_destroy_fftsetup(_fftSetup);
}

- (void)applyWindow:(std::vector<float> &)values {
  for (NSUInteger index = 0; index < MIN(values.size(), _hannWindow.size()); index++) {
    values[index] *= _hannWindow[index];
  }
}

- (void)performFFTWithReal:(std::vector<float> &)real imag:(std::vector<float> &)imag direction:(FFTDirection)direction {
  DSPSplitComplex split = {
    .realp = real.data(),
    .imagp = imag.data(),
  };
  vDSP_fft_zip(_fftSetup, &split, 1, _log2n, direction);
}

- (std::vector<float>)computeMagnitudesWithReal:(const std::vector<float> &)real imag:(const std::vector<float> &)imag count:(NSUInteger)count {
  std::vector<float> magnitudes(count, 0);
  for (NSUInteger index = 0; index < count; index++) {
    magnitudes[index] = real[index] * real[index] + imag[index] * imag[index];
  }
  return magnitudes;
}

- (std::vector<NSUInteger>)findPeaksInMagnitudes:(const std::vector<float> &)magnitudes {
  std::vector<NSUInteger> peaks;
  if (magnitudes.size() <= 4) return peaks;

  NSUInteger index = 2;
  NSUInteger end = (NSUInteger)magnitudes.size() - 2;
  while (index < end) {
    float magnitude = magnitudes[index];
    if (magnitudes[index - 1] >= magnitude || magnitudes[index - 2] >= magnitude) {
      index += 1;
      continue;
    }
    if (magnitudes[index + 1] >= magnitude || magnitudes[index + 2] >= magnitude) {
      index += 1;
      continue;
    }
    peaks.push_back(index);
    index += 2;
  }
  return peaks;
}

- (void)completeSpectrumWithReal:(std::vector<float> &)real imag:(std::vector<float> &)imag {
  NSUInteger half = _blockSize / 2;
  if (half <= 1) return;
  for (NSUInteger index = 1; index < half; index++) {
    real[_blockSize - index] = real[index];
    imag[_blockSize - index] = -imag[index];
  }
}

- (void)shiftSpectrumWithReal:(const std::vector<float> &)real
                         imag:(const std::vector<float> &)imag
                     outReal:(std::vector<float> &)shiftedReal
                     outImag:(std::vector<float> &)shiftedImag
                 pitchFactor:(float)pitchFactor {
  NSUInteger halfCount = _blockSize / 2;
  if (halfCount <= 2) return;

  std::vector<float> magnitudes = [self computeMagnitudesWithReal:real imag:imag count:halfCount + 1];
  std::vector<NSUInteger> peaks = [self findPeaksInMagnitudes:magnitudes];

  for (NSUInteger peakIndex = 0; peakIndex < peaks.size(); peakIndex++) {
    NSInteger currentPeak = (NSInteger)peaks[peakIndex];
    NSInteger shiftedPeak = (NSInteger)llround((double)currentPeak * pitchFactor);
    if (shiftedPeak > (NSInteger)halfCount) break;

    NSInteger startIndex = peakIndex > 0
      ? currentPeak - (NSInteger)floor((double)(currentPeak - (NSInteger)peaks[peakIndex - 1]) / 2.0)
      : 0;
    NSInteger endIndex = peakIndex < peaks.size() - 1
      ? currentPeak + (NSInteger)ceil((double)((NSInteger)peaks[peakIndex + 1] - currentPeak) / 2.0)
      : (NSInteger)halfCount + 1;

    for (NSInteger offset = startIndex - currentPeak; offset < endIndex - currentPeak; offset++) {
      NSInteger binIndex = currentPeak + offset;
      NSInteger shiftedIndex = shiftedPeak + offset;
      if (shiftedIndex < 0 || shiftedIndex > (NSInteger)halfCount || binIndex < 0 || binIndex > (NSInteger)halfCount) continue;

      float omegaDelta = 2.0f * (float)M_PI * (float)(shiftedIndex - binIndex) / (float)_blockSize;
      float phase = omegaDelta * (float)_timeCursor;
      float phaseShiftReal = cosf(phase);
      float phaseShiftImag = sinf(phase);
      float valueReal = real[(NSUInteger)binIndex];
      float valueImag = imag[(NSUInteger)binIndex];

      float shiftedValueReal = valueReal * phaseShiftReal - valueImag * phaseShiftImag;
      float shiftedValueImag = valueReal * phaseShiftImag + valueImag * phaseShiftReal;
      shiftedReal[(NSUInteger)shiftedIndex] += shiftedValueReal;
      shiftedImag[(NSUInteger)shiftedIndex] += shiftedValueImag;
    }
  }
}

- (void)processHopWithPitchFactor:(float)pitchFactor usedChannels:(NSUInteger)usedChannels {
  for (NSUInteger channel = 0; channel < usedChannels; channel++) {
    LXPhaseVocoderChannelState &state = _channels[channel];
    std::copy(state.inputBuffer.begin() + _hopSize, state.inputBuffer.end(), state.inputBuffer.begin());
    std::copy(state.hopInput.begin(), state.hopInput.end(), state.inputBuffer.begin() + (_blockSize - _hopSize));

    std::vector<float> windowedInput = state.inputBuffer;
    [self applyWindow:windowedInput];

    std::vector<float> spectrumReal = windowedInput;
    std::vector<float> spectrumImag(_blockSize, 0);
    [self performFFTWithReal:spectrumReal imag:spectrumImag direction:FFTDirection(FFT_FORWARD)];

    std::vector<float> shiftedReal(_blockSize, 0);
    std::vector<float> shiftedImag(_blockSize, 0);
    [self shiftSpectrumWithReal:spectrumReal imag:spectrumImag outReal:shiftedReal outImag:shiftedImag pitchFactor:pitchFactor];
    [self completeSpectrumWithReal:shiftedReal imag:shiftedImag];

    [self performFFTWithReal:shiftedReal imag:shiftedImag direction:FFTDirection(FFT_INVERSE)];
    std::vector<float> timeDomain(_blockSize, 0);
    for (NSUInteger index = 0; index < _blockSize; index++) timeDomain[index] = shiftedReal[index] / (float)_blockSize;
    [self applyWindow:timeDomain];

    for (NSUInteger index = 0; index < _blockSize; index++) {
      state.outputBuffer[index] += timeDomain[index] / _overlapCount;
    }

    std::copy(state.outputBuffer.begin(), state.outputBuffer.begin() + _hopSize, state.outputQueue.begin());
    std::copy(state.outputBuffer.begin() + _hopSize, state.outputBuffer.end(), state.outputBuffer.begin());
    std::fill(state.outputBuffer.begin() + (_blockSize - _hopSize), state.outputBuffer.end(), 0.0f);
  }
}

- (void)processPCMChannels:(float *const *)channels frameCount:(NSUInteger)frameCount activeChannels:(NSUInteger)activeChannels pitchFactor:(float)pitchFactor {
  NSUInteger usedChannels = MIN(activeChannels, _channelCount);
  if (!channels || usedChannels == 0) return;
  if (fabsf(pitchFactor - 1.0f) < 0.01f) return;

  for (NSUInteger frame = 0; frame < frameCount; frame++) {
    for (NSUInteger channel = 0; channel < usedChannels; channel++) {
      _channels[channel].hopInput[_hopFill] = channels[channel][frame];
    }
    _hopFill += 1;

    if (_outputReadIndex < _hopSize) {
      for (NSUInteger channel = 0; channel < usedChannels; channel++) {
        channels[channel][frame] = _channels[channel].outputQueue[_outputReadIndex];
      }
      _outputReadIndex += 1;
    } else {
      for (NSUInteger channel = 0; channel < usedChannels; channel++) channels[channel][frame] = 0;
    }

    if (_hopFill >= _hopSize) {
      [self processHopWithPitchFactor:pitchFactor usedChannels:usedChannels];
      _hopFill = 0;
      _outputReadIndex = 0;
      _timeCursor += _hopSize;
    }
  }
}
@end

static AVAudioUnitReverbPreset LXSoundEffectReverbPresetForFileName(NSString *fileName) {
  if ([fileName isEqualToString:@"filter-telephone.wav"]) return AVAudioUnitReverbPresetSmallRoom;
  if ([fileName isEqualToString:@"s2_r4_bd.wav"]) return AVAudioUnitReverbPresetCathedral;
  if ([fileName isEqualToString:@"bright-hall.wav"]) return AVAudioUnitReverbPresetLargeHall;
  if ([fileName isEqualToString:@"cinema-diningroom.wav"]) return AVAudioUnitReverbPresetLargeRoom;
  if ([fileName isEqualToString:@"dining-living-true-stereo.wav"]) return AVAudioUnitReverbPresetMediumRoom;
  if ([fileName isEqualToString:@"living-bedroom-leveled.wav"]) return AVAudioUnitReverbPresetSmallRoom;
  if ([fileName isEqualToString:@"spreader50-65ms.wav"]) return AVAudioUnitReverbPresetMediumChamber;
  if ([fileName isEqualToString:@"s3_r1_bd.wav"]) return AVAudioUnitReverbPresetPlate;
  if ([fileName isEqualToString:@"matrix-reverb1.wav"]) return AVAudioUnitReverbPresetMediumHall;
  if ([fileName isEqualToString:@"matrix-reverb2.wav"]) return AVAudioUnitReverbPresetMediumHall2;
  if ([fileName isEqualToString:@"cardiod-35-10-spread.wav"]) return AVAudioUnitReverbPresetLargeChamber;
  if ([fileName isEqualToString:@"tim-omni-35-10-magnetic.wav"]) return AVAudioUnitReverbPresetMediumHall3;
  if ([fileName isEqualToString:@"feedback-spring.wav"]) return AVAudioUnitReverbPresetPlate;
  return AVAudioUnitReverbPresetMediumRoom;
}

static NSDictionary *LXCurrentSoundEffectConfig(void) {
  NSArray<NSNumber *> *gains = LXSoundEffectEqualizerGains;
  if (gains == nil || gains.count != LXSoundEffectEqualizerFrequencies().count) gains = LXSoundEffectDefaultEqualizerGains();
  return @{
    @"enabled": @(LXSoundEffectEqualizerEnabled),
    @"gains": gains,
    @"equalizer": @{
      @"enabled": @(LXSoundEffectEqualizerEnabled),
      @"gains": gains,
    },
    @"convolution": @{
      @"fileName": LXSoundEffectConvolutionFileName ?: @"",
      @"assetUri": LXSoundEffectConvolutionAssetUri ?: @"",
      @"mainGain": @(LXSoundEffectConvolutionMainGain),
      @"sendGain": @(LXSoundEffectConvolutionSendGain),
    },
    @"panner": @{
      @"enabled": @(LXSoundEffectPannerEnabled),
      @"soundR": @(LXSoundEffectPannerSoundR),
      @"speed": @(LXSoundEffectPannerSpeed),
    },
    @"pitchShifter": @{
      @"playbackRate": @(LXSoundEffectPitchShifterPlaybackRate),
    },
  };
}

static void LXUpdateSoundEffectConfig(NSDictionary *config) {
  NSDictionary *equalizerConfig = [config[@"equalizer"] isKindOfClass:[NSDictionary class]] ? config[@"equalizer"] : config;
  NSDictionary *convolutionConfig = [config[@"convolution"] isKindOfClass:[NSDictionary class]] ? config[@"convolution"] : nil;
  NSDictionary *pannerConfig = [config[@"panner"] isKindOfClass:[NSDictionary class]] ? config[@"panner"] : nil;
  NSDictionary *pitchShifterConfig = [config[@"pitchShifter"] isKindOfClass:[NSDictionary class]] ? config[@"pitchShifter"] : nil;

  BOOL enabled = [equalizerConfig[@"enabled"] boolValue];
  NSMutableArray<NSNumber *> *nextGains = [NSMutableArray arrayWithCapacity:LXSoundEffectEqualizerFrequencies().count];
  NSArray *inputGains = [equalizerConfig[@"gains"] isKindOfClass:[NSArray class]] ? equalizerConfig[@"gains"] : nil;
  for (NSUInteger index = 0; index < LXSoundEffectEqualizerFrequencies().count; index += 1) {
    id value = index < inputGains.count ? inputGains[index] : nil;
    [nextGains addObject:@([value respondsToSelector:@selector(floatValue)] ? [value floatValue] : 0.0f)];
  }

  LXSoundEffectEqualizerEnabled = enabled;
  LXSoundEffectEqualizerGains = nextGains.copy;
  LXSoundEffectConvolutionFileName = [convolutionConfig[@"fileName"] isKindOfClass:[NSString class]] ? [convolutionConfig[@"fileName"] copy] : @"";
  LXSoundEffectConvolutionAssetUri = [convolutionConfig[@"assetUri"] isKindOfClass:[NSString class]] ? [convolutionConfig[@"assetUri"] copy] : @"";
  LXSoundEffectConvolutionMainGain = LXSoundEffectClampFloatValue(convolutionConfig[@"mainGain"], 10.0f, 0.0f, 50.0f);
  LXSoundEffectConvolutionSendGain = LXSoundEffectClampFloatValue(convolutionConfig[@"sendGain"], 0.0f, 0.0f, 50.0f);
  LXSoundEffectPannerEnabled = [pannerConfig[@"enabled"] boolValue];
  LXSoundEffectPannerSoundR = LXSoundEffectClampFloatValue(pannerConfig[@"soundR"], 5.0f, 1.0f, 30.0f);
  LXSoundEffectPannerSpeed = LXSoundEffectClampFloatValue(pannerConfig[@"speed"], 25.0f, 1.0f, 50.0f);
  LXSoundEffectPitchShifterPlaybackRate = LXSoundEffectClampFloatValue(pitchShifterConfig[@"playbackRate"], 1.0f, 0.5f, 1.5f);
  [[NSNotificationCenter defaultCenter] postNotificationName:LXSoundEffectConfigDidChangeNotification
                                                      object:nil
                                                    userInfo:LXCurrentSoundEffectConfig()];
}

@interface SoundEffectModule : NSObject<RCTBridgeModule>
@end

@implementation SoundEffectModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return YES;
}

RCT_REMAP_METHOD(updateConfig, updateConfig:(NSDictionary *)config resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  LXUpdateSoundEffectConfig(config ?: @{});
  resolve(nil);
}

RCT_REMAP_METHOD(updateEqualizerConfig, updateEqualizerConfig:(NSDictionary *)config resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  LXUpdateSoundEffectConfig(config ?: @{});
  resolve(nil);
}

@end

@interface StreamingFlacPlayerModule : RCTEventEmitter<RCTBridgeModule, NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, strong) NSMutableData *streamData;
@property (nonatomic, strong) NSCondition *streamCondition;
@property (nonatomic, strong) dispatch_queue_t decoderQueue;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
// 【第 121 轮】解码循环是否已排程/在跑。seek 落点可能在流信息（采样率）就绪前到达，
// 也可能在解码循环解完整首退场之后到达 —— 必须区分「还没开始跑（等它自己应用 seek）」
// 与「已经退场（要补开一轮）」，否则会把恢复播放的 seek 误拒或起出两条解码循环。
@property (atomic, assign) BOOL decoderLoopScheduled;
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioSourceNode *sourceNode;
@property (nonatomic, strong) AVAudioUnitTimePitch *timePitchNode;
@property (nonatomic, strong) AVAudioUnitReverb *reverbNode;
@property (nonatomic, strong) AVAudioMixerNode *dryMixerNode;
@property (nonatomic, strong) AVAudioMixerNode *wetMixerNode;
@property (nonatomic, strong) AVAudioMixerNode *soundEffectMixerNode;
@property (nonatomic, strong) AVAudioFormat *outputFormat;
@property (nonatomic, copy) NSString *convolutionAssetKey;
@property (nonatomic, copy) NSString *currentState;
@property (nonatomic, copy) NSString *currentURL;
@property (nonatomic, strong) NSError *streamError;
@property (nonatomic, assign) BOOL hasListeners;
@property (nonatomic, assign) BOOL downloadCompleted;
@property (nonatomic, assign) BOOL stopRequested;
@property (nonatomic, assign) BOOL playbackStarted;
@property (nonatomic, assign) BOOL manualPause;
@property (nonatomic, assign) BOOL interruptedBySystem;
// 【第 31 轮·追加】短暂系统音（电源键锁定音 / 系统提示音）忽略窗口的待决标记：
// Began 收到通知立即置位，「停引擎 / 让出会话 / 对外呈现暂停」推迟到窗口到期再执行；
// 窗口内 Ended 先到（见 handleAudioSessionInterruption: 的 Ended 忽略窗口分支）→
// 撤销待决 = 当没发生（调度见 scheduleDeferredInterruptionBeganHandling）
@property (nonatomic, assign) BOOL pendingShortInterruptionIgnore;
// 【第 31 轮·条五】建图时的硬件输出采样率（扬声器 44.1k ↔ 蓝牙 A2DP 48k… 变了就要重挂输出）
@property (nonatomic, assign) double configuredHardwareSampleRate;
// 【第 31 轮·条五】IO 死检探针的已渲染帧数快照（引擎在跑却一帧都取不走 = IO 已被掐断）
@property (nonatomic, assign) int64_t renderFramesAtLivenessProbe;
// 【第 69 轮第 2 条】IO 死检的「连拍数」：见 checkStreamingOutputLivenessLocked ——
// 一拍没取走不再定罪，连两拍（≈700ms）才重建引擎
@property (nonatomic, assign) NSInteger livenessMissStreak;
// 【第 69 轮第 2 条】上一条连拍是**对着哪根基准**数出来的（连拍只算同一根快照上的：
// 快照被新的探针链换过就重新起算，否则上一根链的连拍会替新链定罪、700ms 门槛缩回 350ms）
@property (nonatomic, assign) int64_t livenessMissSnapshot;
@property (nonatomic, assign) NSUInteger readOffset;
@property (nonatomic, assign) double duration;
@property (nonatomic, assign) double sampleRate;
@property (nonatomic, assign) NSUInteger channels;
// 输出声道数：解码源可能是 5.1（atmos），但 AVAudioEngine 图与环形缓冲统一按立体声；
// 多声道在 schedulePCMBufferWithFrame 里下混到 2 声道（见 [第 257 轮]）。
@property (nonatomic, assign) NSUInteger outputChannels;
@property (nonatomic, assign) NSUInteger bitsPerSample;
@property (nonatomic, assign) int64_t totalSamples;
@property (nonatomic, assign) double startThresholdSeconds;
@property (nonatomic, assign) double maxBufferSeconds;
@property (nonatomic, assign) double pausedBufferSeconds;
// 【第 33 轮第 5 条】「手动恢复 / 拖动进度 / 打断结束自动续播」用的短门槛（老口径 1.5 秒）：
// 用户要的 10 秒只针对「新流起播」与「缓冲耗尽后重填」，不该把「点一下继续播」也拖成 10 秒
@property (nonatomic, assign) double resumeThresholdSeconds;
// 【第 33 轮第 5 条】当前长门槛的装上时刻（CACurrentMediaTime）：给「弱网迟迟攒不满 10 秒」兜底降档用
@property (nonatomic, assign) double startThresholdArmedAt;
@property (nonatomic, assign) double lastKnownPosition;
@property (nonatomic, assign) int64_t expectedContentLength;
@property (nonatomic, assign) double pendingSeekPosition;
@property (nonatomic, assign) int64_t pendingSeekGeneration; // 登记 seek 时的流代际（切歌复位后失配即作废）
@property (nonatomic, assign) float currentVolume;
// 【第 59 轮第 3 条】自动续播的原生渐入斜坡（见 beginResumeFadeInLocked）：
// 引擎**重新启动**那一拍必须从静音起步，否则自动续播是一记满音量（用户第 59 轮第 3 条：
// 「自动暂停和自动播放也要沿用渐入渐出的效果，和手动暂停和播放一样」）。
@property (nonatomic, assign) BOOL outputVolumeRampActive;
@property (nonatomic, assign) int outputVolumeRampStep;
// 取消令牌：任何一次取消 / 新斜坡都 ++，在途那一拍醒来发现代数变了就静静退出
// （斜坡用 dispatch_after 自链，没有源对象，见 scheduleResumeFadeInStepLocked）。
@property (nonatomic, assign) int64_t outputVolumeRampGeneration;
@property (nonatomic, assign) float currentRate;
@property (nonatomic, assign) int64_t queuedFrames;
@property (nonatomic, assign) int64_t completedFrames;
@property (nonatomic, assign) int64_t seekTargetFrame;
@property (nonatomic, assign) int64_t decodedFramesCursor;
@property (nonatomic, assign) int64_t playbackGeneration;
@property (nonatomic, assign) int64_t playbackAnchorFrame;
@property (nonatomic, assign) float pannerPhase;
@property (nonatomic, assign) BOOL seekRequested;
@property (nonatomic, assign) BOOL seekInProgress;
#if LX_HAS_LIBFLAC
@property (nonatomic, assign) FLAC__StreamDecoder *decoder;
#endif
@end

#if LX_HAS_LIBFLAC
static FLAC__StreamDecoderReadStatus LXStreamingFlacReadCallback(const FLAC__StreamDecoder *decoder, FLAC__byte buffer[], size_t *bytes, void *client_data);
static FLAC__StreamDecoderWriteStatus LXStreamingFlacWriteCallback(const FLAC__StreamDecoder *decoder, const FLAC__Frame *frame, const FLAC__int32 * const buffer[], void *client_data);
static void LXStreamingFlacMetadataCallback(const FLAC__StreamDecoder *decoder, const FLAC__StreamMetadata *metadata, void *client_data);
static void LXStreamingFlacErrorCallback(const FLAC__StreamDecoder *decoder, FLAC__StreamDecoderErrorStatus status, void *client_data);
static NSString *LXStreamingFlacDecoderErrorStatusName(FLAC__StreamDecoderErrorStatus status);
#endif

// 【第 24 轮】「与其他应用同时播放」策略标记（JS 经模块方法 setPlayWithOthers 下发）。
// 语义：YES = 不因其它音频打断自己 —— 系统打断时引擎照旧停摆（音频已被系统压住，
// 继续渲染只会出杂音），但**对外不呈现暂停**：状态与锁屏 / 灵动岛卡片保持「在播」，
// 打断结束分支照常重启引擎、恢复输出；NO = 独占口径（第 13/16/21 轮语义）：打断即
// 暂停并对外呈现 paused，短暂中断自动续播。
// 【为什么不在这里动音频会话分类（第 24 轮结论 · 第 33 轮第 4 条修订）】混音会让本应用
// 失去 Now Playing 主会话资格（Apple 规则：mixable 会话无资格）—— 锁屏 / 灵动岛播放卡片
// 消失：第 24 轮用户把它当 bug（要求「始终显示」），第 33 轮用户把它当需求（原话「勾选后，
// 退出灵动岛占用」），所以**现在可以动会话分类了**。但第二条仍然成立且必须绕开：
// 混音选项与 prepareAudioSession 的 LongFormAudio 路由策略互斥（setCategory 报 -50，
// 会话被停用后表现为「歌曲在走、没有声音」）—— 勾选态的混音分类改用
// AVAudioSessionRouteSharingPolicyDefault（见下方 prepareAudioSession），失败还会退回
// 非混音口径。策略标记本身继续做第 24 轮那件事：勾选 = 引擎被系统停掉也不对外呈现暂停。
static BOOL LXPlayWithOthersEnabled = NO;

// 抗卡顿 I/O 缓冲：以前正常运行交还系统默认（0 = 不设偏好，可能是很小的缓冲），
// 打开其它软件 / 首屏 JS 编译 / 蓝牙链路重协商等 CPU 抖动时，实时渲染回调很容易错过
// 截止时间——听感就是连续的电流声、咔哒与断断续续。这里始终请求更宽的缓冲：
//   正常 0.0464s ≈ 2048 帧 @44.1k；低电量模式 0.0928s ≈ 4096 帧。
// 只改「偏好」，不动数据通路与采样率；音乐播放听不出这点延迟，换来的抗抖动余量更重要。
static NSTimeInterval LXLastAppliedIOBufferDuration = -1;
static void LXInvalidateIOBufferPolicyCache(void) {
  LXLastAppliedIOBufferDuration = -1;
}
static void LXApplyPowerAwareIOBufferPolicy(void) {
  NSTimeInterval preferred = NSProcessInfo.processInfo.isLowPowerModeEnabled ? 0.0928 : 0.0464;
  // 同一个偏好反复写会在活动会话上触发无谓的 I/O 重配；恢复输出链路每秒都可能走到这里。
  if (fabs(LXLastAppliedIOBufferDuration - preferred) < 0.0001) return;
  NSError *bufferError = nil;
  if ([[AVAudioSession sharedInstance] setPreferredIOBufferDuration:preferred error:&bufferError]) {
    LXLastAppliedIOBufferDuration = preferred;
  } else {
    bufferError = nil;
  }
}

// 1x 播放时 AVAudioUnitTimePitch 仍是完整的时间伸缩处理链，会持续占用 CPU 并可能给
// 已经干净的 PCM 引入轻微处理痕迹。rate 回到 1 时直接 bypass；只有用户真的变速
// （0.5~2x）才让它参与处理。bypass 只影响处理，不改变采样数据与输出格式。
static void LXApplyTimePitchBypassIfNeeded(AVAudioUnitTimePitch *node, float rate) {
  if (node == nil) return;
  BOOL bypass = fabsf(rate - 1.0f) < 0.001f;
  if (node.bypass != bypass) node.bypass = bypass;
}

// 【第 75 轮第 2 条】后台保活心跳周期（秒）。一拍只读两个属性，正常播放时读完就返回；
// 只有「该在播、引擎却停了」才自愈一次，两次之间天然隔着一个周期。
static const double LXAudioKeepAliveIntervalSeconds = 30.0;

// 【第 263 轮】原生流式 FLAC 路径的频谱分析：与 Swift AVPlayer Tap 的
// LXAudioVisualizerAnalyzer 同算法（256 点 Blackman 窗 FFT / 60Hz / 128 频段 /
// 0.8 平滑 / -100..-30dB）。APK 参考实现只接了 AVPlayer Tap；本工程无损档默认走
// 原生流式引擎，这里补齐数据源，否则 master/flac 档可视化没有柱子。只读 PCM，不改音频输出。
extern "C" int LXAudioVisualizerIsEnabled(void);
extern "C" void LXAudioVisualizerPublish(const float *values, int count);

// 【第 267 轮】可视化是否要频谱只看这个本地标记，不再调用 LXAudioVisualizerSetEnabled：
// 后者会触发 RNTrackPlayer 的 LXAudioVisualizerEnabledChanged 通知 → 给正在播的 AVPlayer
// 挂 MTAudioProcessingTap（旧 node_modules 补丁即便没重跑也会走这条路）→ 无声音输出。
// 原生流式引擎的分析开关改吃本标记，AVPlayer 的 Tap 只跟音效开关走。
static std::atomic<int> LXAudioVisualizerViewWantsData{0};
static std::atomic<int> LXAudioVisualizerAppIsActive{1};
static inline BOOL LXAudioVisualizerShouldAnalyze(void) {
  return LXAudioVisualizerViewWantsData.load(std::memory_order_acquire) != 0 &&
    LXAudioVisualizerAppIsActive.load(std::memory_order_acquire) != 0;
}

class LXNativeAudioVisualizerAnalyzer {
public:
  LXNativeAudioVisualizerAnalyzer() {
    const double step = 2.0 * 3.14159265358979323846 / 255.0;
    float sum = 0;
    for (int i = 0; i < 256; i++) {
      const float v = (float)(0.42 - 0.5 * cos(step * i) + 0.08 * cos(2.0 * step * i));
      window_[i] = v;
      sum += v;
    }
    windowSum_ = sum > 0 ? sum : 1.0f;
  }
  void configure(double sampleRate) {
    sampleRate_ = sampleRate > 0 ? sampleRate : 44100.0;
    interval_ = (int)(sampleRate_ / 60.0);
    if (interval_ < 1) interval_ = 1;
  }
  void reset() {
    ringPos_ = 0;
    sampleCount_ = 0;
    for (int i = 0; i < 256; i++) ring_[i] = 0;
    for (int i = 0; i < 128; i++) prevMagnitude_[i] = 0;
  }
  // 【第 273 轮】喂入（渲染线程）与 configure/reset（解码线程）互斥：渲染侧 try-lock 不阻塞音频线程
  bool tryBeginFeed() { return !busy_.exchange(true, std::memory_order_acquire); }
  void endFeed() { busy_.store(false, std::memory_order_release); }
  void configureExclusive(double sampleRate) {
    while (busy_.exchange(true, std::memory_order_acquire)) {}
    configure(sampleRate);
    busy_.store(false, std::memory_order_release);
  }
  void resetExclusive() {
    while (busy_.exchange(true, std::memory_order_acquire)) {}
    reset();
    busy_.store(false, std::memory_order_release);
  }
  void feed(float sample) {
    ring_[ringPos_] = sample;
    ringPos_ = (ringPos_ + 1) & 255;
    sampleCount_ += 1;
    if (sampleCount_ < interval_) return;
    sampleCount_ = 0;
    computeSpectrum();
  }
private:
  void computeSpectrum() {
    float re[256];
    float im[256];
    for (int i = 0; i < 256; i++) {
      re[i] = ring_[(ringPos_ + i) & 255] * window_[i];
      im[i] = 0.0f;
    }
    performFFT(re, im);
    float spectrum[128];
    const float dbRange = maxDb_ - minDb_;
    const float floorValue = 1e-7f;
    for (int i = 0; i < 128; i++) {
      const double magnitude = 2.0 * sqrt((double)(re[i] * re[i] + im[i] * im[i])) / (double)windowSum_;
      const float smoothed = prevMagnitude_[i] * smoothing_ + (float)magnitude * (1.0f - smoothing_);
      prevMagnitude_[i] = smoothed;
      const float clamped = smoothed > floorValue ? smoothed : floorValue;
      const float db = (float)(20.0 * log10((double)clamped));
      float value = (db - minDb_) / dbRange * 255.0f;
      if (value < 0) value = 0; else if (value > 255) value = 255;
      spectrum[i] = value;
    }
    LXAudioVisualizerPublish(spectrum, 128);
  }
  static void performFFT(float *re, float *im) {
    const int n = 256;
    int j = 0;
    for (int i = 0; i < n; i++) {
      if (i < j) {
        float tr = re[i]; re[i] = re[j]; re[j] = tr;
        float ti = im[i]; im[i] = im[j]; im[j] = ti;
      }
      int bit = n >> 1;
      while (bit > 0 && (j & bit) != 0) { j ^= bit; bit >>= 1; }
      j ^= bit;
    }
    for (int length = 2; length <= n; length <<= 1) {
      const double angle = -2.0 * 3.14159265358979323846 / (double)length;
      const float wRe = (float)cos(angle);
      const float wIm = (float)sin(angle);
      const int half = length >> 1;
      for (int i = 0; i < n; i += length) {
        float curRe = 1.0f;
        float curIm = 0.0f;
        for (int k = 0; k < half; k++) {
          const int u = i + k;
          const int v = u + half;
          const float vr = re[v] * curRe - im[v] * curIm;
          const float vi = re[v] * curIm + im[v] * curRe;
          re[v] = re[u] - vr;
          im[v] = im[u] - vi;
          re[u] += vr;
          im[u] += vi;
          const float nextRe = curRe * wRe - curIm * wIm;
          curIm = curRe * wIm + curIm * wRe;
          curRe = nextRe;
        }
      }
    }
  }
  float window_[256];
  float windowSum_ = 1.0f;
  double sampleRate_ = 44100.0;
  float ring_[256] = {0};
  int ringPos_ = 0;
  int sampleCount_ = 0;
  int interval_ = 735;
  float prevMagnitude_[128] = {0};
  float smoothing_ = 0.8f;
  float minDb_ = -100.0f;
  float maxDb_ = -30.0f;
  std::atomic<bool> busy_{false};
};

@implementation StreamingFlacPlayerModule {
  std::unique_ptr<LXStreamingPlanarPCMBuffer> _pcmBuffer;
  LXNativeAudioVisualizerAnalyzer _visualizerAnalyzer;
  // 【第 278 轮】输出增益镜像：可视化按它缩放 → 音量渐入渐出时频谱柱同步渐大/渐小
  std::atomic<float> _visualizerOutputGain;
  std::atomic<int64_t> _renderedFrames;
  std::atomic<bool> _sourceRenderingEnabled;
  std::atomic<bool> _streamFinished;
  std::atomic<bool> _stopRequestedFlag;
  std::atomic<bool> _bufferingNotificationScheduled;
  std::atomic<bool> _endedNotificationScheduled;
  std::atomic<int64_t> _renderPlaybackGeneration;
  // 【第 69 轮第 2 条】输出恢复调度的代际（见 schedulePlaybackOutputRestoreWithDelays）：
  // 新调度 ++，在途的旧延迟拍醒来发现代数变了就不再重写音量 / 音效
  std::atomic<int64_t> _playbackOutputRestoreGeneration;
  std::atomic<float> _pitchPlaybackRate;
  std::shared_ptr<LXRealtimeEqualizerProcessor> _realtimeEqualizerProcessor;
  std::shared_ptr<LXRealtimeDynamicsProcessor> _realtimeDynamicsProcessor;
  std::shared_ptr<LXRealtimeConvolutionProcessor> _realtimeConvolutionProcessor;
  std::shared_ptr<LXRealtimePhaseVocoderPitchShifter> _realtimePitchProcessor;
  std::shared_ptr<LXRealtimeSpatialPannerProcessor> _realtimePannerProcessor;
  BOOL _lastRealtimeEqualizerEnabled;
  std::vector<float> _lastRealtimeEqualizerGains;
  // 【第 75 轮第 2 条】后台保活心跳：常驻 GCD 定时源，App 被挂起时自然停摆
  dispatch_source_t _audioKeepAliveTimer;
}

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return YES;
}

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _renderedFrames.store(0, std::memory_order_release);
    _sourceRenderingEnabled.store(false, std::memory_order_release);
    _streamFinished.store(false, std::memory_order_release);
    _stopRequestedFlag.store(false, std::memory_order_release);
    _bufferingNotificationScheduled.store(false, std::memory_order_release);
    _endedNotificationScheduled.store(false, std::memory_order_release);
    _renderPlaybackGeneration.store(0, std::memory_order_release);
    _playbackOutputRestoreGeneration.store(0, std::memory_order_release);
    _pitchPlaybackRate.store(1.0f, std::memory_order_release);
    _lastRealtimeEqualizerEnabled = NO;
    _streamCondition = [[NSCondition alloc] init];
    // 解码与渲染状态更新必须是最高优先级：打开其它软件、首屏编译 JS、蓝牙重协商时，
    // 普通/默认 QoS 的解码队列可能被延后，环形缓冲被抽空就是断断续续/咔哒。
    dispatch_queue_attr_t decoderAttr = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_attr_t renderAttr = dispatch_queue_attr_make_with_qos_class(
      DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    _decoderQueue = dispatch_queue_create("cn.toside.music.mobile.streamingflac.decoder", decoderAttr);
    _renderQueue = dispatch_queue_create("cn.toside.music.mobile.streamingflac.render", renderAttr);
    _currentState = @"idle";
    // 【第 33 轮第 5 条】起播与「缓冲耗尽后重填」要等满 10 秒音频（用户原话「设定缓存歌曲时间为
    // 10 秒，加载歌曲 10 秒缓存后再播放歌曲……缓存下一个 10 秒」）；播放中的解码前瞻水位同步提到
    // 10 秒（环形缓冲容量 = max(maxBuffer+2, 12) 秒 = 12 秒，装得下 10 秒门槛）。
    // 手动恢复 / 拖动进度 / 打断结束续播走 resumeThresholdSeconds（老口径 1.5 秒）。
    _startThresholdSeconds = 10.0;
    _maxBufferSeconds = 10.0;
    _pausedBufferSeconds = 2.0;
    _resumeThresholdSeconds = 1.5;
    _startThresholdArmedAt = 0;
    _currentVolume = 1.0f;
    _visualizerOutputGain.store(1.0f, std::memory_order_release);
    _currentRate = 1.0f;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAudioSessionInterruption:)
                                                 name:AVAudioSessionInterruptionNotification
                                               object:[AVAudioSession sharedInstance]];
    // 【第 31 轮·条五】蓝牙 / 耳机路由变化与引擎配置变化：恢复输出。此前完全没人监听 ——
    // iOS 在路由变化时会把 AVAudioEngine 停掉、把会话重新协商，引擎停在旧路由上 / 会话被
    // 系统收走，就是用户报的「连上蓝牙后播放时不时没声音、卡顿」。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAudioRouteChangeWhileStreaming:)
                                                 name:AVAudioSessionRouteChangeNotification
                                               object:[AVAudioSession sharedInstance]];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAudioEngineConfigurationChangeWhileStreaming:)
                                                 name:AVAudioEngineConfigurationChangeNotification
                                               object:nil];
    // 【第 62 轮第 2 条】媒体服务被系统重置（mediaserverd 崩溃 / 重启，iOS 上不罕见）：
    // 会话、引擎、音频单元全部作废，且**不会有**打断 / 路由通知来提示 —— 旧实现完全没有
    // 监听，表现是「音乐再也没声音，重启 App 才好」。用户第 62 轮第 2 条要「所有情况下都
    // 可以持续播放音乐」，补上这一条。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleMediaServicesWereReset:)
                                                 name:AVAudioSessionMediaServicesWereResetNotification
                                               object:[AVAudioSession sharedInstance]];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleApplicationWillResignActive:)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleApplicationDidEnterBackground:)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleApplicationDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleSoundEffectConfigChanged:)
                                                 name:LXSoundEffectConfigDidChangeNotification
                                               object:nil];
    // 【第 78 轮第 4 条】低电量模式开关变化：重贴 I/O 缓冲偏好（正在播放时顺手走一次轻量输出恢复）
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePowerStateDidChange:)
                                                 name:NSProcessInfoPowerStateDidChangeNotification
                                               object:nil];
    // 【第 75 轮第 2 条】后台保活心跳。在这里起一次、之后常驻：它只依赖「进程在跑」这个事实，
    // 不依赖播放状态（没在播时那一拍会当场早退），所以不需要在起播/暂停的每条路径上挂接。
    [self startAudioKeepAliveWatchdog];
  }
  return self;
}

- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
  // 复位态的定时源必须显式取消（dealloc 后还挂着的事件处理器会去戳已释放的 self）
  if (_audioKeepAliveTimer != nil) {
    dispatch_source_cancel(_audioKeepAliveTimer);
    _audioKeepAliveTimer = nil;
  }
}

- (NSArray<NSString *> *)supportedEvents {
  return @[ @"streaming-flac-event" ];
}

- (void)startObserving {
  self.hasListeners = YES;
}

- (void)stopObserving {
  self.hasListeners = NO;
}

- (void)emitEventWithType:(NSString *)type body:(NSDictionary *)body {
  if (!self.hasListeners) return;
  NSMutableDictionary *payload = body != nil ? [body mutableCopy] : [NSMutableDictionary dictionary];
  payload[@"type"] = type ?: @"state";
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"streaming-flac-event" body:payload];
  });
}

- (void)emitState:(NSString *)state position:(NSNumber *)position duration:(NSNumber *)duration {
  self.currentState = state ?: @"idle";
  // 【第 105 轮】停声模型整条删除（见上方说明）：真正的断流本就没数据、自然无声；
  // seek 引起的补货由 JS 侧按 seek 宽限忽略 buffering 事件，不在这里做任何静音。
  [self emitEventWithType:@"state" body:@{
    @"state": self.currentState,
    @"position": position ?: @(self.lastKnownPosition),
    @"duration": duration ?: @(self.duration),
  }];
}

- (void)emitErrorMessage:(NSString *)message {
  [self emitEventWithType:@"error" body:@{
    @"message": message ?: @"Unknown streaming flac error",
    @"state": self.currentState ?: @"idle",
    @"position": @(self.lastKnownPosition),
    @"duration": @(self.duration),
  }];
}

- (void)emitWarningMessage:(NSString *)message code:(NSNumber *)code statusName:(NSString *)statusName {
  NSMutableDictionary *payload = [NSMutableDictionary dictionary];
  payload[@"message"] = message ?: @"Unknown streaming flac warning";
  payload[@"state"] = self.currentState ?: @"idle";
  payload[@"position"] = @(self.lastKnownPosition);
  payload[@"duration"] = @(self.duration);
  if (code != nil) payload[@"code"] = code;
  if (statusName.length) payload[@"statusName"] = statusName;
  [self emitEventWithType:@"warning" body:payload];
}

// 【第 69 轮第 2 条】会话「已应用组合」的记忆（用户原话：「当我按下系统截图按键、快速切换软件
// 画面等，可能会出现声音波动，需要再次加强播放音乐时的稳定性及保证高质量输出」）。
//
// 病根是**冗余的 setCategory**：旧实现每次调用都把分类 + 模式 + 路由策略整组重设一遍，而它
// 被大量调用的场合是「组合根本没变过」的恢复拍 ——
//   · 截图键 / 电源键 / 系统提示音：走短暂忽略窗口（没停引擎、没让出会话），结束时
//     restoreOutputAfterIgnoredShortInterruption 重设一次会话；
//   · 勾选「与其他应用同时播放」时回到前台：JS 的重取阶梯每一拍 play() → 原生 resume
//     又重设一次（1.0 / 3.5 / 7.5 / 13 / 20 / 29s 各一次）；
//   · 打断结束的恢复拍、播放中每一次用户恢复（JS 的 scheduleAutoResume 阶梯）。
// 在**激活态**的会话上重设分类 = 让系统做一次重新协商，本文件 openStream 处的注释记着它的
// 另一副面孔（LongFormAudio 策略重设失败 = setCategory 报 -50 =「引擎在跑、没有声音」）——
// 而它轻的那一面正是用户报的「声音波动」。
//
// 所以记一笔「会话上现在应用的是哪个组合」：组合没变就只 setActive:YES（已激活时是空操作：
// 会话没被系统收走时它什么都不做，被收走了它才是真正把输出挂回来的那一步），不再碰分类。
// 失效口径（宁多设一次，绝不少设）：
//   · 任何一次 setCategory / setActive 失败 → 记回 Unknown（会话状态已不可信）；
//   · 媒体服务重置 / 路由变化 / 引擎配置变化 → 清（系统正在重新协商，组合要重新落一遍，
//     见 recoverStreamingOutputForRouteChange 开头）；
//   · 我们自己把会话交还系统（打断 Began 的让出、openStream 的强制接管）→ 清（回来时重新落，
//     第 13/16/33 轮那套「抢回来就是全新的」口径一字不变）。
// 线程：通知的投递线程不确定、RN 方法队列也未必是主队列，所以用原子量，不假设「都在主线程」。
typedef NS_ENUM(NSInteger, LXAudioSessionCombination) {
  LXAudioSessionCombinationUnknown = 0,
  LXAudioSessionCombinationMixable,   // Playback + ModeDefault + RouteSharingPolicyDefault   + MixWithOthers
  LXAudioSessionCombinationExclusive, // Playback + ModeDefault + RouteSharingPolicyLongFormAudio
};

static std::atomic<NSInteger> LXAudioSessionAppliedCombination(LXAudioSessionCombinationUnknown);

static NSInteger LXCurrentAudioSessionCombination(void) {
  return LXAudioSessionAppliedCombination.load(std::memory_order_acquire);
}

static void LXRememberAudioSessionCombination(LXAudioSessionCombination combination) {
  LXAudioSessionAppliedCombination.store((NSInteger)combination, std::memory_order_release);
}

- (BOOL)prepareAudioSession:(NSError **)error {
  return [self prepareAudioSessionAllowingExclusiveFallback:YES error:error];
}

// 【第 62 轮第 2 条】allowExclusiveFallback = NO：混音态**只**试混音组合，失败就原样返回 NO。
//
// 混音分支下面那截「非混音口径」的兜底，语义上是一次**抢占**：把分类换成独占（options:0）
// 再 setActive:YES，等于从正在出声的应用手里抢会话（或把它打断）。起播 / 用户主动恢复
// （openStream / resume 的独占口径）抢一下是应该的 —— 用户刚点了歌。但自愈路径
//（路由变化、引擎配置变化、媒体服务重置、混音态打断的重取阶梯）绝不能带这一手：
// 它们只是「把输出悄悄挂回来」，一旦有抢占能力，就会和正在出声的应用来回拉锯 ——
// 正是第 58 轮记过的「一停一响」。这些路径统一用本函数的 NO 口径（失败即放弃、下拍再来）。
- (BOOL)prepareAudioSessionAllowingExclusiveFallback:(BOOL)allowExclusiveFallback error:(NSError **)error {
  AVAudioSession *session = [AVAudioSession sharedInstance];
  // 【第 78 轮第 4 条】每次建/恢复会话都重贴一次省电档的 I/O 缓冲偏好（开关状态可能刚变过）
  LXApplyPowerAwareIOBufferPolicy();
  // 【第 69 轮第 2 条】只有真的落了 setCategory 才更新组合记忆（见上面的注释）：
  // 走「组合没变」的快路时这一趟什么都没设，会话上仍是原来那一组，记忆保持不动
  LXAudioSessionCombination appliedCombination = LXAudioSessionCombinationUnknown;
  if (@available(iOS 13.0, *)) {
    // 【第 33 轮第 4 条】勾选「与其他应用同时播放」= 真·同时出声：改用混音（mixable）会话，
    // 后台不论什么音频在播都压不住本应用（不再触发「会话被系统停用 → 引擎停摆」）。代价
    // 由需求反转：混音会话失去 Now Playing 主会话资格，卡片 / 灵动岛占用交还系统 —— 正是
    // 用户这一条要的「退出灵动岛占用」（卡片另由 JS 侧 nowPlaying 抑制开关清掉，两边同口径）。
    // 因此混音分支**不配** LongFormAudio 路由策略（两者互斥，setCategory 报 -50 =
    // 有进度没声音），改用 AVAudioSessionRouteSharingPolicyDefault —— 这是混音的标准组合。
    if (LXPlayWithOthersEnabled) {
      // 【第 69 轮第 2 条】组合没变：只把会话激活（已激活时是空操作），不重发 setCategory。
      // 这条快路覆盖的正是用户报的那两类现场（截图键后的轻量自愈、回前台的每一拍重取）。
      if (LXCurrentAudioSessionCombination() == LXAudioSessionCombinationMixable) {
        if ([session setActive:YES error:error]) return YES;
        // 激活失败 = 会话状态已经不可信：记忆作废，下拍重新落组合
        LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
        return NO;
      }
      if ([session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
          routeSharingPolicy:AVAudioSessionRouteSharingPolicyDefault
                     options:AVAudioSessionCategoryOptionMixWithOthers
                       error:error]) {
        LXRememberAudioSessionCombination(LXAudioSessionCombinationMixable);
        if ([session setActive:YES error:error]) return YES;
        // 组合落上了、激活没成功（会话被别家占着）：记忆作废 —— 下一次从「重新落组合」走起
        LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
        return NO;
      }
      // 系统拒绝（例如会话正被别家独占）/ 分类不支持：静默退回下面的非混音口径，
      // 至少保住「能出声」，再由 JS 侧的有界重取阶梯去抢会话。
      // 【第 62 轮第 2 条】自愈路径（allowExclusiveFallback = NO）不退回：混音态下
      //「退回独占」= 抢会话，见上面函数头注释。此时分类多半已经落在混音组合上
      //（成败取决于 setActive），保持原样、什么都不改最安全。
      LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
      if (!allowExclusiveFallback) return NO;
    }
    if (LXCurrentAudioSessionCombination() != LXAudioSessionCombinationExclusive) {
      if (![session setCategory:AVAudioSessionCategoryPlayback
                        mode:AVAudioSessionModeDefault
          routeSharingPolicy:AVAudioSessionRouteSharingPolicyLongFormAudio
                     options:0
                       error:error]) {
        LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
        return NO;
      }
      appliedCombination = LXAudioSessionCombinationExclusive;
    }
  } else {
    // iOS 12 及以下没有带 routeSharingPolicy 的 setCategory：组合记忆在这条路上没有意义
    //（老系统的分类是一次性的），保持原写法与原来的语义
    if (![session setCategory:AVAudioSessionCategoryPlayback error:error]) return NO;
  }
  if (![session setActive:YES error:error]) {
    LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
    return NO;
  }
  if (appliedCombination != LXAudioSessionCombinationUnknown) LXRememberAudioSessionCombination(appliedCombination);
  return YES;
}

- (BOOL)isCurrentStreamSession:(NSURLSession *)session task:(NSURLSessionTask *)task {
  if (session == nil || session != self.session) return NO;
  if (task != nil && task != self.task) return NO;
  return YES;
}

- (void)waitForDecoderLoopToFinish {
  dispatch_sync(self.decoderQueue, ^{
    // Wait until any previously queued decoder work has exited.
  });
}

- (int64_t)currentQueuedFrameCountLocked {
  int64_t queuedFrames = _pcmBuffer != nullptr ? (int64_t)_pcmBuffer->availableToRead() : 0;
  self.queuedFrames = queuedFrames;
  return queuedFrames;
}

- (void)updatePlaybackGenerationLocked {
  self.playbackGeneration += 1;
  _renderPlaybackGeneration.store(self.playbackGeneration, std::memory_order_release);
}

- (void)resetRealtimeRenderStateLocked {
  // ⚠️ 位置守恒：播放位置 = playbackAnchorFrame + _renderedFrames（见
  // currentPlaybackPositionLocked）。本方法会把 _renderedFrames 清零，若不同时把
  // 已渲染的帧数折进 anchor，位置就会从 (anchor + rendered) 突变到 (anchor + 0)
  // ——表现为控制中心进度条左侧时间倒退、进度条回跳。
  //
  // 但【不能无条件折算】：sampleRate <= 0 表示流已复位（resetStreamingState 会先
  // 把 sampleRate 清零、anchor 归零再调本方法），此时折算会把刚归零的 anchor 又
  // 写成旧值，让换歌后的位置凭空冒出来。故仅在「流仍有效」时守恒。
  //
  // 逐路径核对（sampleRate > 0 时才会走到折算）：
  //   ① resetStreamingState（换歌）：sampleRate 已置 0 → 不折算，anchor 保持 0 ✓
  //   ② configureAudioGraphWithSampleRate（首次配置）：anchor/rendered 均 0 → 空操作 ✓
  //   ③④ applyPendingSeekIfNeeded / seekToPosition：reset 之后显式写入
  //      playbackAnchorFrame = 目标帧，折算值被覆盖 → 落点仍正确 ✓
  //   ⑤ cleanupAudioGraphLocked ← stopStreamingInternal（停止）：sampleRate 仍 > 0，
  //      此前正缺这一步，rendered 清零而 anchor 停在旧值 → 位置回退到 anchor/sampleRate
  //      （实测可倒退数十秒）。折算后位置保持在停止那一刻 ✓
  int64_t rendered = _renderedFrames.load(std::memory_order_acquire);
  if (self.sampleRate > 0 && (self.playbackAnchorFrame != 0 || rendered != 0)) {
    int64_t completed = self.playbackAnchorFrame + rendered;
    self.completedFrames = completed;
    self.playbackAnchorFrame = completed;
    self.lastKnownPosition = MAX(0, (double)completed / self.sampleRate);
  }
  if (_pcmBuffer != nullptr) _pcmBuffer->clear();
  _renderedFrames.store(0, std::memory_order_release);
  _sourceRenderingEnabled.store(false, std::memory_order_release);
  _bufferingNotificationScheduled.store(false, std::memory_order_release);
  _endedNotificationScheduled.store(false, std::memory_order_release);
  self.queuedFrames = 0;
}

- (void)rebuildRealtimeProcessorsLocked {
  std::atomic_store_explicit(&_realtimeEqualizerProcessor, std::shared_ptr<LXRealtimeEqualizerProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimeDynamicsProcessor, std::shared_ptr<LXRealtimeDynamicsProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimePitchProcessor, std::shared_ptr<LXRealtimePhaseVocoderPitchShifter>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimePannerProcessor, std::shared_ptr<LXRealtimeSpatialPannerProcessor>(), std::memory_order_release);
  _lastRealtimeEqualizerEnabled = NO;
  _lastRealtimeEqualizerGains.clear();
  self.convolutionAssetKey = nil;
  [self applySoundEffectConfigLocked];
}

- (void)scheduleBufferingStateForGeneration:(int64_t)generation {
  if (_bufferingNotificationScheduled.exchange(true, std::memory_order_acq_rel)) return;
  _sourceRenderingEnabled.store(false, std::memory_order_release);
  dispatch_async(self.renderQueue, ^{
    if (generation != self.playbackGeneration) return;
    if (_sourceRenderingEnabled.load(std::memory_order_acquire)) return;
    if (self.stopRequested || self.manualPause || !self.playbackStarted) return;
    self.lastKnownPosition = [self currentPlaybackPositionLocked];
    // 【第 33 轮第 5 条】缓冲耗尽 = 用户要的「立即显示为缓存中，缓存下一个 10 秒」：重填按 10 秒
    // 门槛重新计时（此前若被 resume / seek 装过短门槛，这里必须换回长门槛）
    self.startThresholdSeconds = self.maxBufferSeconds;
    self.startThresholdArmedAt = CACurrentMediaTime();
    self.playbackStarted = NO;
    self.currentState = @"buffering";
    [self emitState:@"buffering" position:@(self.lastKnownPosition) duration:@(self.duration)];
    // 【第 267 轮】弱网兜底：缓冲期没有新帧到达（解码线程卡在 readBytes 等数据 / 流已结束）时
    // 也要在 20s 后检查一次能否按弱网降档起播，否则会永远停在「缓存中」
    __weak StreamingFlacPlayerModule *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20.5 * NSEC_PER_SEC)), self.renderQueue, ^{
      StreamingFlacPlayerModule *strongSelf = weakSelf;
      if (strongSelf == nil) return;
      if (generation != strongSelf.playbackGeneration || strongSelf.playbackStarted || strongSelf.stopRequested) return;
      [strongSelf maybeStartPlaybackLocked];
    });
  });
}

- (void)scheduleEndedStateForGeneration:(int64_t)generation {
  if (_endedNotificationScheduled.exchange(true, std::memory_order_acq_rel)) return;
  _sourceRenderingEnabled.store(false, std::memory_order_release);
  dispatch_async(self.renderQueue, ^{
    if (generation != self.playbackGeneration) return;
    // 【第 116 轮】「这一拍没有可渲染的帧」≠ 播放结束：seek 会先清空环形缓冲，本地流已
    // 下载完成时同样满足「队列空」——此时误发 ended，JS 会以为这首停了，之后 seek /
    // 暂停全发给空轨道，而本引擎仍在出声。只有「队列空 + 位置真的到尾」才认 ended；
    // 其余情况把调度标记放回去（旧实现让它永久为真：真播完时反而永远发不出 ended）。
    // 【第 119 轮】seekRequested = 还有一次 seek 没被解码线程应用：此时环形缓冲空是
    // seek 复位造成的，不能当成播放结束。放回调度标记，等 seek 落地后由下一拍重新判定。
    BOOL queueEmpty = !(_sourceRenderingEnabled.load(std::memory_order_acquire) ||
                        self.stopRequested || self.seekRequested || self.streamError != nil ||
                        !self.downloadCompleted || [self currentQueuedFrameCountLocked] > 0);
    double endedPosition = [self currentPlaybackPositionLocked];
    BOOL reachedEnd = self.duration <= 0 || endedPosition + 0.75 >= self.duration;
    if (queueEmpty && reachedEnd) {
      self.lastKnownPosition = endedPosition;
      self.playbackStarted = NO;
      self.currentState = @"stopped";
      [self emitEventWithType:@"ended" body:@{
        @"state": @"stopped",
        @"position": @(self.lastKnownPosition),
        @"duration": @(self.duration),
      }];
    } else {
      _endedNotificationScheduled.store(false, std::memory_order_release);
    }
  });
}

- (void)resetStreamingState {
  self.streamData = [NSMutableData data];
  self.readOffset = 0;
  self.streamError = nil;
  self.downloadCompleted = NO;
  self.stopRequested = NO;
  _streamFinished.store(false, std::memory_order_release);
  _stopRequestedFlag.store(false, std::memory_order_release);
  self.playbackStarted = NO;
  self.manualPause = NO;
  self.interruptedBySystem = NO;
  // 【第 31 轮·追加】切歌 / 复位（openStream / reset 都会走到这里）：撤销短暂系统音窗口里的
  // 待决暂停 —— 别让窗口到期去停一首刚打开 / 已复位的歌
  self.pendingShortInterruptionIgnore = NO;
  self.duration = 0;
  self.sampleRate = 0;
  self.channels = 0;
  self.outputChannels = 2;
  self.bitsPerSample = 0;
  self.totalSamples = 0;
  self.expectedContentLength = -1;
  self.lastKnownPosition = 0;
  self.pendingSeekPosition = 0;
  self.queuedFrames = 0;
  self.completedFrames = 0;
  self.seekTargetFrame = 0;
  self.decodedFramesCursor = 0;
  self.seekRequested = NO;
  self.seekInProgress = NO;
  [self updatePlaybackGenerationLocked];
  self.playbackAnchorFrame = 0;
  _pitchPlaybackRate.store(1.0f, std::memory_order_release);
  [self resetRealtimeRenderStateLocked];
  self.outputFormat = nil;
  self.sourceNode = nil;
  self.reverbNode = nil;
  self.dryMixerNode = nil;
  self.wetMixerNode = nil;
  self.soundEffectMixerNode = nil;
  self.convolutionAssetKey = nil;
  self.pannerPhase = 0.0f;
  std::atomic_store_explicit(&_realtimeEqualizerProcessor, std::shared_ptr<LXRealtimeEqualizerProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimeDynamicsProcessor, std::shared_ptr<LXRealtimeDynamicsProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimePitchProcessor, std::shared_ptr<LXRealtimePhaseVocoderPitchShifter>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimePannerProcessor, std::shared_ptr<LXRealtimeSpatialPannerProcessor>(), std::memory_order_release);
  _lastRealtimeEqualizerEnabled = NO;
  _lastRealtimeEqualizerGains.clear();
  // 【第 59 轮第 3 条】换歌 / 复位：作废在途的续播渐入（图马上就拆，斜坡没有意义了；
  // 新流起播的渐入由 JS 侧 armVolumeStartFadeIn + 起始音量 0 负责）
  [self cancelOutputVolumeRampLocked];
}

- (void)handleSoundEffectConfigChanged:(NSNotification *)notification {
  dispatch_async(self.renderQueue, ^{
    [self applySoundEffectConfigLocked];
  });
}

- (BOOL)shouldRestorePlaybackOutputLocked {
  if (self.stopRequested || self.currentURL.length == 0) return NO;
  if (self.manualPause) return NO;
  if (self.sourceNode == nil || self.soundEffectMixerNode == nil) return NO;
  return ![self.currentState isEqualToString:@"idle"] && ![self.currentState isEqualToString:@"stopped"];
}

- (void)restorePlaybackOutputLocked {
  if (![self shouldRestorePlaybackOutputLocked]) return;
  // 【第 59 轮第 3 条】非显式写入（让行在途渐入，见 applyOutputVolumeLocked）
  [self applyOutputVolumeLocked:self.currentVolume explicitWrite:NO];
  if (self.timePitchNode != nil) {
    self.timePitchNode.rate = self.currentRate;
    LXApplyTimePitchBypassIfNeeded(self.timePitchNode, self.currentRate);
  }
  [self applySoundEffectConfigLocked];
}

// 【第 69 轮第 2 条】恢复调度的**合并**（用户原话：「当我按下系统截图按键、快速切换软件画面等，
// 可能会出现声音波动」）。
// 病根是「谁也不撤销谁」：一条前后台通知链（ResignActive → EnterBackground → BecomeActive）
// 会连着调三次本方法（2+2+3 = 7 拍），快速来回切软件时更是几十条通知叠几十拍。虽然每一拍都是
// 幂等重贴（音量 / 音效 / rate），但它们全部落在**正在出声**的节点上：设定音量被反复重写、
// 音效链被反复刷新，密集重写本身就是听感里的「波动」；而且这些拍与 JS 侧同刻的渐入渐出、
// 混音重取阶梯挤在同一窗口里互相顶。
// 做法：每次调度 ++ 代际，在途的旧延迟拍醒来发现代数变了就静静退出。**立即那一拍永远保留**
// （任何一次调度都至少恢复一次，语义不缩水；延迟拍的用途只是「晚一点再确认一次」，最新一代的
// 拍本身就覆盖了前面所有拍要做的同一件事）。
- (void)schedulePlaybackOutputRestoreWithDelays:(NSArray<NSNumber *> *)delays {
  int64_t generation = _playbackOutputRestoreGeneration.fetch_add(1, std::memory_order_acq_rel) + 1;
  dispatch_async(self.renderQueue, ^{
    [self restorePlaybackOutputLocked];
  });

  for (NSNumber *delay in delays) {
    NSTimeInterval delaySeconds = MAX(delay.doubleValue, 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)), self.renderQueue, ^{
      if (_playbackOutputRestoreGeneration.load(std::memory_order_acquire) != generation) return;
      [self restorePlaybackOutputLocked];
    });
  }
}

// 【第 57 轮】拆掉 pannerTimer 定时器家族（属性 + 创建 + 取消）：声像摆动早已改由
// _realtimePannerProcessor 在渲染回调里做，那个 dispatch_source 没有任何创建点，
// 只留下「取消一个永远是 nil 的定时器」——纯冗余。
- (void)stopPannerLocked {
  std::atomic_store_explicit(&_realtimePannerProcessor, std::shared_ptr<LXRealtimeSpatialPannerProcessor>(), std::memory_order_release);
  self.pannerPhase = 0.0f;
  if (self.soundEffectMixerNode != nil) self.soundEffectMixerNode.pan = 0.0f;
}

- (void)restartPannerLockedWithSoundR:(float)soundR speed:(float)speed {
  [self stopPannerLocked];
  if (self.sampleRate <= 0 || self.outputChannels < 2) return;
  std::shared_ptr<LXRealtimeSpatialPannerProcessor> processor = std::make_shared<LXRealtimeSpatialPannerProcessor>(self.sampleRate, soundR, speed);
  std::atomic_store_explicit(&_realtimePannerProcessor, processor, std::memory_order_release);
  self.soundEffectMixerNode.pan = 0.0f;
}

- (BOOL)refreshConvolutionEngineLockedWithAssetUri:(NSString *)assetUri fileName:(NSString *)fileName mainGain:(float)mainGain sendGain:(float)sendGain {
  if (self.sampleRate <= 0 || self.outputChannels == 0 || fileName.length == 0) {
    std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
    self.convolutionAssetKey = nil;
    return NO;
  }

  NSURL *assetURL = LXSoundEffectResolveAssetURL(assetUri, fileName);
  if (assetURL == nil) {
    std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
    self.convolutionAssetKey = nil;
    return NO;
  }

  NSString *assetKey = assetURL.absoluteString ?: fileName;
  std::shared_ptr<LXRealtimeConvolutionProcessor> currentProcessor = std::atomic_load_explicit(&_realtimeConvolutionProcessor, std::memory_order_acquire);
  if (currentProcessor != nullptr && [self.convolutionAssetKey isEqualToString:assetKey]) {
    currentProcessor->updateDryGain(mainGain / 10.0f, sendGain / 10.0f);
    return YES;
  }

  LXImpulseResponseData impulse = LXLoadImpulseResponse(assetURL, self.sampleRate);
  if (impulse.channels.empty()) {
    std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
    self.convolutionAssetKey = nil;
    return NO;
  }

  std::shared_ptr<LXRealtimeConvolutionProcessor> processor = std::make_shared<LXRealtimeConvolutionProcessor>(
    impulse,
    self.outputChannels,
    MIN(self.outputChannels, (NSUInteger)2),
    mainGain / 10.0f,
    sendGain / 10.0f
  );
  if (!processor->isReady()) {
    std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
    self.convolutionAssetKey = nil;
    return NO;
  }

  std::atomic_store_explicit(&_realtimeConvolutionProcessor, processor, std::memory_order_release);
  self.convolutionAssetKey = assetKey;
  return YES;
}

- (void)refreshPitchShifterEngineLockedWithPitchFactor:(float)pitchFactor {
  if (self.sampleRate <= 0 || self.outputChannels == 0 || fabsf(pitchFactor - 1.0f) < 0.01f) {
    std::atomic_store_explicit(&_realtimePitchProcessor, std::shared_ptr<LXRealtimePhaseVocoderPitchShifter>(), std::memory_order_release);
    return;
  }
  std::shared_ptr<LXRealtimePhaseVocoderPitchShifter> currentProcessor = std::atomic_load_explicit(&_realtimePitchProcessor, std::memory_order_acquire);
  if (currentProcessor != nullptr) return;
  std::shared_ptr<LXRealtimePhaseVocoderPitchShifter> processor = std::make_shared<LXRealtimePhaseVocoderPitchShifter>(self.outputChannels);
  if (!processor->isReady()) return;
  std::atomic_store_explicit(&_realtimePitchProcessor, processor, std::memory_order_release);
}

- (void)refreshDynamicsProcessorLockedWithActive:(BOOL)active {
  if (self.sampleRate <= 0 || !active) {
    std::atomic_store_explicit(&_realtimeDynamicsProcessor, std::shared_ptr<LXRealtimeDynamicsProcessor>(), std::memory_order_release);
    return;
  }

  std::shared_ptr<LXRealtimeDynamicsProcessor> processor = std::atomic_load_explicit(&_realtimeDynamicsProcessor, std::memory_order_acquire);
  if (processor != nullptr) return;

  processor = std::make_shared<LXRealtimeDynamicsProcessor>(self.sampleRate);
  if (!processor->isReady()) {
    std::atomic_store_explicit(&_realtimeDynamicsProcessor, std::shared_ptr<LXRealtimeDynamicsProcessor>(), std::memory_order_release);
    return;
  }
  std::atomic_store_explicit(&_realtimeDynamicsProcessor, processor, std::memory_order_release);
}

- (void)refreshEqualizerEngineLockedWithEnabled:(BOOL)enabled gains:(const std::vector<float> &)gains {
  if (self.sampleRate <= 0 || self.outputChannels == 0 || !enabled) {
    std::atomic_store_explicit(&_realtimeEqualizerProcessor, std::shared_ptr<LXRealtimeEqualizerProcessor>(), std::memory_order_release);
    _lastRealtimeEqualizerEnabled = NO;
    _lastRealtimeEqualizerGains.clear();
    return;
  }

  bool hasEnabledGain = false;
  for (float gain : gains) {
    if (fabsf(gain) >= 0.01f) {
      hasEnabledGain = true;
      break;
    }
  }
  if (!hasEnabledGain) {
    std::atomic_store_explicit(&_realtimeEqualizerProcessor, std::shared_ptr<LXRealtimeEqualizerProcessor>(), std::memory_order_release);
    _lastRealtimeEqualizerEnabled = NO;
    _lastRealtimeEqualizerGains.clear();
    return;
  }

  bool hasSameConfig = _lastRealtimeEqualizerEnabled == enabled && _lastRealtimeEqualizerGains.size() == gains.size();
  if (hasSameConfig) {
    for (NSUInteger index = 0; index < gains.size(); index++) {
      if (fabsf(_lastRealtimeEqualizerGains[index] - gains[index]) >= 0.0001f) {
        hasSameConfig = false;
        break;
      }
    }
  }
  if (hasSameConfig) return;

  std::shared_ptr<LXRealtimeEqualizerProcessor> processor = std::make_shared<LXRealtimeEqualizerProcessor>(self.sampleRate, self.outputChannels, gains);
  if (!processor->isReady()) {
    std::atomic_store_explicit(&_realtimeEqualizerProcessor, std::shared_ptr<LXRealtimeEqualizerProcessor>(), std::memory_order_release);
    _lastRealtimeEqualizerEnabled = NO;
    _lastRealtimeEqualizerGains.clear();
    return;
  }
  std::atomic_store_explicit(&_realtimeEqualizerProcessor, processor, std::memory_order_release);
  _lastRealtimeEqualizerEnabled = enabled;
  _lastRealtimeEqualizerGains = gains;
}

- (void)applySoundEffectConfigLocked {
  if (self.timePitchNode == nil) return;

  NSDictionary *config = LXCurrentSoundEffectConfig();
  NSDictionary *equalizerConfig = [config[@"equalizer"] isKindOfClass:[NSDictionary class]] ? config[@"equalizer"] : config;
  NSDictionary *convolutionConfig = [config[@"convolution"] isKindOfClass:[NSDictionary class]] ? config[@"convolution"] : nil;
  NSDictionary *pannerConfig = [config[@"panner"] isKindOfClass:[NSDictionary class]] ? config[@"panner"] : nil;
  NSDictionary *pitchShifterConfig = [config[@"pitchShifter"] isKindOfClass:[NSDictionary class]] ? config[@"pitchShifter"] : nil;

  BOOL enabled = [equalizerConfig[@"enabled"] boolValue];
  NSArray<NSNumber *> *gains = [equalizerConfig[@"gains"] isKindOfClass:[NSArray class]] ? equalizerConfig[@"gains"] : LXSoundEffectDefaultEqualizerGains();
  NSArray<NSNumber *> *frequencies = LXSoundEffectEqualizerFrequencies();
  std::vector<float> equalizerGains;
  equalizerGains.reserve(frequencies.count);
  for (NSUInteger index = 0; index < frequencies.count; index += 1) {
    id value = index < gains.count ? gains[index] : nil;
    equalizerGains.push_back([value respondsToSelector:@selector(floatValue)] ? [value floatValue] : 0.0f);
  }
  NSString *convolutionFileName = [convolutionConfig[@"fileName"] isKindOfClass:[NSString class]] ? convolutionConfig[@"fileName"] : @"";
  NSString *convolutionAssetUri = [convolutionConfig[@"assetUri"] isKindOfClass:[NSString class]] ? convolutionConfig[@"assetUri"] : @"";
  float convolutionMainGain = LXSoundEffectClampFloatValue(convolutionConfig[@"mainGain"], 10.0f, 0.0f, 50.0f);
  float convolutionSendGain = LXSoundEffectClampFloatValue(convolutionConfig[@"sendGain"], 0.0f, 0.0f, 50.0f);
  BOOL pannerEnabled = [pannerConfig[@"enabled"] boolValue];
  float pannerSoundR = LXSoundEffectClampFloatValue(pannerConfig[@"soundR"], 5.0f, 1.0f, 30.0f);
  float pannerSpeed = LXSoundEffectClampFloatValue(pannerConfig[@"speed"], 25.0f, 1.0f, 50.0f);
  float pitchPlaybackRate = LXSoundEffectClampFloatValue(pitchShifterConfig[@"playbackRate"], 1.0f, 0.5f, 1.5f);
  BOOL hasConvolution = convolutionFileName.length > 0;
  BOOL hasPitchShift = fabsf(pitchPlaybackRate - 1.0f) >= 0.01f;
  _pitchPlaybackRate.store(pitchPlaybackRate, std::memory_order_release);
  [self refreshEqualizerEngineLockedWithEnabled:enabled gains:equalizerGains];
  [self refreshDynamicsProcessorLockedWithActive:(enabled || hasConvolution || pannerEnabled || hasPitchShift)];
  BOOL usesTrueConvolution = hasConvolution && [self refreshConvolutionEngineLockedWithAssetUri:convolutionAssetUri fileName:convolutionFileName mainGain:convolutionMainGain sendGain:convolutionSendGain];
  if (!hasConvolution) {
    std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
    self.convolutionAssetKey = nil;
  }
  [self refreshPitchShifterEngineLockedWithPitchFactor:pitchPlaybackRate];
  if (pannerEnabled) {
    std::shared_ptr<LXRealtimeSpatialPannerProcessor> pannerProcessor = std::atomic_load_explicit(&_realtimePannerProcessor, std::memory_order_acquire);
    if (pannerProcessor == nullptr) [self restartPannerLockedWithSoundR:pannerSoundR speed:pannerSpeed];
    else pannerProcessor->updateSoundR(pannerSoundR, pannerSpeed);
  } else {
    [self stopPannerLocked];
  }

  if (self.timePitchNode != nil) {
    self.timePitchNode.rate = self.currentRate;
    self.timePitchNode.pitch = 0.0f;
    LXApplyTimePitchBypassIfNeeded(self.timePitchNode, self.currentRate);
  }

  if (self.reverbNode != nil) {
    self.reverbNode.wetDryMix = 100.0f;
    self.reverbNode.bypass = !hasConvolution || usesTrueConvolution;
    if (hasConvolution && !usesTrueConvolution) [self.reverbNode loadFactoryPreset:LXSoundEffectReverbPresetForFileName(convolutionFileName)];
  }
  if (self.dryMixerNode != nil) self.dryMixerNode.outputVolume = usesTrueConvolution ? 1.0f : (hasConvolution ? (convolutionMainGain / 10.0f) : 1.0f);
  if (self.wetMixerNode != nil) self.wetMixerNode.outputVolume = usesTrueConvolution ? 0.0f : (hasConvolution ? (convolutionSendGain / 10.0f) : 0.0f);
  // 【第 59 轮第 3 条】音效刷新也是「非显式写入」：引擎重启的同一拍里 applySoundEffectConfigLocked
  // 会跟着 ensureAudioEngineRunningLocked 跑，这里的输出音量若直写就把渐入的第一拍顶回满音量
  [self applyOutputVolumeLocked:self.currentVolume explicitWrite:NO];

}

- (void)handleAudioSessionInterruption:(NSNotification *)notification {
  NSDictionary *userInfo = notification.userInfo;
  if (userInfo == nil || self.currentURL.length == 0) return;

  AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)[userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
  switch (type) {
    case AVAudioSessionInterruptionTypeBegan: {
      // 【第 31 轮·追加】短暂系统音忽略窗口（用户报：按电源键 / 系统提示音时音乐会短暂
      // 声音变化）：iOS 对「锁定音、提示音」这类短促系统音同样会发一对「打断开始 → 很快
      // 结束」的通知 —— 立刻停引擎 / 让出会话会把一声 0.3s 的系统音放大成「音乐被切一下
      // 再接回」。改为：标记照旧**立即、无条件**置位（第 13/16 轮口径：拿到打断通知就算数；
      // 同时让路由自愈在窗口期不抢会话），停引擎 / 让出会话 / 对外呈现暂停整段推迟到
      // LXShortInterruptionIgnoreMs 之后（见 scheduleDeferredInterruptionBeganHandling）；
      // 窗口内 Ended 先到（见下方 Ended 分支的忽略窗口分支）就整单撤销 —— 播放全程不被
      // 触碰。只有超过一定长度的打断才走完整处理。
      self.interruptedBySystem = YES;
      [self scheduleDeferredInterruptionBeganHandling];
      break;
    }
    case AVAudioSessionInterruptionTypeEnded: {
      // 【第 31 轮·追加】忽略窗口内结束 = 电源键 / 系统提示音这类短暂系统音：「停引擎 /
      // 让出会话 / 对外呈现暂停」都还没执行过 —— 撤销待决、回滚打断标记，当没发生；
      // 只补一次输出自愈（系统在提示音期间可能已把会话掐过一下；全是幂等操作，无事零副作用）。
      if (self.pendingShortInterruptionIgnore) {
        self.pendingShortInterruptionIgnore = NO;
        self.interruptedBySystem = NO;
        [self restoreOutputAfterIgnoredShortInterruption];
        return;
      }
      // 标记由 Began 分支无条件置位（含手动暂停 / 未出声），这里只看它。
      if (!self.interruptedBySystem) return;
      self.interruptedBySystem = NO;
      // 【用户第 16 轮第 9 条】手动暂停**不**续播、也**不**抢会话（本条按用户本轮反馈
      // 反转第 13 轮的口径）：用户自己按的暂停就是用户意图 —— 其他音频结束后要保持安静，
      // 音频会话继续留在系统 / 其他音频手里。只有「不是手动暂停」（播放中被系统打断）
      // 才抢回会话并自动续播，不等打断方的 ShouldResume 标志。
      if (self.manualPause) return;
      // 没有可续播的流（从未 open / 已 stop / 已 reset）就别抢会话，只清标记：
      // 那是用户明确结束播放，自动播放会变成误播。
      if (self.sourceNode == nil || [self.currentState isEqualToString:@"stopped"] || [self.currentState isEqualToString:@"idle"]) return;

      NSError *sessionError = nil;
      if (![self prepareAudioSession:&sessionError]) {
        // 【第 69 轮第 2 条】见 handleInterruptionResumeFailureWithMessage: 的注释：
        // 刚结束的打断里拿不回会话是**瞬态**，不再直接冒充 error
        [self handleInterruptionResumeFailureWithMessage:sessionError.localizedDescription ?: @"Failed to reactivate audio session"];
        return;
      }

      __block NSError *engineError = nil;
      __block BOOL didResumePlaying = NO;
      __block BOOL shouldEmitBuffering = NO;
      dispatch_sync(self.renderQueue, ^{
        if (![self ensureAudioEngineRunningLocked:&engineError]) return;
        self.manualPause = NO;
        // 【第 33 轮第 5 条】系统打断结束的自动续播：装短门槛 —— 这是「接着放刚才那首」，
        // 不是新流起播；第 24/31 轮修好的自动续播手感不能被 10 秒门槛拖住
        self.startThresholdSeconds = self.resumeThresholdSeconds;
        self.startThresholdArmedAt = 0;
        [self maybeStartPlaybackLocked];
        didResumePlaying = self.playbackStarted;
        if (!didResumePlaying) {
          self.currentState = @"buffering";
          shouldEmitBuffering = YES;
        }
      });
      if (engineError != nil) {
        // 【第 69 轮第 2 条】同上：引擎起不来是瞬态，走 warning + 有界恢复 + 兜底升级
        [self handleInterruptionResumeFailureWithMessage:engineError.localizedDescription ?: @"Failed to restart audio engine after interruption"];
        return;
      }
      [self schedulePlaybackOutputRestoreWithDelays:@[ @0.15, @0.6 ]];
      if (shouldEmitBuffering) {
        [self emitState:@"buffering" position:@(self.lastKnownPosition) duration:@(self.duration)];
      }
      break;
    }
    default:
      break;
  }
}

// 【第 69 轮第 2 条】打断结束时「会话拿不回 / 引擎起不来」的上报口径（用户原话：「当我按下系统
// 截图按键、快速切换软件画面等，可能会出现声音波动，需要再次加强播放音乐时的稳定性及保证
// 高质量输出」）。
//
// 这两处此前一律 emitErrorMessage。error 在 JS 侧不是「一条日志」，而是**判死刑**：
//   · nativeFlac.ts 的 error 分支把 playbackState 翻成 'paused'（播放态当场变暂停）；
//   · controller.ts 的 handleError 随即执行**音质逐级降级 + 重新取链**（getNextTryQuality
//     → setMusicUrl(…, nextQuality)），两次取链失败还会自动跳歌。
// ——一次瞬态抖动换来一次降档重取，用户这一条要的「保证高质量输出」正是被这条路径打穿的。
// 而打断刚结束的那一瞬间拿不到会话本来就是常态（对方刚松手、系统还在收尾）：JS 侧的遥控
// Duck/Ended 与原生通知谁先谁后并不保证，原生这一刻失败不代表音乐回不来。
//
// 三拍（不缩小失败面，只把「一次瞬态抖动」和「真的起不来」分开）：
//   ① warning 先出去（不翻播放态、不降档）；
//   ② 走与路由自愈同一套的**有界**重试阶梯（无独占回退口径 = 绝不抢别人的会话，幂等）；
//   ③ 阶梯跑完仍没恢复（引擎没在跑 / 渲染没开 / 还没出声）才补一次 error。
- (void)handleInterruptionResumeFailureWithMessage:(NSString *)message {
  [self emitWarningMessage:message code:nil statusName:nil];
  [self scheduleStreamingOutputRecoveryWithDelays:@[ @0.25, @0.8, @2.0 ] treatAsDisconnect:NO];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.9 * NSEC_PER_SEC)), self.renderQueue, ^{
    // 用户的明确动作已经接管（暂停 / 停止 / 换流）就不算这条失败
    if (self.manualPause || self.stopRequested || self.currentURL.length == 0) return;
    if ([self.currentState isEqualToString:@"idle"] || [self.currentState isEqualToString:@"stopped"]) return;
    // 已经自己恢复（引擎在跑 + 渲染开着 + 已出声）就别再补刀
    if (self.engine != nil && self.engine.isRunning && self.playbackStarted &&
        _sourceRenderingEnabled.load(std::memory_order_acquire)) return;
    [self emitErrorMessage:message];
  });
}

// 【第 31 轮·追加】短暂系统音忽略窗口的毫秒数（与 JS 侧 SHORT_INTERRUPTION_IGNORE_MS 同值）：
// 电源键锁定音 / 系统提示音基本都会在 1.5s 内走完「Began → Ended」，窗口内结束就当没发生；
// 超过它的打断（导航播报、通话、其它音乐）照走 performInterruptionBeganHandling 的完整处理。
static const int64_t LXShortInterruptionIgnoreMs = 2500;

// 【第 31 轮·追加】Began 的推迟调度：立即置待决标记，窗口到期后若仍待决（没等到 Ended）
// 才执行完整处理；窗口内 Ended 到达会清掉待决（见 handleAudioSessionInterruption: 的
// Ended 忽略窗口分支）—— 待决期间播放不被触碰。
- (void)scheduleDeferredInterruptionBeganHandling {
  self.pendingShortInterruptionIgnore = YES;
  __weak StreamingFlacPlayerModule *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LXShortInterruptionIgnoreMs * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
    StreamingFlacPlayerModule *strongSelf = weakSelf;
    if (strongSelf == nil) return;
    // 窗口内 Ended 已到（短暂系统音；或用户已自行接管播放）→ 当没发生
    if (!strongSelf.pendingShortInterruptionIgnore) return;
    strongSelf.pendingShortInterruptionIgnore = NO;
    [strongSelf performInterruptionBeganHandling];
  });
}

// 【第 31 轮·追加】Began 的实际处理（原 Began 分支整段搬来）：判定（shouldHandle /
// manualPause / canReleaseSession）全部在**执行时刻**求值 —— 窗口内用户手动暂停 /
// 恢复播放都能被正确看见；只有超过忽略窗口的真实打断才会走到这里。
- (void)performInterruptionBeganHandling {
  __block BOOL shouldEmitPause = NO;
  __block BOOL canReleaseSession = NO;
  __block BOOL shouldArmMixRecovery = NO;
  dispatch_sync(self.renderQueue, ^{
    BOOL shouldHandle = self.sourceNode != nil && (self.playbackStarted || [self.currentState isEqualToString:@"buffering"]);
    // 【第 58 轮第 3 条】勾选「与其他应用同时播放」时**整段让行**：不停引擎、不掐渲染、
    // 不交还会话，只记一下播放位置。第 24 轮的写法在混音态仍然走完「[engine pause] +
    // _sourceRenderingEnabled = NO + setActive:NO」，只把 paused 事件吞掉不发 —— 于是其它
    // 应用每次出声都要经历一轮「拆掉自己 → JS 重取阶梯的 play() 再装回来」，用户听到的正是
    // 「声音自动不定时中断，然后又自动播放」；而重取阶梯（scheduleMixReclaim 的六拍）把
    // 非混音的会话抢回来，和对方来回拉锯时更是一停一响。
    // 混音口径下正确做法是原地不动：iOS 在打断期间本来就已把我们的输出压住，打断结束它会
    // 自己把会话还回来 —— 引擎不拆、渲染开关不动时这一过程是连续的，不需要拆装。
    // 这里的早退只跳会话 / 状态那两步，interruptedBySystem 照置（Ended 分支口径不变）；
    // 混音态本来就不发 paused（shouldEmitPause 恒为 NO），所以也不存在「不呈现暂停」的落差。
    if (LXPlayWithOthersEnabled) {
      if (shouldHandle && !self.manualPause) self.lastKnownPosition = [self currentPlaybackPositionLocked];
      // 【第 62 轮第 2 条】原地不动之外，再补一条**原生侧**的重取阶梯（与路由自愈同一套顺序：
      // 重设混音会话 → 引擎在跑吗 → 重贴输出 / 接回播放 → 0.35s 的 IO 死检）。
      // 为什么原生也要有：JS 侧那条 scheduleMixReclaim 阶梯首拍在 1s、每次都要走一轮桥；
      // 而对方开麦 / 关麦真正伤害我们的方式是「把输出 IO 悄悄掐断」（引擎 isRunning 仍为真），
      // 只有这里的死检能发现它。两条阶梯互不干扰：全是幂等操作，谁先成功谁把声音挂回来。
      // 混音口径下只激活混音组合，不会把对方的会话抢走（见 prepareAudioSession）。
      // 触发点挪到 dispatch_sync 之外（会话操作会阻塞几十毫秒，不该压在 renderQueue 上）。
      shouldArmMixRecovery = YES;
      return;
    }
    if (shouldHandle && !self.manualPause) {
      self.lastKnownPosition = [self currentPlaybackPositionLocked];
      // 【第 61 轮第 1 条】回滚第 60 轮的「推迟兜底停」，恢复同一拍硬切（第 47 轮口径）。
      // 那一层推迟（LXInterruptionPauseDeferMs = 900 + scheduleInterruptionPauseFallback）
      // 的出发点是让 JS 那条自动暂停的渐出先把音量降下去；代价却是原生这半边所有收尾
      // （停引擎 / 掐渲染 / 清出声记账）连同后续的暂停落地一并晚 900ms —— 用户第 61 轮原话
      // 「越改越乱，就连点击暂停播放按钮显示都有延迟了，需要还原」。而且这笔交易本来就不成立：
      // 系统在打断那一刻已经把我们的输出压住，被压住的那条斜坡根本听不见。
      // 三件事必须在**同一拍**做完，动其中任何一件都等于没停：
      //   · [engine pause] —— 引擎停不下来，声音就不会停；
      //   · _sourceRenderingEnabled = NO —— 渲染回调立刻返回静音（见渲染回调处的判据）；
      //   · playbackStarted = NO —— 它不是出声开关，但会让 schedulePCMBufferWithFrame 那条
      //     持续路径（每个解码帧都调 maybeStartPlaybackLocked）当场把播放重新拉起来。
      if (self.engine != nil && self.engine.isRunning) [self.engine pause];
      _sourceRenderingEnabled.store(false, std::memory_order_release);
      self.playbackStarted = NO;
      // 【第 24 轮】「与其他应用同时播放」下不对外呈现暂停：引擎照旧停摆（系统此刻早已把
      // 我们的音频压住），但不发 paused、不改 currentState —— UI / 锁屏 / 灵动岛保持
      // 「在播」，interruptedBySystem 照置，结束分支会重启引擎并恢复输出。
      shouldEmitPause = !LXPlayWithOthersEnabled;
    }
    // 【让出会话的前提】引擎必须先停下来：引擎还在跑时 setActive:NO 会把它的 IO 掐断，
    // 之后 isRunning 仍为真、Ended 分支不会重启它 —— 表现为打断结束后无声。
    canReleaseSession = self.sourceNode != nil && (self.engine == nil || !self.engine.isRunning);
  });
  // 【用户第 13 轮第 1 条】手动暂停 / 尚未出声时也必须走到这里。旧实现在这两种
  // 情况下（!shouldHandle || manualPause）直接 return，于是：
  //   ① 不置 interruptedBySystem —— 打断结束后 Ended 分支整单作废，表现为
  //      「手动暂停时，其他音频播放结束后不会自动开始播放」；
  //   ② 不让出音频会话 —— 其他音频在播，我们还占着，其他音频无法正常使用。
  // 【第 16 轮第 9 条】其中「暂停态占着会话」的来源已从根上拔掉：pause 命令改成
  // 立刻 setActive:NO 让出会话（见 pauseStreamWithResolver），这里的兜底释放
  // 对暂停态只是幂等的重复让出。
  if (shouldArmMixRecovery) {
    [self scheduleStreamingOutputRecoveryWithDelays:@[ @0.4, @1.2, @3.0 ] treatAsDisconnect:NO];
  }
  self.interruptedBySystem = YES;
  if (canReleaseSession) {
    // 与 openStream 接管会话时的对手写法：NotifyOthersOnDeactivation 把会话
    // 干干净净地交还给系统 / 其他音频。
    [[AVAudioSession sharedInstance] setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    // 【第 69 轮第 2 条】会话交还了：组合记忆一并作废 —— 结束时（Ended 分支）必须重新落一遍
    // 分类 + 路由策略，第 13/16/33 轮那套「抢回来就是全新的」口径不变。
    // 注意这条清只落在**真的让出**这一支（canReleaseSession）：勾选态本来就不停引擎、不让出，
    // 会话一直在我们手里，记忆继续有效（那条路上要省掉的正是每次重取的重设）。
    LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
  }
  if (!shouldEmitPause) return;
  self.currentState = @"paused";
  [self emitState:@"paused" position:@(self.lastKnownPosition) duration:@(self.duration)];
}

// 【第 31 轮·追加】被忽略的短暂系统音结束后的轻量自愈：系统在提示音期间可能把会话掐过
// 一下（或让引擎 IO 停摆），这里按 Ended 恢复分支的同一套顺序补一次 —— 重设会话 → 保证
// 引擎在跑 → 重贴音量 / 音效。不启动播放、不发状态、不动播放位置（忽略窗口内播放本来
// 就没被碰过）；全是幂等操作，什么都没发生过的正常播放零副作用。
- (void)restoreOutputAfterIgnoredShortInterruption {
  if (self.currentURL.length == 0 || self.manualPause || self.sourceNode == nil) return;
  NSError *sessionError = nil;
  if (![self prepareAudioSession:&sessionError]) return;
  dispatch_async(self.renderQueue, ^{
    NSError *engineError = nil;
    [self ensureAudioEngineRunningLocked:&engineError];
  });
  [self schedulePlaybackOutputRestoreWithDelays:@[ @0.1, @0.5 ]];
}

// 【第 31 轮·条五】蓝牙 / 耳机路由变化后的输出自愈（用户报：连上蓝牙后播放时不时没声音、卡顿）。
//
// 为什么必须有这段：iOS 在路由变化时（蓝牙连上 / 断开、A2DP ↔ HFP 切换、硬件采样率变化）
// 会把 AVAudioEngine 停掉、把音频会话重新协商；本模块此前只监听打断与前后台通知，路由变化
// 完全没人管 —— 引擎停在旧路由上 / 会话被系统收走，表现就是「进度在走、没有声音」或断续卡顿。
// 这正是第 13 轮打断里记过的同一个坑：引擎 isRunning 仍为真，但 IO 已经被掐断。
//
// 自愈三步（幂等、可重入；路由变化通知会成串来，靠延迟重试收敛）：
//   ① 重设会话（playback + LongFormAudio + setActive:YES）：只在「有流、非手动暂停、
//      非系统打断」时做 —— 绝不抢用户暂停 / 系统打断期间的会话（第 16 轮口径）；
//   ② 引擎自愈：硬件格式变了（扬声器 44.1k ↔ 蓝牙 A2DP 48k）或 IO 已死（环里有数据却
//      一帧都取不走）→ stop + start 重挂输出；只是被系统停了 → 直接 start；
//   ③ 重贴音量 / 音效并把输出接回播放（restorePlaybackOutputLocked + maybeStartPlaybackLocked）。
- (BOOL)currentRouteHasHeadphoneOutput {
  AVAudioSessionRouteDescription *route = [AVAudioSession sharedInstance].currentRoute;
  if (route == nil) return NO;
  for (AVAudioSessionPortDescription *output in route.outputs) {
    NSString *portType = output.portType;
    if ([portType isEqualToString:AVAudioSessionPortHeadphones] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
      return YES;
    }
  }
  return NO;
}

// 【第 80 轮第 1 条】路由输出的**身份**（UID + 端口类型）。用户原话「蓝牙信号变差或者
// 切换更好信号的过程中，耳机里突然播放声音抖动，断断续续，然后过了一会儿又好了」：蓝牙链路变差
// 时的编解码 / 码率重协商会换端口对象、**照样发一条路由变化通知**，而输出设备其实没变。
// 抖动期冷却（ms）：非设备级的路由变化在这个窗口内只做轻量重贴输出，不重建引擎与图
static double LXAudioRouteRecoveryLastAtMs = 0;
static const double LXAudioRouteRecoveryCooldownMs = 800.0;

// 身份 = 每个输出端口的 UID + 端口类型（两者都在且无弃用；不用 dataSourceName —— 那个属性挂在
// AVAudioSessionDataSourceDescription 上，端口描述对象没有它，写了直接编译失败）。
static NSString *LXAudioRouteOutputIdentity(AVAudioSessionRouteDescription *route) {
  if (route == nil) return @"";
  NSMutableString *identity = [NSMutableString string];
  for (AVAudioSessionPortDescription *output in route.outputs) {
    [identity appendFormat:@"%@|%@;", output.UID ?: @"", output.portType ?: @""];
  }
  return identity;
}

- (void)handleAudioRouteChangeWhileStreaming:(NSNotification *)notification {
  if (self.currentURL.length == 0) return;
  LXInvalidateIOBufferPolicyCache();
  NSDictionary *userInfo = [notification.userInfo isKindOfClass:[NSDictionary class]] ? notification.userInfo : @{};
  NSNumber *reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey];
  AVAudioSessionRouteChangeReason reason = reasonValue != nil
    ? (AVAudioSessionRouteChangeReason)reasonValue.unsignedIntegerValue
    : AVAudioSessionRouteChangeReasonUnknown;
  // 真断连（耳机 / 蓝牙被拔掉、新路由退回扬声器）：JS 侧 headphones-disconnected 会暂停播放，
  // 这里不恢复 —— 否则会在扬声器上抢放几百毫秒才被暂停（静音突然外放）。被抢占、切换设备
  // （新路由仍是耳机类输出）与其它原因照常恢复输出。
  BOOL isPhysicalDisconnect = reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable;
  // 同一条线上的重协商：输出身份没变、硬件采样率也没变 ⇒ 引擎与整张图都不用动，只重贴一次输出。
  // 全链（含「停引擎 → 重挂图」）在信号抖动期被反复触发，正是用户听到的「断断续续；过一会儿又好了」。
  AVAudioSessionRouteDescription *previousRoute = userInfo[AVAudioSessionRouteChangePreviousRouteKey];
  NSString *previousIdentity = LXAudioRouteOutputIdentity(
    [previousRoute isKindOfClass:[AVAudioSessionRouteDescription class]] ? previousRoute : nil);
  NSString *currentIdentity = LXAudioRouteOutputIdentity([AVAudioSession sharedInstance].currentRoute);
  double hardwareSampleRate = [AVAudioSession sharedInstance].sampleRate;
  BOOL formatChanged = hardwareSampleRate > 0 && self.configuredHardwareSampleRate > 0 &&
    fabs(hardwareSampleRate - self.configuredHardwareSampleRate) > 0.5;
  if (previousIdentity.length > 0 && [previousIdentity isEqualToString:currentIdentity] && !formatChanged) {
    [self schedulePlaybackOutputRestoreWithDelays:@[ @0.1, @0.4 ]];
    return;
  }
  // 抖动期连着来的其它原因（非「设备来了 / 走了」这两类确定的设备级变化）：冷却窗口内只轻量重贴，
  // 不反复重建输出。设备级变化永远走全链 —— 那是真的换了设备，必须重建。
  BOOL deviceLevelChange = reason == AVAudioSessionRouteChangeReasonNewDeviceAvailable ||
    reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable;
  double nowMs = CACurrentMediaTime() * 1000.0;
  if (!deviceLevelChange && nowMs - LXAudioRouteRecoveryLastAtMs < LXAudioRouteRecoveryCooldownMs) {
    [self schedulePlaybackOutputRestoreWithDelays:@[ @0.15 ]];
    return;
  }
  LXAudioRouteRecoveryLastAtMs = nowMs;
  [self scheduleStreamingOutputRecoveryWithDelays:@[ @0.15, @0.6, @1.5 ] treatAsDisconnect:isPhysicalDisconnect];
}

- (void)handleAudioEngineConfigurationChangeWhileStreaming:(NSNotification *)notification {
  if (self.currentURL.length == 0) return;
  LXInvalidateIOBufferPolicyCache();
  // 引擎配置变了（采样率 / 通道数 / 路由）：系统通常已把引擎停掉，尽快恢复输出
  [self scheduleStreamingOutputRecoveryWithDelays:@[ @0, @0.3, @1.0 ] treatAsDisconnect:NO];
}

// 【第 62 轮第 2 条】媒体服务被系统重置（mediaserverd 崩溃 / 重启）后的自愈：会话、引擎、
// 音频单元全部作废，而且**不会有**打断 / 路由通知来提示 —— 以往这条路径完全没人管，表现是
// 「音乐再也没声音，重启 App 才好」。做法是把作废的引擎停掉，再走既有的路由自愈链重新挂
// 会话与输出：顺序不能反，引擎带着失效的音频单元时 isRunning 可能仍为真，恢复链里的
// `if (!self.engine.isRunning)` 就会整段跳过、永远不重建（同第 13 轮那个坑）。
// 混音态走无独占回退口径（见 prepareAudioSession），绝不趁重置去抢别的应用的会话。
// 如实说明：这是 stop + start 的**轻量重建**，不是官方建议的整图重建；媒体服务重置后若引擎
// 仍然 start 不起来，恢复链发的是 warning 而不是 error（不会把播放态翻成暂停），
// JS 侧的有界重取阶梯会继续补试。
// 【第 78 轮第 4 条】低电量模式开关变化：重贴 I/O 缓冲偏好。正在播放时顺手走一次轻量输出
// 恢复（只重贴输出与音量，不重建引擎 —— 开关本身不该造成一次可听见的中断）。
- (void)handlePowerStateDidChange:(NSNotification *)notification {
  LXInvalidateIOBufferPolicyCache();
  LXApplyPowerAwareIOBufferPolicy();
  if (self.currentURL.length == 0) return;
  [self schedulePlaybackOutputRestoreWithDelays:@[ @0.1, @0.5 ]];
}

- (void)handleMediaServicesWereReset:(NSNotification *)notification {
  if (self.currentURL.length == 0 || self.manualPause) return;
  LXInvalidateIOBufferPolicyCache();
  dispatch_async(self.renderQueue, ^{
    if (self.engine != nil) [self.engine stop];
  });
  [self scheduleStreamingOutputRecoveryWithDelays:@[ @0.1, @0.6, @2.0 ] treatAsDisconnect:NO];
}

- (void)scheduleStreamingOutputRecoveryWithDelays:(NSArray<NSNumber *> *)delays treatAsDisconnect:(BOOL)treatAsDisconnect {
  [self recoverStreamingOutputForRouteChange:treatAsDisconnect];
  for (NSNumber *delay in delays) {
    NSTimeInterval delaySeconds = MAX(delay.doubleValue, 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [self recoverStreamingOutputForRouteChange:treatAsDisconnect];
    });
  }
}

- (void)recoverStreamingOutputForRouteChange:(BOOL)treatAsDisconnect {
  if (self.currentURL.length == 0) return;
  // 【第 69 轮第 2 条】路由 / 硬件格式 / 媒体服务这几类变化意味着系统正在**重新协商**会话，
  // 组合记忆当场作废：下面那一句 setCategory 照旧每次都落（与改动前逐字一致的行为，
  // 不多不少），「组合没变就不重设」的快路只服务于 App 自己的恢复拍（截图键、回前台、恢复播放）。
  LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);
  // 【第 62 轮第 2 条】勾选「与其他应用同时播放」时放行 interruptedBySystem。用户现场：
  // 直播类应用开麦 / 关麦（打开、退出）会把我们的输出 IO 悄悄掐断 —— 引擎 isRunning 仍为真、
  // 但一帧都取不走，表现就是「短暂没有声音」，而**这条自愈链是唯一会把 IO 重新挂回去的地方**
  //（下面的 0.35s liveness 探针负责发现死 IO 并重建引擎）。旧闸门把混音态在打断标记还立着时
  // 整条链挡死（混音态的 Began 分支虽然不动引擎，但照置 interruptedBySystem，见
  // performInterruptionBeganHandling），于是路由变化 / 引擎配置变化通知全被忽略，
  // 声音只能等 JS 重取阶梯里那次「恰好赶上会话空闲」的 resume —— 用户听到的就是不定时断一下。
  // 独占态口径不变：系统打断期间绝不抢会话（第 16 轮）。
  if (self.manualPause) return;
  if (self.interruptedBySystem && !LXPlayWithOthersEnabled) return;
  if (self.sourceNode == nil || [self.currentState isEqualToString:@"idle"] || [self.currentState isEqualToString:@"stopped"]) return;
  if (treatAsDisconnect && ![self currentRouteHasHeadphoneOutput]) return;

  NSError *sessionError = nil;
  // 自愈口径：混音态只试混音组合，绝不退回独占（不抢会话），见 prepareAudioSession 的注释
  if (![self prepareAudioSessionAllowingExclusiveFallback:NO error:&sessionError]) return;

  // 全部落在 renderQueue 上做（引擎 / 环 / 音量都归它管）；异步派发，避免在
  // 「配置变化通知可能就来自渲染线程」的路径上同队列 dispatch_sync 死锁
  dispatch_async(self.renderQueue, ^{
    if (self.engine == nil) return;
    // 【第 31 轮修正·编译】硬件输出采样率从会话读：AVAudioSession.sampleRate 就是硬件当下的
    // 真实值，会话激活期间恒可取；引擎端口那种读法（outputNode 的 inputFormatForBus:）
    // 在引擎已停 / 未挂图时可能没有意义甚至抛异常 —— 本处此前误写成 Swift 风格的
    // 「inputFormat(forBus:0)」，ObjC 里不合法，CI 在 AppDelegate.mm 上直接语法报错。
    double hardwareSampleRate = [AVAudioSession sharedInstance].sampleRate;
    BOOL hardwareFormatChanged = hardwareSampleRate > 0 && self.configuredHardwareSampleRate > 0 &&
      fabs(hardwareSampleRate - self.configuredHardwareSampleRate) > 0.5;
    if (self.engine.isRunning && hardwareFormatChanged) {
      // 硬件输出格式变了：引擎的输出还挂在旧设备格式上，停下来按新格式重挂一次。
      // 不重建整张图（重建会清空 PCM 环、与解码线程抢缓冲），位置由 anchor 守恒。
      [self.engine stop];
    }
    if (!self.engine.isRunning) {
      NSError *engineError = nil;
      if (![self ensureAudioEngineRunningLocked:&engineError]) {
        // 用 warning 而不是 error：JS 侧把 error 当「暂停」，会把可自愈的路由抖动变成停播
        [self emitWarningMessage:engineError.localizedDescription ?: @"Failed to restart audio engine after route change" code:nil statusName:nil];
        return;
      }
    }
    if (hardwareSampleRate > 0) self.configuredHardwareSampleRate = hardwareSampleRate;
    [self restorePlaybackOutputLocked];
    [self maybeStartPlaybackLocked];
    // IO 死检快照：引擎在跑、渲染开着、环里有数据，却一帧都没被取走 → 会话被收走 / IO 被掐断
    self.renderFramesAtLivenessProbe = _renderedFrames.load(std::memory_order_acquire);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), self.renderQueue, ^{
      [self checkStreamingOutputLivenessLocked];
    });
  });
}

- (void)checkStreamingOutputLivenessLocked {
  if (![self shouldRestorePlaybackOutputLocked]) return;
  if (self.engine == nil || !self.engine.isRunning) return;
  if (!self.playbackStarted || !_sourceRenderingEnabled.load(std::memory_order_acquire)) return;
  // 【第 69 轮第 2 条】前台门：IO 取不走**只在前台才算异常**。按截图键、上滑切应用、拉控制中心
  // 的那一刻，系统本来就可能短暂压住我们的输出（转场动画 / 提示音 / 会话重排），后台时更是
  // 理所当然 —— 这些都不是「IO 死了」，不该在用户根本没看屏幕的时候去 stop + start 整条引擎图。
  // 代价已补偿：回前台的 handleApplicationDidBecomeActive 会重新挂一次死检（见那里），
  // 所以「后台真被掐断、回前台没声音」照旧会被发现。
  if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
    self.livenessMissStreak = 0;
    return;
  }
  int64_t queuedFrames = _pcmBuffer != nullptr ? (int64_t)_pcmBuffer->availableToRead() : 0;
  // 环里没数据 = 正在等缓冲，不是 IO 死（别在正常缓冲时误重启引擎）
  if (queuedFrames <= 0) return;
  int64_t renderedFrames = _renderedFrames.load(std::memory_order_acquire);
  if (renderedFrames != self.renderFramesAtLivenessProbe) {
    self.livenessMissStreak = 0;
    return;
  }
  // 【第 69 轮第 2 条】两拍制：一拍没取走**不再定罪**（旧写法 0.35s 直接 stop + start 整条引擎图，
  // 代价是几百毫秒的静音 + 一次音量重贴 —— 而误判恰恰发生在**正在出声**的时候，正是用户报的
  //「声音波动」）。连两拍（≈700ms）一帧都没取走才重建。代价是不对称的：真死的 IO 本来就是静音，
  // 多等 350ms 用户听不出来；错杀的重启却是在出声时凭空造静音。宁可晚修，不可错杀。
  // 快照**不**刷新：第二拍量的仍是「上一次快照到现在」，两拍合起来才是那 ≈700ms。
  if (self.livenessMissSnapshot != self.renderFramesAtLivenessProbe) {
    // 基准换过（新的探针链）：连拍从这一拍重新起算，绝不让上一根链的连拍替新链定罪
    self.livenessMissSnapshot = self.renderFramesAtLivenessProbe;
    self.livenessMissStreak = 1;
  } else {
    self.livenessMissStreak += 1;
  }
  if (self.livenessMissStreak < 2) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), self.renderQueue, ^{
      [self checkStreamingOutputLivenessLocked];
    });
    return;
  }
  self.livenessMissStreak = 0;
  // 引擎报告在跑、渲染开着、环里还有数据，却整整 700ms 一帧都没取走：IO 已经不在我们这条路由上
  [self.engine stop];
  NSError *engineError = nil;
  if (![self ensureAudioEngineRunningLocked:&engineError]) {
    [self emitWarningMessage:engineError.localizedDescription ?: @"Failed to restart audio engine after silent output" code:nil statusName:nil];
    return;
  }
  [self restorePlaybackOutputLocked];
  [self maybeStartPlaybackLocked];
}

- (void)cleanupAudioGraphLocked {
  [self stopPannerLocked];
  [self resetRealtimeRenderStateLocked];
  if (self.engine != nil) {
    [self.engine stop];
    if (self.sourceNode != nil) [self.engine detachNode:self.sourceNode];
    if (self.timePitchNode != nil) [self.engine detachNode:self.timePitchNode];
    if (self.reverbNode != nil) [self.engine detachNode:self.reverbNode];
    if (self.dryMixerNode != nil) [self.engine detachNode:self.dryMixerNode];
    if (self.wetMixerNode != nil) [self.engine detachNode:self.wetMixerNode];
    if (self.soundEffectMixerNode != nil) [self.engine detachNode:self.soundEffectMixerNode];
  }
  self.sourceNode = nil;
  self.timePitchNode = nil;
  self.reverbNode = nil;
  self.dryMixerNode = nil;
  self.wetMixerNode = nil;
  self.soundEffectMixerNode = nil;
  self.engine = nil;
  self.outputFormat = nil;
  // 【第 31 轮·条五】图没了：硬件格式记录一并清零，下次建图重新记
  self.configuredHardwareSampleRate = 0;
  std::atomic_store_explicit(&_realtimeEqualizerProcessor, std::shared_ptr<LXRealtimeEqualizerProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimeDynamicsProcessor, std::shared_ptr<LXRealtimeDynamicsProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimeConvolutionProcessor, std::shared_ptr<LXRealtimeConvolutionProcessor>(), std::memory_order_release);
  std::atomic_store_explicit(&_realtimePitchProcessor, std::shared_ptr<LXRealtimePhaseVocoderPitchShifter>(), std::memory_order_release);
  _lastRealtimeEqualizerEnabled = NO;
  _lastRealtimeEqualizerGains.clear();
  _pcmBuffer.reset();
}

- (double)currentPlaybackPositionLocked {
  if (self.sampleRate <= 0) return self.lastKnownPosition;
  int64_t renderedFrames = _renderedFrames.load(std::memory_order_acquire);
  // 【55b199a 回退】_renderedFrames 在 AVAudioEngine 输出渲染回调（renderSource-
  // FramesToBufferList）里累计——它是「已从输出环取走、交给扬声器」的已播帧数，
  // anchor + rendered 本就是可听位置；当时误判为解码写环计数、再减 queued 造成
  // 双重扣减，位置滞后一个环深（快进/快退后歌词落后于音频数秒，真机实锤）。
  self.completedFrames = self.playbackAnchorFrame + renderedFrames;
  self.lastKnownPosition = MAX(0, (double)self.completedFrames / self.sampleRate);
  return self.lastKnownPosition;
}

- (double)currentBufferedPositionLocked {
  double position = [self currentPlaybackPositionLocked];
  double buffered = position;
  NSUInteger streamLength = 0;
  NSUInteger readOffset = 0;
  [self.streamCondition lock];
  streamLength = self.streamData.length;
  readOffset = self.readOffset;
  [self.streamCondition unlock];

  if (self.sampleRate > 0) {
    int64_t queuedFrames = [self currentQueuedFrameCountLocked];
    buffered = MAX(buffered, position + MAX(0, (double)queuedFrames / self.sampleRate));

    NSUInteger availableCompressedBytes = streamLength > readOffset ? streamLength - readOffset : 0;
    if (readOffset > 0 && self.decodedFramesCursor > 0 && availableCompressedBytes > 0) {
      double estimatedDecodedFrames = ((double)availableCompressedBytes * (double)self.decodedFramesCursor) / (double)readOffset;
      buffered = MAX(buffered, position + ((double)queuedFrames + estimatedDecodedFrames) / self.sampleRate);
    }
  }

  if (self.expectedContentLength > 0 && self.duration > 0 && streamLength > 0) {
    double downloadedPosition = ((double)streamLength / (double)self.expectedContentLength) * self.duration;
    buffered = MAX(buffered, downloadedPosition);
  }

  if (self.duration > 0) buffered = MIN(buffered, self.duration);
  return buffered;
}

- (OSStatus)renderSourceFramesToBufferList:(AudioBufferList *)outputData
                                 frameCount:(AVAudioFrameCount)frameCount
                                  isSilence:(BOOL *)isSilence
                                  timestamp:(const AudioTimeStamp *)timestamp {
  if (outputData == NULL || frameCount == 0) {
    if (isSilence != NULL) *isSilence = YES;
    return noErr;
  }

  UInt32 bufferCount = outputData->mNumberBuffers;
  float **channelPointers = (float **)alloca(sizeof(float *) * MAX((UInt32)1, bufferCount));
  for (UInt32 channel = 0; channel < bufferCount; channel++) {
    channelPointers[channel] = (float *)outputData->mBuffers[channel].mData;
    if (channelPointers[channel] != NULL) memset(channelPointers[channel], 0, (size_t)frameCount * sizeof(float));
  }

  if (_stopRequestedFlag.load(std::memory_order_acquire) || !_sourceRenderingEnabled.load(std::memory_order_acquire) || _pcmBuffer == nullptr) {
    if (isSilence != NULL) *isSilence = YES;
    return noErr;
  }

  NSUInteger activeChannels = MIN((NSUInteger)bufferCount, self.outputChannels);
  size_t framesRead = _pcmBuffer->read(channelPointers, frameCount, activeChannels);
  if (framesRead > 0) {
    std::shared_ptr<LXRealtimeEqualizerProcessor> equalizerProcessor = std::atomic_load_explicit(&_realtimeEqualizerProcessor, std::memory_order_acquire);
    if (equalizerProcessor != nullptr) {
      equalizerProcessor->processPCMChannels(channelPointers, (NSUInteger)framesRead, activeChannels);
    }

    std::shared_ptr<LXRealtimePhaseVocoderPitchShifter> pitchProcessor = std::atomic_load_explicit(&_realtimePitchProcessor, std::memory_order_acquire);
    if (pitchProcessor != nullptr) {
      pitchProcessor->processPCMChannels(channelPointers, (NSUInteger)framesRead, activeChannels, _pitchPlaybackRate.load(std::memory_order_acquire));
    }

    std::shared_ptr<LXRealtimeConvolutionProcessor> convolutionProcessor = std::atomic_load_explicit(&_realtimeConvolutionProcessor, std::memory_order_acquire);
    if (convolutionProcessor != nullptr) {
      convolutionProcessor->processPCMChannels(channelPointers, (NSUInteger)framesRead, activeChannels);
    }

    std::shared_ptr<LXRealtimeDynamicsProcessor> dynamicsProcessor = std::atomic_load_explicit(&_realtimeDynamicsProcessor, std::memory_order_acquire);
    if (dynamicsProcessor != nullptr) {
      dynamicsProcessor->processPCMChannels(channelPointers, (NSUInteger)framesRead, activeChannels);
    }

    std::shared_ptr<LXRealtimeSpatialPannerProcessor> pannerProcessor = std::atomic_load_explicit(&_realtimePannerProcessor, std::memory_order_acquire);
    if (pannerProcessor != nullptr) {
      pannerProcessor->processPCMChannels(channelPointers, (NSUInteger)framesRead, activeChannels);
    }

    for (NSUInteger channel = 0; channel < activeChannels; channel++) {
      for (NSUInteger frame = 0; frame < (NSUInteger)framesRead; frame++) {
        channelPointers[channel][frame] = fmaxf(fminf(channelPointers[channel][frame], 1.0f), -1.0f);
      }
    }

    // 【第 273 轮】可视化改在渲染回调（真正出声的采样）里喂分析器：频谱节拍与声音同步。
    // 旧实现在解码侧喂（环形缓冲 ~10s 深，频谱跑在声音前面且随解码成块跳）。
    if (LXAudioVisualizerShouldAnalyze() && activeChannels > 0 &&
        _visualizerAnalyzer.tryBeginFeed()) {
      float *left = channelPointers[0];
      float *right = activeChannels > 1 ? channelPointers[1] : left;
      // 【第 278 轮】乘输出音量：JS 渐入/渐出（setVolume 桥 50Hz 写音量 → applyOutputVolumeLocked）
      // 与原生自动续播渐入都会经过 _visualizerOutputGain → 频谱柱随音量同步渐大/渐小
      const float visualizerGain = _visualizerOutputGain.load(std::memory_order_acquire);
      for (NSUInteger sample = 0; sample < (NSUInteger)framesRead; sample++) {
        _visualizerAnalyzer.feed((left[sample] + right[sample]) * 0.5f * visualizerGain);
      }
      _visualizerAnalyzer.endFeed();
    }
  }

  _renderedFrames.fetch_add((int64_t)framesRead, std::memory_order_acq_rel);
  if (isSilence != NULL) *isSilence = framesRead == 0;

  int64_t generation = _renderPlaybackGeneration.load(std::memory_order_acquire);
  int64_t remainingFrames = _pcmBuffer != nullptr ? (int64_t)_pcmBuffer->availableToRead() : 0;
  if (_streamFinished.load(std::memory_order_acquire)) {
    if (remainingFrames == 0 && !_stopRequestedFlag.load(std::memory_order_acquire)) {
      [self scheduleEndedStateForGeneration:generation];
    }
  } else if (self.sampleRate > 0 && _sourceRenderingEnabled.load(std::memory_order_acquire) && ((double)remainingFrames / self.sampleRate) < 0.35) {
    [self scheduleBufferingStateForGeneration:generation];
  }

  return noErr;
}

- (void)configureAudioGraphWithSampleRate:(double)sampleRate channels:(NSUInteger)channels bitsPerSample:(NSUInteger)bitsPerSample {
  dispatch_sync(self.renderQueue, ^{
    if (self.engine != nil) return;

    self.outputFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32
                                                         sampleRate:sampleRate
                                                           channels:(AVAudioChannelCount)channels
                                                        interleaved:NO];
    NSUInteger bufferCapacityFrames = MAX((NSUInteger)llround(sampleRate * MAX(self.maxBufferSeconds + 2.0, 12.0)), (NSUInteger)4096);
    _pcmBuffer = std::make_unique<LXStreamingPlanarPCMBuffer>();
    _pcmBuffer->reset(channels, bufferCapacityFrames);
    [self resetRealtimeRenderStateLocked];
    self.engine = [[AVAudioEngine alloc] init];
    __weak StreamingFlacPlayerModule *weakSelf = self;
    self.sourceNode = [[AVAudioSourceNode alloc] initWithFormat:self.outputFormat renderBlock:^OSStatus(BOOL *isSilence, const AudioTimeStamp *timestamp, AVAudioFrameCount frameCount, AudioBufferList *outputData) {
      StreamingFlacPlayerModule *strongSelf = weakSelf;
      if (strongSelf == nil) {
        if (isSilence != NULL) *isSilence = YES;
        if (outputData != NULL) {
          for (UInt32 index = 0; index < outputData->mNumberBuffers; index++) {
            if (outputData->mBuffers[index].mData != NULL) memset(outputData->mBuffers[index].mData, 0, outputData->mBuffers[index].mDataByteSize);
          }
        }
        return noErr;
      }
      return [strongSelf renderSourceFramesToBufferList:outputData frameCount:frameCount isSilence:isSilence timestamp:timestamp];
    }];
    self.timePitchNode = [[AVAudioUnitTimePitch alloc] init];
    self.reverbNode = [[AVAudioUnitReverb alloc] init];
    self.dryMixerNode = [[AVAudioMixerNode alloc] init];
    self.wetMixerNode = [[AVAudioMixerNode alloc] init];
    self.soundEffectMixerNode = [[AVAudioMixerNode alloc] init];
    [self.engine attachNode:self.sourceNode];
    [self.engine attachNode:self.timePitchNode];
    [self.engine attachNode:self.reverbNode];
    [self.engine attachNode:self.dryMixerNode];
    [self.engine attachNode:self.wetMixerNode];
    [self.engine attachNode:self.soundEffectMixerNode];
    [self.engine connect:self.sourceNode to:self.timePitchNode format:self.outputFormat];
    AVAudioConnectionPoint *dryConnectionPoint = [[AVAudioConnectionPoint alloc] initWithNode:self.dryMixerNode bus:0];
    AVAudioConnectionPoint *reverbConnectionPoint = [[AVAudioConnectionPoint alloc] initWithNode:self.reverbNode bus:0];
    [self.engine connect:self.timePitchNode
      toConnectionPoints:@[dryConnectionPoint, reverbConnectionPoint]
                 fromBus:0
                  format:self.outputFormat];
    [self.engine connect:self.reverbNode to:self.wetMixerNode format:self.outputFormat];
    [self.engine connect:self.dryMixerNode to:self.soundEffectMixerNode format:self.outputFormat];
    [self.engine connect:self.wetMixerNode to:self.soundEffectMixerNode format:self.outputFormat];
    [self.engine connect:self.soundEffectMixerNode to:self.engine.mainMixerNode format:self.outputFormat];
    self.timePitchNode.rate = self.currentRate;
    LXApplyTimePitchBypassIfNeeded(self.timePitchNode, self.currentRate);
    self.reverbNode.wetDryMix = 100.0f;
    self.dryMixerNode.outputVolume = 1.0f;
    self.wetMixerNode.outputVolume = 0.0f;
    self.soundEffectMixerNode.pan = 0.0f;
    // 【第 59 轮第 3 条】建图 = 全新节点：显式写入（顺带作废可能还挂着的旧斜坡，
    // 新图不该继承上一段会话的渐入状态）
    [self applyOutputVolumeLocked:self.currentVolume explicitWrite:YES];
    [self applySoundEffectConfigLocked];
    [self.engine prepare];

    NSError *error = nil;
    if (![self.engine startAndReturnError:&error]) {
      self.streamError = error ?: LXError(@"streaming_flac_engine", @"Failed to start AVAudioEngine");
    } else {
      // 【第 31 轮·条五】记下建图时的硬件输出格式：路由变化后比对它判断要不要重挂输出
      // 【第 31 轮修正·编译】用会话的硬件采样率（AVAudioSession.sampleRate）：与引擎端口读法
      // 等价（会话激活时它就是硬件当下值），且不会在引擎状态不完整时抛异常；原写法误用了
      // Swift 风格的端口调用语法，ObjC 编译不通过。
      self.configuredHardwareSampleRate = [AVAudioSession sharedInstance].sampleRate;
    }
  });

  if (self.streamError != nil) {
    [self emitErrorMessage:self.streamError.localizedDescription ?: @"Failed to start AVAudioEngine"];
  }
}

// 【第 59 轮第 3 条】自动续播的原生渐入：600ms，步长 40ms（15 步）。
// 【第 63 轮第 2 条】定为**衔接斜坡**，不再与 JS 侧同值：JS 的主渐入改成 0~3 秒可配的设置项
//（默认 2 秒），这一段只在「引擎刚重启、JS 还没接手」的窗口里把首拍补平，随后 JS 的任一显式
// 写音量都会取消它（setVolume 桥 = explicitWrite:YES）。所以只要求「短于主渐入、长到听得出来」。
static const int64_t LXResumeFadeInMs = 600;
static const int64_t LXResumeFadeStepMs = 40;

// 【第 59 轮第 3 条】写输出音量（soundEffectMixerNode.outputVolume）的唯一出口。
// 斜坡在跑时**非显式**写入一律让行：引擎重启 / 输出自愈那几句（ensureAudioEngineRunningLocked、
// restorePlaybackOutputLocked、applySoundEffectConfigLocked）若直写，会把斜坡刚压下去的音量
// 一步顶回设定值 —— 渐入当场作废，听感回到「自动播放一记满音量」（用户第 59 轮第 3 条）。
// 显式写入（JS 的 setVolume 桥：音量条、用户播放意图、JS 自己的渐入渐出）取消斜坡：
// 用户 / JS 的意图永远优先，两层斜坡也因此不会互顶。调用方必须已持有 renderQueue。
- (void)applyOutputVolumeLocked:(float)volume explicitWrite:(BOOL)explicitWrite {
  if (explicitWrite) {
    [self cancelOutputVolumeRampLocked];
  } else if (self.outputVolumeRampActive) {
    return;
  }
  if (self.soundEffectMixerNode != nil) self.soundEffectMixerNode.outputVolume = volume;
  _visualizerOutputGain.store(volume, std::memory_order_release);
}

// 【第 59 轮第 3 条】取消在途斜坡：只置标记 + 翻代数（在途那一拍自己退出），**不写音量** ——
// 调用方紧接着要写自己的值（显式写入）或根本没有节点可写（拆图），这里再写一拍只会多一次跳变。
- (void)cancelOutputVolumeRampLocked {
  self.outputVolumeRampActive = NO;
  self.outputVolumeRampStep = 0;
  self.outputVolumeRampGeneration += 1;
}

// 【第 59 轮第 3 条】引擎**重新启动**时的渐入：先把输出压到 0，再在 LXResumeFadeInMs 内按
// smoothstep 升到 currentVolume。
// 为什么必须由原生开这一枪：这一拍（引擎重启 → 首帧出声）完全由原生决定，JS 的渐入要等它
// 自己的 'playing' 才起步，两次事件谁先谁后没有保证 —— 原生先出声的那些次序里，首拍就是
// 满音量，用户听到的正是「自动播放很快、声音突然很大」。JS 随后每一拍写音量都会取消本斜坡
//（setVolume 桥 = 显式写入），所以两层叠加不互顶，终点都收敛到用户设定音量。
// currentVolume 已经是 0（JS 已经压过）时不开：那说明 JS 自己会渐入，原生保持静音即可。
//
// 【第 68 轮第 2 条】本方法只给「**重启前没在出声**」的重启用（冷启动 / 系统打断结束的自动续播 /
// 用户点恢复）；「播放途中的重启」走下面 shouldFadeInOnEngineRestartLocked 判为 NO，不塌这一次。
- (void)beginResumeFadeInLocked {
  [self cancelOutputVolumeRampLocked];
  if (self.soundEffectMixerNode == nil) return;
  if (self.currentVolume <= 0.001f) return;
  self.outputVolumeRampActive = YES;
  self.outputVolumeRampStep = 0;
  // 先压 0 再让调用方启动引擎：首拍就是静音（顺序反过来的话首拍会带着上一次的输出音量出去）
  self.soundEffectMixerNode.outputVolume = 0.0f;
  _visualizerOutputGain.store(0.0f, std::memory_order_release);
  [self scheduleResumeFadeInStepLocked:self.outputVolumeRampGeneration];
}

// 斜坡的一拍：dispatch_after 自链（不用 dispatch_source —— 源对象会被自己的 handler 持有成环，
// 模块释放后仍会持续唤醒 CPU，与第 57 轮的省电口径冲突）。代数即取消令牌。
- (void)scheduleResumeFadeInStepLocked:(int64_t)generation {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, LXResumeFadeStepMs * NSEC_PER_MSEC), self.renderQueue, ^{
    [self stepResumeFadeInLocked:generation];
  });
}

- (void)stepResumeFadeInLocked:(int64_t)generation {
  if (generation != self.outputVolumeRampGeneration || !self.outputVolumeRampActive) return;
  if (self.soundEffectMixerNode == nil) { [self cancelOutputVolumeRampLocked]; return; }
  self.outputVolumeRampStep += 1;
  float steps = (float)MAX((int64_t)1, LXResumeFadeInMs / LXResumeFadeStepMs);
  float progress = MIN(1.0f, (float)self.outputVolumeRampStep / steps);
  float eased = progress * progress * (3.0f - 2.0f * progress);
  self.soundEffectMixerNode.outputVolume = self.currentVolume * eased;
  _visualizerOutputGain.store(self.currentVolume * eased, std::memory_order_release);
  if (progress >= 1.0f) {
    // 终点写满：斜坡结束时节点上一定是用户设定音量，绝不留在半途
    [self cancelOutputVolumeRampLocked];
    return;
  }
  [self scheduleResumeFadeInStepLocked:generation];
}

// 【第 68 轮第 2 条】引擎**重新启动**时该不该压 0 渐入 —— 这是本轮「声音突然卡顿一下」的主因判据。
//
// 第 59/63 轮把「引擎不在跑」一律当成「从静音起步」，条件太宽：那个判据无法区分
//   ① 冷启动 / 自动续播：重启前确实没有在出声 → 必须渐入（首拍满音量就是第 59 轮那个 bug）。
//   ② 播放途中的重启：音频本来正在流，只是引擎被我们自己或系统停了一下 ——
//      · checkStreamingOutputLivenessLocked 的 IO 死检（引擎报在跑、环里有数据，350ms 一帧没被取走）
//      · 路由变化里的硬件格式变更（扬声器 44.1k ↔ 蓝牙 A2DP 48k，见 handleAVAudioSessionRouteChange）
//      · 被忽略的短暂系统音结束后的轻量自愈（restoreOutputAfterIgnoredShortInterruption）
//        —— 电源键 / 提示音 / 灵动岛活动正好落在这个窗口里
//      这三支都发生在**用户以为音乐一直在正常播放**的时候，此时压 0 再爬 600ms 等于凭空造出
//      一次音量塌陷并顺着听感变成「卡顿一下 / 声音波动」（第 68 轮第 2 条原话）。
//
// 判据：`playbackStarted && 渲染开着` 就是「刚才在流音频」。这一拍不渐入不会爆音 ——
// 引擎停摆期间渲染回调不再被调用，PCM 环的读指针原地不动，重启后接着取的是**紧邻的下一个采样**，
// 波形天然连续；音量节点上留着的本来就该是 currentVolume（不是「上一次的输出残留」）。
- (BOOL)shouldFadeInOnEngineRestartLocked {
  if (!self.playbackStarted) return YES;
  if (!_sourceRenderingEnabled.load(std::memory_order_acquire)) return YES;
  return self.currentVolume <= 0.001f;
}

- (BOOL)ensureAudioEngineRunningLocked:(NSError **)error {
  if (self.engine != nil && !self.engine.isRunning) {
    // 【第 59 轮第 3 条】引擎是**被重新启动**的（打断让位 / 自动续播 / 路由自愈），不是一直在跑：
    // 从静音渐入。反例：引擎本来就在跑（混音态打断期间引擎不停，见 performInterruptionBeganHandling）
    // → 不动音量，不凭空多出一次音量塌陷。
    // 【第 68 轮第 2 条】只给「重启前没在出声」的那一半渐入；播放途中的重启不动音量（见上面判据）。
    if ([self shouldFadeInOnEngineRestartLocked]) [self beginResumeFadeInLocked];
    if (![self.engine startAndReturnError:error]) return NO;
  }
  // 【第 59 轮第 3 条】非显式写入：斜坡在跑时让行（否则渐入的第一拍就被这一句顶回满音量）
  [self applyOutputVolumeLocked:self.currentVolume explicitWrite:NO];
  if (self.timePitchNode != nil) {
    self.timePitchNode.rate = self.currentRate;
    LXApplyTimePitchBypassIfNeeded(self.timePitchNode, self.currentRate);
  }
  [self applySoundEffectConfigLocked];
  return YES;
}

- (void)maybeStartPlaybackLocked {
  if (self.manualPause || self.sourceNode == nil || self.sampleRate <= 0) return;
  if (self.engine == nil || !self.engine.isRunning) return;
  int64_t queuedFrames = [self currentQueuedFrameCountLocked];
  double queuedSeconds = (double)queuedFrames / self.sampleRate;
  // 【第 98 轮第 1 条】停声模型的**恢复侧**：缓冲期间渲染是关的（见 emitState 里那一段），
  // 补满到短门槛后重新打开渲染并广播 playing。位置**必须用外推值** —— `lastKnownPosition`
  // 可能落后，广播出去会把卡片 / 进度条往回拉（第 96 轮那次回退就是它）。
  if (self.playbackStarted && !_sourceRenderingEnabled.load(std::memory_order_acquire)
      && queuedFrames > 0 && queuedSeconds >= self.resumeThresholdSeconds) {
    _sourceRenderingEnabled.store(true, std::memory_order_release);
    NSNumber *cachedRate = [LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate] isKindOfClass:[NSNumber class]]
      ? LXNowPlayingInfoCache[MPNowPlayingInfoPropertyPlaybackRate]
      : nil;
    double rate = cachedRate.doubleValue > 0 ? cachedRate.doubleValue : 1.0;
    double resumeSeconds = self.lastKnownPosition;
    if (LXNowPlayingLyricAnchorSystemMs > 0) {
      resumeSeconds = (LXNowPlayingLyricAnchorElapsedMs
        + ((CACurrentMediaTime() * 1000.0) - LXNowPlayingLyricAnchorSystemMs) * rate) / 1000.0;
    }
    [self emitState:@"playing" position:@(resumeSeconds) duration:@(self.duration)];
  }
  // 【第 33 轮第 5 条】「快速启动 + 后台缓冲」的兜底：10 秒门槛装上后 20 秒还攒不够（弱网 /
  // 源站限速），退回老门槛先出声 —— 宁可偶发一次卡顿，也不能一直静默不播。只在已攒到短门槛
  // 时才降档，绝不提前出声；整首下完时下面的 downloadCompleted 快路径本来就会起播。
  double startThreshold = self.startThresholdSeconds;
  if (startThreshold > self.resumeThresholdSeconds && self.startThresholdArmedAt > 0
      && (CACurrentMediaTime() - self.startThresholdArmedAt) > 20.0
      && queuedSeconds >= self.resumeThresholdSeconds) {
    startThreshold = self.resumeThresholdSeconds;
  }
  if (!self.playbackStarted && (queuedSeconds >= startThreshold || (self.downloadCompleted && queuedFrames > 0))) {
    _sourceRenderingEnabled.store(true, std::memory_order_release);
    _bufferingNotificationScheduled.store(false, std::memory_order_release);
    _endedNotificationScheduled.store(false, std::memory_order_release);
    self.playbackStarted = YES;
    [self emitState:@"playing" position:@(self.lastKnownPosition) duration:@(self.duration)];
  }
}

- (void)handleApplicationWillResignActive:(NSNotification *)notification {
  LXAudioVisualizerAppIsActive.store(0, std::memory_order_release);
  if (self.currentURL.length == 0) return;
  [self schedulePlaybackOutputRestoreWithDelays:@[ @0.08, @0.35 ]];
}

- (void)handleApplicationDidEnterBackground:(NSNotification *)notification {
  if (self.currentURL.length == 0) return;
  [self schedulePlaybackOutputRestoreWithDelays:@[ @0.15, @0.6 ]];
}

- (void)handleApplicationDidBecomeActive:(NSNotification *)notification {
  LXAudioVisualizerAppIsActive.store(1, std::memory_order_release);
  // AVPlayer(非无损档) 不经过 StreamingFlacPlayerModule 的 prepareAudioSession；这里也在
  // 回前台补一次 I/O 缓冲偏好（有 applied 缓存，同值不会重写会话）。
  LXApplyPowerAwareIOBufferPolicy();
  // P0 兜底（整屏无响应 / 只能重启）：回到前台时把主窗口的 key 与交互状态恢复一次。
  // 此前这条恢复只挂在文件选择器、分享面板的关闭回调上；其它能把主窗口弄成
  // 非 keyWindow / userInteractionEnabled=NO 的路径（系统浮层收起、控制器转场被
  // 打断、原生面板被强杀…）没有任何自愈点，只能杀进程。
  // LXEnsureKeyWindow 自带 isKeyWindow 判空守卫，窗口本来就正常时是零副作用；
  // 它必须在 currentURL 早退之前调用——「没在播放」恰恰是最需要兜底的那一类会话。
  LXEnsureKeyWindow();
  if (self.currentURL.length == 0) return;
  [self schedulePlaybackOutputRestoreWithDelays:@[ @0.05, @0.2, @0.8 ]];
  // 【第 69 轮第 2 条】回前台补挂一次 IO 死检：死检本身加了前台门（后台那条路本来就不该动引擎，
  // 见 checkStreamingOutputLivenessLocked），而「后台期间 IO 真被掐断」不会有任何通知来提示
  //（第 62 轮已证），回前台这一拍是唯一能把它发现回来的地方 —— 与路由自愈 / 混音重取同款两行：
  // 先记渲染帧数快照，0.35s 后比对（连两拍没涨才重建引擎，见两拍制的说明）。
  // 没在播放时这两句是空的：死检自己会早退，快照值也没有别的读者。
  dispatch_async(self.renderQueue, ^{
    self.renderFramesAtLivenessProbe = _renderedFrames.load(std::memory_order_acquire);
  });
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), self.renderQueue, ^{
    [self checkStreamingOutputLivenessLocked];
  });
}

// 【第 75 轮第 2 条】后台保活心跳。挂主队列（那一拍要读 applicationState），
// 引擎检查与自愈再跳 renderQueue。不依赖播放状态，所以不需要在起播/暂停路径上挂接。
- (void)startAudioKeepAliveWatchdog {
  if (_audioKeepAliveTimer != nil) return;
  _audioKeepAliveTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  uint64_t interval = (uint64_t)(LXAudioKeepAliveIntervalSeconds * NSEC_PER_SEC);
  // leeway 2s：允许系统把这一拍与别的唤醒合并，省电口径的一部分（定时源本来就不需要准点）
  dispatch_source_set_timer(_audioKeepAliveTimer,
                            dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                            interval,
                            (uint64_t)(2.0 * NSEC_PER_SEC));
  __weak __typeof(self) weakSelf = self;
  dispatch_source_set_event_handler(_audioKeepAliveTimer, ^{
    [weakSelf handleAudioKeepAliveTick];
  });
  dispatch_resume(_audioKeepAliveTimer);
}

- (void)handleAudioKeepAliveTick {
  // 这一拍的全部成本就是下面这一次属性读。前台不需要它（前台那条路有回前台的重挂 + IO 死检，
  // 见 handleApplicationDidBecomeActive），直接返回。
  if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) return;
  // 没在播（或用户手动暂停）时不碰任何东西 —— 后台挂着暂停态的 App 本来就该被系统挂起
  if (self.currentURL.length == 0 || self.manualPause) return;
  // 引擎与播放状态都归 renderQueue 管，读它们也要在 renderQueue 上（AVAudioEngine 不是线程安全的）
  __weak __typeof(self) weakSelf = self;
  dispatch_async(self.renderQueue, ^{
    [weakSelf handleAudioKeepAliveTickLocked];
  });
}

- (void)handleAudioKeepAliveTickLocked {
  if (self.currentURL.length == 0 || self.manualPause) return;
  if (self.sourceNode == nil) return;
  if ([self.currentState isEqualToString:@"idle"] || [self.currentState isEqualToString:@"stopped"]) return;
  // 系统打断期间（独占态）会话本来就不该由我们抢回来（第 16 轮口径）
  if (self.interruptedBySystem && !LXPlayWithOthersEnabled) return;
  // 便宜判据：引擎还在跑就什么都不做（会话与输出 IO 都还挂着），这一拍一个会话调用都不发
  if (self.engine != nil && self.engine.isRunning) return;
  // 引擎掉了 = 后台音频资格跟着掉 → 几秒后被挂起 → 被系统回收（用户报的「突然被杀」）。
  // 走与路由变化同一条自愈链。⚠ 只认「引擎停了」；会话活着但 IO 被悄悄掐断那一种
  // 后台读不出来，只能等回前台那一拍的死检（与第 69 轮第 2 条前台门同口径）。
  [self recoverStreamingOutputForRouteChange:NO];
}

- (void)waitForBufferCapacityIfNeeded {
  while (!self.stopRequested && !self.seekRequested) {
    BOOL shouldWait = NO;
    if (self.sourceNode != nil && self.sampleRate > 0) {
      double queuedSeconds = (double)[self currentQueuedFrameCountLocked] / self.sampleRate;
      double limit = self.manualPause ? self.pausedBufferSeconds : self.maxBufferSeconds;
      shouldWait = limit > 0 && queuedSeconds >= limit;
    }
    if (!shouldWait) break;
    // 【第 57 轮】手动暂停时把轮询从 33Hz（30ms）放宽到 5Hz（200ms）：暂停期间环里已经
    // 存着 pausedBufferSeconds 的音频，恢复播放后最坏 200ms 才补货（存货是这个量级的
    // 几十倍，听感无差异），换来「暂停挂着」每秒少 28 次线程唤醒——这是暂停 / 挂着后台
    // 时唯一还在高频转的轮询（歌词时钟早已按播放态 + 熄屏双闸停钟，第 23/42 轮）。
    // 【第 108 轮】等缓冲从「原地 sleep 轮询」改成**条件变量 + 有界等待**：任何一处
    // `_streamCondition` 信号都能立刻醒来（例如 seek / 恢复拍把环腾出空间），没有信号时
    // 仍按原节拍（暂停 200ms / 播放 250ms）超时醒来 —— 环深 10s，补货最多晚 250ms 不会欠载。
    // 现场：多次快速 seek / 拖到 0:00 之后「声音在放、进度条与暂停全失灵、播完不跳歌」。
    [_streamCondition lock];
    [_streamCondition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:(self.manualPause ? 0.2 : 0.25)]];
    [_streamCondition unlock];
  }
}

#if LX_HAS_LIBFLAC
- (void)applyPendingSeekIfNeeded {
  if (!self.seekRequested || self.sampleRate <= 0) return;
  // 切歌竞态守卫：登记 pendingSeek 后流代际已前进（发生过切歌/复位）= 该 seek 属于
  // 上一首歌，绝不应用到新流（新歌从 0 开始播）
  if (self.pendingSeekGeneration != self.playbackGeneration) {
    self.seekRequested = NO;
    return;
  }

  double clampedPosition = self.duration > 0
    ? LXClampDouble(self.pendingSeekPosition, 0, self.duration)
    : MAX(self.pendingSeekPosition, 0);
  int64_t targetFrame = (int64_t)llround(clampedPosition * self.sampleRate);

  self.seekRequested = NO;
  self.seekTargetFrame = MAX((int64_t)0, targetFrame);
  self.seekInProgress = self.seekTargetFrame > 0;
  self.decodedFramesCursor = 0;

  [self.streamCondition lock];
  self.readOffset = 0;
  [self.streamCondition broadcast];
  [self.streamCondition unlock];

  if (self.decoder != NULL && !FLAC__stream_decoder_reset(self.decoder)) {
    self.streamError = LXError(@"streaming_flac_seek", @"Failed to reset FLAC decoder for seek");
    [self emitErrorMessage:self.streamError.localizedDescription];
    return;
  }

  // 【第 119 轮】seek 会重新解码：清掉「整首已解完」标记。否则解码器从关键帧重走、
  // 环形缓冲一空，渲染回调就把上一次解到末尾留下的 _streamFinished 当成「这首播完了」
  // 提前发 ended —— 现场是「进度条到了最后一秒、UI 变暂停、声音还在放」。
  _streamFinished.store(false, std::memory_order_release);

  dispatch_sync(self.renderQueue, ^{
    [self updatePlaybackGenerationLocked];
    [self resetRealtimeRenderStateLocked];
    [self rebuildRealtimeProcessorsLocked];
    self.completedFrames = self.seekTargetFrame;
    self.playbackAnchorFrame = self.seekTargetFrame;
    self.lastKnownPosition = clampedPosition;
    self.playbackStarted = NO;
  });
}
#endif

- (void)schedulePCMBufferWithFrame:(const FLAC__Frame *)frame buffer:(const FLAC__int32 * const[])decodedBuffer startOffset:(NSUInteger)startOffset {
  if (self.outputFormat == nil || self.streamError != nil || _pcmBuffer == nullptr) return;

  const NSUInteger blockSize = frame->header.blocksize;
  if (startOffset >= blockSize) return;

  const NSUInteger playableFrames = blockSize - startOffset;
  const NSUInteger sourceChannels = MAX(self.channels, (NSUInteger)1);
  std::vector<std::vector<float>> pcmChannels(sourceChannels, std::vector<float>(playableFrames, 0));
  std::vector<float *> channelPointers(sourceChannels, nullptr);
  for (NSUInteger channel = 0; channel < sourceChannels; channel++) {
    channelPointers[channel] = pcmChannels[channel].data();
  }
  double scale = self.bitsPerSample > 1 ? ldexp(1.0, (int)self.bitsPerSample - 1) : 1.0;
  if (scale <= 0) scale = 1.0;
  for (NSUInteger channel = 0; channel < sourceChannels; channel++) {
    for (NSUInteger sample = 0; sample < playableFrames; sample++) {
      FLAC__int32 value = decodedBuffer[channel][sample + startOffset];
      double normalized = LXClampDouble((double)value / scale, -1.0, 1.0);
      pcmChannels[channel][sample] = (float)normalized;
    }
  }

  // [第 257 轮] 多声道（atmos 5.1）在写入环形缓冲前下混成立体声。
  // AVAudioEngine 的 source/timePitch 节点按 2 声道组图，不再直接吃 6 声道格式；
  // 2 声道原样拷贝，单声道复制到两声道。ITU 5.1 下混：
  //   L = FL + 0.707*FC + 0.707*BL + 0.5*LFE
  //   R = FR + 0.707*FC + 0.707*BR + 0.5*LFE   （再乘 0.5 留足余量）
  const NSUInteger outChannels = MAX(self.outputChannels, (NSUInteger)1);
  std::vector<std::vector<float>> mixedChannels(outChannels, std::vector<float>(playableFrames, 0));
  std::vector<float *> mixedPointers(outChannels, nullptr);
  for (NSUInteger channel = 0; channel < outChannels; channel++) {
    mixedPointers[channel] = mixedChannels[channel].data();
  }
  if (sourceChannels == outChannels) {
    for (NSUInteger channel = 0; channel < outChannels; channel++) {
      if (playableFrames) memcpy(mixedPointers[channel], channelPointers[channel], playableFrames * sizeof(float));
    }
  } else if (sourceChannels == 1) {
    for (NSUInteger channel = 0; channel < outChannels; channel++) {
      if (playableFrames) memcpy(mixedPointers[channel], channelPointers[0], playableFrames * sizeof(float));
    }
  } else {
    const BOOL hasCenter = sourceChannels >= 3;
    const BOOL hasLfe = sourceChannels >= 6;
    const NSUInteger backLeftIndex = sourceChannels >= 6 ? 4 : (sourceChannels == 5 ? 3 : (sourceChannels == 4 ? 2 : 0));
    const NSUInteger backRightIndex = sourceChannels >= 6 ? 5 : (sourceChannels == 5 ? 4 : (sourceChannels == 4 ? 3 : 0));
    const float centerGain = hasCenter ? 0.70710678f : 0.0f;
    const float backGain = sourceChannels >= 4 ? 0.70710678f : 0.0f;
    const float lfeGain = hasLfe ? 0.5f : 0.0f;
    for (NSUInteger sample = 0; sample < playableFrames; sample++) {
      float frontLeft = channelPointers[0][sample];
      float frontRight = channelPointers[1][sample];
      float center = hasCenter ? channelPointers[2][sample] : 0.0f;
      float lfe = hasLfe ? channelPointers[3][sample] : 0.0f;
      float backLeft = sourceChannels >= 4 ? channelPointers[backLeftIndex][sample] : 0.0f;
      float backRight = sourceChannels >= 4 ? channelPointers[backRightIndex][sample] : 0.0f;
      float left = (frontLeft + centerGain * center + backGain * backLeft + lfeGain * lfe) * 0.5f;
      float right = (frontRight + centerGain * center + backGain * backRight + lfeGain * lfe) * 0.5f;
      mixedPointers[0][sample] = (float)LXClampDouble(left, -1.0, 1.0);
      if (outChannels > 1) mixedPointers[1][sample] = (float)LXClampDouble(right, -1.0, 1.0);
    }
  }

  size_t writtenFrames = _pcmBuffer->write(mixedPointers.data(), playableFrames, outChannels);
  if (writtenFrames != playableFrames) {
    self.streamError = LXError(@"streaming_flac_buffer", @"Streaming PCM ring buffer overflow");
    [self emitErrorMessage:self.streamError.localizedDescription];
    return;
  }

  dispatch_sync(self.renderQueue, ^{
    if (self.sourceNode == nil || self.stopRequested) return;
    [self currentQueuedFrameCountLocked];
    [self maybeStartPlaybackLocked];
  });
}

- (void)startDecoderLoop {
#if !LX_HAS_LIBFLAC
  self.streamError = LXError(@"streaming_flac_decoder", @"libFLAC is not available");
  [self emitErrorMessage:self.streamError.localizedDescription];
#else
  self.decoderLoopScheduled = YES;
  dispatch_async(self.decoderQueue, ^{
    self.decoder = FLAC__stream_decoder_new();
    if (self.decoder == NULL) {
      self.streamError = LXError(@"streaming_flac_decoder", @"Failed to create FLAC decoder");
      [self emitErrorMessage:self.streamError.localizedDescription];
      self.decoderLoopScheduled = NO;
      return;
    }

    FLAC__stream_decoder_set_md5_checking(self.decoder, false);
    FLAC__StreamDecoderInitStatus initStatus = FLAC__stream_decoder_init_stream(
      self.decoder,
      LXStreamingFlacReadCallback,
      NULL,
      NULL,
      NULL,
      NULL,
      LXStreamingFlacWriteCallback,
      LXStreamingFlacMetadataCallback,
      LXStreamingFlacErrorCallback,
      (__bridge void *)self
    );
    if (initStatus != FLAC__STREAM_DECODER_INIT_STATUS_OK) {
      self.streamError = LXError(@"streaming_flac_init", [NSString stringWithFormat:@"FLAC decoder init failed: %d", initStatus]);
      [self emitErrorMessage:self.streamError.localizedDescription];
      FLAC__stream_decoder_delete(self.decoder);
      self.decoder = NULL;
      self.decoderLoopScheduled = NO;
      return;
    }

    while (!self.stopRequested) {
      [self applyPendingSeekIfNeeded];
      if (!FLAC__stream_decoder_process_single(self.decoder)) {
        if (self.streamError == nil) {
          self.streamError = LXError(@"streaming_flac_decode", @"FLAC decoder failed during processing");
          [self emitErrorMessage:self.streamError.localizedDescription];
        }
        break;
      }
      [self waitForBufferCapacityIfNeeded];
      if (self.totalSamples > 0 && self.decodedFramesCursor >= self.totalSamples) {
        [self finishStreamDownloadIfNeeded];
        break;
      }
      if (FLAC__stream_decoder_get_state(self.decoder) == FLAC__STREAM_DECODER_END_OF_STREAM) {
        self.downloadCompleted = YES;
        _streamFinished.store(true, std::memory_order_release);
        break;
      }
    }

    FLAC__stream_decoder_finish(self.decoder);
    FLAC__stream_decoder_delete(self.decoder);
    self.decoder = NULL;
    self.decoderLoopScheduled = NO;

    // 【第 119 轮】带代际：解码循环退出与切歌/复位并发时，这个块可能在新流已经打开后
    // 才执行 —— 旧流的 ended 绝不能发到新歌头上（那会一次拖到末尾连跳两首）。
    int64_t completionGeneration = self.playbackGeneration;
    dispatch_async(self.renderQueue, ^{
      if (completionGeneration != self.playbackGeneration) return;
      // 【第 267 轮】流在「缓存中」期间结束/断流（弱网 EOF、服务器提前收尾）：环里还有已解码
      // 音频时补一次起播检查，把已有缓冲播出来，绝不静默挂起在「缓存中」
      if (self.streamError == nil && !self.stopRequested) [self maybeStartPlaybackLocked];
      if (self.streamError == nil && self.downloadCompleted && [self currentQueuedFrameCountLocked] == 0 && !self.stopRequested &&
          !self.seekRequested && !_endedNotificationScheduled.exchange(true, std::memory_order_acq_rel)) {
        self.lastKnownPosition = [self currentPlaybackPositionLocked];
        self.playbackStarted = NO;
        self.currentState = @"stopped";
        [self emitEventWithType:@"ended" body:@{
          @"state": @"stopped",
          @"position": @(self.lastKnownPosition),
          @"duration": @(self.duration),
        }];
      }
    });

    // 【第 119 轮】循环退出与 seek 请求撞车（seekTo 那侧读 decoder 时它还没置空）：
    // 不补这一轮，seek 请求就永远没人应用（进度条停在落点、缓冲里剩下的音频照放）。
    // 仍在同一条串行队列上重开一轮，顶部 applyPendingSeekIfNeeded 会先消费这次 seek。
    if (!self.stopRequested && self.seekRequested) {
      self.readOffset = 0;
      [self startDecoderLoop];
    }
  });
#endif
}

- (void)stopStreamingInternal:(BOOL)resetAudio {
  self.stopRequested = YES;
  _stopRequestedFlag.store(true, std::memory_order_release);
  [self.streamCondition lock];
  self.downloadCompleted = YES;
  _streamFinished.store(true, std::memory_order_release);
  [self.streamCondition broadcast];
  [self.streamCondition unlock];
  [self.task cancel];
  [self.session invalidateAndCancel];
  self.task = nil;
  self.session = nil;
  if (resetAudio) {
    dispatch_sync(self.renderQueue, ^{
      self.lastKnownPosition = [self currentPlaybackPositionLocked];
      [self updatePlaybackGenerationLocked];
      [self cleanupAudioGraphLocked];
    });
  }
  [self waitForDecoderLoopToFinish];
}

- (void)finishStreamDownloadIfNeeded {
  NSURLSessionDataTask *task = self.task;
  NSURLSession *session = self.session;
  self.task = nil;
  self.session = nil;
  self.downloadCompleted = YES;
  _streamFinished.store(true, std::memory_order_release);
  [self.streamCondition lock];
  [self.streamCondition broadcast];
  [self.streamCondition unlock];
  if (task != nil) [task cancel];
  if (session != nil) [session invalidateAndCancel];
}

// 【第 121 轮】待应用 seek 的循环保底：在解码串行队列上按「当前真实状态」判定。
//   · 循环已在跑（scheduled = YES）→ 下一拍 applyPendingSeekIfNeeded 会消费它；
//   · 流还没开始跑（openStream 刚排程）→ 同上，等它自己消费（不能另起一轮）；
//   · 循环已退场（scheduled = NO）→ 补开一轮。
// 绝不能在桥线程用 `decoder == NULL` 猜：恢复播放时流信息尚未解析、decoder 本来就是空的，
// 那样要么误拒 seek，要么并发出两条解码循环。
- (void)ensureDecoderLoopForPendingSeek {
  dispatch_async(self.decoderQueue, ^{
    if (self.stopRequested || !self.seekRequested || self.decoderLoopScheduled) return;
    self.readOffset = 0;
    [self startDecoderLoop];
  });
}

- (void)restartDecoderLoopForSeek {
  self.stopRequested = YES;
  _stopRequestedFlag.store(true, std::memory_order_release);
  [self.streamCondition lock];
  [self.streamCondition broadcast];
  [self.streamCondition unlock];
  dispatch_sync(self.decoderQueue, ^{});
  self.stopRequested = NO;
  _stopRequestedFlag.store(false, std::memory_order_release);
  self.streamError = nil;
  self.readOffset = 0;
  [self startDecoderLoop];
}

RCT_REMAP_METHOD(openStream, openStream:(NSString *)urlString headers:(NSDictionary *)headers volume:(nonnull NSNumber *)volume rate:(nonnull NSNumber *)rate autoplay:(nonnull NSNumber *)autoplay resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (![urlString isKindOfClass:[NSString class]] || urlString.length == 0) {
      NSError *error = LXError(@"streaming_flac_url", @"Missing FLAC stream url");
      reject(@"streaming_flac_url", error.localizedDescription, error);
      return;
    }

    // 强制从 TrackPlayer 或其他持有者手中接管音频会话：先停用再重新配置。
    // 如果直接在已激活的会话上 setCategory，iOS 可能无法重新应用 LongFormAudio
    // 策略，导致 AVAudioEngine 运行正常但无音频输出。
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
    // 【第 69 轮第 2 条】上面这行的语义就是「把会话交还系统再抢回来」：组合记忆一并作废，
    // 下一句 prepareAudioSession 必须真的重落一遍分类 + 路由策略（这条路径的意义就在于此）
    LXRememberAudioSessionCombination(LXAudioSessionCombinationUnknown);

    NSError *sessionError = nil;
    if (![self prepareAudioSession:&sessionError]) {
      [self emitErrorMessage:sessionError.localizedDescription ?: @"Failed to activate audio session"];
      reject(@"streaming_flac_session", sessionError.localizedDescription ?: @"Failed to activate audio session", sessionError);
      return;
    }

    [self stopStreamingInternal:YES];
    [self resetStreamingState];
    self.currentURL = urlString;
    self.currentState = @"loading";
    self.currentVolume = [volume floatValue];
    self.currentRate = MAX([rate floatValue], 0.5f);
    BOOL shouldAutoplay = autoplay == nil ? YES : [autoplay boolValue];
    self.manualPause = !shouldAutoplay;
    self.interruptedBySystem = NO;
    LXBeginReceivingRemoteControlEvents();
    [self emitState:(shouldAutoplay ? @"loading" : @"paused") position:@0 duration:@0];

    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) {
      NSError *error = LXError(@"streaming_flac_url", @"Invalid FLAC stream url");
      reject(@"streaming_flac_url", error.localizedDescription, error);
      return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if ([headers isKindOfClass:[NSDictionary class]]) {
      for (NSString *key in headers) {
        NSString *value = [headers[key] isKindOfClass:[NSString class]] ? headers[key] : nil;
        if (value.length) [request setValue:value forHTTPHeaderField:key];
      }
    }

    NSOperationQueue *delegateQueue = [[NSOperationQueue alloc] init];
    delegateQueue.maxConcurrentOperationCount = 1;
    self.session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration] delegate:self delegateQueue:delegateQueue];
    self.task = [self.session dataTaskWithRequest:request];
    // 【第 33 轮第 5 条】新流起播：等满 10 秒音频（或整首下完）再出声。此处必须显式重装——
    // 否则上一首残留的短门槛（resume / seek 装过）会让新歌只攒 1.5 秒就起播，长门槛形同虚设。
    self.startThresholdSeconds = self.maxBufferSeconds;
    self.startThresholdArmedAt = CACurrentMediaTime();
    [self.task resume];
    [self startDecoderLoop];
    resolve(nil);
  });
}

RCT_REMAP_METHOD(resume, resumeStreamWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    // 【第 62 轮第 2 条】勾选「与其他应用同时播放」时，会话被别家占着是**常态而非故障**：
    // 混音态下 iOS 允许对方压住 / 独占我们的输出（对方开麦时尤其如此），此刻 resume 拿不到
    // 会话完全正常，等对方放手就会好。旧写法把这一条也发成 error 并 reject —— 而 JS 侧
    // `global.app_event.error()` 会把播放态翻成暂停（UI / 锁屏 / 迷你播放器栏当场变「暂停」），
    // 更致命的是 service.ts 的混音重取阶梯以 `playerState.isPlay` 为闸门：那一翻就把整条
    // 重取阶梯一起掐死，音乐再也回不来（用户第 62 轮现场：「迷你播放器栏还显示播放图标」+
    // 「声音消失」）。所以混音态一律降级为 warning + 继续往下走：不发 error、不 reject，
    // 播放态只由用户意图决定；真正的重取交给下面的 liveness 死检与 JS 的有界阶梯。
    NSError *sessionError = nil;
    BOOL sessionReady = [self prepareAudioSession:&sessionError];
    if (!sessionReady && !LXPlayWithOthersEnabled) {
      [self emitErrorMessage:sessionError.localizedDescription ?: @"Failed to activate audio session"];
      reject(@"streaming_flac_resume", sessionError.localizedDescription ?: @"Failed to activate audio session", sessionError);
      return;
    }
    if (!sessionReady) {
      [self emitWarningMessage:sessionError.localizedDescription ?: @"Audio session busy, will retry" code:nil statusName:nil];
    }

    __block NSError *engineError = nil;
    __block BOOL shouldEmitBuffering = NO;
    dispatch_sync(self.renderQueue, ^{
      if (![self ensureAudioEngineRunningLocked:&engineError]) return;
      self.manualPause = NO;
      self.interruptedBySystem = NO;
      // 【第 31 轮·追加】用户主动恢复播放：撤销短暂系统音窗口里的待决暂停（用户要的音乐优先）
      self.pendingShortInterruptionIgnore = NO;
      // 【第 33 轮第 5 条】手动恢复：装短门槛、并撤掉长时间计时 —— 这是「继续放刚才那首」，
      // 刚才已经攒过一轮缓存，不该再等 10 秒
      self.startThresholdSeconds = self.resumeThresholdSeconds;
      self.startThresholdArmedAt = 0;
      [self maybeStartPlaybackLocked];
      shouldEmitBuffering = !self.playbackStarted;
      if (shouldEmitBuffering) self.currentState = @"buffering";
    });

    // 混音态：引擎起不来同样只给 warning（会话不在我们手里时这是预期结果，下拍再来）
    if (engineError != nil && !LXPlayWithOthersEnabled) {
      [self emitErrorMessage:engineError.localizedDescription ?: @"Failed to restart audio engine before resuming playback"];
      reject(@"streaming_flac_resume", engineError.localizedDescription ?: @"Failed to restart audio engine before resuming playback", engineError);
      return;
    }
    if (engineError != nil) {
      [self emitWarningMessage:engineError.localizedDescription ?: @"Failed to restart audio engine before resuming playback" code:nil statusName:nil];
    }

    // 【第 62 轮第 2 条】混音态：每次重取都挂一次 IO 死检（与路由自愈同款，0.35s 后比对渲染帧数）。
    // 对方开麦 / 关麦会把我们的输出 IO 悄悄掐断，引擎 isRunning 却仍为真 ——
    // ensureAudioEngineRunningLocked 不会重启它，光靠通知（可能一条都不来）永远发现不了。
    // JS 重取阶梯的每一拍 resume 都落到这里，于是混音态有了一条与通知无关的兜底。
    if (LXPlayWithOthersEnabled && self.engine != nil) {
      dispatch_async(self.renderQueue, ^{
        self.renderFramesAtLivenessProbe = _renderedFrames.load(std::memory_order_acquire);
      });
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), self.renderQueue, ^{
        [self checkStreamingOutputLivenessLocked];
      });
    }

    if (shouldEmitBuffering) {
      [self emitState:@"buffering" position:@(self.lastKnownPosition) duration:@(self.duration)];
    }
    LXBeginReceivingRemoteControlEvents();
    resolve(nil);
  });
}

RCT_REMAP_METHOD(pause, pauseStreamWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_sync(self.renderQueue, ^{
    self.lastKnownPosition = [self currentPlaybackPositionLocked];
    self.manualPause = YES;
    // 【第 16 轮第 9 条】interruptedBySystem 仍然**不**在这里清：取消自动续播现在由
    // Ended 分支的 manualPause 门槛本身完成（手动暂停 ⇒ 打断结束也不续播）；
    // 而停止 / 切歌 / 复位照旧各自清标记。
    // 【第 47 轮】去掉 `isRunning` 前置：**无条件**停引擎。
    // 用户原话「点击暂停按钮后，进度条暂停了，歌词还正常加载，声音也在继续播放」。
    // 旧写法 `if (self.engine != nil && self.engine.isRunning) [self.engine pause];` 把
    // 「停不停」押在 isRunning 这个前置上 —— 引擎恰好处于「已 prepare 未 start /
    // 刚被系统停掉待重建」的窗口时，这一整句被跳过，只有下一行的
    // `_sourceRenderingEnabled = false` 生效（那只是让渲染回调不再喂新数据，
    // 已经进了渲染管线 / 另一台引擎的音频照旧出声）。`pause` 在未运行时是幂等空操作，
    // 所以无条件调用不会带来任何副作用，只会把「暂停」这件事钉死。
    if (self.engine != nil) [self.engine pause];
    _sourceRenderingEnabled.store(false, std::memory_order_release);
    self.playbackStarted = NO;
  });
  // 【第 48 轮】暂停**不再让出音频会话**（删掉第 16 轮那一对
  // canReleaseSession + setActive:NO + NotifyOthersOnDeactivation）。用户原话：
  // 「锁屏界面和灵动岛界面还是不行，无法点击控制，无法拖动进度条调节播放时间，需要修复，
  //   请参考 lx-music-mobile-ios-adaptation 项目，这个项目的锁屏界面和灵动岛界面都可以
  //   控制，如果还是不行就一比一复制它的」。
  //
  // 病根（第 43/44/45 轮那串「点一次就不能再点」「用一会儿就点不动」的最终答案）：
  // 暂停即 setActive:NO 会把 Now Playing 会话交还系统 —— 卡片还在屏幕上（我们的
  // nowPlayingInfo 还在），但它已经不是当前音频会话的持有者，于是
  //   ① 系统把卡片画成失效态（68.jpg 那张灰掉的 ▶、两侧 -:--）；
  //   ② MPRemoteCommandCenter 的按键与**进度条拖动**不再投递给本 App（点击无反应、
  //      进度条拖不动）；
  //   ③ 恢复播放要等 resume → prepareAudioSession 把会话抢回来，抢的过程还依赖
  //      别的 App 不占着 —— 一旦抢不到，卡片永远停在 ▶（第 43 轮在遥控处理器里
  //      「按下即抢回会话」就是给这个窗口打的补丁，本轮已随根因删除）。
  //
  // 参考工程的做法就是**会话常驻**：它的 pause 只 prepareAudioSession（保持激活），
  // 全文件没有任何 setActive:NO；它的遥控处理器也只有发通知一句。本轮一比一对齐，
  // 这是用户明确授权的「如果还是不行就一比一复制它的」。
  //
  // 【第 16 轮第 9 条】「暂停后其他音频要能出声」由打断通路继续保证：其他音频激活自己的
  // 会话时系统发 AVAudioSessionInterruptionTypeBegan，Began 分支照样
  // setActive:NO + NotifyOthersOnDeactivation 把会话交还（见本文件打断处理器）——
  // 差别只是不再由「用户按下暂停」这一下**提前**交还，而是等真有别的音频来要
  //（与本工程 DidBecomeActive 观察者「只有真的在播放才 setActive:YES」同一口径）。
  LXBeginReceivingRemoteControlEvents();
  [self emitState:@"paused" position:@(self.lastKnownPosition) duration:@(self.duration)];
  resolve(nil);
}

// 【第 57 轮】停止播放后释放音频会话（只在「图已拆干净」时）。
//
// 为什么释放：会话既是「正在播放」的所有权凭证，也是**后台执行权**的凭证
// （Info.plist 的 UIBackgroundModes=audio：进程持有激活的 playback 会话时不会被系统挂起）。
// 停止之后已经没有流可播，会话却一直挂在进程上——全文件此前只有「被打断」与 openStream
// 两处 setActive:NO——于是「不播放音乐、退到后台」时进程照旧活着：JS 定时器、桥接、
// 各类存活检查全部继续跑，是用户第 57 轮「不播放音乐留在后台也会很烫」的一条确定成因。
//
// 只在 stop 释放，**不动 pause、也不动 reset**：
//   · pause —— 会话常驻是第 48 轮定案（删不得：暂停即让出会让锁屏卡片变灰、遥控按键与
//     进度条拖动全部失效，见 pauseStreamWithResolver 的长注释；那是用户拿真机反复确认过的）。
//   · reset —— JS 侧把 reset 当作「换引擎前的清场」（resourceLoader 的 nativeFlac → AVPlayer
//     兜底、startNativeFlacPlayback 的开场），紧随其后就是另一台引擎起播；那条兜底路径的
//     会话激活由 RNTP 自己做，见下一条。
// 安全性（【第 57 轮·已核实，不是推断】）：回到播放的每条路都会重新激活会话——
//   · 原生流式引擎：openStream 自己先 setActive:NO 再 prepareAudioSession（setActive:YES），
//     resume / 打断结束 / 输出恢复 / applyPlayWithOthersNow 也全走 prepareAudioSession；
//   · RNTP / AVPlayer 兜底路径：已下载 lyswhut/react-native-track-player 该 commit
//     （d4a062f，package.json 里钉的那个）的 ios/RNTrackPlayer/RNTrackPlayer.swift 逐字核对：
//     `@objc(play:rejecter:)` 的第一句就是 `try? AVAudioSession.sharedInstance().setActive(true)`，
//     即 JS 每次 TrackPlayer.play() 都会把会话抢回来（SwiftAudioEx 0.14.7 自己完全不碰会话，
//     这一步只可能由 RNTP 桥做）。所以 stopped → 播放（无论哪台引擎）都不会失声。
// 代价（如实记录）：stopped 且退后台时进程可被系统挂起，锁屏卡片在这个状态下的按键投递
// 会失效到用户重新打开 App 为止。暂停态不受影响（会话仍常驻），锁屏控制的主用例不变。
- (void)releaseAudioSessionWhenIdle {
  if (self.engine != nil || self.sourceNode != nil) return;
  AVAudioSession *session = [AVAudioSession sharedInstance];
  [session setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
}

RCT_REMAP_METHOD(stop, stopStreamWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  self.manualPause = YES;
  self.interruptedBySystem = NO;
  // 【第 31 轮·追加】停止：短暂系统音窗口的待决暂停一并作废
  self.pendingShortInterruptionIgnore = NO;
  [self stopStreamingInternal:YES];
  [self releaseAudioSessionWhenIdle];
  self.currentState = @"stopped";
  [self emitState:@"stopped" position:@0 duration:@(self.duration)];
  resolve(nil);
}

RCT_REMAP_METHOD(reset, resetStreamWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  [self stopStreamingInternal:YES];
  [self resetStreamingState];
  LXEndReceivingRemoteControlEvents();
  self.currentState = @"idle";
  [self emitState:@"idle" position:@0 duration:@0];
  resolve(nil);
}

RCT_REMAP_METHOD(seekTo, seekToStream:(nonnull NSNumber *)position resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  // 【第 119 轮】只有「流已拆干净」（idle / 停止后 cleanupAudioGraph 把图拆没）才拒绝。
  // 不再按 stopped 拒绝：解码循环到达整首末尾后会自行退出，而播放状态仍停在刚才那一拍，
  // 一次「拖到最后一秒」不该被当成「没有流可 seek」整单丢掉。
  // 【第 121 轮】也不能把「流信息还没解析完」当成失效：恢复播放的 seek 就在 openStream
  // 返回后立刻发出，那一刻采样率仍是 0、sourceNode 还没挂上 —— 旧守卫把它整单拒绝，
  // 记忆进度永远落不到引擎上（现场就是「播放进度记录功能没了」）。
  BOOL tornDown = [self.currentState isEqualToString:@"stopped"] && self.sourceNode == nil;
  if (self.currentURL.length == 0 || [self.currentState isEqualToString:@"idle"] || tornDown) {
    NSError *error = LXError(@"streaming_flac_seek", @"No streaming FLAC playback to seek");
    reject(@"streaming_flac_seek", error.localizedDescription, error);
    return;
  }

  double requestedPosition = MAX([position doubleValue], 0);
  if (self.duration > 0) requestedPosition = LXClampDouble(requestedPosition, 0, self.duration);

  // 【切歌竞态守卫】seek 与切歌（resetStreamingState → playbackGeneration++）并发时，
  // 旧歌的 seek 会落在新流上：锚点/lastKnownPosition 被写到旧目标、pendingSeek 在
  // 新流解码时被应用 → 新歌不从头上播放（真机有概率复现）。以请求时刻的 generation
  // 与 currentURL 为凭：应用锚点前后各校验一次，任一变化即整单作废（resolve(@0)，
  // JS 侧 targetPosition=0 不走快路径，不会污染新流）。
  int64_t entryGeneration = self.playbackGeneration;
  NSString *entryURL = self.currentURL;
  __block BOOL seekApplied = NO;

  dispatch_sync(self.renderQueue, ^{
    if (self.playbackGeneration != entryGeneration || ![entryURL isEqualToString:self.currentURL]) return;
    seekApplied = YES;
    self.lastKnownPosition = requestedPosition;
    [self updatePlaybackGenerationLocked];
    [self resetRealtimeRenderStateLocked];
    [self rebuildRealtimeProcessorsLocked];
    self.completedFrames = self.sampleRate > 0 ? (int64_t)llround(requestedPosition * self.sampleRate) : 0;
    self.playbackAnchorFrame = self.completedFrames;
    self.playbackStarted = NO;
    // 【第 33 轮第 5 条】拖动进度：装短门槛 —— 用户刚动过手，先出声再说；真被网络拖住时
    // 渲染回调会照常切到 buffering（「缓存中...」），不需要在这里等满 10 秒把人晾着
    self.startThresholdSeconds = self.resumeThresholdSeconds;
    self.startThresholdArmedAt = 0;
  });
  if (!seekApplied || self.playbackGeneration != entryGeneration + 1 || ![entryURL isEqualToString:self.currentURL]) {
    resolve(@0);
    return;
  }

  self.pendingSeekPosition = requestedPosition;
  self.pendingSeekGeneration = self.playbackGeneration;
  self.seekRequested = YES;
  self.seekInProgress = self.sampleRate > 0 && requestedPosition > 0;
  self.currentState = self.manualPause ? @"paused" : @"buffering";
  // seek 生效窗口冻结控制中心/灵动岛/锁屏歌词时钟（对齐上游 waiting→lrc.pause）。
  // nativeFlac 的 emitState 只发 JS 桥、原生时钟收不到生命周期事件（AVPlayer 路径
  // 由 RNTrackPlayer 生命周期通知驱动冻结，本路径没有），不冻结会在整个重解码
  // 缓冲期从旧位置继续外推——歌词在静音期往前走。出声后 JS 确认 playing 才发布
  // 正速率，由「见正 playbackRate 即解除」（LXSetNowPlayingInfo 内）自动解冻，
  // 并随同一次发布的带戳位置重锚到真实落点。
  LXNowPlayingClockHold = YES;
  [self.streamCondition lock];
  [self.streamCondition broadcast];
  [self.streamCondition unlock];

  [self ensureDecoderLoopForPendingSeek];

  [self emitState:self.currentState position:@(requestedPosition) duration:@(self.duration)];
  resolve(@(requestedPosition));
}

RCT_REMAP_METHOD(setVolume, setStreamVolume:(nonnull NSNumber *)volume resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  self.currentVolume = [volume floatValue];
  dispatch_sync(self.renderQueue, ^{
    // 【第 59 轮第 3 条】**显式写入**：这是 JS（用户意图 / JS 自己的渐入渐出）唯一写音量的桥，
    // 到达即作废在途的原生渐入 —— 用户的按键永远赢；也让两层斜坡不会互顶（见 beginResumeFadeInLocked）
    [self applyOutputVolumeLocked:self.currentVolume explicitWrite:YES];
  });
  resolve(nil);
}

RCT_REMAP_METHOD(setRate, setStreamRate:(nonnull NSNumber *)rate resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  self.currentRate = MAX([rate floatValue], 0.5f);
  dispatch_sync(self.renderQueue, ^{
    if (self.timePitchNode != nil) {
      self.timePitchNode.rate = self.currentRate;
      LXApplyTimePitchBypassIfNeeded(self.timePitchNode, self.currentRate);
    }
  });
  resolve(nil);
}

// 【第 24 轮】下发「与其他应用同时播放」策略标记（勾选 = YES = 不因其它音频自我暂停）。
// 幂等、只写一个文件级标记：不碰播放器、不碰音频会话，所以切换设置无感（不打断当前
// 播放、不会让锁屏 / 灵动岛卡片消失）。行为在打断分支生效，见
// handleAudioSessionInterruption: 的 Began 分支。
RCT_REMAP_METHOD(setPlayWithOthers, setPlayWithOthers:(BOOL)enabled resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  LXPlayWithOthersEnabled = enabled;
  // 【第 58 轮第 4 条】勾选态当场撤下锁屏 / 灵动岛卡片（取消勾选当场放行，下一次元数据
  // 发布就把卡片装回来）：这里是标记下发的**最短路径**，JS 侧若没走到补发布那一步，
  // 也必须让抑制口径立即生效。
  LXSuppressNowPlayingCard = enabled;
  LXApplyNowPlayingInfo();
  resolve(nil);
}

// 【第 56 轮第 3 条】(b)(c)「勾选/取消勾选**立即**生效」：把静态标记换成真的重配音频会话。
// 第 33 轮的既知代价之一是「混音会话要等下一次 prepareAudioSession（下次起播/换流）才生效」，
// 而用户这一条明确要求「勾选上就立即执行设置」——正在放的这一首也要当场换口径，不能等下一首。
//
// 为什么安全：第 24 轮实锤的 -50 / 失声是「**激活态的**会话被重设分类」造成的，而本方法的
// 调用顺序由 JS 侧保证——闸门要的「引擎已停」在两条路径上都成立后才调到这里：
//   · 切换时已经暂停 / 没在播 ⇒ JS 本体内那次下发，此刻引擎就是停的；
//   · 正在播放时切换 ⇒ JS 先 await setPause（300ms 渐出 + pause 桥在 renderQueue 内无条件
//     [engine pause]），停下之后**再**下发一次（第 56 轮第 3 条 (b)：这两处缺一处，
//     「勾选上就立即执行设置」在最常见的那条用例上就等于没生效）。
// 再加一道原生闸门：只有**本机流式引擎持有音源、且引擎已经不在跑**（= 已暂停/已停）时才重配。
//   · 引擎还在跑（暂停还没落地、或用户在 0.x 秒内又点了播放）⇒ 只写标记，resolve NO，
//     口径照旧落到下一次 prepareAudioSession —— 与改动前逐字一致，不会更差。
//   · 非无损档（RNTP / AVPlayer 持有音源，self.sourceNode == nil）⇒ 同样只写标记：
//     那条路径的会话分类在 setupPlayer 时定死（第 24 轮禁区别名），不从这里碰。
//
// 「占用灵动岛」方向：取消勾选 ⇒ 会话当场回到独占口径（Playback + LongFormAudio），
// 本应用重新成为 Now Playing 主会话；勾选 ⇒ 会话当场变混音（Playback + Default 路由策略），
// 失去主会话资格。两者都是**系统**据此决定卡片/灵动岛占用的状态，代码不介入系统 UI
// （第 34 轮定案：iOS 没有「只关灵动岛、保留锁屏」这种粒度的公开 API）。
//
// 选项字面量仍**只有 prepareAudioSession 里那一处**（本方法复用它）——
// sim-play-with-others-toggle 的「全文恰一处」计数契约不破。
RCT_REMAP_METHOD(applyPlayWithOthersNow, applyPlayWithOthersNow:(BOOL)enabled resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  // 【第 58 轮第 4 条】与 setPlayWithOthers 同一口径：无论下面的会话重配是否走得通
  //（引擎还在跑 / 非无损档都会在这里早退），锁屏 / 灵动岛卡片的抑制都必须当场生效。
  // 位置有意放在策略标记之前、闸门之前：标记那一行与紧随的闸门判定是一对**连写**的
  // 顺序契约（sim-play-with-others-immediate 的 n7 反例按这个字面量做搬迁），不许在中间插东西。
  LXSuppressNowPlayingCard = enabled;
  LXApplyNowPlayingInfo();
  LXPlayWithOthersEnabled = enabled;
  if (self.sourceNode == nil || self.engine == nil || self.engine.isRunning) {
    resolve(@(NO));
    return;
  }
  NSError *error = nil;
  BOOL ok = [self prepareAudioSession:&error];
  resolve(@(ok));
}

RCT_REMAP_METHOD(getPosition, getStreamPositionWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  __block double position = 0;
  dispatch_sync(self.renderQueue, ^{
    position = [self currentPlaybackPositionLocked];
  });
  resolve(@(position));
}

// 带原生时钟戳的位置快照：position 为 renderQueue 内取得的引擎真实位置，
// snapshotAt 为该快照对应的 CACurrentMediaTime 毫秒。JS 校准链路/元数据发布
// 据此把歌词时钟锚点回放到快照时刻（LXReanchorNowPlayingLyric），消除「快照
// 位置被钉在现在」造成的灵动岛/控制中心歌词恒定滞后（桥接往返 ~100-300ms）。
RCT_REMAP_METHOD(getPositionStamped, getStreamPositionStampedWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  __block double position = 0;
  __block double snapshotAt = 0;
  dispatch_sync(self.renderQueue, ^{
    position = [self currentPlaybackPositionLocked];
    snapshotAt = CACurrentMediaTime() * 1000.0;
  });
  resolve(@{ @"position": @(position), @"snapshotAt": @(snapshotAt) });
}

RCT_REMAP_METHOD(getBufferedPosition, getStreamBufferedPositionWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  __block double buffered = 0;
  dispatch_sync(self.renderQueue, ^{
    buffered = [self currentBufferedPositionLocked];
  });
  resolve(@(buffered));
}

RCT_REMAP_METHOD(getDuration, getStreamDurationWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  resolve(@(self.duration));
}

RCT_REMAP_METHOD(getState, getStreamStateWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  resolve(self.currentState ?: @"idle");
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition disposition))completionHandler {
  if (![self isCurrentStreamSession:session task:dataTask]) {
    completionHandler(NSURLSessionResponseCancel);
    return;
  }
  int64_t expectedContentLength = response.expectedContentLength;
  if (expectedContentLength <= 0 && [response isKindOfClass:[NSHTTPURLResponse class]]) {
    id contentLengthValue = [((NSHTTPURLResponse *)response) allHeaderFields][@"Content-Length"];
    if ([contentLengthValue isKindOfClass:[NSString class]]) expectedContentLength = [contentLengthValue longLongValue];
  }
  self.expectedContentLength = expectedContentLength > 0 ? expectedContentLength : -1;
  completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
  if (![self isCurrentStreamSession:session task:dataTask]) return;
  if (self.stopRequested || !data.length) return;
  [self.streamCondition lock];
  [self.streamData appendData:data];
  [self.streamCondition broadcast];
  [self.streamCondition unlock];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  if (![self isCurrentStreamSession:session task:task]) return;
  [self.streamCondition lock];
  if (error != nil && error.code != NSURLErrorCancelled) {
    self.streamError = error;
    [self emitErrorMessage:error.localizedDescription ?: @"FLAC stream download failed"];
  }
  self.downloadCompleted = YES;
  _streamFinished.store(true, std::memory_order_release);
  [self.streamCondition broadcast];
  [self.streamCondition unlock];
}

#if LX_HAS_LIBFLAC
- (FLAC__StreamDecoderReadStatus)readBytes:(FLAC__byte *)buffer bytes:(size_t *)bytes {
  [self.streamCondition lock];
  while (!self.stopRequested) {
    NSUInteger available = self.streamData.length > self.readOffset ? self.streamData.length - self.readOffset : 0;
    if (available > 0) {
      size_t requested = *bytes;
      size_t count = MIN(requested, available);
      memcpy(buffer, ((const FLAC__byte *)self.streamData.bytes) + self.readOffset, count);
      self.readOffset += count;
      *bytes = count;
      [self.streamCondition unlock];
      return FLAC__STREAM_DECODER_READ_STATUS_CONTINUE;
    }
    if (self.streamError != nil) {
      [self.streamCondition unlock];
      return FLAC__STREAM_DECODER_READ_STATUS_ABORT;
    }
    if (self.downloadCompleted) {
      *bytes = 0;
      [self.streamCondition unlock];
      return FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM;
    }
    [self.streamCondition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  }
  [self.streamCondition unlock];
  return FLAC__STREAM_DECODER_READ_STATUS_ABORT;
}

- (void)handleStreamInfo:(const FLAC__StreamMetadata_StreamInfo *)streamInfo {
  self.sampleRate = streamInfo->sample_rate;
  self.channels = streamInfo->channels > 0 ? (NSUInteger)streamInfo->channels : 1;
  // 解码侧按源声道数解；引擎图 / 环形缓冲固定立体声（多声道在写入前下混）
  self.outputChannels = 2;
  _visualizerAnalyzer.configureExclusive(self.sampleRate);
  _visualizerAnalyzer.resetExclusive();
  self.bitsPerSample = streamInfo->bits_per_sample;
  self.totalSamples = (int64_t)streamInfo->total_samples;
  self.duration = streamInfo->total_samples > 0 && streamInfo->sample_rate > 0
    ? (double)streamInfo->total_samples / streamInfo->sample_rate
    : 0;
  [self configureAudioGraphWithSampleRate:self.sampleRate channels:self.outputChannels bitsPerSample:self.bitsPerSample];
}

- (FLAC__StreamDecoderWriteStatus)handleFrame:(const FLAC__Frame *)frame buffer:(const FLAC__int32 * const[])decodedBuffer {
  if (self.streamError != nil) return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;

  const NSUInteger blockSize = frame->header.blocksize;
  const int64_t frameStart = self.decodedFramesCursor;
  const int64_t frameEnd = frameStart + (int64_t)blockSize;
  NSUInteger startOffset = 0;
  self.decodedFramesCursor = frameEnd;

  if (self.seekInProgress) {
    if (frameEnd <= self.seekTargetFrame) return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
    if (self.seekTargetFrame > frameStart) startOffset = (NSUInteger)(self.seekTargetFrame - frameStart);
    self.seekInProgress = NO;
  }

  [self waitForBufferCapacityIfNeeded];
  if (self.stopRequested || self.seekRequested) return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;

  [self schedulePCMBufferWithFrame:frame buffer:decodedBuffer startOffset:startOffset];
  return self.streamError == nil ? FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE : FLAC__STREAM_DECODER_WRITE_STATUS_ABORT;
}

- (void)handleDecoderErrorStatus:(FLAC__StreamDecoderErrorStatus)status {
  if (self.stopRequested) return;
  NSString *statusName = LXStreamingFlacDecoderErrorStatusName(status);
  dispatch_sync(self.renderQueue, ^{
    self.lastKnownPosition = [self currentPlaybackPositionLocked];
  });
  if (status == FLAC__STREAM_DECODER_ERROR_STATUS_LOST_SYNC) {
    if (self.totalSamples > 0 && self.decodedFramesCursor >= self.totalSamples) return;
    [self emitWarningMessage:[NSString stringWithFormat:@"FLAC decoder warning: %@ (%d)", statusName, status]
                        code:@(status)
                  statusName:statusName];
    return;
  }
  self.streamError = LXError(@"streaming_flac_decode", [NSString stringWithFormat:@"FLAC decoder error: %@ (%d)", statusName, status]);
  [self emitErrorMessage:self.streamError.localizedDescription];
  [self.streamCondition lock];
  [self.streamCondition broadcast];
  [self.streamCondition unlock];
}
#endif

@end

#if LX_HAS_LIBFLAC
static FLAC__StreamDecoderReadStatus LXStreamingFlacReadCallback(const FLAC__StreamDecoder *decoder, FLAC__byte buffer[], size_t *bytes, void *client_data) {
  return [(__bridge StreamingFlacPlayerModule *)client_data readBytes:buffer bytes:bytes];
}

static FLAC__StreamDecoderWriteStatus LXStreamingFlacWriteCallback(const FLAC__StreamDecoder *decoder, const FLAC__Frame *frame, const FLAC__int32 * const buffer[], void *client_data) {
  return [(__bridge StreamingFlacPlayerModule *)client_data handleFrame:frame buffer:buffer];
}

static void LXStreamingFlacMetadataCallback(const FLAC__StreamDecoder *decoder, const FLAC__StreamMetadata *metadata, void *client_data) {
  if (metadata->type != FLAC__METADATA_TYPE_STREAMINFO) return;
  [(__bridge StreamingFlacPlayerModule *)client_data handleStreamInfo:&metadata->data.stream_info];
}

static void LXStreamingFlacErrorCallback(const FLAC__StreamDecoder *decoder, FLAC__StreamDecoderErrorStatus status, void *client_data) {
  [(__bridge StreamingFlacPlayerModule *)client_data handleDecoderErrorStatus:status];
}

static NSString *LXStreamingFlacDecoderErrorStatusName(FLAC__StreamDecoderErrorStatus status) {
  if (status >= 0 && status <= FLAC__STREAM_DECODER_ERROR_STATUS_MISSING_FRAME) {
    const char *name = FLAC__StreamDecoderErrorStatusString[status];
    if (name != NULL) return [NSString stringWithUTF8String:name];
  }
  return [NSString stringWithFormat:@"UNKNOWN_%d", status];
}
#endif

@interface FilePickerModule : NSObject<RCTBridgeModule, UIDocumentPickerDelegate>
@property (nonatomic, copy) RCTPromiseResolveBlock pickerResolve;
@property (nonatomic, copy) RCTPromiseRejectBlock pickerReject;
@property (nonatomic, copy) NSString *targetPath;
@property (nonatomic, strong) UIDocumentPickerViewController *pickerController;
@property (nonatomic, assign) BOOL pickerPresenting;
@property (nonatomic, assign) BOOL pickerIsFolder;
// 分享面板（UIActivityViewController）的独立状态。不复用 picker 状态机，
// 避免与 UIDocumentPicker / 目录选择器的 busy 判断互相干扰。
@property (nonatomic, copy) RCTPromiseResolveBlock shareResolve;
@property (nonatomic, copy) RCTPromiseRejectBlock shareReject;
@property (nonatomic, strong) UIActivityViewController *shareController;
@end

@implementation FilePickerModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return YES;
}

- (void)resetPickerState {
  self.pickerResolve = nil;
  self.pickerReject = nil;
  self.targetPath = nil;
  self.pickerController = nil;
  self.pickerPresenting = NO;
  self.pickerIsFolder = NO;
}

- (void)rejectPickerWithCode:(NSString *)code message:(NSString *)message error:(NSError *)error {
  if (self.pickerReject != nil) self.pickerReject(code, message, error);
  [self resetPickerState];
}

RCT_REMAP_METHOD(openDocument, openDocument:(NSDictionary *)options resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self.pickerController != nil || self.pickerPresenting) {
      // 若旧 picker 已不在视图层级（例如之前 present 到了正在消失的 VC 上，delegate 永远不会回调），
      // 状态机会一直占住导致后续点击全部 busy。检测到这种 orphan picker 时强制清理并继续 present。
      BOOL isOrphan = self.pickerController != nil
        && self.pickerController.presentingViewController == nil
        && self.pickerController.view.window == nil
        && ![self.pickerController isBeingPresented];
      if (isOrphan || (self.pickerPresenting && self.pickerController == nil)) {
        if (self.pickerController != nil) {
          [self.pickerController dismissViewControllerAnimated:NO completion:^{ LXEnsureKeyWindow(); }];
        }
        [self resetPickerState];
      } else {
        reject(@"picker_busy", @"Another picker is already active", LXError(@"picker_busy", @"Another picker is already active"));
        return;
      }
    }

    self.pickerResolve = resolve;
    self.pickerReject = reject;
    self.targetPath = [options[@"toPath"] isKindOfClass:[NSString class]] ? options[@"toPath"] : @"";

    NSArray<NSString *> *documentTypes = LXDocumentTypesForExtensions(options[@"extTypes"]);
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:documentTypes inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    // FormSheet 不移除底层 VC 的 view（FullScreen 会移除），降低交互异常概率。
    // 真正导致“选完文件后整屏卡死、只能重启”的根因是：UIDocumentPicker 以独立进程运行，
    // 关闭后应用主窗口常常不再是 keyWindow / 交互未恢复。该问题已由 LXEnsureKeyWindow()
    // 在关闭完成的回调中修复，与 modalPresentationStyle 无关。
    picker.modalPresentationStyle = UIModalPresentationFormSheet;
    self.pickerPresenting = YES;
    // 不立即 present：JS 侧已在调起原生面板前卸载了底层 RN Modal，但 Modal 的原生视图
    // 释放存在时序（淡出动画 / 独立 window 移除 / keyWindow 切回主窗口），过早 present
    // 会让 picker 落到正在释放的 VC 上或被残留的 Modal window 遮挡，表现为“点了没反应”。
    // 这里轮询等待到底层 Modal 彻底消失后再 present，最多等待约 2s，超时则明确报错便于定位。
    [self presentDocumentPickerWhenReady:picker attempts:0];
  });
}

- (void)presentDocumentPickerWhenReady:(UIDocumentPickerViewController *)picker attempts:(NSInteger)attempts {
  if (attempts >= 40) {
    self.pickerPresenting = NO;
    [self rejectPickerWithCode:@"picker_present" message:@"Timed out waiting for previous modal to dismiss before showing file picker" error:LXError(@"picker_present", @"Timed out waiting for previous modal to dismiss before showing file picker")];
    return;
  }
  UIViewController *controller = LXTopViewController();
  // 仍需等待的情况：
  // ① 取不到 VC；② 顶层 VC 仍持有上一个 modal（RN Modal 以 present 方式挂载）；
  // ③ 顶层 VC 自身就是 RN Modal 的 RCTModalHostViewController（Modal 直接挂在主 window 上，
  //    LXAnotherRNModalWindowPresent 检测不到，会导致 picker 呈现到正在消失的 Modal VC 上）；
  // ④ 顶层 VC 正在 dismiss；⑤ 仍有 RCTModalHostViewController 的独立 window 残留。
  BOOL isRNModalVC = controller != nil && [NSStringFromClass([controller class]) isEqualToString:@"RCTModalHostViewController"];
  BOOL isBeingDismissed = controller != nil && controller.isBeingDismissed;
  if (controller == nil || controller.presentedViewController != nil || isRNModalVC || isBeingDismissed || LXAnotherRNModalWindowPresent()) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
      [self presentDocumentPickerWhenReady:picker attempts:attempts + 1];
    });
    return;
  }
  [controller presentViewController:picker animated:YES completion:^{
    self.pickerController = picker;
    self.pickerPresenting = NO;
  }];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
  [controller dismissViewControllerAnimated:YES completion:^{
    LXEnsureKeyWindow();
  }];
  [self rejectPickerWithCode:@"picker_cancelled" message:@"Document selection was cancelled" error:LXError(@"picker_cancelled", @"Document selection was cancelled")];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  NSURL *pickedURL = urls.firstObject;
  [controller dismissViewControllerAnimated:YES completion:^{
    LXEnsureKeyWindow();
  }];

  if (pickedURL == nil) {
    [self rejectPickerWithCode:@"picker_empty" message:@"No document was selected" error:LXError(@"picker_empty", @"No document was selected")];
    return;
  }

  // 目录选择模式：直接返回所选文件夹路径（不复制文件）。
  // 选择器已通过 directoryURL 限定在应用沙盒 Documents 内，所选目录恒可写，
  // 无需安全作用域书签（iOS 对沙盒外目录的持久写入才需要，已在 JS 层拒绝此类选择）。
  if (self.pickerIsFolder) {
    NSString *folderPath = [pickedURL.path stringByStandardizingPath];
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    result[@"path"] = folderPath;
    result[@"data"] = folderPath;
    if (self.pickerResolve != nil) self.pickerResolve(result);
    [self resetPickerState];
    return;
  }

  NSError *error = nil;
  BOOL startedAccessing = [pickedURL startAccessingSecurityScopedResource];
  NSString *targetPath = LXPrepareImportedFilePath(self.targetPath ?: @"", pickedURL, &error);
  if (targetPath == nil) {
    if (startedAccessing) [pickedURL stopAccessingSecurityScopedResource];
    [self rejectPickerWithCode:@"copy_target_failed" message:error.localizedDescription ?: @"Failed to prepare imported file path" error:error];
    return;
  }

  NSFileManager *fileManager = [NSFileManager defaultManager];
  [fileManager removeItemAtPath:targetPath error:nil];
  if (![fileManager copyItemAtURL:pickedURL toURL:[NSURL fileURLWithPath:targetPath] error:&error]) {
    if (startedAccessing) [pickedURL stopAccessingSecurityScopedResource];
    [self rejectPickerWithCode:@"copy_failed" message:error.localizedDescription ?: @"Failed to import selected file" error:error];
    return;
  }
  if (startedAccessing) [pickedURL stopAccessingSecurityScopedResource];

  NSDictionary *fileInfo = LXFileInfoFromPath(targetPath);
  NSMutableDictionary *result = fileInfo != nil ? [fileInfo mutableCopy] : [NSMutableDictionary dictionary];
  if (result == nil) result = [NSMutableDictionary dictionary];
  result[@"data"] = targetPath;
  if (self.pickerResolve != nil) self.pickerResolve(result);
  [self resetPickerState];
}

// 选择文件夹（系统原生目录选择器，用于"下载路径"等选目录场景）
RCT_REMAP_METHOD(selectFolder, selectFolderWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self.pickerController != nil || self.pickerPresenting) {
      reject(@"picker_busy", @"Another picker is already active", LXError(@"picker_busy", @"Another picker is already active"));
      return;
    }
    UIViewController *controller = LXTopViewController();
    if (controller == nil) {
      reject(@"picker_present", @"Unable to find a view controller to present folder picker", LXError(@"picker_present", @"Unable to find a view controller to present folder picker"));
      return;
    }

    self.pickerResolve = resolve;
    self.pickerReject = reject;
    self.pickerIsFolder = YES;

    // public.folder 在 UIDocumentPickerModeOpen 下用于选择目录。
    // 将初始目录限定在应用沙盒 Documents，用户在该范围内所选目录恒可写（无需安全作用域书签）。
    NSArray<NSString *> *documentTypes = @[@"public.folder"];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:documentTypes inMode:UIDocumentPickerModeOpen];
    picker.directoryURL = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    // 同 openDocument：FormSheet 不移除底层 view；关闭后的主窗口交互恢复由 LXEnsureKeyWindow() 负责
    picker.modalPresentationStyle = UIModalPresentationFormSheet;
    self.pickerPresenting = YES;
    [controller presentViewController:picker animated:YES completion:^{
      self.pickerController = picker;
      self.pickerPresenting = NO;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (self.pickerPresenting && self.pickerController == nil) {
        [self rejectPickerWithCode:@"picker_present" message:@"Folder picker did not finish presenting" error:LXError(@"picker_present", @"Folder picker did not finish presenting")];
      }
    });
  });
}

// 超时/失败时统一收敛 share 状态并 reject，避免状态卡死导致后续导出全部无响应。
- (void)finishShareSheetWithErrorCode:(NSString *)code message:(NSString *)message {
  RCTPromiseRejectBlock reject = self.shareReject;
  self.shareController = nil;
  self.shareResolve = nil;
  self.shareReject = nil;
  if (reject != nil) reject(code, message, LXError(code, message));
}

- (void)presentShareSheetWhenReady:(UIActivityViewController *)activityViewController attempts:(NSInteger)attempts {
  if (attempts >= 40) {
    [self finishShareSheetWithErrorCode:@"share_present" message:@"Timed out waiting for previous modal to dismiss before showing share sheet"];
    return;
  }
  UIViewController *controller = LXTopViewController();
  // 与 openDocument 同理，以下情况必须继续等待：
  // ① 取不到 VC；② 顶层 VC 仍持有上一个 modal；③ 顶层 VC 本身就是 RN Modal 的
  // RCTModalHostViewController；④ 顶层 VC 正在 dismiss；⑤ 仍有 Modal 独立 window 残留。
  BOOL isRNModalVC = controller != nil && [NSStringFromClass([controller class]) isEqualToString:@"RCTModalHostViewController"];
  BOOL isBeingDismissed = controller != nil && controller.isBeingDismissed;
  if (controller == nil || controller.presentedViewController != nil || isRNModalVC || isBeingDismissed || LXAnotherRNModalWindowPresent()) {
    // 本文件是 Objective-C++（.mm），C++ 模式下没有 typeof 关键字，因此这里与
    // presentDocumentPickerWhenReady 保持一致，直接捕获 self（延迟 50ms 即释放，无实际影响）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
      [self presentShareSheetWhenReady:activityViewController attempts:attempts + 1];
    });
    return;
  }
  if (UI_USER_INTERFACE_IDIOM() == UIUserInterfaceIdiomPad && controller.view != nil) {
    activityViewController.popoverPresentationController.sourceView = controller.view;
    activityViewController.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(controller.view.bounds), CGRectGetMaxY(controller.view.bounds), 0, 0);
    activityViewController.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionDown;
  }
  RCTPromiseResolveBlock resolve = self.shareResolve;
  self.shareResolve = nil;
  self.shareReject = nil;
  [controller presentViewController:activityViewController animated:YES completion:^{
    if (resolve != nil) resolve(nil);
  }];
}

// 系统分享面板（UIActivityViewController），用于"导出/保存"场景
RCT_REMAP_METHOD(shareFile, shareFile:(NSString *)filePath resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *targetPath = [filePath isKindOfClass:[NSString class]] ? [filePath stringByStandardizingPath] : @"";
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (!targetPath.length || ![fileManager fileExistsAtPath:targetPath]) {
      reject(@"file_not_found", @"File not found", LXError(@"file_not_found", @"File not found"));
      return;
    }
    // 面板已在展示：忽略重复请求，避免连点导出叠加多层面板。
    if (self.shareController != nil && self.shareController.presentingViewController != nil) {
      resolve(nil);
      return;
    }

    NSURL *fileURL = [NSURL fileURLWithPath:targetPath];
    UIActivityViewController *activityViewController = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
    // 分享面板关闭后恢复主窗口为 key 并重新开启交互（兜底，真正修复依赖 JS 侧先卸载 RN Modal）。
    // 同样避免 typeof：直接捕获 self，由下面的 self.shareController = nil 在面板关闭时打破引用环。
    activityViewController.completionWithItemsHandler = ^(UIActivityType __nullable activityType, BOOL completed, NSArray * __nullable returnedItems, NSError * __nullable activityError) {
      LXEnsureKeyWindow();
      self.shareController = nil;
    };
    self.shareController = activityViewController;
    self.shareResolve = resolve;
    self.shareReject = reject;
    // 导出入口（歌单 / 备份 / 音源菜单项）都由 RN Modal 承载，点击菜单项时 Modal 仍在
    // 关闭动画中，此时 LXTopViewController() 返回的是 RCTModalHostViewController，
    // 面板会被 present 到正在消失的 VC 上并随之销毁，表现为"点了导出没任何反应"。
    // 这里轮询等到底层 Modal 彻底消失后再 present，最多等待约 2s。
    [self presentShareSheetWhenReady:activityViewController attempts:0];
  });
}



@end

@interface UserApiModule : RCTEventEmitter<RCTBridgeModule>
@property (nonatomic, strong) JSContext *jsContext;
@property (nonatomic, strong) dispatch_queue_t scriptQueue;
@property (nonatomic, copy) NSString *scriptKey;
@property (nonatomic, assign) BOOL initSent;
@property (nonatomic, assign) BOOL hasListeners;
@property (nonatomic, strong) NSDictionary *scriptInfo;
@end

@implementation UserApiModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _scriptQueue = dispatch_queue_create("cn.toside.music.mobile.userapi", DISPATCH_QUEUE_SERIAL);
  }
  return self;
}

- (NSArray<NSString *> *)supportedEvents {
  return @[ @"api-action" ];
}

- (void)startObserving {
  self.hasListeners = YES;
}

- (void)stopObserving {
  self.hasListeners = NO;
}

- (void)emitLogWithType:(NSString *)type message:(NSString *)message {
  if (!self.hasListeners) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"api-action" body:@{
      @"action": @"log",
      @"type": type ?: @"log",
      @"log": message ?: @"",
    }];
  });
}

- (void)emitAction:(NSString *)action dataString:(NSString *)dataString errorMessage:(NSString *)errorMessage {
  if (!self.hasListeners) return;
  NSMutableDictionary *body = [NSMutableDictionary dictionaryWithObject:action forKey:@"action"];
  if (dataString != nil) body[@"data"] = dataString;
  if (errorMessage != nil) body[@"errorMessage"] = errorMessage;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"api-action" body:body];
  });
}

- (NSString *)loadPreloadScript {
  NSString *path = [[NSBundle mainBundle] pathForResource:@"user-api-preload" ofType:@"js"];
  if (!path.length) return nil;
  return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

- (void)emitInitFailed:(NSString *)message {
  NSDictionary *data = @{
    @"info": [NSNull null],
    @"status": @NO,
    @"errorMessage": message ?: @"Create JavaScript Env Failed",
  };
  [self emitAction:@"init" dataString:LXJSONString(data) errorMessage:(message ?: @"Create JavaScript Env Failed")];
  [self emitLogWithType:@"error" message:(message ?: @"Create JavaScript Env Failed")];
}

- (void)destroyContext {
  self.jsContext = nil;
  self.scriptKey = nil;
  self.initSent = NO;
  self.scriptInfo = nil;
}

- (void)callJSAction:(NSString *)action data:(id)data {
  if (self.jsContext == nil) return;
  JSValue *nativeCall = self.jsContext[@"__lx_native__"];
  if (nativeCall == nil || nativeCall.isUndefined) return;

  NSMutableArray *arguments = [NSMutableArray arrayWithObjects:self.scriptKey ?: @"", action ?: @"", nil];
  if (data != nil) {
    NSString *jsonString = [data isKindOfClass:[NSString class]] ? data : LXJSONString(data);
    if (jsonString != nil) [arguments addObject:jsonString];
  }
  [nativeCall callWithArguments:arguments];
}

- (BOOL)createJSEnv:(NSDictionary *)scriptInfo error:(NSString **)errorMessage {
  self.scriptKey = NSUUID.UUID.UUIDString;
  self.scriptInfo = scriptInfo;
  self.initSent = NO;
  JSContext *context = [[JSContext alloc] init];
  self.jsContext = context;

  __weak UserApiModule *weakSelf = self;
  __block NSString *lastException = nil;
  context.exceptionHandler = ^(JSContext *ctx, JSValue *exception) {
    ctx.exception = exception;
    lastException = exception.toString ?: @"Unknown JavaScript exception";
    [weakSelf emitLogWithType:@"error" message:[NSString stringWithFormat:@"Call script error: %@", lastException]];
  };

  context[@"globalThis"] = context.globalObject;
  context[@"window"] = context.globalObject;
  context[@"self"] = context.globalObject;
  context[@"global"] = context.globalObject;

  JSValue *console = [JSValue valueWithNewObjectInContext:context];
  console[@"log"] = ^{ [weakSelf emitLogWithType:@"log" message:LXJoinJSArguments([JSContext currentArguments])]; };
  console[@"info"] = ^{ [weakSelf emitLogWithType:@"info" message:LXJoinJSArguments([JSContext currentArguments])]; };
  console[@"warn"] = ^{ [weakSelf emitLogWithType:@"warn" message:LXJoinJSArguments([JSContext currentArguments])]; };
  console[@"error"] = ^{ [weakSelf emitLogWithType:@"error" message:LXJoinJSArguments([JSContext currentArguments])]; };
  context[@"console"] = console;

  context[@"__lx_native_call__"] = ^id(NSString *key, NSString *action, NSString *data) {
    if (![weakSelf.scriptKey isEqualToString:key]) return nil;
    if ([action isEqualToString:@"init"]) {
      if (weakSelf.initSent) return nil;
      weakSelf.initSent = YES;
    }
    [weakSelf emitAction:action dataString:data errorMessage:nil];
    return nil;
  };

  context[@"__lx_native_call__utils_str2b64"] = ^NSString *(NSString *input) {
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    return [data base64EncodedStringWithOptions:0];
  };

  context[@"__lx_native_call__utils_b642buf"] = ^NSString *(NSString *input) {
    NSData *data = [[NSData alloc] initWithBase64EncodedString:input options:NSDataBase64DecodingIgnoreUnknownCharacters] ?: [NSData data];
    NSMutableArray<NSNumber *> *result = [NSMutableArray arrayWithCapacity:data.length];
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    for (NSUInteger index = 0; index < data.length; index++) {
      [result addObject:@((NSInteger)bytes[index])];
    }
    return LXJSONString(result) ?: @"[]";
  };

  context[@"__lx_native_call__utils_str2md5"] = ^NSString *(NSString *input) {
    NSString *decoded = [input stringByRemovingPercentEncoding] ?: input ?: @"";
    NSData *data = [decoded dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hash = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (NSInteger i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
      [hash appendFormat:@"%02x", digest[i]];
    }
    return hash;
  };

  context[@"__lx_native_call__utils_aes_encrypt"] = ^NSString *(NSString *text, NSString *key, NSString *iv, NSString *mode) {
    return LXAES(text ?: @"", key ?: @"", iv ?: @"", mode ?: @"", kCCEncrypt, nil) ?: @"";
  };

  context[@"__lx_native_call__utils_rsa_encrypt"] = ^NSString *(NSString *text, NSString *key, NSString *padding) {
    return LXRSAEncrypt(text ?: @"", key ?: @"", padding ?: @"", nil) ?: @"";
  };

  context[@"__lx_native_call__set_timeout"] = ^id(NSNumber *identifier, NSNumber *timeout) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(timeout.doubleValue, 0) * NSEC_PER_MSEC)), weakSelf.scriptQueue, ^{
      [weakSelf callJSAction:@"__set_timeout__" data:identifier ?: @0];
    });
    return nil;
  };

  NSString *preloadScript = [self loadPreloadScript];
  if (!preloadScript.length) {
    if (errorMessage != NULL) *errorMessage = @"create JavaScript Env failed";
    return NO;
  }

  [context evaluateScript:preloadScript];
  if (lastException.length) {
    if (errorMessage != NULL) *errorMessage = lastException;
    return NO;
  }

  JSValue *setup = context[@"lx_setup"];
  [setup callWithArguments:@[
    self.scriptKey ?: @"",
    scriptInfo[@"id"] ?: @"",
    scriptInfo[@"name"] ?: @"Unknown",
    scriptInfo[@"description"] ?: @"",
    scriptInfo[@"version"] ?: @"",
    scriptInfo[@"author"] ?: @"",
    scriptInfo[@"homepage"] ?: @"",
    scriptInfo[@"script"] ?: @"",
  ]];
  if (lastException.length) {
    if (errorMessage != NULL) *errorMessage = lastException;
    return NO;
  }
  return YES;
}

RCT_EXPORT_METHOD(loadScript:(NSDictionary *)data) {
  dispatch_async(self.scriptQueue, ^{
    [self destroyContext];
    NSString *errorMessage = nil;
    if (![self createJSEnv:data error:&errorMessage]) {
      [self emitInitFailed:errorMessage];
      return;
    }

    __weak UserApiModule *weakSelf = self;
    __block NSString *lastException = nil;
    self.jsContext.exceptionHandler = ^(JSContext *ctx, JSValue *exception) {
      ctx.exception = exception;
      lastException = exception.toString ?: @"Unknown JavaScript exception";
      [weakSelf emitLogWithType:@"error" message:[NSString stringWithFormat:@"Call script error: %@", lastException]];
    };

    [self.jsContext evaluateScript:data[@"script"] ?: @""];
    if (lastException.length) {
      [weakSelf callJSAction:@"__run_error__" data:nil];
      if (!weakSelf.initSent) {
        weakSelf.initSent = YES;
        [weakSelf emitInitFailed:lastException];
      }
    }
  });
}

RCT_EXPORT_METHOD(sendAction:(NSString *)action info:(NSString *)info) {
  dispatch_async(self.scriptQueue, ^{
    if (self.jsContext == nil) return;
    [self callJSAction:action data:info];
  });
}

RCT_EXPORT_METHOD(destroy) {
  dispatch_async(self.scriptQueue, ^{
    [self destroyContext];
  });
}

@end

static NSString *LXMediaMetadataSidecarPath(NSString *filePath) {
  return [filePath stringByAppendingString:@".lxmeta.json"];
}

static NSString *LXMediaLyricSidecarPath(NSString *filePath) {
  NSString *basePath = [filePath stringByDeletingPathExtension];
  return [basePath stringByAppendingPathExtension:@"lrc"];
}

static NSString *LXMediaCoverSidecarPrefix(NSString *filePath) {
  return [filePath stringByAppendingString:@".lxcover"];
}

static NSString *LXAudioExtForPath(NSString *filePath) {
  NSString *ext = filePath.pathExtension.lowercaseString;
  if ([ext isEqualToString:@"flac"] ||
      [ext isEqualToString:@"ogg"] ||
      [ext isEqualToString:@"wav"] ||
      [ext isEqualToString:@"m4a"] ||
      [ext isEqualToString:@"aac"]) return ext;
  return @"mp3";
}

static NSDictionary *LXReadJSONFile(NSString *path) {
  NSData *data = [NSData dataWithContentsOfFile:path];
  if (!data.length) return @{};
  id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [result isKindOfClass:[NSDictionary class]] ? result : @{};
}

static BOOL LXWriteJSONFile(NSString *path, NSDictionary *json, NSError **error) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:json options:0 error:error];
  if (!data) return NO;
  return [data writeToFile:path options:NSDataWritingAtomic error:error];
}

static NSArray<AVMetadataItem *> *LXAllMetadataItems(AVAsset *asset) {
  NSMutableArray<AVMetadataItem *> *items = [NSMutableArray array];
  [items addObjectsFromArray:asset.commonMetadata];
  for (NSString *format in asset.availableMetadataFormats) {
    [items addObjectsFromArray:[asset metadataForFormat:format]];
  }
  return items;
}

static NSString *LXMetadataStringValue(id value) {
  if ([value isKindOfClass:[NSString class]]) return value;
  if ([value isKindOfClass:[NSNumber class]]) return ((NSNumber *)value).stringValue;
  return @"";
}

static NSString *LXFindMetadataString(AVAsset *asset, NSArray<NSString *> *commonKeys, NSArray<NSString *> *identifierKeywords) {
  NSArray<AVMetadataItem *> *items = LXAllMetadataItems(asset);
  for (AVMetadataItem *item in items) {
    NSString *commonKey = item.commonKey.lowercaseString ?: @"";
    NSString *identifier = item.identifier.lowercaseString ?: @"";
    BOOL matched = [commonKeys containsObject:commonKey];
    if (!matched) {
      for (NSString *keyword in identifierKeywords) {
        if ([identifier containsString:keyword]) {
          matched = YES;
          break;
        }
      }
    }
    if (!matched) continue;
    NSString *stringValue = item.stringValue ?: LXMetadataStringValue(item.value);
    if (stringValue.length) return stringValue;
  }
  return @"";
}

static NSData *LXFindArtworkData(AVAsset *asset) {
  NSArray<AVMetadataItem *> *items = LXAllMetadataItems(asset);
  for (AVMetadataItem *item in items) {
    NSString *commonKey = item.commonKey.lowercaseString ?: @"";
    NSString *identifier = item.identifier.lowercaseString ?: @"";
    if (![commonKey isEqualToString:@"artwork"] &&
        ![identifier containsString:@"artwork"] &&
        ![identifier containsString:@"covr"] &&
        ![identifier containsString:@"apic"]) continue;

    if (item.dataValue.length) return item.dataValue;
    if ([item.value isKindOfClass:[NSData class]]) return (NSData *)item.value;
    if ([item.value isKindOfClass:[NSDictionary class]]) {
      id data = ((NSDictionary *)item.value)[@"data"];
      if ([data isKindOfClass:[NSData class]]) return data;
    }
  }
  return nil;
}

static NSString *LXImageExtensionForData(NSData *data) {
  if (data.length >= 8) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) return @"png";
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) return @"jpg";
    if (bytes[0] == 'G' && bytes[1] == 'I' && bytes[2] == 'F') return @"gif";
  }
  return @"jpg";
}

static NSString *LXFindCoverSidecarPath(NSString *filePath) {
  NSString *directory = [filePath stringByDeletingLastPathComponent];
  NSString *prefix = [[filePath.lastPathComponent stringByAppendingString:@".lxcover."] lowercaseString];
  NSArray<NSString *> *contents = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil] ?: @[];
  for (NSString *name in contents) {
    if ([name.lowercaseString hasPrefix:prefix]) {
      return [directory stringByAppendingPathComponent:name];
    }
  }
  return nil;
}

static void LXRemoveCoverSidecars(NSString *filePath) {
  NSString *directory = [filePath stringByDeletingLastPathComponent];
  NSString *prefix = [[filePath.lastPathComponent stringByAppendingString:@".lxcover."] lowercaseString];
  NSArray<NSString *> *contents = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil] ?: @[];
  for (NSString *name in contents) {
    if ([name.lowercaseString hasPrefix:prefix]) {
      NSString *target = [directory stringByAppendingPathComponent:name];
      [[NSFileManager defaultManager] removeItemAtPath:target error:nil];
    }
  }
}

#include "LXEmbeddedMetadataHelpers.mm"

@interface LocalMediaMetadata : NSObject<RCTBridgeModule>
@end

@implementation LocalMediaMetadata

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

RCT_REMAP_METHOD(readMetadata, readMetadata:(NSString *)filePath resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSURL *fileURL = [NSURL fileURLWithPath:filePath];
  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:fileURL options:nil];
  NSDictionary *sidecar = LXReadJSONFile(LXMediaMetadataSidecarPath(filePath));
  NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:filePath error:nil] ?: @{};

  // 优先读取音频文件内部已嵌入的元数据；内部没有时再用旧版 sidecar 兜底。
  NSString *title = LXFindMetadataString(asset, @[ @"title" ], @[ @"title" ]);
  if (!title.length) title = [sidecar[@"name"] isKindOfClass:[NSString class]] ? sidecar[@"name"] : nil;
  if (!title.length) title = fileURL.URLByDeletingPathExtension.lastPathComponent ?: fileURL.lastPathComponent ?: @"";

  NSString *artist = LXFindMetadataString(asset, @[ @"artist", @"creator" ], @[ @"artist", @"author", @"performer" ]);
  if (!artist.length) artist = [sidecar[@"singer"] isKindOfClass:[NSString class]] ? sidecar[@"singer"] : nil;
  if (!artist.length) artist = @"";

  NSString *albumName = LXFindMetadataString(asset, @[ @"albumname" ], @[ @"album" ]);
  if (!albumName.length) albumName = [sidecar[@"albumName"] isKindOfClass:[NSString class]] ? sidecar[@"albumName"] : nil;
  if (!albumName.length) albumName = @"";

  AVAssetTrack *audioTrack = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
  NSInteger bitrate = audioTrack != nil ? (NSInteger)llround(audioTrack.estimatedDataRate / 1000.0) : 0;
  Float64 duration = CMTimeGetSeconds(asset.duration);
  if (!isfinite(duration) || duration < 0) duration = 0;

  NSString *ext = LXAudioExtForPath(filePath);
  resolve(@{
    @"type": ext,
    @"bitrate": @(bitrate).stringValue ?: @"0",
    @"interval": @((NSInteger)llround(duration)),
    @"size": attributes[NSFileSize] ?: @0,
    @"ext": ext,
    @"albumName": albumName,
    @"singer": artist,
    @"name": title,
  });
}

RCT_REMAP_METHOD(writeMetadata, writeMetadata:(NSString *)filePath metadata:(NSDictionary *)metadata overwrite:(BOOL)isOverwrite resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  // iOS：把标签直接写入音频文件内部（MP3/FLAC），不再生成 .lxmeta.json 伴生文件。
  // 对于不支持的格式（如 m4a）仍回退到 sidecar。
  LXWriteEmbeddedMetadataAsync(filePath, metadata, nil, nil, @"write_metadata_failed", resolve, reject);
}

RCT_REMAP_METHOD(readPic, readPic:(NSString *)filePath targetPath:(NSString *)targetPath resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSData *coverData = nil;
  NSString *ext = @"jpg";
  // 1. 优先读取音频文件内部嵌入的封面
  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:filePath] options:nil];
  coverData = LXFindArtworkData(asset);
  if (coverData.length) ext = LXImageExtensionForData(coverData);
#if LX_HAS_LIBFLAC
  if (!coverData.length && [filePath.pathExtension.lowercaseString isEqualToString:@"flac"]) {
    coverData = LXReadFLACPicture(filePath, &ext);
  }
#endif
  // 2. 没有内嵌封面时回退到旧版 sidecar 封面
  if (!coverData.length) {
    NSString *sidecarCoverPath = LXFindCoverSidecarPath(filePath);
    if (sidecarCoverPath.length) {
      coverData = [NSData dataWithContentsOfFile:sidecarCoverPath];
      ext = sidecarCoverPath.pathExtension.length ? sidecarCoverPath.pathExtension.lowercaseString : @"jpg";
    }
  }

  if (!coverData.length) {
    reject(@"read_pic_failed", @"No picture metadata found", nil);
    return;
  }

  NSError *error = nil;
  [[NSFileManager defaultManager] createDirectoryAtPath:targetPath withIntermediateDirectories:YES attributes:nil error:&error];
  if (error != nil) {
    reject(@"read_pic_failed", error.localizedDescription ?: @"Failed to create picture cache directory", error);
    return;
  }

  NSString *targetFilePath = [targetPath stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", LXSHA1(filePath), ext]];
  if (![coverData writeToFile:targetFilePath options:NSDataWritingAtomic error:&error]) {
    reject(@"read_pic_failed", error.localizedDescription ?: @"Failed to save picture", error);
    return;
  }

  resolve(targetFilePath);
}

RCT_REMAP_METHOD(writePic, writePic:(NSString *)filePath picPath:(NSString *)picPath resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  // iOS：把封面直接嵌入音频文件（MP3/FLAC），不生成 .lxcover 伴生文件。
  LXWriteEmbeddedMetadataAsync(filePath, @{}, picPath, nil, @"write_pic_failed", resolve, reject);
}

RCT_REMAP_METHOD(readLyric, readLyric:(NSString *)filePath isReadLrcFile:(BOOL)isReadLrcFile resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  if (isReadLrcFile) {
    NSString *lrcPath = LXMediaLyricSidecarPath(filePath);
    if ([[NSFileManager defaultManager] fileExistsAtPath:lrcPath]) {
      NSString *lyric = [NSString stringWithContentsOfFile:lrcPath encoding:NSUTF8StringEncoding error:nil];
      resolve(lyric ?: @"");
      return;
    }
  }

  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:filePath] options:nil];
  NSString *lyric = LXFindMetadataString(asset, @[], @[ @"lyric", @"lyrics", @"uslt" ]);
#if LX_HAS_LIBFLAC
  if (!lyric.length && [filePath.pathExtension.lowercaseString isEqualToString:@"flac"]) {
    lyric = LXReadFLACLyric(filePath) ?: @"";
  }
#endif
  resolve(lyric ?: @"");
}

RCT_REMAP_METHOD(writeLyric, writeLyric:(NSString *)filePath lyric:(NSString *)lyric resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  // iOS：把歌词直接嵌入音频文件（MP3/FLAC），不生成 .lrc 伴生文件。
  LXWriteEmbeddedMetadataAsync(filePath, @{}, nil, lyric, @"write_lyric_failed", resolve, reject);
}

@end

@interface CacheModule : NSObject<RCTBridgeModule>
@end

@implementation CacheModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

RCT_REMAP_METHOD(getAppCacheSize, getAppCacheSizeWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    unsigned long long total = 0;
    for (NSString *path in LXCacheDirectories()) {
      total += LXDirectorySize(path);
    }
    resolve(@((double)total));
  });
}

RCT_REMAP_METHOD(clearAppCache, clearAppCacheWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    NSError *error = nil;
    for (NSString *path in LXCacheDirectories()) {
      if (!LXClearDirectoryContents(path, &error)) {
        reject(@"clear_cache_failed", error.localizedDescription ?: @"Failed to clear app cache", error);
        return;
      }
    }
    [[NSURLCache sharedURLCache] removeAllCachedResponses];
    resolve(nil);
  });
}

// 按缓存大小上限对全部应用缓存（Caches + Tmp，排除 TrackPlayer 原生缓存目录）做
// LRU 清理。iOS 上 RNTP 的 maxCacheSize 不生效，getAppCacheSize/clearAppCache 跳过
// TrackPlayer（见 LXShouldSkipManagedCacheEntry），这里保持一致：只清理应用自身可
// 管理的缓存（云盘播放缓存、FastImage 封面缓存、URLCache、临时文件等），按最后
// 修改时间最旧优先删除，直到总大小 <= limitBytes。limitBytes <= 0 表示不限制。
RCT_REMAP_METHOD(enforceCacheLimit, enforceCacheLimitWithLimitBytes:(nonnull NSNumber *)limitBytes
                          resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  long long limit = [limitBytes longLongValue];
  if (limit <= 0) { resolve(@(0)); return; }

  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSString *dir in LXCacheDirectories()) {
      NSDirectoryEnumerator *enumerator = [fileManager enumeratorAtPath:dir];
      for (NSString *itemPath in enumerator) {
        // 与 getAppCacheSize 一致：跳过 TrackPlayer 原生缓存目录
        if (LXShouldSkipManagedCacheEntry(itemPath)) { [enumerator skipDescendants]; continue; }
        NSString *fullPath = [dir stringByAppendingPathComponent:itemPath];
        NSDictionary *attrs = [fileManager attributesOfItemAtPath:fullPath error:nil];
        if (!attrs || [attrs[NSFileType] isEqualToString:NSFileTypeDirectory]) continue;
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        NSDate *modDate = attrs[NSFileModificationDate];
        long long mtime = modDate ? (long long)([modDate timeIntervalSince1970] * 1000) : 0;
        [files addObject:@{@"path": fullPath, @"size": @(size), @"mtime": @(mtime)}];
        total += size;
      }
    }
    if (total <= (unsigned long long)limit) { resolve(@(0)); return; }

    // 最旧在前，优先删除最久未使用的缓存文件
    NSArray *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
      return [a[@"mtime"] compare:b[@"mtime"]];
    }];

    unsigned long long freed = 0;
    for (NSDictionary *f in sorted) {
      if (total <= (unsigned long long)limit) break;
      NSString *path = f[@"path"];
      unsigned long long size = [f[@"size"] unsignedLongLongValue];
      if ([fileManager removeItemAtPath:path error:nil]) {
        total -= size;
        freed += size;
      }
    }
    resolve(@(freed));
  });
}

@end

// 【第 310 轮】整首预加载缓存：原生渐进下载 + 本机只读流式服务。
// 最后 10 秒预取下一首并整曲下载到 Caches/preload_music/<token>.<ext>（NSURLSessionDataTask
// 边下边写盘——RNFS 的 downloadTask 是下完才落盘，读不到半截文件）；
// 下一首起播时若还没下完，把「已下载前缀 + 正在增长的文件」经 127.0.0.1:<随机端口> 的
// 只读 HTTP（支持 Range）交给播放器（AVPlayer / 原生 FLAC 流都按普通 http 流读取）：
// 已缓存的部分直接复用、不再从远程重下开头，边播边下，缓冲进度条 = 已下载进度；
// 手动切歌 / 清缓存调 cancel / cancelAll 取消下载并让等待中的连接退出。
@interface LXPreloadServerEntry : NSObject
@property (nonatomic, copy) NSString *token;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *mimeType;
@property (nonatomic, strong) NSCondition *condition;
@property (nonatomic, strong) NSFileHandle *fileHandle;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (atomic, assign) long long contentLength;
@property (atomic, assign) long long bytesWritten;
@property (atomic, assign) NSInteger statusCode;
@property (atomic, assign) BOOL finished;
@property (atomic, assign) BOOL cancelled;
@end

@implementation LXPreloadServerEntry
- (instancetype)init {
  if ((self = [super init])) {
    _condition = [[NSCondition alloc] init];
    _contentLength = -1;
  }
  return self;
}
@end

static NSString *LXPreloadMimeType(NSString *ext) {
  NSString *lower = ext.lowercaseString;
  if ([lower isEqualToString:@"mp3"]) return @"audio/mpeg";
  if ([lower isEqualToString:@"flac"]) return @"audio/flac";
  if ([lower isEqualToString:@"m4a"] || [lower isEqualToString:@"m4b"]) return @"audio/mp4";
  if ([lower isEqualToString:@"aac"]) return @"audio/aac";
  if ([lower isEqualToString:@"ogg"] || [lower isEqualToString:@"opus"]) return @"audio/ogg";
  if ([lower isEqualToString:@"wav"]) return @"audio/wav";
  if ([lower isEqualToString:@"ape"]) return @"audio/x-ape";
  if ([lower isEqualToString:@"wma"]) return @"audio/x-ms-wma";
  return @"application/octet-stream";
}

static BOOL LXPreloadSendAll(int fd, const void *buf, size_t len) {
  const uint8_t *ptr = (const uint8_t *)buf;
  size_t sent = 0;
  while (sent < len) {
    ssize_t n = send(fd, ptr + sent, len - sent, 0);
    if (n <= 0) {
      if (n < 0 && errno == EINTR) continue;
      return NO;
    }
    sent += (size_t)n;
  }
  return YES;
}

@interface LXPreloadServer : NSObject<NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableDictionary<NSString *, LXPreloadServerEntry *> *entries;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *taskTokens;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, assign) int listenFd;
@property (nonatomic, assign) int port;
@property (nonatomic, copy) void (^eventHandler)(NSString *token, NSString *type, NSInteger statusCode, long long bytesWritten, NSString *message);
+ (instancetype)shared;
- (int)ensureServer;
- (LXPreloadServerEntry *)entryForToken:(NSString *)token;
- (void)startDownload:(NSString *)token url:(NSString *)url path:(NSString *)path ext:(NSString *)ext;
- (void)cancelToken:(NSString *)token;
- (void)cancelAll;
@end

@interface LXPreloadServer ()
- (void)acceptLoop:(int)listenFd;
- (void)handleClient:(int)clientFd;
- (NSString *)tokenForTask:(NSURLSessionTask *)task;
- (void)finishEntry:(LXPreloadServerEntry *)entry ok:(BOOL)ok statusCode:(NSInteger)statusCode message:(NSString *)message;
- (void)emitEvent:(NSString *)token type:(NSString *)type statusCode:(NSInteger)statusCode bytesWritten:(long long)bytesWritten message:(NSString *)message;
@end

@implementation LXPreloadServer

+ (instancetype)shared {
  static LXPreloadServer *shared = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    shared = [[LXPreloadServer alloc] init];
  });
  return shared;
}

- (instancetype)init {
  if ((self = [super init])) {
    _entries = [NSMutableDictionary dictionary];
    _taskTokens = [NSMutableDictionary dictionary];
    _lock = [[NSLock alloc] init];
    _listenFd = -1;
    _port = 0;
  }
  return self;
}

- (int)ensureServer {
  @synchronized (self) {
    if (self.listenFd >= 0) return self.port;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = 0;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(fd); return 0; }
    if (listen(fd, 16) != 0) { close(fd); return 0; }
    socklen_t addrLen = sizeof(addr);
    if (getsockname(fd, (struct sockaddr *)&addr, &addrLen) != 0) { close(fd); return 0; }
    self.listenFd = fd;
    self.port = (int)ntohs(addr.sin_port);
    __weak LXPreloadServer *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      [weakSelf acceptLoop:fd];
    });
    return self.port;
  }
}

- (void)acceptLoop:(int)listenFd {
  while (self.listenFd == listenFd) {
    struct sockaddr_in clientAddr;
    socklen_t clientLen = sizeof(clientAddr);
    int clientFd = accept(listenFd, (struct sockaddr *)&clientAddr, &clientLen);
    if (clientFd < 0) {
      if (errno == EINTR) continue;
      break;
    }
    int one = 1;
    setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    __weak LXPreloadServer *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
      [weakSelf handleClient:clientFd];
    });
  }
}

- (LXPreloadServerEntry *)entryForToken:(NSString *)token {
  if (!token.length) return nil;
  [self.lock lock];
  LXPreloadServerEntry *entry = self.entries[token];
  [self.lock unlock];
  return entry;
}

- (NSString *)tokenForTask:(NSURLSessionTask *)task {
  [self.lock lock];
  NSString *token = self.taskTokens[@(task.taskIdentifier)];
  [self.lock unlock];
  return token;
}

- (void)handleClient:(int)clientFd {
  NSMutableData *requestData = [NSMutableData data];
  char buf[1024];
  while (requestData.length < 16384) {
    ssize_t n = recv(clientFd, buf, sizeof(buf), 0);
    if (n <= 0) break;
    [requestData appendBytes:buf length:(NSUInteger)n];
    NSString *text = [[NSString alloc] initWithData:requestData encoding:NSISOLatin1StringEncoding];
    if (text && [text rangeOfString:@"\r\n\r\n"].location != NSNotFound) break;
  }
  NSString *request = [[NSString alloc] initWithData:requestData encoding:NSISOLatin1StringEncoding];
  if (request.length == 0) {
    close(clientFd);
    return;
  }
  NSArray<NSString *> *lines = [request componentsSeparatedByString:@"\r\n"];
  NSArray<NSString *> *parts = [(lines.firstObject ?: @"") componentsSeparatedByString:@" "];
  NSString *method = parts.count > 0 ? parts[0] : @"";
  NSString *target = parts.count > 1 ? parts[1] : @"";
  if (![method isEqualToString:@"GET"] && ![method isEqualToString:@"HEAD"]) {
    const char *resp = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    LXPreloadSendAll(clientFd, resp, strlen(resp));
    close(clientFd);
    return;
  }
  NSString *prefix = @"/preload/";
  NSString *token = nil;
  if ([target hasPrefix:prefix]) {
    NSString *rest = [target substringFromIndex:prefix.length];
    NSRange queryRange = [rest rangeOfString:@"?"];
    if (queryRange.location != NSNotFound) rest = [rest substringToIndex:queryRange.location];
    NSRange dotRange = [rest rangeOfString:@"." options:NSBackwardsSearch];
    token = dotRange.location != NSNotFound ? [rest substringToIndex:dotRange.location] : rest;
  }
  LXPreloadServerEntry *entry = [self entryForToken:token];
  if (!entry) {
    const char *resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    LXPreloadSendAll(clientFd, resp, strlen(resp));
    close(clientFd);
    return;
  }
  long long rangeStart = -1;
  long long rangeEnd = -1;
  BOOL hasRange = NO;
  for (NSString *line in lines) {
    if (![line.lowercaseString hasPrefix:@"range:"]) continue;
    NSString *value = [[line substringFromIndex:6] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (![value.lowercaseString hasPrefix:@"bytes="]) break;
    NSString *spec = [value substringFromIndex:6];
    NSRange dashRange = [spec rangeOfString:@"-"];
    if (dashRange.location == NSNotFound) break;
    NSString *startStr = [spec substringToIndex:dashRange.location];
    NSString *endStr = [spec substringFromIndex:dashRange.location + 1];
    if (startStr.length) rangeStart = startStr.longLongValue;
    if (endStr.length) rangeEnd = endStr.longLongValue;
    if (rangeStart < 0) rangeStart = 0;
    hasRange = YES;
    break;
  }
  // 等下载响应头（contentLength）就绪：最多等 3s
  [entry.condition lock];
  NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
  while (entry.contentLength <= 0 && !entry.finished && !entry.cancelled && deadline.timeIntervalSinceNow > 0) {
    [entry.condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
  }
  long long total = entry.contentLength;
  BOOL cancelled = entry.cancelled;
  [entry.condition unlock];
  if (cancelled) {
    close(clientFd);
    return;
  }
  long long start = rangeStart > 0 ? rangeStart : 0;
  long long end = -1;
  if (total > 0) {
    end = total - 1;
    if (rangeEnd >= 0 && rangeEnd < end) end = rangeEnd;
  } else if (rangeEnd >= 0) {
    end = rangeEnd;
  }
  if (total > 0 && start >= total) {
    char resp[256];
    snprintf(resp, sizeof(resp), "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */%lld\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", total);
    LXPreloadSendAll(clientFd, resp, strlen(resp));
    close(clientFd);
    return;
  }
  NSString *mime = entry.mimeType.length ? entry.mimeType : @"application/octet-stream";
  NSMutableString *header = [NSMutableString string];
  if (total > 0) {
    long long contentLength = end >= start ? (end - start + 1) : 0;
    if (hasRange) {
      [header appendFormat:@"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes %lld-%lld/%lld\r\n", start, end, total];
    } else {
      [header appendString:@"HTTP/1.1 200 OK\r\n"];
    }
    [header appendFormat:@"Content-Type: %@\r\nAccept-Ranges: bytes\r\nContent-Length: %lld\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", mime, contentLength];
  } else {
    [header appendFormat:@"HTTP/1.1 200 OK\r\nContent-Type: %@\r\nAccept-Ranges: bytes\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", mime];
  }
  NSData *headerData = [header dataUsingEncoding:NSISOLatin1StringEncoding];
  if (!LXPreloadSendAll(clientFd, headerData.bytes, headerData.length) || [method isEqualToString:@"HEAD"]) {
    close(clientFd);
    return;
  }
  long long toSend = -1;
  if (total > 0) toSend = end >= start ? (end - start + 1) : 0;
  long long sent = 0;
  int fileFd = -1;
  BOOL failed = NO;
  while (!failed && !entry.cancelled) {
    if (fileFd < 0 && entry.path.length) fileFd = open(entry.path.fileSystemRepresentation, O_RDONLY);
    long long available = 0;
    if (fileFd >= 0) {
      struct stat st;
      if (fstat(fileFd, &st) == 0) available = (long long)st.st_size;
    }
    while (available > start + sent && (toSend < 0 || sent < toSend)) {
      long long want = available - (start + sent);
      if (want > 32 * 1024) want = 32 * 1024;
      if (toSend >= 0 && sent + want > toSend) want = toSend - sent;
      uint8_t chunk[32 * 1024];
      ssize_t r = pread(fileFd, chunk, (size_t)want, (off_t)(start + sent));
      if (r <= 0) break;
      if (!LXPreloadSendAll(clientFd, chunk, (size_t)r)) { failed = YES; break; }
      sent += r;
    }
    if (failed) break;
    if (toSend >= 0 && sent >= toSend) break;
    if (entry.finished) {
      if (fileFd < 0) break;
      struct stat st;
      if (fstat(fileFd, &st) != 0 || start + sent >= (long long)st.st_size) break;
    }
    [entry.condition lock];
    if (!entry.cancelled && !entry.finished) {
      [entry.condition waitUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.15]];
    }
    [entry.condition unlock];
  }
  if (fileFd >= 0) close(fileFd);
  close(clientFd);
}

- (void)startDownload:(NSString *)token url:(NSString *)url path:(NSString *)path ext:(NSString *)ext {
  if (!token.length || !url.length || !path.length) return;
  [self cancelToken:token];
  LXPreloadServerEntry *entry = [[LXPreloadServerEntry alloc] init];
  entry.token = token;
  entry.path = path;
  entry.mimeType = LXPreloadMimeType(ext);
  NSURL *target = [NSURL URLWithString:url];
  if (!target) {
    [self emitEvent:token type:@"error" statusCode:0 bytesWritten:0 message:@"bad url"];
    return;
  }
  [self.lock lock];
  self.entries[token] = entry;
  [self.lock unlock];
  [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
  if (!self.session) {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    config.HTTPMaximumConnectionsPerHost = 4;
    config.timeoutIntervalForRequest = 30;
    self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
  }
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:target];
  request.timeoutInterval = 30;
  [request setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile" forHTTPHeaderField:@"User-Agent"];
  NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request];
  entry.task = task;
  [self.lock lock];
  self.taskTokens[@(task.taskIdentifier)] = token;
  [self.lock unlock];
  [task resume];
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
  NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
  NSString *token = [self tokenForTask:dataTask];
  LXPreloadServerEntry *entry = [self entryForToken:token];
  if (!entry || entry.cancelled) {
    completionHandler(NSURLSessionResponseCancel);
    return;
  }
  [entry.condition lock];
  entry.statusCode = status;
  if (response.expectedContentLength > 0) entry.contentLength = (long long)response.expectedContentLength;
  [entry.condition broadcast];
  [entry.condition unlock];
  if (status < 200 || status >= 300) {
    completionHandler(NSURLSessionResponseCancel);
    [self finishEntry:entry ok:NO statusCode:status message:[NSString stringWithFormat:@"http %ld", (long)status]];
    return;
  }
  entry.fileHandle = [NSFileHandle fileHandleForWritingAtPath:entry.path];
  if (!entry.fileHandle) {
    completionHandler(NSURLSessionResponseCancel);
    [self finishEntry:entry ok:NO statusCode:status message:@"open file failed"];
    return;
  }
  @try { [entry.fileHandle truncateFileAtOffset:0]; } @catch (NSException *e) { (void)e; }
  completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
  NSString *token = [self tokenForTask:dataTask];
  LXPreloadServerEntry *entry = [self entryForToken:token];
  if (!entry || entry.cancelled || !entry.fileHandle) return;
  @try {
    [entry.fileHandle writeData:data];
  } @catch (NSException *e) {
    (void)e;
    return;
  }
  [entry.condition lock];
  entry.bytesWritten += (long long)data.length;
  [entry.condition broadcast];
  [entry.condition unlock];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  NSString *token = [self tokenForTask:task];
  if (!token.length) return;
  [self.lock lock];
  [self.taskTokens removeObjectForKey:@(task.taskIdentifier)];
  [self.lock unlock];
  LXPreloadServerEntry *entry = [self entryForToken:token];
  if (!entry) return;
  [entry.fileHandle closeFile];
  entry.fileHandle = nil;
  if (entry.cancelled) return;
  if (error) {
    [self finishEntry:entry ok:NO statusCode:entry.statusCode message:error.localizedDescription ?: @"download error"];
    return;
  }
  BOOL ok = entry.statusCode >= 200 && entry.statusCode < 300 && entry.bytesWritten > 0;
  [self finishEntry:entry ok:ok statusCode:entry.statusCode message:ok ? @"" : @"empty or bad status"];
}

- (void)finishEntry:(LXPreloadServerEntry *)entry ok:(BOOL)ok statusCode:(NSInteger)statusCode message:(NSString *)message {
  [entry.condition lock];
  entry.finished = YES;
  if (!ok) entry.cancelled = YES;
  [entry.condition broadcast];
  [entry.condition unlock];
  if (!ok) {
    [self.lock lock];
    if (self.entries[entry.token] == entry) [self.entries removeObjectForKey:entry.token];
    [self.lock unlock];
  }
  [self emitEvent:entry.token type:ok ? @"done" : @"error" statusCode:statusCode bytesWritten:entry.bytesWritten message:message ?: @""];
}

- (void)emitEvent:(NSString *)token type:(NSString *)type statusCode:(NSInteger)statusCode bytesWritten:(long long)bytesWritten message:(NSString *)message {
  void (^handler)(NSString *, NSString *, NSInteger, long long, NSString *) = self.eventHandler;
  if (!handler) return;
  handler(token ?: @"", type ?: @"", statusCode, bytesWritten, message ?: @"");
}

- (void)cancelToken:(NSString *)token {
  if (!token.length) return;
  [self.lock lock];
  LXPreloadServerEntry *entry = self.entries[token];
  [self.entries removeObjectForKey:token];
  if (entry && entry.task) [self.taskTokens removeObjectForKey:@(entry.task.taskIdentifier)];
  [self.lock unlock];
  if (!entry) return;
  [entry.condition lock];
  entry.cancelled = YES;
  entry.finished = YES;
  [entry.condition broadcast];
  [entry.condition unlock];
  [entry.task cancel];
}

- (void)cancelAll {
  [self.lock lock];
  NSArray<NSString *> *tokens = self.entries.allKeys;
  [self.lock unlock];
  for (NSString *token in tokens) {
    [self cancelToken:token];
  }
}

@end

@interface LXPreloadServerModule : RCTEventEmitter<RCTBridgeModule>
@property (nonatomic, assign) BOOL hasListeners;
@end

@implementation LXPreloadServerModule

RCT_EXPORT_MODULE(LXPreloadServer);

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

- (instancetype)init {
  if ((self = [super init])) {
    __weak LXPreloadServerModule *weakSelf = self;
    [LXPreloadServer shared].eventHandler = ^(NSString *token, NSString *type, NSInteger statusCode, long long bytesWritten, NSString *message) {
      LXPreloadServerModule *module = weakSelf;
      if (module == nil || !module.hasListeners) return;
      dispatch_async(dispatch_get_main_queue(), ^{
        [module sendEventWithName:@"LXPreloadDownload" body:@{
          @"token": token ?: @"",
          @"type": type ?: @"",
          @"statusCode": @(statusCode),
          @"bytesWritten": @(bytesWritten),
          @"message": message ?: @"",
        }];
      });
    };
  }
  return self;
}

- (NSArray<NSString *> *)supportedEvents {
  return @[ @"LXPreloadDownload" ];
}

- (void)startObserving {
  self.hasListeners = YES;
}

- (void)stopObserving {
  self.hasListeners = NO;
}

RCT_EXPORT_METHOD(startDownload:(NSString *)token url:(NSString *)url path:(NSString *)path ext:(NSString *)ext) {
  [[LXPreloadServer shared] startDownload:token url:url path:path ext:ext];
}

RCT_EXPORT_METHOD(cancel:(NSString *)token) {
  [[LXPreloadServer shared] cancelToken:token];
}

RCT_EXPORT_METHOD(cancelAll) {
  [[LXPreloadServer shared] cancelAll];
}

RCT_REMAP_METHOD(getUrl, getUrlWithToken:(NSString *)token ext:(NSString *)ext resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  LXPreloadServer *server = [LXPreloadServer shared];
  if (!token.length || [server entryForToken:token] == nil) {
    resolve(nil);
    return;
  }
  int port = [server ensureServer];
  if (port <= 0) {
    resolve(nil);
    return;
  }
  resolve([NSString stringWithFormat:@"http://127.0.0.1:%d/preload/%@.%@", port, token, ext.length ? ext : @"mp3"]);
}

@end

@interface NowPlayingModule : NSObject<RCTBridgeModule>
@end

@implementation NowPlayingModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

RCT_REMAP_METHOD(updateNowPlayingInfo, updateNowPlayingInfo:(NSDictionary *)metadata resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingInfo(metadata ?: @{});
    resolve(nil);
  });
}

RCT_REMAP_METHOD(playNowPlaying, playNowPlaying:(NSDictionary *)options resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    // 先激活音频会话再发布 Now Playing。iOS 27 Beta 7 对未激活会话的
    // 媒体信息更容易判定为“未在播放”，尤其是首次播放和从后台恢复时。
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    LXSetNowPlayingPlaybackState(MPNowPlayingPlaybackStatePlaying, options);
    resolve(nil);
  });
}

RCT_REMAP_METHOD(pauseNowPlaying, pauseNowPlaying:(NSDictionary *)options resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingPlaybackState(MPNowPlayingPlaybackStatePaused, options);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      if (LXNowPlayingState != MPNowPlayingPlaybackStatePaused) return;
      LXApplyNowPlayingInfo();
    });
    resolve(nil);
  });
}

RCT_REMAP_METHOD(stopNowPlaying, stopNowPlaying:(NSDictionary *)options resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingPlaybackState(MPNowPlayingPlaybackStateStopped, options);
    resolve(nil);
  });
}

RCT_REMAP_METHOD(clearNowPlayingInfo, clearNowPlayingInfoWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXClearNowPlayingInfo();
    resolve(nil);
  });
}

// JS 在歌词加载完成后把整条时间轴（[{time: ms, text}]）交给原生：
// 原生 GCD 时钟按锚点外推位置直接驱动控制中心歌词，不依赖 JS 定时器。
// positionMs / snapshotAtMs / ageMs（可选，2026-10-02）：装载同刻的引擎位置快照，
// 原生同调用内重锚 + 仲裁出当前行；缺省（老调用）时退回按缓存里的位置重锚。
RCT_REMAP_METHOD(setNowPlayingLyrics, setNowPlayingLyrics:(NSArray *)lines positionMs:(NSNumber *)positionMs snapshotAtMs:(NSNumber *)snapshotAtMs ageMs:(NSNumber *)ageMs resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingLyricLines(lines ?: @[], positionMs, snapshotAtMs, ageMs);
    resolve(nil);
  });
}

// 【第 124 轮】歌词时间轴归属：JS 在 setNowPlayingLyrics 之前调用。原生据此区分
// 「新歌首帧元数据发布时的时间轴是上一首残留」与「新歌自己的歌词已经装好」，
// 后者不再被换歌清理抹掉（详见 LXNowPlayingLyricMusicId 声明处）。
RCT_REMAP_METHOD(setNowPlayingLyricMusicId, setNowPlayingLyricMusicId:(NSString *)musicId resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingLyricMusicId(musicId);
    resolve(nil);
  });
}

// JS 慢速校准 tick（~1s 一次的引擎真实位置查询）回传位置：重锚原生歌词/位置时钟。
// snapshotAtMs / ageMs：快照时间补偿（见 LXReanchorNowPlayingLyric），消除桥接
// 往返被钉进锚点造成的灵动岛/控制中心歌词恒定滞后。
RCT_REMAP_METHOD(reanchorNowPlayingLyric, reanchorNowPlayingLyric:(double)positionMs
                  snapshotAtMs:(NSNumber *)snapshotAtMs
                  ageMs:(NSNumber *)ageMs
                  resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXReanchorNowPlayingLyric(positionMs, snapshotAtMs.doubleValue, ageMs.doubleValue);
    resolve(nil);
  });
}

// 【第 50 轮】卡片歌词区状态文案（「歌曲链接获取中 / 歌曲加载中 / 缓存中…」）。
// JS 侧与详情页状态条同源（playStateTextChanged → core/init/player/nowPlayingStatus.ts）。
// 传空串 = 撤销覆盖、把当前歌词行立即仲裁回来。
RCT_REMAP_METHOD(setNowPlayingStatusText, setNowPlayingStatusText:(NSString *)text resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingStatusText(text);
    resolve(nil);
  });
}

// 【第 50 轮】逐行快速通路（取消换行延迟）：JS 逐行钩子（与详情页大歌词同一个
// onLyricPlay 事件）把当前行直接写进卡片歌词区，不等元数据发布管线的桥往返。
RCT_REMAP_METHOD(setNowPlayingCurrentLine, setNowPlayingCurrentLine:(NSString *)text resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXSetNowPlayingCurrentLine(text);
    resolve(nil);
  });
}

@end

// 当前持有的后台任务（切歌取链期间申请）。放在原生侧而非依赖 JS 回传：
// 锁屏时 JS↔原生 往返可能来不及完成，若由 JS 独家记账会出现「已 begin 但没 end」的泄漏。
// 这里做幂等管理：重复 begin 复用同一个任务，end 一律结束当前任务。
static UIBackgroundTaskIdentifier LXBackgroundTaskId = UIBackgroundTaskInvalid;

// Tab 栏收起状态机（定义在文件后部的跟踪器区块；此处前置声明供 setTabBarExpanded 使用）
static BOOL LXTabBarManualExpanded = NO;
static NSNotificationName const LXTabBarCollapseChangedNotification = @"LXTabBarCollapseChanged";
static void LXSetTabBarCollapsed(BOOL collapsed);
// 【第 75 轮第 3 条】记一次「翻转时刻」。定义在下方「最短驻留」区块里（与那个静态量同处），
// 这里前置声明是因为 `setTabBarExpanded`（手点展开，定义在本区块**之前**）只有它可用 ——
// 直接在那儿读 `LXTabBarLastFlipTime` 会撞上「使用未声明的标识符」（CI 就是这么挂的）。
static void LXTabBarNoteFlip(void);

// 【第 41 轮】遥控命令「不许静默丢弃」暂存区。
//
// 用户原话：「锁屏界面和灵动岛界面的上一首、下一首、播放/暂停按钮点击后还是无法控制，
// 特别是播放一段时间后，上面的按钮就不管作用了」。
// 用户按下的每一个锁屏 / 灵动岛按键都必须有下落：旧实现在 handleRemoteCommandNotification:
// 开头就有一句「监听者没挂上就 return」，JS 监听者还没就位时会把用户的按键**直接吞掉**——
// 这是所有「点了没反应」里最难查的一种（原生侧看不到任何异常，JS 侧连事件都没收到）。
// 现在改成：监听者不在就暂存，startObserving（JS 第一次 addListener）时按序补投。
// 上限 8 条：补投只对「刚发生的那几下」有意义，堆多了在挂载瞬间连放十几下才是灾难。
static NSMutableArray<NSDictionary *> *LXPendingRemoteCommandBodies = nil;
static const NSUInteger LXPendingRemoteCommandLimit = 8;
static void LXEnqueuePendingRemoteCommandBody(NSDictionary *body) {
  if (body == nil) return;
  if (LXPendingRemoteCommandBodies == nil) LXPendingRemoteCommandBodies = [NSMutableArray array];
  [LXPendingRemoteCommandBodies addObject:body];
  while (LXPendingRemoteCommandBodies.count > LXPendingRemoteCommandLimit) {
    [LXPendingRemoteCommandBodies removeObjectAtIndex:0];
  }
}

// App 快捷指令（App Intents）来的动作：Swift 侧写 UserDefaults 队列并 post LXRemoteCommand 通知。
// JS 已监听时通知直接消化（消费掉队列项）；JS 未就绪时留在队列，由 startObserving 补投。
static NSString * const LXShortcutPendingCommandsKey = @"lx_shortcut_pending_commands";
static NSArray<NSString *> *LXTakePendingShortcutCommands(void) {
  NSArray<NSString *> *list = [[NSUserDefaults standardUserDefaults] stringArrayForKey:LXShortcutPendingCommandsKey];
  if (list.count == 0) return @[];
  [[NSUserDefaults standardUserDefaults] removeObjectForKey:LXShortcutPendingCommandsKey];
  return list;
}
static BOOL LXConsumePendingShortcutCommand(NSString *command) {
  if (command.length == 0) return NO;
  NSArray<NSString *> *list = [[NSUserDefaults standardUserDefaults] stringArrayForKey:LXShortcutPendingCommandsKey];
  if (list.count == 0) return NO;
  NSMutableArray<NSString *> *pendingList = [list mutableCopy];
  NSUInteger idx = [pendingList indexOfObject:command];
  if (idx == NSNotFound) return NO;
  [pendingList removeObjectAtIndex:idx];
  [[NSUserDefaults standardUserDefaults] setObject:[pendingList copy] forKey:LXShortcutPendingCommandsKey];
  return YES;
}

@interface UtilsModule : RCTEventEmitter<RCTBridgeModule>
@property (nonatomic, assign) BOOL hasListeners;
@end

@implementation UtilsModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return YES;
}

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAudioRouteChange:)
                                                 name:AVAudioSessionRouteChangeNotification
                                               object:[AVAudioSession sharedInstance]];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleRemoteCommandNotification:)
                                                 name:LXRemoteCommandNotificationName
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleTabBarCollapseChanged:)
                                                 name:LXTabBarCollapseChangedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePlayerPositionChanged:)
                                                 name:LXPlayerPositionNotificationName
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePreloadNext:)
                                                 name:LXPlayerPreloadNextNotificationName
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePlayerSeeked:)
                                                 name:LXTrackPlayerLifecycleNotificationName
                                               object:nil];
    // 【第 235 轮】小歌词常驻按钮点击 → 转成 pagerTap 事件（JS 侧监听）。
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePagerTapNotification:)
                                                 name:@"LXPagerTapNotification"
                                               object:nil];
  }
  return self;
}

- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (NSArray<NSString *> *)supportedEvents {
  // screen-size-changed 已移除：iOS 端从未发送该事件（窗口尺寸由 JS 侧 SizeView onLayout 同步），
  // 声明而不发送属于死事件，且避免误导后续接入
  return @[ @"headphones-disconnected", @"remote-command", @"screen-state", @"tabBarCollapseChanged", @"player-position", @"player-seeked", @"bluetooth-device-changed", @"pagerTap" ];
}

// Tab 栏收起状态（原生跟踪器维护，JS 经 tabBarCollapseChanged 事件与 setTabBarExpanded 命令交互）
- (void)sendTabBarCollapseChanged:(NSNumber *)collapsed {
  if (!self.hasListeners) return;
  [self sendEventWithName:@"tabBarCollapseChanged" body:collapsed];
}

- (void)handleTabBarCollapseChanged:(NSNotification *)notification {
  if (!self.hasListeners) return;
  BOOL collapsed = [notification.userInfo[@"collapsed"] boolValue];
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"tabBarCollapseChanged" body:@(collapsed)];
  });
}

// ≈ 上游 `seeked`：AVPlayer seek completion（引擎真正到达落点）→ JS 触发歌词重锚。
// 仅 AVPlayer 路径；nativeFlac 路径由其 playing 状态事件（出声即发）承担同一职责。
- (void)handlePlayerSeeked:(NSNotification *)notification {
  if (!self.hasListeners) return;
  NSDictionary *userInfo = [notification.userInfo isKindOfClass:[NSDictionary class]] ? notification.userInfo : @{};
  NSString *event = [userInfo[@"event"] isKindOfClass:[NSString class]] ? userInfo[@"event"] : @"";
  NSNumber *position = [userInfo[@"position"] isKindOfClass:[NSNumber class]] ? userInfo[@"position"] : nil;
  if (![event isEqualToString:@"seeked"] || position == nil) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"player-seeked" body:@{ @"position": position }];
  });
}

// 【第 125 轮】最后 10 秒预取触发（原生歌词时钟跨过门槛时发一次）：转发给 JS。
// 与 player-position 不同，这条**不看前后台**——锁屏 / 灵动岛 / 后台正是它存在的理由。
- (void)handlePreloadNext:(NSNotification *)notification {
  if (!self.hasListeners) return;
  NSDictionary *userInfo = [notification.userInfo isKindOfClass:[NSDictionary class]] ? notification.userInfo : @{};
  NSNumber *position = [userInfo[@"position"] isKindOfClass:[NSNumber class]] ? userInfo[@"position"] : nil;
  NSString *musicId = [userInfo[@"musicId"] isKindOfClass:[NSString class]] ? userInfo[@"musicId"] : @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"preload-next" body:@{ @"position": position ?: @0, @"musicId": musicId }];
  });
}

// 播放位置事件（原生歌词时钟 4Hz 外推位置，仅前台播放时发布）：转发给 JS 驱动进度 UI
- (void)handlePlayerPositionChanged:(NSNotification *)notification {
  if (!self.hasListeners) return;
  NSNumber *position = [notification.userInfo[@"position"] isKindOfClass:[NSNumber class]] ? notification.userInfo[@"position"] : nil;
  NSNumber *rate = [notification.userInfo[@"rate"] isKindOfClass:[NSNumber class]] ? notification.userInfo[@"rate"] : nil;
  if (position == nil) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"player-position" body:@{ @"position": position, @"rate": rate ?: @1 }];
  });
}

- (void)startObserving {
  self.hasListeners = YES;
  // App 快捷指令（App Intents）在 JS 就绪前留下的动作并入同一条补投队列
  for (NSString *shortcutCommand in LXTakePendingShortcutCommands()) {
    if (![shortcutCommand isKindOfClass:[NSString class]] || shortcutCommand.length == 0) continue;
    LXEnqueuePendingRemoteCommandBody(@{ @"command": shortcutCommand });
  }
  // 【第 41 轮】把「监听者不在时」暂存的遥控命令按序补投（见 LXPendingRemoteCommandBodies
  // 的说明）。用户按下的键不许凭空消失：这里补投掉，否则锁屏 / 灵动岛的按键就是「点了没反应」。
  // 只补投 remote-command：其它事件都是状态广播（重播无意义），按键是用户的**意图**。
  if (LXPendingRemoteCommandBodies.count == 0) return;
  NSArray<NSDictionary *> *pending = [LXPendingRemoteCommandBodies copy];
  [LXPendingRemoteCommandBodies removeAllObjects];
  for (NSDictionary *body in pending) {
    [self sendEventWithName:@"remote-command" body:body];
  }
}

- (void)stopObserving {
  self.hasListeners = NO;
}

// 这条路由里有没有「耳机类」输出（有线 / 蓝牙 A2DP / 蓝牙 HFP / BLE）。
// 注意：真拔线断连 与 被其它 App 抢占（导航播报、来电）在端口类型上完全一样，
// 只凭端口类型分不出来 —— 区分靠的是看哪一条路由，见 handleAudioRouteChange:。
- (BOOL)routeHasHeadphoneOutput:(AVAudioSessionRouteDescription *)route {
  if (route == nil) return NO;
  for (AVAudioSessionPortDescription *output in route.outputs) {
    NSString *portType = output.portType;
    if ([portType isEqualToString:AVAudioSessionPortHeadphones] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
      return YES;
    }
  }
  return NO;
}

- (BOOL)shouldEmitHeadphonesDisconnectedForPreviousRoute:(AVAudioSessionRouteDescription *)route {
  return [self routeHasHeadphoneOutput:route];
}

// 【第 31 轮·条六】这条路由里有没有蓝牙音频输出（A2DP / HFP / BLE）。
// 用途：前后两条路由的「有没有蓝牙」发生翻转 = 蓝牙音频设备接入或移除 —— 用户要求：
// 连接或断开都暂停播放（见 handleAudioRouteChange:）。
// 只看「有没有」，不比端口明细：同一台设备在通话时 A2DP ↔ HFP 切换不算接入/移除
//（否则每通电话都会暂停且不自动续播，第 21 轮修好的车机蓝牙续播会被打回去）。
// 有线耳机不在内 —— 有线插拔仍走 headphones-disconnected 那条老路。
- (BOOL)routeHasBluetoothOutput:(AVAudioSessionRouteDescription *)route {
  if (route == nil) return NO;
  for (AVAudioSessionPortDescription *output in route.outputs) {
    NSString *portType = output.portType;
    if ([portType isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothHFP] ||
        [portType isEqualToString:AVAudioSessionPortBluetoothLE]) {
      return YES;
    }
  }
  return NO;
}

- (void)handleAudioRouteChange:(NSNotification *)notification {
  if (!self.hasListeners) return;

  NSDictionary *userInfo = notification.userInfo;
  if (userInfo == nil) return;

  // 【第 31 轮·条六】蓝牙音频设备接入 / 移除 → 通知 JS 暂停（用户要求：连接或断开都暂停播放）。
  // 判定不看 reason（接入是 NewDeviceAvailable、移除是 OldDeviceUnavailable、耳机切车机还可能
  // 是 RouteConfigurationChange），只看前后两条路由的「有没有蓝牙输出」是否翻转。
  // previousRoute 为空（系统没给旧路由）时无法比较，宁可不发也不误暂停。
  // 这段必须在下面 OldDeviceUnavailable 的 reason 闸门**之前**：接入根本不是那个 reason。
  AVAudioSessionRouteDescription *previousRouteForBluetooth = userInfo[AVAudioSessionRouteChangePreviousRouteKey];
  if (previousRouteForBluetooth != nil) {
    BOOL hadBluetooth = [self routeHasBluetoothOutput:previousRouteForBluetooth];
    BOOL hasBluetooth = [self routeHasBluetoothOutput:[AVAudioSession sharedInstance].currentRoute];
    if (hadBluetooth != hasBluetooth) {
      dispatch_async(dispatch_get_main_queue(), ^{
        [self sendEventWithName:@"bluetooth-device-changed" body:nil];
      });
    }
  }

  NSNumber *reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey];
  if (reasonValue == nil || [reasonValue unsignedIntegerValue] != AVAudioSessionRouteChangeReasonOldDeviceUnavailable) return;

  AVAudioSessionRouteDescription *previousRoute = userInfo[AVAudioSessionRouteChangePreviousRouteKey];
  if (previousRoute == nil || ![self shouldEmitHeadphonesDisconnectedForPreviousRoute:previousRoute]) return;

  // 【第 21 轮·优化 1】还要看**新**路由：关掉「与其他应用同时播放」后，车机蓝牙下
  // 高德播报会把音频路由整体抢走，系统同样发 OldDeviceUnavailable 且 previousRoute
  // 是蓝牙 —— 旧实现只看旧路由，于是把它误判成「耳机被拔」发 headphones-disconnected，
  // JS 那边随即暂停播放且之后不恢复（用户实车报的 bug）。真拔线/真断连时新路由会退回
  // 扬声器（没有耳机类输出），抢占时车机/耳机仍在（新路由里仍是 A2DP/HFP）——
  // 用新路由有没有耳机类输出就能把两者分开：还在 → 是抢占，不发事件，交给 RNTP 的
  // 打断流程（duck / 自动续播）处理。
  AVAudioSessionRouteDescription *currentRoute = [AVAudioSession sharedInstance].currentRoute;
  if (currentRoute != nil && [self routeHasHeadphoneOutput:currentRoute]) return;

  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"headphones-disconnected" body:nil];
  });
}

- (void)handleRemoteCommandNotification:(NSNotification *)notification {
  NSDictionary *userInfo = [notification.userInfo isKindOfClass:[NSDictionary class]] ? notification.userInfo : @{};
  NSString *command = [userInfo[@"command"] isKindOfClass:[NSString class]] ? userInfo[@"command"] : @"";
  if (!command.length) return;

  // App 快捷指令通知带 lxShortcut 标记：通知与 UserDefaults 队列谁先到谁消化，晚到的一方直接忽略（防重复）
  if ([userInfo[@"lxShortcut"] boolValue] && !LXConsumePendingShortcutCommand(command)) return;

  NSMutableDictionary *body = [NSMutableDictionary dictionaryWithDictionary:userInfo];
  body[@"command"] = command;

  // 【第 41 轮】监听者还没挂上时**不许把用户的按键丢掉**（旧实现在这里直接 return 丢掉，
  // 正是「点了没反应」里最难查的一种：原生侧一切正常，JS 侧连事件都没收到）。
  // 暂存下来，startObserving 时按序补投；监听者在就直接发。
  if (!self.hasListeners) {
    LXEnqueuePendingRemoteCommandBody(body);
    return;
  }

  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"remote-command" body:body];
  });
}

RCT_EXPORT_METHOD(exitApp) {
  // iOS 禁止程序化退出（违反 HIG，有审核风险）；JS 侧实际走 BackHandler.exitApp（iOS no-op），
  // 此方法保留为 no-op 防止误用
}

// 屏幕常亮：播放歌词/横屏详情页时保持屏幕不熄灭（idleTimerDisabled）
RCT_EXPORT_METHOD(screenkeepAwake) {
  dispatch_async(dispatch_get_main_queue(), ^{
    [UIApplication sharedApplication].idleTimerDisabled = YES;
  });
}

RCT_EXPORT_METHOD(screenUnkeepAwake) {
  dispatch_async(dispatch_get_main_queue(), ^{
    [UIApplication sharedApplication].idleTimerDisabled = NO;
  });
}

// 【第 232 轮】小歌词区域的「隐形按钮」：原生 tap 手势挂在目标视图上，只识别点击，
// 滑动时自动失败、不拦 FlatList 滚动；点击异步广播 pagerTap 给 JS 触发切页。
static NSMutableDictionary<NSNumber *, UITapGestureRecognizer *> *LXPagerTapGestures = nil;

RCT_EXPORT_METHOD(attachPagerTap:(nonnull NSNumber *)reactTag) {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIView *view = [self.bridge.uiManager viewForReactTag:reactTag];
    if (view == nil) return;
    if (LXPagerTapGestures == nil) LXPagerTapGestures = [NSMutableDictionary dictionary];
    if (LXPagerTapGestures[reactTag] != nil) return;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePagerTapGesture:)];
    tap.cancelsTouchesInView = NO;
    tap.delaysTouchesBegan = NO;
    tap.delaysTouchesEnded = NO;
    [view addGestureRecognizer:tap];
    LXPagerTapGestures[reactTag] = tap;
  });
}

RCT_EXPORT_METHOD(detachPagerTap:(nonnull NSNumber *)reactTag) {
  dispatch_async(dispatch_get_main_queue(), ^{
    UITapGestureRecognizer *tap = LXPagerTapGestures[reactTag];
    if (tap == nil) return;
    [tap.view removeGestureRecognizer:tap];
    [LXPagerTapGestures removeObjectForKey:reactTag];
  });
}

- (void)handlePagerTapGesture:(UITapGestureRecognizer *)gesture {
  if (!self.hasListeners) return;
  [self sendEventWithName:@"pagerTap" body:@{}];
}

- (void)handlePagerTapNotification:(NSNotification *)notification {
  if (!self.hasListeners) return;
  NSDictionary *info = [notification.userInfo isKindOfClass:[NSDictionary class]] ? notification.userInfo : @{};
  dispatch_async(dispatch_get_main_queue(), ^{
    [self sendEventWithName:@"pagerTap" body:info];
  });
}

// 【第 227 轮】点击小歌词：主线程同一拍先清 PagerView 闩锁，再走库的 goTo 动画。
// 顺序确定，不与 JS 侧 setPage 命令队列抢先后；找不到原生实例时静默返回（JS 回退）。
RCT_EXPORT_METHOD(setPagerPage:(nonnull NSNumber *)reactTag index:(double)index animated:(BOOL)animated callback:(RCTResponseSenderBlock)callback) {
  dispatch_async(dispatch_get_main_queue(), ^{
    void (^done)(BOOL) = ^(BOOL ok) {
      if (callback != nil) callback(@[@(ok)]);
    };
    UIView *view = [self.bridge.uiManager viewForReactTag:reactTag];
    if (view == nil) { done(NO); return; }
    UIView *pager = LXPagerFindPagerView(view);
    if (pager == nil) {
      UIView *parent = view.superview;
      while (parent != nil && pager == nil) {
        if ([NSStringFromClass(parent.class) containsString:@"RNCPagerView"]) pager = parent;
        parent = parent.superview;
      }
    }
    if (pager == nil) { done(NO); return; }
    LXPagerHealOneView(pager);
    // 防重入：同一目标 0.8s 内只放行一次，避免 JS 阶梯重发打断正在跑的 UIKit 转场。
    static CFTimeInterval LXLastPagerSetAt = 0;
    static NSInteger LXLastPagerSetIndex = -1;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - LXLastPagerSetAt < 0.8 && LXLastPagerSetIndex == (NSInteger)index) {
      done(YES);
      return;
    }
    LXLastPagerSetAt = now;
    LXLastPagerSetIndex = (NSInteger)index;
    // 公开 API 优先：直接对 UIPageViewController 调 setViewControllers，绕开库的
    // goTo / disableSwipe / animating / _destinationIndex 全部闩锁（手动左滑走的也是这条）。
    UIPageViewController *pageVC = nil;
    @try {
      id value = [pager valueForKey:@"reactPageViewController"];
      if ([value isKindOfClass:[UIPageViewController class]]) pageVC = value;
    } @catch (NSException *exception) {
      (void)exception;
    }
    NSArray *controllers = LXPagerControllers(pager);
    UIViewController *target = nil;
    if (controllers.count > (NSUInteger)index) {
      id candidate = controllers[(NSUInteger)index];
      if ([candidate isKindOfClass:[UIViewController class]]) target = candidate;
    }
    if (target == nil && pageVC != nil) {
      // 库私有数组取不到时，用 UIPageViewController 的公开 dataSource 取相邻页 ——
      // 不依赖私有属性，也不经过 goTo / disableSwipe。
      UIViewController *current = pageVC.viewControllers.firstObject;
      id<UIPageViewControllerDataSource> dataSource = pageVC.dataSource;
      if (current != nil && dataSource != nil) {
        if (index >= 1) {
          target = [dataSource pageViewController:pageVC viewControllerAfterViewController:current];
        } else {
          target = [dataSource pageViewController:pageVC viewControllerBeforeViewController:current];
        }
      }
    }
    if (pageVC != nil && target != nil) {
      UIPageViewControllerNavigationDirection direction = (index >= 1)
        ? UIPageViewControllerNavigationDirectionForward
        : UIPageViewControllerNavigationDirectionReverse;
      @try {
        [pageVC setViewControllers:@[target] direction:direction animated:animated completion:^(BOOL finished) {
          LXPagerHealOneView(pager);
          @try { [pager setValue:@(-1) forKey:@"destinationIndex"]; } @catch (NSException *exception) { (void)exception; }
        }];
        done(YES);
        return;
      } @catch (NSException *exception) {
        (void)exception;
      }
    }
    // 公开 API 不可用：交回 JS `setPage` 兜底。**不再调用私有 goTo** ——
    // IMP 签名随库版本漂移，之前就是它把 App 打崩的。
    done(NO);
  });
}

// 【第 227 轮】真挖洞：给封面旋转层加 even-odd 遮罩，中心孔透明、透出下层页面背景。
RCT_EXPORT_METHOD(setViewHole:(nonnull NSNumber *)reactTag radius:(double)radius) {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIView *view = [self.bridge.uiManager viewForReactTag:reactTag];
    if (view == nil || radius <= 0) return;
    CGRect bounds = view.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) return;
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = bounds;
    UIBezierPath *path = [UIBezierPath bezierPathWithRect:bounds];
    UIBezierPath *hole = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(
      CGRectGetMidX(bounds) - radius, CGRectGetMidY(bounds) - radius, radius * 2, radius * 2)];
    [path appendPath:hole];
    path.usesEvenOddFillRule = YES;
    mask.path = path.CGPath;
    mask.fillRule = kCAFillRuleEvenOdd;
    view.layer.mask = mask;
  });
}

RCT_EXPORT_METHOD(clearViewHole:(nonnull NSNumber *)reactTag) {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIView *view = [self.bridge.uiManager viewForReactTag:reactTag];
    if (view != nil) view.layer.mask = nil;
  });
}

// 【第 225 轮】点击切页前立即清 PagerView 的 animating / 交互闩锁，不等 300ms 周期扫描。
// 否则第一发动画 setPage 会被 Manager 丢弃，只能等 350ms 重发 —— 用户感知为「卡一下」。
RCT_EXPORT_METHOD(healPagerViews) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXPagerHealTick();
  });
}

// 【第 124 轮】返回转场开始：刷新仍处于暂停态的液态玻璃冻结帧（不解除暂停）。
// 现场：「上下左右滑动界面再切入切回，透过的画面显示的是移动前的画面，背景已经移动，
// 动画结束才闪一下刷新」。账本覆盖门要等 screenPopped 才翻，JS 的 50ms 放行轮不到，
// 返回整段展示的都是冻结旧帧。这里由 JS 在派发 pop 命令前直接调进来，走 Kit 的
// LXGlassNotifyRefreshFrozenFrames：逐块重采当前主界面 + 同步 present，isPaused 不变。
RCT_EXPORT_METHOD(refreshLiquidGlassFrames) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXGlassNotifyRefreshFrozenFrames();
  });
}

// 【第 268 轮】背景内容变了（动态背景切换 / 主题切换）：让玻璃放开「返回后保持冻结帧」并立刻重采，
// 否则不滚动一下的话底栏透过的永远是切换前那张旧背景（用户报的「轻滑一下就更新好了」）。
RCT_EXPORT_METHOD(notifyLiquidGlassContentChanged) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXGlassNotifyContentChanged();
  });
}

// 【第 160 轮】JS 转场窗口（beginNavTransitionWindow）：窗口内原生死死按住采景。
// 只有 JS 知道整段窗口的确切起止，且不受「动画是否可见 / 快照式转场」影响。
RCT_EXPORT_METHOD(setLiquidGlassNavTransition:(BOOL)active) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXGlassNotifyNavTransition(active ? 1 : 0);
  });
}

// Tab 栏手动展开（点击左下角收起按钮）：保持展开直到下一次列表滚动离开顶部
RCT_EXPORT_METHOD(setTabBarExpanded) {
  dispatch_async(dispatch_get_main_queue(), ^{
    LXTabBarManualExpanded = YES;
    // 【第 75 轮第 3 条】手点展开也记一次翻转时刻：不然刚点完的 0.35s 内，一次轻微下滑就能
    // 立刻把它顶回收起态（手势侧那道驻留门只看「上一次翻转」，不看是谁翻的）。
    LXTabBarNoteFlip();
    LXSetTabBarCollapsed(NO);
  });
}

// 锁屏/后台切歌时，JS 侧需要时间请求下一首的播放链接。iOS 在音频停止后会很快挂起 App，
// 导致取链的网络请求被冻结、播放器永久卡在暂停态不再跳歌（Info.plist 的 UIBackgroundModes
// 只有 audio，音频一停就失去后台运行资格）。
// 这里暴露 UIApplication 的后台任务接口：切歌开始时 begin，取链结束后 end，
// 为 JS 争取一段额外的后台执行时间（时长由系统决定，通常约 30 秒）。
// 【第 101 轮】把原生记录的最后播放进度交给 JS（启动恢复时合并）：它与锁屏进度条同源，
// 且在后台也一直更新 —— 强杀之后这就是「杀之前最后一次真实位置」。
RCT_EXPORT_METHOD(getSavedPlaybackProgress:(RCTPromiseResolveBlock)resolve
                                  rejecter:(RCTPromiseRejectBlock)reject) {
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  resolve(@{
    @"time": @([defaults doubleForKey:@"LXSavedProgressTime"]),
    @"duration": @([defaults doubleForKey:@"LXSavedProgressDuration"]),
    @"savedAt": @([defaults doubleForKey:@"LXSavedProgressAt"]),
  });
}

RCT_EXPORT_METHOD(beginBackgroundTask:(RCTPromiseResolveBlock)resolve
                             rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    // 已有有效任务时直接复用，避免连续切歌把系统给的后台预算重复耗光
    if (LXBackgroundTaskId != UIBackgroundTaskInvalid) {
      resolve(@((NSUInteger)LXBackgroundTaskId));
      return;
    }
    LXBackgroundTaskId = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"LXFetchNextUrl" expirationHandler:^{
      // 系统分配的后台时间耗尽：必须结束任务，否则 App 会被系统直接终止
      if (LXBackgroundTaskId != UIBackgroundTaskInvalid) {
        [[UIApplication sharedApplication] endBackgroundTask:LXBackgroundTaskId];
        LXBackgroundTaskId = UIBackgroundTaskInvalid;
      }
    }];
    // UIBackgroundTaskInvalid 为 0，JS 侧据此判断是否申请成功
    resolve(@((NSUInteger)LXBackgroundTaskId));
  });
}

RCT_EXPORT_METHOD(endBackgroundTask:(nonnull NSNumber *)taskId) {
  UIBackgroundTaskIdentifier identifier = (UIBackgroundTaskIdentifier)[taskId unsignedIntegerValue];
  if (identifier == UIBackgroundTaskInvalid) return;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (LXBackgroundTaskId == UIBackgroundTaskInvalid) return;
    [[UIApplication sharedApplication] endBackgroundTask:LXBackgroundTaskId];
    LXBackgroundTaskId = UIBackgroundTaskInvalid;
  });
}

// 把 RNN 的 Toast 浮层窗口提到主窗口之上（用户第 6 条）。
// JS 侧 utils/tools.ts 的 toast() 在每次 showOverlay 成功回调里立刻调一次；
// 方法缺失时 JS 侧安全降级（见 utils/nativeModules/utils.ts 的 raiseToastOverlay），
// 老包上不会报错。
RCT_EXPORT_METHOD(raiseOverlayWindows) {
  LXRaiseOverlayWindows();
}

// 【第 21 轮·优化 2（2026-10-03）】把本地图片文件写进系统相册（用户「照片」App 里直接可见）。
// 用户报「长按封面点『下载封面』无效」的另一半原因：JS 侧旧实现只把封面写进应用沙盒的
// Pictures 目录，用户在系统相册里永远看不到，等于没保存。这里补上真正写相册的能力。
// 图片必须已经是磁盘上的真实文件（JS 侧先下载到缓存临时文件再调本方法，保存后自行删除）。
// 返回 YES = 已写入相册；路径为空 / 文件不存在 / 用户拒绝权限 / 写入失败一律 reject
//（JS 侧统一折算成 false，见 utils/nativeModules/utils.ts 的 saveImageToPhotosLibrary）。
// 依赖 Info.plist 的 NSPhotoLibraryAddUsageDescription（只申请「新增」权限，不读相册）。
RCT_REMAP_METHOD(saveImageToPhotosLibrary,
                 saveImageToPhotosLibrary:(NSString *)filePath
                 resolver:(RCTPromiseResolveBlock)resolve
                 rejecter:(RCTPromiseRejectBlock)reject) {
  NSString *path = [filePath isKindOfClass:[NSString class]] ? filePath : @"";
  if ([path hasPrefix:@"file://"]) {
    path = [NSURL URLWithString:path].path ?: path;
  }
  path = path.stringByStandardizingPath;
  if (path.length == 0) {
    reject(@"save_image_failed", @"图片路径为空", nil);
    return;
  }
  if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
    reject(@"save_image_failed", @"图片文件不存在", nil);
    return;
  }

  void (^performSave)(void) = ^{
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
      // 登记一次「用文件创建图片资源」的请求；真正的写入（含拷贝进相册库）由 performChanges 完成，
      // 所以调用方在本方法返回后即可安全删除源文件。
      [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:[NSURL fileURLWithPath:path]];
    } completionHandler:^(BOOL success, NSError * _Nullable error) {
      // 回调在系统队列上，RCTPromiseResolveBlock/RejectBlock 自身线程安全，无需再切主队列
      if (success) {
        resolve(@(YES));
      } else {
        reject(@"save_image_failed", error.localizedDescription ?: @"保存到相册失败", error);
      }
    }];
  };

  if (@available(iOS 14.0, *)) {
    // 只申请「新增」权限（AddOnly）：不读用户相册，弹窗文案取 NSPhotoLibraryAddUsageDescription；
    // Limited（用户选择部分照片）对 AddOnly 而言同样意味着可写入。
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
      if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        performSave();
      } else {
        reject(@"save_image_denied", @"没有相册写入权限，请在系统设置中允许本应用添加照片", nil);
      }
    }];
  } else {
    [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus status) {
      if (status == PHAuthorizationStatusAuthorized) {
        performSave();
      } else {
        reject(@"save_image_denied", @"没有相册写入权限，请在系统设置中允许本应用访问相册", nil);
      }
    }];
  }
}

// 生成并缓存一张「已模糊的背景图」到本地，返回 file:// 地址；无需模糊 / 失败时返回 nil。
// 背景（动态背景 = 整屏封面 / 自定义背景图）原先由 JS 侧 Image 的 blurRadius 在每次挂载时重算，
// 整屏图的解码 + 模糊要几十毫秒，期间页面只有底色（浅色主题纯白）= 进入页面「闪一下白色」。
// 这里按 地址 + 半径 缓存到 Caches/lx_bg_blur（模糊算法与 RN 完全一致，观感不变），
// 页面改用本地文件后首帧即可绘制；热缓存时异步往返只有几毫秒。
RCT_REMAP_METHOD(getBlurredPic,
                 getBlurredPic:(NSString *)uriString
                 blurRadius:(nonnull NSNumber *)blurRadius
                 resolver:(RCTPromiseResolveBlock)resolve
                 rejecter:(RCTPromiseRejectBlock)reject) {
  NSString *uri = [uriString isKindOfClass:[NSString class]] ? uriString : @"";
  CGFloat radius = MAX(0, blurRadius.doubleValue);
  // 【第 268 轮】模糊度 0 也要落缓存：用户把「背景模糊度」调到 0 时此前整条缓存链路都被跳过
  //（没有本地图、没有平均色）→ 进详情/设置页先画纯白底再等远程图解码 = 闪白。radius=0 直接
  // 用原图写入本地缓存并同样算平均色。
  if (uri.length == 0) {
    resolve(nil);
    return;
  }

  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    NSString *cachePath = LXBlurredBackgroundCachePath(uri, radius);
    if (cachePath.length == 0) {
      resolve(nil);
      return;
    }
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if ([fileManager fileExistsAtPath:cachePath]) {
      resolve([NSURL fileURLWithPath:cachePath].absoluteString);
      return;
    }

    NSData *data = nil;
    if ([uri hasPrefix:@"http://"] || [uri hasPrefix:@"https://"]) {
      NSURL *url = [NSURL URLWithString:uri];
      if (url == nil) {
        resolve(nil);
        return;
      }
      // 与 JS 侧 defaultHeaders、控制中心封面下载保持一致：部分音源封面 CDN 对无 UA 的请求返回 403
      NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
      [request setValue:@"Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36" forHTTPHeaderField:@"User-Agent"];
      request.timeoutInterval = 20;
      __block NSData *fetched = nil;
      dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
      NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
                                                                  completionHandler:^(NSData * _Nullable taskData, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        if (error == nil && taskData.length > 0) fetched = taskData;
        dispatch_semaphore_signal(semaphore);
      }];
      [task resume];
      // 本方法本身已在后台队列，这里同步等待下载完成（超时兜底，保证 Promise 一定会返回）
      dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25 * NSEC_PER_SEC)));
      data = fetched;
    } else {
      NSString *filePath = uri;
      if ([filePath hasPrefix:@"file://"]) filePath = [NSURL URLWithString:filePath].path ?: filePath;
      data = [NSData dataWithContentsOfFile:filePath.stringByStandardizingPath];
    }

    UIImage *image = data.length > 0 ? [UIImage imageWithData:data] : nil;
    if (image == nil) {
      resolve(nil);
      return;
    }

    UIImage *blurred = radius > 0 ? LXBlurredBackgroundImage(image, radius) : image;
    NSData *output = UIImageJPEGRepresentation(blurred, 0.92);
    if (output.length == 0) {
      resolve(nil);
      return;
    }
    BOOL written = [output writeToFile:cachePath atomically:YES];
    if (written) {
      // 顺带把平均色落盘（此刻模糊图已在内存里，求平均色几乎不额外花时间）：
      // JS 侧据此把 push 转场背景色设成与该页背景接近的颜色，消除转场时的闪白。
      NSString *colorPath = LXBlurredBackgroundColorPath(cachePath);
      NSString *colorHex = LXAverageColorHexOfImage(blurred);
      if (colorPath.length > 0 && colorHex.length > 0) {
        [colorHex writeToFile:colorPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
      }
      // 只保留最近 6 张：够覆盖最近播放的几首歌（下一张进入前必定命中），又不会无限占空间
      LXTrimBlurredBackgroundCache(cachePath, 6);
    }
    resolve(written ? [NSURL fileURLWithPath:cachePath].absoluteString : nil);
  });
}

// 取「背景模糊图」的平均色（#RRGGBB），供 JS 侧作为 push 转场背景色与页面首帧底色。
// 与 getBlurredPic 共用同一份缓存命名：模糊图存在时读同名 .color 文本（几十字节，读取极快）。
// 旧版本生成的模糊图没有 .color（升级兼容）时现场补算一次并落盘，此后直接读文件。
// 模糊图尚不存在时返回 nil——JS 侧会在拿到模糊图地址后再调用本方法，顺序由 JS 保证。
RCT_REMAP_METHOD(getBgPicColor,
                 getBgPicColor:(NSString *)uriString
                 blurRadius:(nonnull NSNumber *)blurRadius
                 resolver:(RCTPromiseResolveBlock)resolve
                 rejecter:(RCTPromiseRejectBlock)reject) {
  NSString *uri = [uriString isKindOfClass:[NSString class]] ? uriString : @"";
  CGFloat radius = MAX(0, blurRadius.doubleValue);
  if (uri.length == 0) {
    resolve(nil);
    return;
  }

  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    NSString *cachePath = LXBlurredBackgroundCachePath(uri, radius);
    if (cachePath.length == 0) {
      resolve(nil);
      return;
    }
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:cachePath]) {
      resolve(nil);
      return;
    }

    NSString *colorPath = LXBlurredBackgroundColorPath(cachePath);
    if (colorPath.length > 0) {
      NSString *cachedColor = [NSString stringWithContentsOfFile:colorPath
                                                       encoding:NSUTF8StringEncoding
                                                          error:nil];
      cachedColor = [cachedColor stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
      if (cachedColor.length > 0) {
        resolve(cachedColor);
        return;
      }
    }

    UIImage *image = [UIImage imageWithContentsOfFile:cachePath];
    NSString *colorHex = image ? LXAverageColorHexOfImage(image) : nil;
    if (colorHex.length == 0) {
      resolve(nil);
      return;
    }
    if (colorPath.length > 0) {
      [colorHex writeToFile:colorPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    resolve(colorHex);
  });
}

// 【第 268 轮】同步查背景缓存：① 本地缓存图（模糊图 / blur=0 副本）是否已落盘 ② 平均色文件是否已有。
// 只做一次 stat + 读几十字节文本，供 JS 在 push 前与页面首帧同步拿到 file:// 地址与平均色——
// 等一次异步桥的 1~2 帧就是「进详情/设置页闪一下白」。
RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(getCachedBlurredPicSync:(NSString *)uriString blurRadius:(NSNumber *)blurRadius) {
  NSString *uri = [uriString isKindOfClass:[NSString class]] ? uriString : @"";
  CGFloat radius = MAX(0, blurRadius.doubleValue);
  if (uri.length == 0) return nil;
  NSString *cachePath = LXBlurredBackgroundCachePath(uri, radius);
  if (cachePath.length == 0) return nil;
  if (![[NSFileManager defaultManager] fileExistsAtPath:cachePath]) return nil;
  return [NSURL fileURLWithPath:cachePath].absoluteString;
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(getCachedBgPicColorSync:(NSString *)uriString blurRadius:(NSNumber *)blurRadius) {
  NSString *uri = [uriString isKindOfClass:[NSString class]] ? uriString : @"";
  CGFloat radius = MAX(0, blurRadius.doubleValue);
  if (uri.length == 0) return nil;
  NSString *cachePath = LXBlurredBackgroundCachePath(uri, radius);
  if (cachePath.length == 0) return nil;
  NSString *colorPath = LXBlurredBackgroundColorPath(cachePath);
  if (colorPath.length == 0) return nil;
  NSString *cachedColor = [NSString stringWithContentsOfFile:colorPath
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil];
  cachedColor = [cachedColor stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  return cachedColor.length > 0 ? cachedColor : nil;
}

// 当前安装包的版本号（CFBundleShortVersionString，CI 构建时按日期注入，如 20260926）。
// 「关于」页展示用：JS 侧 package.json 里的 version 只是打包时的快照，可能与实际安装的包不一致，
// 所以必须从运行中的主包读取。
RCT_REMAP_METHOD(getVersionInfo,
                 getVersionInfoWithResolver:(RCTPromiseResolveBlock)resolve
                 rejecter:(RCTPromiseRejectBlock)reject) {
  NSDictionary *info = [NSBundle mainBundle].infoDictionary;
  NSString *version = info[@"CFBundleShortVersionString"];
  if (version.length == 0) version = info[@"CFBundleVersion"];
  resolve(version ?: @"");
}

// 安全区 insets：JS 侧据此给底部面板/列表补 padding，避免最后一行被 Home 指示器
// （iPhone 刘海/灵动岛机型底部约 34pt）或 iPad 底部区域遮挡。
// iOS 13+ 必须走 UIWindowScene 取 keyWindow：多场景/分屏下 UIApplication.keyWindow 可能为 nil。
RCT_REMAP_METHOD(getSafeAreaInsets,
                 getSafeAreaInsetsWithResolver:(RCTPromiseResolveBlock)resolve
                 rejecter:(RCTPromiseRejectBlock)reject) {
  dispatch_async(dispatch_get_main_queue(), ^{
    UIEdgeInsets insets = UIEdgeInsetsZero;
    if (@available(iOS 13.0, *)) {
      UIWindow *keyWindow = nil;
      for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
          if (window.isKeyWindow) {
            keyWindow = window;
            break;
          }
        }
        if (keyWindow != nil) break;
      }
      if (keyWindow != nil) insets = keyWindow.safeAreaInsets;
    }
    resolve(@{
      @"top": @(insets.top),
      @"bottom": @(insets.bottom),
      @"left": @(insets.left),
      @"right": @(insets.right),
    });
  });
}

@end

// ============================================================================
// Tab 栏收起跟踪器（iOS 26 风格：列表滚动收起、回顶展开、点收起按钮手动展开）
// ============================================================================
// 监听主界面的滚动视图（Home 各页歌曲列表、搜索页列表……无需逐页接线）：
// swizzle -[RCTScrollView scrollViewDidScroll:]，原生侧维护收起状态机
// （offset > LXTabBarCollapseOffset 收起 / ≤ LXTabBarExpandOffset 展开，中间为迟滞区防抖，
// 两个门限的定义与取值见下方常量），仅在状态变化时把
// tabBarCollapseChanged 事件发给 JS——滚动事件本身不过桥，性能无损。
// 状态变化经 NSNotification 通知 UtilsModule 转发（避免跨模块拿 bridge 实例）。
//
// 【第 63 轮】曾把驱动范围收窄成「属于主界面 + 主界面正露着 + 不在转场里」三门
//（LXScrollViewDrivesTabBar），为的是挡住「进入播放详情页时，歌词列表挂载即自动滚到
// 当前行」这一个动作把 Home 的 tab 栏一起收起。但那条门靠「沿响应链上溯到的 VC 是不是
// 导航栈的 firstObject」判断——RNN 的屏幕 VC 是嵌在它自己的容器 VC 里的，这个条件在全
// App 恒为假：于是**任何**滚动都不再驱动状态机，也就是用户第 64 轮第 1 条报的
//「迷你播放器栏和底部 tab 栏不会合并了」。
//
// 【第 64 轮第 1 条】用户原话：「迷你播放器栏和底部 tab 栏不会合并了，需要恢复，但是要
// 避免闪的问题」。恢复 = 驱动范围回到「挂在窗口上即可」（与第 63 轮之前逐字一致）；「避免
// 闪」改由两条**不依赖视图层级**的规则承担，它们拦住的正是第 63 轮想拦的那件事：
//   ① **只有用户主动的滚动才改变状态**（手指按着拖 / 松手后的惯性）。程序化滚动
//      （歌词列表挂载时的 scrollToOffset、列表数据变化后的自动归位……）一律不算。
//      判据取 panGestureRecognizer.state：手指参与的全程（Began/Changed/Ended）都算主动，
//      而惯性滑行期间 pan 一直停在 Ended —— isDecelerating 分不开「setContentOffset:animated:」
//      和惯性，pan 状态分得开。
//   ② **谁收起的谁负责展开**：把栏收起的那个列表被记住（弱引用，销毁即归零），别的列表
//      在 Home 被盖住期间程序化滚到顶部不许把栏展开 —— 否则「主界面滚到深处 → 进详情页
//      → 返回」会莫名其妙看到栏又展开了。
// 剩下的「布局在玻璃冻着的时候变化」由 JS 侧兜底：utils/tabBarCollapse.ts 在 Home 被盖住 /
// 转场窗口期间只记账不下发，等玻璃真的醒来（转场按住门松开）再一次性落地。
//
// 【第 65 轮第 2 条】用户原话：「迷你播放器栏和底部tab栏的合并触发设置为容易触发，目前不
// 容易触发」。触发门限从 48 / 2 降到 16 / 8（见下方 LXTabBarCollapseOffset / ExpandOffset）：
// 随手往下一滑就合并、回到接近顶部就展开。**规则一条没动**（主动滚动 / 手动展开门 / 驱动者
// 守卫全部照旧），只调门限 —— 用户要的是「更容易触发」，不是「无条件触发」。
static BOOL LXTabBarCollapsedState = NO;
static IMP LXOrigRCTScrollViewDidScroll = NULL;
// 驱动者（谁收起的谁负责展开）：弱引用，列表被销毁/重建后自动归零 = 谁都可以重新接管
static __weak UIScrollView *LXTabBarCollapseDriver = nil;
// 触发门限【第 65 轮第 2 条】用户原话：「迷你播放器栏和底部tab栏的合并触发设置为容易触发，
// 目前不容易触发」。第 31 轮定的 48 / 2 对「随手滑一下」太钝：下滑不到 48pt 不合并、回顶
// 要回到 2pt 以内才展开。降到 16 / 8（中间仍留 8pt 迟滞区，防顶部抖动来回切换）。
// 【第 69 轮第 4 条】用户原话：「迷你播放器栏的收缩功能，上下滑动时会收缩，当前灵敏度有点低，
// 很难触发，请增加灵敏度，使其变得容易收缩」。16 / 8 对「快速轻扫一下」仍然偏钝 —— 手指抬起
// 得早、offset 还没走出 16pt，惯性那一截又因为 pan 判据的门（见下）不一定算数。这一轮两件事
// 一起做：门限再降到 8 / 4（迟滞区仍留 4pt，防顶部抖动来回切换），以及把「用户主动的滚动」
// 判据补上惯性那一段（LXGlassIsUserDrivenScroll）。
// 【第 70 轮第 1 条】用户原话：「迷你播放器栏的收缩功能，太灵敏了，恢复一点」。第 69 轮降到
// 8 / 4 又滑到了另一头：8pt 差不多是手指抖一下就走过的距离，加上判据刚补了惯性（轻扫也算数），
// 整条手感偏过敏。本轮**只把门限收回来、判据一个字不动**（轻扫仍然算数，第 69 轮第 4 条的口径
// 保住）：8 / 4 → 12 / 6，迟滞区仍留 6pt（防顶部抖动来回切换）。
// 两个数只在这里出现一次 —— 以后调手感改这两行，状态机的结构一个字不用动。
static const CGFloat LXTabBarCollapseOffset = 12;
static const CGFloat LXTabBarExpandOffset = 6;

// 【第 75 轮第 3 条】收起 / 展开的**最短驻留**（秒）：用户原话「上下滑动时，感觉迷你播放器栏和
// 底部 tab 栏收缩和展开会出现抖动，不要短时间出现又收缩又展开的情况」。迟滞区（12 / 6）只管
// 「当前 offset 落在哪」，管不住「外推落点在边界附近来回跨」——手指在门限附近抖动、或在惯性尾巴
// 上连续两次 fling，都会让 judgeY 一个来回同时越过两个门限，状态机就收缩 → 展开 → 收缩地跳。
// 收起 / 展开动画本身 220ms，所以驻留必须比它长：0.35s 意味着一次翻转落地后至少 350ms 内不再
// 接受反向翻转（同向的重复请求本就由 LXSetTabBarCollapsed 的同值短路吃掉，不占驻留）。
// 两道门分别落在滚动驱动的两个分支上：**收起侧无条件过门**（那条路本来就只在 userDriven 分支
// 里，且手势事件连绵，挡一次下一拍重来）；**展开侧只对手势过门**（程序化归位只有一两个事件，
// 挡掉就永远没人重试 = 卡在收起态）。手点收起按钮的展开是显式意图，不过门，但**记一次翻转** ——
// 免得刚点完就被一次反向下滑顶回去。
static CFTimeInterval LXTabBarLastFlipTime = 0;
static const CFTimeInterval LXTabBarMinDwellSeconds = 0.35;
/** 手点展开那条显式通道用：只记时刻、不过驻留门（前置声明在本区块之前）。 */
static void LXTabBarNoteFlip(void) {
  LXTabBarLastFlipTime = CACurrentMediaTime();
}
/** 距上一次翻转是否已过最短驻留；过了就顺手把这一刻记为新的翻转时刻（调用方随后必须真的翻）。
 *  首次调用（从未翻过）直接放行 —— 冷启动那一次不该被罚 0.35s。 */
static BOOL LXTabBarDwellElapsed(void) {
  CFTimeInterval now = CACurrentMediaTime();
  if (LXTabBarLastFlipTime > 0 && now - LXTabBarLastFlipTime < LXTabBarMinDwellSeconds) return NO;
  LXTabBarLastFlipTime = now;
  return YES;
}

static void LXSetTabBarCollapsed(BOOL collapsed) {
  if (LXTabBarCollapsedState == collapsed) return;
  LXTabBarCollapsedState = collapsed;
  [[NSNotificationCenter defaultCenter] postNotificationName:LXTabBarCollapseChangedNotification
                                                      object:nil
                                                    userInfo:@{ @"collapsed": @(collapsed) }];
}

// 【第 66 轮第 1 条】滚动速度采样：定义在下面「玻璃冻结前贴落点」区块里，本回调每个滚动
// 事件顺手喂一拍（喂在 tab 栏那几道门之前 —— 那几道门管的是「谁有权改变收起状态」，
// 与「列表滑多快」无关）。声明前置，因为定义在下面的区块。
static void LXGlassSampleScrollVelocity(UIScrollView *scrollView);

// 【第 69 轮第 3/4 条】这两个也定义在下面那个区块里（要读那里的采样账本：手指有没有参与过
// 这一串滚动、惯性还在不在、速度多少、衰减比例量到了多少），这里只前置声明。
//   · LXGlassIsUserDrivenScroll —— 状态机的「用户主动的滚动」判据（补上惯性那一段）；
//   · LXGlassPredictedRestOffsetY —— 惯性落点（判定用「本来会停在哪」而不是「现在在哪」）。
static BOOL LXGlassIsUserDrivenScroll(UIScrollView *scrollView);
static CGFloat LXGlassPredictedRestOffsetY(UIScrollView *scrollView);

static void LX_RCTScrollView_scrollViewDidScroll(id self, SEL _cmd, UIScrollView *scrollView) {
  if (LXOrigRCTScrollViewDidScroll != NULL) {
    ((void (*)(id, SEL, UIScrollView *))LXOrigRCTScrollViewDidScroll)(self, _cmd, scrollView);
  }
  // 【第 66 轮第 1 条】滚动速度采样（给「玻璃冻结前贴落点」用，见下方同名区块）。
  // 放在 tab 栏那几道门**之前**：它是独立的一件事，不受「程序化滚动不算」「手动展开门」
  // 等状态机规则影响 —— 那些规则管的是「谁有权改变收起状态」，这里只关心「列表滑多快」。
  LXGlassSampleScrollVelocity(scrollView);
  // 挂在窗口上才算数（被移出层级的列表滚动事件不算）。这是第 63 轮之前唯一的门，
  // 也是现在唯一的门——它只是一次指针比较，不像原来的门要在每个滚动事件里沿响应链
  // 上溯找 VC（60~120 次/秒的热路径，第 64 轮的省电口径顺手把这段省掉了）。
  UIView *host = [self isKindOfClass:[UIView class]] ? (UIView *)self : (UIView *)scrollView;
  if (host.window == nil) return;
  // 用户主动的滚动（含松手后的惯性）：判据见 LXGlassIsUserDrivenScroll —— 手指接触期间直接
  // 放行；手指抬起之后靠「这一串滚动是手指开的头 + 还在惯性里」放行（第 69 轮第 4 条把惯性
  // 这一段补上：轻扫一下就该合并，不该只有「手指一直按着拖」才算数）。
  BOOL userDriven = LXGlassIsUserDrivenScroll(scrollView);
  // 【第 73 轮第 4 条】滚动实时档：用户主动的滚动期间玻璃背后那一整幅都在动，而玻璃的采景 /
  // 渲染恒压在静止档 30fps（那是为**静止背景**定的档），列表却以 60~120fps 在动 —— 透过的
  // 画面系统性落后 1~3 拍，就是用户报的「上下滑动过程优化，目前感觉画面有点抖动，不平滑流畅」。
  // 这里只把「用户正在滚动」这一事实递给 Kit（见 LXGlassFreezeHook.h 的反向桥）：Kit 侧记一个
  // 0.3s 的滚动窗口，窗口内采景 / 渲染走实时档（与横滑的 `live` prop、透镜抬起同一档），
  // 到期自己落回静止档 —— 一行 Notify，档位不在这里判。
  // 判据复用上面刚算好的 userDriven（与 tab 栏收起状态机同一道门）：程序化滚动
  //（歌词自动跟随那类）不算 —— 不为了看不见的手势把全屏玻璃提到 60fps。
  if (userDriven) LXGlassNotifyScrollActivity();
  // 【第 69 轮第 3 条】判定用「惯性落点」而不是「当前点」。用户原话：「迷你播放会收缩和展开，
  // 会向下向上滑动，会有惯性，所以会导致切换到其他界面时固定的帧和返回后的帧不一致……
  // 需要在切换到其他界面时就已经算好返回时固定的帧的内容」。玻璃冻的是**未来**那几百毫秒的
  // 画面：只要收起/展开发生在冻结之后，返回后的几何就和冻结帧对不上（用户看到的那一下刷新）。
  // 所以这里问的是「这条惯性本来会停在哪」：停车点越过门限 = 现在就把状态定下来，JS 才来得及
  // 在冻结之前把布局落地。手指按着拖 / 已经停下来时不预测（LXGlassPredictedRestOffsetY
  // 内部保证返回当前值），与原口径逐字一致。
  CGFloat judgeY = LXGlassPredictedRestOffsetY(scrollView);
  if (judgeY > LXTabBarCollapseOffset) {
    // 程序化滚动不许收起（歌词列表挂载自动滚到当前行 = 用户第 63 轮第 1 条报的
    //「突然进入播放详情页就变成合并状态」）
    if (!userDriven) return;
    // 【第 74 轮第 1 条】落点越过门限只说明「松开手之后会滑过去」，还要**当前位置**真的走出
    // 顶部迟滞区才判收起。顶/底被甩出边界之后的**回弹**会把 offset 从越界处拉回边界，而穿过
    // 边界那一刻的速度方向与「刚从顶部往下滑」完全相同（都朝内容下方），外推于是给出一个很
    // 深的落点：状态机在列表明明停在顶部时把它判成收起，等弹簧在边界停稳（offset = 0）又判回
    // 展开 —— 用户第 74 轮报的「向上滑到顶部碰撞时，展开/收起抽动一下」「滑动过程中出现展开
    // 跳动」。第 71 轮的 LXGlassLegalRestOffsetY 只堵住了「offset 还在越界区」的那几帧，
    // 回弹穿过边界之后的那一段没有覆盖，这里补上。
    // 加上这一条后：回弹全程 current ≤ 展开门限 ⇒ 不可能判收起；真正的下滑 / fling 跨过展开
    // 门限只要一两帧，收起最多晚一两帧发生 —— 第 69 轮第 4 条「轻扫一下就该合并」的口径保住
    //（轻扫时当前点本来就已经走出 12pt，只有「手指是在顶部 6pt 之内抬起的」那一种才晚一拍）。
    if (scrollView.contentOffset.y <= LXTabBarExpandOffset) return;
    // 点过收起按钮手动展开的（第 31 轮口径：保持到列表重新离开顶部）：不被一次拖动收回去
    if (LXTabBarManualExpanded) return;
    // 【第 75 轮第 3 条】最短驻留：刚翻过就不许立刻反向翻（见 LXTabBarDwellElapsed）
    if (!LXTabBarDwellElapsed()) return;
    LXTabBarCollapseDriver = scrollView;
    LXSetTabBarCollapsed(YES);
  } else if (judgeY <= LXTabBarExpandOffset) {
    // 展开：驱动者自己（同一列表滚回顶部，含程序化的归位）或用户主动拖的滚动都可以；
    // 别的列表在 Home 被盖住期间程序化滚到顶部不算（见 ②）
    if (!userDriven && LXTabBarCollapseDriver != nil && LXTabBarCollapseDriver != scrollView) return;
    if (userDriven) LXTabBarCollapseDriver = scrollView;
    // 【第 75 轮第 3 条】最短驻留，但**只对真手势**（userDriven）：手势期间事件连绵不断，被挡掉
    // 的那一次下一拍就会重来；程序化归位（切页 / 列表重建后滚回顶部）往往只有一两个滚动事件，
    // 挡掉就再没人来重试 —— 那会把状态机**卡在收起态**，正是第 64 轮用户报过的「合并了不展开」。
    if (userDriven && !LXTabBarDwellElapsed()) return;
    LXTabBarManualExpanded = NO;
    LXSetTabBarCollapsed(NO);
  }
  // (LXTabBarExpandOffset, LXTabBarCollapseOffset] 迟滞区：保持当前状态，避免顶部抖动来回切换
}

@interface LXTabBarCollapseSetup : NSObject
@end
@implementation LXTabBarCollapseSetup

+ (void)load {
  Method method = class_getInstanceMethod([RCTScrollView class], @selector(scrollViewDidScroll:));
  if (method == nil) return;
  LXOrigRCTScrollViewDidScroll = method_getImplementation(method);
  method_setImplementation(method, (IMP)LX_RCTScrollView_scrollViewDidScroll);
}

@end

// ============================================================================
// 玻璃冻结前贴落点：把正在惯性滑行的列表直接放到它「本来会滑到」的位置
// ============================================================================
// 【第 66 轮第 1 条】用户原话：「迷你播放器栏和底部 tab 栏透过的画面，例如正在向下滑动当前
// 列表，然后突然点击进入播放详情页，迷你播放器栏和底部 tab 栏透过的画面是停留在进入播放详情
// 页前的画面，而返回时，向下滑动的列表还会向下移动一点距离，这样迷你播放器栏和底部 tab 栏
// 透过的画面就会和进入详情页前的画面不一致，造成短暂的显示错误并闪一下，这样解决办法是，
// 计算进入页面前列表的滑动速度并计算出将要滑到的位置，然后返回时直接显示这个位置就行，如果
// 进入页面前列表的滑动速度为0，这为静止显示即可，如果速度不为0，则将用此方法显示透过的
// 实时画面。」
//
// 机制：底部两块玻璃（迷你播放器栏 / tab 栏）逐帧把背后的画面采进纹理再折射（vendored
// LiquidGlassKit 的液态档），被压栈页盖住 / 转场期间渲染循环被暂停省电，CAMetalLayer 上
// 留着「暂停前最后一次画的」那一帧。只要列表在冻结**之后**还动过，冻结帧与返回后的实时
// 画面就不一致 —— 用户看到的就是那一下闪。
//
// 本段做用户要的那件事，且**只在冻结前那一刻**做：
//   ① 在既有滚动回调里采样速度（每帧一次差分；只记用户主动的滚动，含松手后的惯性）；
//   ② 玻璃冻结前（Kit 经 LXGlassNotifyWillFreeze 同步回调进来）把正在惯性滑行的列表直接
//      贴到按当前速度算出的预测落点，并**停掉惯性**；
//   ③ 玻璃随后采一帧「定格」（LiquidGlassView.handlePauseForFreeze）—— 于是冻结帧 =
//      落点画面 = 返回后第一帧的画面，两边一致，闪消失。
// 速度为 0 / 已经停下来时什么都不做：静止显示即可（用户口径原话：「如果进入页面前列表的
// 滑动速度为0，这为静止显示即可」）。
//
// 为什么必须在冻结前贴、而不是返回时再贴：「返回时贴」只能改返回**之后**的画面，冻结帧还是
// 旧的 —— 闪照旧，而且新旧差值更大（老画面 vs 新落点）。只有把落点提前到冻结之前，两帧才会
// 一样。反过来说，本段不贴也没关系：贴的落点就是这条惯性本来会停的地方（指数减速求和），
// 所以用户看到的是「列表提前到了它本来就要到的位置」，不是「列表被挪走了」。
static __weak UIScrollView *LXGlassSettleScrollView = nil;   // 最近一次主动滚动的列表
static CGFloat LXGlassSettleLastOffsetY = 0;                  // 采样基准（上一次回调的 offset.y）
static CFTimeInterval LXGlassSettleLastSampleAt = 0;          // 采样时刻（CACurrentMediaTime）
static CGFloat LXGlassSettleVelocity = 0;                     // 速度（pt/s，正 = 向下滚 = offset 增大）
// 采样过期上限：超过它就不再相信手上的速度（惯性早停了，或者列表已被移出层级）。
// 取 0.5s 是因为点击 → 过桥 → 下发 props 这段通常只有几十毫秒，而 0.5s 之后按下面的
// 衰减折算出来的速度已经小到走不出 0.5pt（见 LXGlassSettleMinDistance），本来就该静止。
static const CFTimeInterval LXGlassSettleSampleMaxAge = 0.5;
// 落点与当前位置差不到这个距离就不动（「速度为 0 = 静止显示」的判据落在这里）。
static const CGFloat LXGlassSettleMinDistance = 0.5;
// 【第 69 轮第 3 条】「这一串滚动是手指开的头」：手指接触期间置 YES，滚动彻底停下来
//（既没有手指、也不在惯性里）才复位。为什么要它：手指抬起后 panGestureRecognizer 很快
// 回到 Possible，而列表还在按指数减速往前走 —— 只认 pan 状态的话，惯性这一整段既采不到
// 速度（老账本停在抬起那一刻）、也算不上「用户主动的滚动」。用户第 69 轮第 3 条原话
// 「你那列表在冻结之后还在自己往下滑」报的正是惯性这一段没被记账。
static BOOL LXGlassSettleUserRun = NO;
// 【第 69 轮第 3 条】实测的衰减比例（每毫秒保留多少）。用户原话：「减速的速度小了点，
// 还是有偏差」—— 预测落点用的是 scrollView.decelerationRate 这个**名义值**，真实衰减跟它
// 并不总是一致（同一 rate 在不同刷新率 / 系统版本上还会差一点），差一点就是几百毫秒后
// 几十 pt 的偏差。惯性期间本来就有连续的速度采样，顺手用相邻两拍把真实比例量出来：
//   v2 / v1 = rate^(间隔毫秒)  ⇒  rate = exp( ln(v2/v1) / 间隔毫秒 )
// 量不到（间隔太短、方向变了、比值离谱）就退回名义值。0 = 还没量到。
static CGFloat LXGlassSettleMeasuredRate = 0;
// 实测比例是哪个列表量到的（弱引用）：换了列表就作废 —— decelerationRate 是每个列表各自
// 的属性（RN 的 prop 可以单独改），别人的读数不能拿来用。
static __weak UIScrollView *LXGlassSettleRateOwner = nil;
static CGFloat LXGlassSettlePrevVelocity = 0;   // 上一拍速度（量比例用）
static CFTimeInterval LXGlassSettlePrevVelocityAt = 0;
// 量比例的两拍间隔下限：太短的比值是两个同帧噪声相除，没意义（120Hz 下相邻两拍只有 8ms）。
static const CFTimeInterval LXGlassSettleRateMinSpan = 0.012;

// 实测衰减比例：只在「手指已离开 + 还在惯性」时量（手指按着拖是匀速输入，比值恒为 1，
// 量出来的「比例」是假的）。
static void LXGlassMeasureDecayRate(UIScrollView *scrollView, CGFloat velocity, CFTimeInterval now) {
  if (LXGlassSettleRateOwner != scrollView) {
    LXGlassSettleRateOwner = scrollView;
    LXGlassSettleMeasuredRate = 0;
    LXGlassSettlePrevVelocityAt = 0;
  }
  if (LXGlassSettlePrevVelocityAt <= 0) {
    LXGlassSettlePrevVelocity = velocity;
    LXGlassSettlePrevVelocityAt = now;
    return;
  }
  CFTimeInterval span = now - LXGlassSettlePrevVelocityAt;
  // 间隔还不够就先留着旧基准（下一拍间隔更大），攒够一次有效测量再滚动基准
  if (span < LXGlassSettleRateMinSpan) return;
  LXGlassSettlePrevVelocity = velocity;
  LXGlassSettlePrevVelocityAt = now;
  // 惯性里速度只会变小；乘积分正判同方向，> 1 一点点属于采样抖动，直接弃用
  if (fabs(velocity) <= 40 || velocity * LXGlassSettlePrevVelocity <= 0) return;
  double ratio = (double)fabs(velocity) / (double)fabs(LXGlassSettlePrevVelocity);
  if (!(ratio > 0.02 && ratio < 1.02)) return;
  double rate = exp(log(ratio) / (span * 1000.0));
  // 合理区间：UIKit 两档（fast 0.99 / normal 0.998）的邻域。明显离谱的读数不留 ——
  // 一次坏采样会把落点算飞，比不量还糟。
  if (!(rate > 0.985 && rate < 0.9995)) return;
  // 指数平滑：单帧比值噪声不小，量到的比例只在每拍往里挪 40%
  LXGlassSettleMeasuredRate = LXGlassSettleMeasuredRate > 0
    ? (CGFloat)((double)LXGlassSettleMeasuredRate * 0.6 + rate * 0.4)
    : (CGFloat)rate;
}

// 当前该用哪个衰减比例：实测优先（同一个列表量到的才算），没有实测退回名义值
//（RN 的 decelerationRate prop 可以改，所以运行时读；读不到再退回 normal 档）。
static CGFloat LXGlassSettleDecayRate(UIScrollView *scrollView) {
  if (LXGlassSettleMeasuredRate > 0 && LXGlassSettleRateOwner == scrollView) {
    return LXGlassSettleMeasuredRate;
  }
  CGFloat rate = scrollView.decelerationRate;
  if (!(rate > 0 && rate < 1)) rate = UIScrollViewDecelerationRateNormal;
  return rate;
}

// 剩余距离 = v × 1ms / (1 - rate)：v[pt/s] × 0.001s 是这一毫秒走的路，之后每毫秒乘 rate，
// 等比数列求和 ⇒ v × 0.001 / (1 - rate)。（normal 档下 ≈ v/2000 秒的位移，即速度的一半）
// 采样点到「此刻」之间隔了 age，速度自己也在按同一个比例衰减：先折算到此刻再求和，
// 否则落点会算远一截。
static CGFloat LXGlassRemainingDistance(UIScrollView *scrollView, CFTimeInterval age) {
  CGFloat rate = LXGlassSettleDecayRate(scrollView);
  CGFloat velocity = LXGlassSettleVelocity;
  if (age > 0.001) velocity *= (CGFloat)pow((double)rate, (double)(age * 1000.0));
  return velocity * 0.001 / (1 - rate);
}

// 【第 69 轮第 3/4 条】「这一串滚动有手指参与」：手指接触期间直接算；手指抬起后靠
// 「手指开的头（LXGlassSettleUserRun）+ 还在惯性里」算。程序化滚动两条都不满足
//（没有手指、也没有用户开的头），第 63 轮那道门原样保住。
static BOOL LXGlassIsUserDrivenScroll(UIScrollView *scrollView) {
  if (scrollView.panGestureRecognizer.state != UIGestureRecognizerStatePossible) return YES;
  return scrollView.isDecelerating && LXGlassSettleScrollView == scrollView && LXGlassSettleUserRun;
}

// 【第 71 轮第 1 条】合法滚动范围的**唯一出处**（此前只有「冻结前贴落点」那一处算过它，
// 惯性落点预测根本没看这个范围 —— 用户本轮报的两个现象都出在这个缺口上）。
//   minY = 内容顶端（= 顶部 inset 的负值，下拉刷新持位时它会跟着 inset 一起变）
//   maxY = 内容底端；内容比视口还短时两者取等（那种列表压根滚不动，任何 offset 都算越界）
static void LXScrollViewLegalRangeY(UIScrollView *scrollView, CGFloat *outMinY, CGFloat *outMaxY) {
  CGFloat minY = -scrollView.adjustedContentInset.top;
  CGFloat maxY = scrollView.contentSize.height - scrollView.bounds.size.height
               + scrollView.adjustedContentInset.bottom;
  if (maxY < minY) maxY = minY;
  *outMinY = minY;
  *outMaxY = maxY;
}

// 【第 71 轮第 1 条】把「预测落点」修正成列表**真会停的地方**。用户本轮原话：
//   「迷你播放器栏收缩有问题，主界面向下拉刷新时，回弹跳动幅度过大，上下滑动时存在跳跃卡顿」。
// 等比外推（LXGlassRemainingDistance 的 v×0.001/(1-rate)）只对**自由滑行**成立。橡皮筋区段
// （offset 已经跑出合法范围）不是自由滑行 —— 它是被弹簧拉回边界的，在那一段照搬公式会算出一个
// **方向相反**的落点：
//   · 下拉刷新松手那一瞬：offset 还在 -80 上下（越界），列表正被弹回顶部（速度为正 = 朝内容
//     下方），公式给出 -80 + 上百 pt = +几十上百 pt ⇒ 判定值当场越过收起门限 ⇒ 迷你播放器栏
//     立刻飞向左下角合并，等列表真的弹回顶部又判成展开 ⇒ 用户看到的「回弹跳动幅度过大」；
//   · 顶/底被甩出边界之后的回弹同理（快速上滑到顶必带一次回弹）⇒ 每次到顶都闪一下 =
//     用户报的「上下滑动时存在跳跃卡顿」。
// 所以：当前 offset 已越界 ⇒ 落点就是那个边界本身（弹簧必定把它拉回边界，外推在这里没有
// 意义）；没越界 ⇒ 外推值也要夹回范围内（列表不可能停在范围外，弹回来的是它自己）。
// 两个消费方共用这一份口径：① tab 栏状态机的判定值；② 冻结前贴落点 —— 那一处原来只夹「内容
// 范围」，越界的 -80 会被外推到内容里 +120，冻结帧与返回后的画面都停在错的位置上。
// 第 69 轮第 3 条「判定用落点而不是当前点」的口径一个字没动，只是落点这回算对了。
static CGFloat LXGlassLegalRestOffsetY(UIScrollView *scrollView, CGFloat currentY, CGFloat restY) {
  CGFloat minY = 0;
  CGFloat maxY = 0;
  LXScrollViewLegalRangeY(scrollView, &minY, &maxY);
  // 判据读的是**当前** offset（「我是不是已经在橡皮筋里」），不是落点：写成 restY 就等于只剩
  // 一个普通的夹取，橡皮筋那一段照旧被外推 —— 本轮要修的就是它。
  if (currentY < minY) return minY;
  if (currentY > maxY) return maxY;
  if (restY < minY) return minY;
  if (restY > maxY) return maxY;
  return restY;
}

// 【第 69 轮第 3 条】惯性落点：当前 offset.y + 剩余距离（与 settle 同一套公式），再经
// LXGlassLegalRestOffsetY 修正到「真会停的地方」（橡皮筋区段取边界，【第 71 轮第 1 条】）。
// 只有「手指开的头 + 还在惯性里 + 账本没过期」才给预测值，其余一律返回当前 offset.y
//（=「速度为 0 就静止显示」的原口径，逐字保留）。
static CGFloat LXGlassPredictedRestOffsetY(UIScrollView *scrollView) {
  CGPoint offset = scrollView.contentOffset;
  if (!scrollView.isDecelerating) return offset.y;
  if (LXGlassSettleScrollView != scrollView || !LXGlassSettleUserRun) return offset.y;
  if (LXGlassSettleLastSampleAt <= 0) return offset.y;
  CFTimeInterval age = CACurrentMediaTime() - LXGlassSettleLastSampleAt;
  if (age > LXGlassSettleSampleMaxAge) return offset.y;
  return LXGlassLegalRestOffsetY(scrollView, offset.y,
                                 offset.y + LXGlassRemainingDistance(scrollView, age));
}

static void LXGlassSampleScrollVelocity(UIScrollView *scrollView) {
  // 只记**用户主动的滚动**：pan 停在 Possible 说明是程序化滚动（歌词列表挂载时自动滚到当前
  // 行、列表数据变化后的自动归位……），那些的终点是代码定的、不是惯性滑出来的，不参与预测。
  // 判据与 tab 栏状态机的「主动滚动门」同源（panGestureRecognizer.state）。
  // 【第 69 轮第 3 条】惯性滑行这一段也要采（判据见 LXGlassIsUserDrivenScroll）：手指抬起后
  // pan 回到 Possible，而列表还在往前走 —— 老账本停在抬起那一刻的速度/时刻上，等用户过几百
  // 毫秒才点进去，"冻结前贴落点" 会直接判成「账本过期」而放弃，列表于是继续滑 = 用户报的
  // 「冻结帧和返回后的画面差着一个时间差」。
  BOOL fingerOn = scrollView.panGestureRecognizer.state != UIGestureRecognizerStatePossible;
  // 滚动彻底停了（手指不在、惯性也不在）：这一串到此为止，下一次滚动重新开一串。
  // 判据必须是「有没有在动」，不能写成「算不算用户主动」—— 手指刚抬起的那一帧 pan 已经回到
  // Possible 而 isDecelerating 还没翻起来，按后者清标记会把整段惯性丢掉（本轮要修的就是它）。
  if (!fingerOn && !scrollView.isDecelerating && LXGlassSettleScrollView == scrollView) {
    LXGlassSettleUserRun = NO;
  }
  if (!LXGlassIsUserDrivenScroll(scrollView)) return;
  CGPoint offset = scrollView.contentOffset;
  CFTimeInterval now = CACurrentMediaTime();
  if (LXGlassSettleScrollView == scrollView) {
    CFTimeInterval dt = now - LXGlassSettleLastSampleAt;
    // dt 太小的重复回调（同一毫秒内两次 scrollViewDidScroll）差分噪声极大（除以接近 0 的
    // dt 会算出荒谬速度）：这一拍不算，沿用上一次的速度。
    if (dt >= 0.004) {
      CGFloat velocity = (CGFloat)((offset.y - LXGlassSettleLastOffsetY) / dt);
      if (!fingerOn) LXGlassMeasureDecayRate(scrollView, velocity, now);
      LXGlassSettleVelocity = velocity;
    }
  } else {
    // 换了列表（或上一次贴完落点把账本清了）：上一次的速度属于别人，不能拿来用，
    // 只建立一个基准，下一次回调才算出速度。（实测到的衰减比例跟着它的列表走，见
    // LXGlassSettleRateOwner —— 同一个列表多量几串更准，换了列表才作废。）
    LXGlassSettleScrollView = scrollView;
    LXGlassSettleVelocity = 0;
    LXGlassSettlePrevVelocityAt = 0;
  }
  if (fingerOn) {
    // 手指参与的全程都算「用户开的头」；同时把上一串量到的两拍基准作废 —— 手指一上来就是
    // 新的输入段落，跨段落的速度比值不能拿来量衰减。
    LXGlassSettleUserRun = YES;
    LXGlassSettlePrevVelocityAt = 0;
  }
  LXGlassSettleLastOffsetY = offset.y;
  LXGlassSettleLastSampleAt = now;
}

// 【第 152 轮】刹车入口（定义在贴落点后面，避免动到那一段的契约锚点）。
static BOOL LXGlassBrakeNavScrollView(void);

// 玻璃冻结前调用（Kit：LXGlassNotifyWillFreeze → 本函数）。
// 返回 YES = 确实改动了屏幕内容（玻璃据此知道冻结帧必须重采），NO = 没动。
static BOOL LXGlassSettleDeceleratingScrollView(void) {
  // 【第 152 轮】用户口径：「滑动过程中点击、切入其他画面，就要立即去除惯性，滑轮锁住
  // 刹车」。冻结前把正在惯性滑行的滚动视图停在**当前**位置（不预测、不外推），冻结帧
  // 采到的就是用户点下去那一刻看到的画面；返回时列表不会再动，玻璃透过的画面与背景
  // 天然重合（第 148 轮担心的「贴到预测落点 = 向滑动方向跳一下」也不会发生）。
  // 历史预测 / 贴落点实现原样保留在下面，不再执行。
  BOOL braked = LXGlassBrakeNavScrollView();
  if (braked) return braked;
  return NO;
  UIScrollView *scrollView = LXGlassSettleScrollView;
  // 没有可用的列表（App 刚起来、或采样已被清）就别动
  if (scrollView == nil || scrollView.window == nil) return NO;
  // 只在**惯性滑行中**才贴：isDecelerating = 手指已离开、还在减速。
  // 速度为 0 / 手指正按着拖 / 已经停下来，一律不动（用户口径：「如果进入页面前列表的滑动
  // 速度为0，这为静止显示即可」）。手指按着拖的那种，松手前不会自己动，本来就该静止。
  if (!scrollView.isDecelerating) return NO;
  // 【第 69 轮第 3 条】还得是**手指开的头**那一串：程序化动画（代码自己的 setContentOffset）
  // 不是惯性，把它当成惯性贴到「预测落点」等于替代码改终点。
  if (!LXGlassSettleUserRun) return NO;
  CFTimeInterval now = CACurrentMediaTime();
  if (LXGlassSettleLastSampleAt <= 0) return NO;
  CFTimeInterval age = now - LXGlassSettleLastSampleAt;
  if (age > LXGlassSettleSampleMaxAge) return NO;
  // 衰减比例：实测优先（第 69 轮第 3 条，LXGlassMeasureDecayRate），量不到才用名义值
  //（UIScrollView 的减速是指数衰减：decelerationRate = 每毫秒保留的比例，normal 0.998 /
  // fast 0.99）。用户报的「减速的速度小了点，还是有偏差」就出在这两者不一致上。
  // 采样点到冻结之间隔了几十毫秒（点击 → 过桥 → 下发 props → 玻璃暂停），这段时间速度自己
  // 也在按同一个比例衰减 —— 折算到「此刻」再求和，否则落点会算远一截。
  CGFloat distance = LXGlassRemainingDistance(scrollView, age);
  CGPoint offset = scrollView.contentOffset;
  // 落点 = 当前点 + 剩余距离，再修正成「列表真会停的地方」：夹到合法滚动范围内（越界会让列表
  // 弹回去，那一下同样是「返回后画面不一致」），橡皮筋区段直接取边界 —— 两条口径都在
  // LXGlassLegalRestOffsetY 里（【第 71 轮第 1 条】把「范围」与「修正」收成一处，与 tab 栏
  // 状态机的判定值共用同一份；此前这里只夹内容范围，下拉刷新松手那一瞬的越界点会被外推到
  // 内容里几十上百 pt，冻结帧采到的是那个错位置 = 返回后画面与冻结帧对不上）。
  CGFloat targetY = LXGlassLegalRestOffsetY(scrollView, offset.y, offset.y + distance);
  if (fabs(targetY - offset.y) < LXGlassSettleMinDistance) return NO;
  // 两步 setContentOffset:animated:NO：第一下按当前位置写一次，把在途的减速动画打断
  //（UIKit 停性的惯用写法），第二下落到预测位置。两次都在主线程同步完成 —— 玻璃紧接着
  // 采景（handlePauseForFreeze）拿到的一定是贴完之后的位置。
  [scrollView setContentOffset:offset animated:NO];
  [scrollView setContentOffset:CGPointMake(offset.x, targetY) animated:NO];
  // 贴完就把账本清干净：多块玻璃各自被暂停时各回调一次（迷你播放器栏 / tab 栏 / 透镜），
  // 第二次进来必须什么都不做 —— 否则每块玻璃都会把列表再往前贴一段，彼此采到的冻结帧
  // 还不一致，等于换个方式重现「画面不一致」。
  LXGlassSettleScrollView = nil;
  LXGlassSettleVelocity = 0;
  LXGlassSettleLastSampleAt = 0;
  // 这一串到此为止（列表已经被贴到落点并停住）：下一次滚动回调重新开一串。
  // 实测到的衰减比例**留着** —— 它是这个列表（乃至这台设备）的固有属性，多量几串更准。
  LXGlassSettleUserRun = NO;
  return YES;
}

// 【第 152/155 轮】刹车：收集窗口里所有滚动视图（纵向列表、横滑 Pager 都算）。
static void LXGlassCollectScrollViews(UIView *view, NSMutableArray<UIScrollView *> *views) {
  if ([view isKindOfClass:[UIScrollView class]]) {
    [views addObject:(UIScrollView *)view];
  }
  for (UIView *subview in view.subviews) {
    LXGlassCollectScrollViews(subview, views);
  }
}

// 最近一次真正刹停画面的时刻：冻结时据此决定是否按 model 重采。
static CFTimeInterval LXGlassLastBrakeAt = 0;

static BOOL LXGlassBrakeNavScrollView(void) {
  UIWindow *window = LXGlassSettleScrollView.window;
  if (window == nil) {
    for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
      if (candidate.isKeyWindow) { window = candidate; break; }
    }
  }
  NSMutableArray<UIScrollView *> *views = [NSMutableArray array];
  if (window != nil) LXGlassCollectScrollViews(window, views);
  BOOL changed = NO;
  for (UIScrollView *scrollView in views) {
    // 手指还按着的时候是用户在拖，不是惯性：硬写偏移会和手势打架。
    if (scrollView.isTracking || scrollView.isDragging) continue;
    CGPoint model = scrollView.contentOffset;
    CGPoint visible = model;
    CALayer *presentation = [scrollView.layer presentationLayer];
    if (presentation != nil) visible = presentation.bounds.origin;
    // 惯性减速，或程序化 / 分页动画（model 已到终点、屏幕上还在走）。
    BOOL moving = scrollView.isDecelerating ||
      fabs(visible.x - model.x) > 1.0 || fabs(visible.y - model.y) > 1.0;
    if (!moving) continue;
    // 停在**当前可见**位置：惯性时与 model 一致；分页动画停在半路，不会跳回终点。
    BOOL scrollEnabled = scrollView.scrollEnabled;
    scrollView.scrollEnabled = NO;
    [scrollView setContentOffset:CGPointMake(visible.x, visible.y) animated:NO];
    scrollView.scrollEnabled = scrollEnabled;
    changed = YES;
  }
  if (changed) {
    LXGlassSettleScrollView = nil;
    LXGlassSettleVelocity = 0;
    LXGlassSettleLastSampleAt = 0;
    LXGlassSettleUserRun = NO;
    LXGlassLastBrakeAt = CACurrentMediaTime();
    // 立即提交这一拍：后面的 model 补采虽然不读合成，但 live 路径要尽快显示停住后的画面。
    [CATransaction flush];
  }
  return changed;
}

// 把「冻结前贴落点」注册给 LiquidGlassKit（Kit 在把渲染循环暂停之前同步回调进来）。
// +load 早于 main、早于任何 UI：第一次暂停之前一定已经装好。
@interface LXGlassFreezeSettleSetup : NSObject
@end
@implementation LXGlassFreezeSettleSetup

+ (void)load {
  LXGlassSetWillFreezeFn(LXGlassSettleDeceleratingScrollView);
}

@end

// ============================================================================
// 【第 126 轮】右滑返回的冻结帧刷新锚点
// ============================================================================
// 用户现场：惯性滑动中点迷你播放器进入详情 → 右滑返回。手势全程底部玻璃透过的画面
// 仍是进入详情前的冻结帧，与完全返回后的背景不一致，收尾还会闪一下。
//
// 为什么现有两条路都盖不住：
//   · JS 的三个 pop 入口只覆盖「返回按钮」；系统右滑手势不经过 JS；
//   · RNN 的 screenPopped 在交互结束时才到 —— JS 的整段放行窗口（第 125 轮）此时
//     才开，整段手势早就展示完了；
//   · 第 124 轮的原生刷新只在 JS 的 pop 入口被调用，右滑路径没人叫它。
//
// 最简单的锚点：UIKit 在交互式 pop **一开始**就会调用目标页（Home）的
// -viewWillAppear:（手势取消也会调用）。这是这条路径上最早、且完全不依赖 JS 的
// 时机。这里直接走 Kit 桥开启冻结帧刷新会话（第 130 轮起整段 60Hz 连续补帧），
// 暂停态不变。第 130 轮补的方向门：push 进来的新页同样会走 viewWillAppear，但那里
// 没有冻结帧要救，整树重采只会和新页首次布局抢主线程（「进入详情页卡顿」）。
static void (*LXOrigViewControllerViewWillAppear)(UIViewController *, SEL, BOOL) = NULL;

static void LX_UIViewController_viewWillAppear(UIViewController *self, SEL _cmd, BOOL animated) {
  if (LXOrigViewControllerViewWillAppear != NULL) {
    LXOrigViewControllerViewWillAppear(self, _cmd, animated);
  }
  // 只有「返回到这一页」（pop / 右滑返回）才需要救冻结帧。push 进来的新页
  // （movingToParentViewController / beingPresented）没有冻结帧要刷新，整树重采只会和
  // 新页首次布局抢主线程 —— 用户第 130 轮报的「进入播放详情页卡顿」。
  if (self.movingToParentViewController || self.beingPresented) return;
  LXGlassNotifyRefreshFrozenFrames();
}

@interface LXGlassReturnGestureSetup : NSObject
@end
@implementation LXGlassReturnGestureSetup

+ (void)load {
  Method method = class_getInstanceMethod([UIViewController class], @selector(viewWillAppear:));
  if (method == nil) return;
  LXOrigViewControllerViewWillAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(method);
  method_setImplementation(method, (IMP)LX_UIViewController_viewWillAppear);
}

@end

// ============================================================================
// 【第 153 轮】导航转场开始 / 结束的原生锚点
// ============================================================================
// 用户现场：滑动中切入、返回收尾时玻璃透过的画面还会更新一下（闪）。根因是冻结帧
// 抓得太晚：JS 的 paused prop 要经过 React 渲染 + 桥，常落在 push 动画开始之后；
// 返回侧又只能按时间猜「转场结束」，换帧撞在转场尾巴上。
//
// UIKit 自带两个准时锚点：
//   · -viewWillDisappear:：转场开始前（窗口还是这一屏自己的画面）→ 先刹车，再定格；
//   · -viewDidAppear:：转场真正结束 → 放开导航冻结，按静止后的完整合成恢复采景。
// 两个回调都不依赖 JS，也不猜时长。
static void (*LXOrigViewControllerViewWillDisappear)(UIViewController *, SEL, BOOL) = NULL;
static void (*LXOrigViewControllerViewDidAppear)(UIViewController *, SEL, BOOL) = NULL;

static void LX_UIViewController_viewWillDisappear(UIViewController *self, SEL _cmd, BOOL animated) {
  UIView *view = self.view;
  if (view.window != nil) {
    // 刚刹过车（手指按下时刹的）：冻结帧必须按 model 重采 —— 窗口合成比滚动位置
    // 晚一拍，读合成就是「列表停了、透过的画面还停在刹车前（上下偏移）」。
    BOOL braked = LXGlassNotifyWillFreeze();
    CFTimeInterval now = CACurrentMediaTime();
    BOOL recapture = braked || (LXGlassLastBrakeAt > 0 && now - LXGlassLastBrakeAt < 0.5);
    LXGlassNotifyFreezeInView((__bridge void *)view, recapture ? 1 : 0);
  }
  if (LXOrigViewControllerViewWillDisappear != NULL) {
    LXOrigViewControllerViewWillDisappear(self, _cmd, animated);
  }
}

static void LX_UIViewController_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
  if (LXOrigViewControllerViewDidAppear != NULL) {
    LXOrigViewControllerViewDidAppear(self, _cmd, animated);
  }
  LXGlassNotifyScreenSettled((__bridge void *)self.view);
}

@interface LXGlassNavFreezeSetup : NSObject
@end
@implementation LXGlassNavFreezeSetup

+ (void)load {
  Method disappear = class_getInstanceMethod([UIViewController class], @selector(viewWillDisappear:));
  if (disappear != nil) {
    LXOrigViewControllerViewWillDisappear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(disappear);
    method_setImplementation(disappear, (IMP)LX_UIViewController_viewWillDisappear);
  }
  Method didAppear = class_getInstanceMethod([UIViewController class], @selector(viewDidAppear:));
  if (didAppear != nil) {
    LXOrigViewControllerViewDidAppear = (void (*)(UIViewController *, SEL, BOOL))method_getImplementation(didAppear);
    method_setImplementation(didAppear, (IMP)LX_UIViewController_viewDidAppear);
  }
}

@end

// ============================================================================
// 【第 154 轮】触摸按下即刹车
// ============================================================================
// 用户口径：「刹车还是慢了」。导航要等 JS 派发，而手指按下那一刻是所有路径里最早的。
// 窗口级 sendEvent 拿到的第一个 Began 事件就刹车：列表当场停在手指按下的位置，
// 之后无论冻结帧哪一拍采，都与返回后的背景重合。没有在减速的滚动视图时什么都不做。
static void (*LXOrigWindowSendEvent)(UIWindow *, SEL, UIEvent *) = NULL;

static void LX_UIWindow_sendEvent(UIWindow *self, SEL _cmd, UIEvent *event) {
  if (event.type == UIEventTypeTouches) {
    for (UITouch *touch in event.allTouches) {
      if (touch.phase == UITouchPhaseBegan) {
        LXGlassBrakeNavScrollView();
        break;
      }
    }
  }
  if (LXOrigWindowSendEvent != NULL) {
    LXOrigWindowSendEvent(self, _cmd, event);
  }
}

@interface LXGlassTouchBrakeSetup : NSObject
@end
@implementation LXGlassTouchBrakeSetup

+ (void)load {
  Method method = class_getInstanceMethod([UIWindow class], @selector(sendEvent:));
  if (method == nil) return;
  LXOrigWindowSendEvent = (void (*)(UIWindow *, SEL, UIEvent *))method_getImplementation(method);
  method_setImplementation(method, (IMP)LX_UIWindow_sendEvent);
}

@end

@interface CryptoModule : NSObject<RCTBridgeModule>
@end

@implementation CryptoModule

RCT_EXPORT_MODULE();

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

RCT_REMAP_METHOD(generateRsaKey, generateRsaKeyWithResolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSError *error = nil;
  NSDictionary *keyPair = LXGenerateRSAKeyPair(&error);
  if (keyPair == nil) {
    reject(@"generate_rsa_key", error.localizedDescription ?: @"Failed to generate RSA key pair", error);
    return;
  }
  resolve(keyPair);
}

RCT_REMAP_METHOD(rsaEncrypt, rsaEncrypt:(NSString *)text key:(NSString *)key padding:(NSString *)padding resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSError *error = nil;
  NSString *result = LXRSAEncrypt(text, key, padding, &error);
  if (result == nil) {
    reject(@"rsa_encrypt", error.localizedDescription ?: @"RSA encrypt failed", error);
    return;
  }
  resolve(result);
}

RCT_REMAP_METHOD(rsaDecrypt, rsaDecrypt:(NSString *)text key:(NSString *)key padding:(NSString *)padding resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSError *error = nil;
  NSString *result = LXRSADecrypt(text, key, padding, &error);
  if (result == nil) {
    reject(@"rsa_decrypt", error.localizedDescription ?: @"RSA decrypt failed", error);
    return;
  }
  resolve(result);
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(rsaEncryptSync:(NSString *)text key:(NSString *)key padding:(NSString *)padding) {
  return LXRSAEncrypt(text, key, padding, nil) ?: @"";
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(rsaDecryptSync:(NSString *)text key:(NSString *)key padding:(NSString *)padding) {
  return LXRSADecrypt(text, key, padding, nil) ?: @"";
}

RCT_REMAP_METHOD(aesEncrypt, aesEncrypt:(NSString *)text key:(NSString *)key iv:(NSString *)iv mode:(NSString *)mode resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSError *error = nil;
  NSString *result = LXAES(text, key, iv, mode, kCCEncrypt, &error);
  if (result == nil) {
    reject(@"aes_encrypt", error.localizedDescription ?: @"AES encrypt failed", error);
    return;
  }
  resolve(result);
}

RCT_REMAP_METHOD(aesDecrypt, aesDecrypt:(NSString *)text key:(NSString *)key iv:(NSString *)iv mode:(NSString *)mode resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  NSError *error = nil;
  NSString *result = LXAES(text, key, iv, mode, kCCDecrypt, &error);
  if (result == nil) {
    reject(@"aes_decrypt", error.localizedDescription ?: @"AES decrypt failed", error);
    return;
  }
  resolve(result);
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(aesEncryptSync:(NSString *)text key:(NSString *)key iv:(NSString *)iv mode:(NSString *)mode) {
  return LXAES(text, key, iv, mode, kCCEncrypt, nil) ?: @"";
}

RCT_EXPORT_BLOCKING_SYNCHRONOUS_METHOD(aesDecryptSync:(NSString *)text key:(NSString *)key iv:(NSString *)iv mode:(NSString *)mode) {
  return LXAES(text, key, iv, mode, kCCDecrypt, nil) ?: @"";
}

RCT_REMAP_METHOD(sha1, sha1:(NSString *)input resolver:(RCTPromiseResolveBlock)resolve rejecter:(RCTPromiseRejectBlock)reject) {
  resolve(LXSHA1(input ?: @""));
}

@end

// 【第 220 轮】PagerView 持续激活（从 App 启动就跑，不等进入详情页）。
// react-native-pager-view 的 goTo: 会先 disableSwipe（reactPageViewController.view.
// userInteractionEnabled = NO），completion 在转场被打断 / 起始页设置时可能不回调 ——
// 表现为播放详情页「封面到小歌词整块连点带滑全死」，而 header 返回按钮与控制条正常。
// JS 侧改不回这个原生布尔值，重挂 PagerView 又会闪；这里在前台周期遍历当前窗口，
// 把卡在 NO 的交互直接恢复：不重挂、不闪、首进与切回同一套。
static dispatch_source_t LXPagerHealTimer = nil;

// 【第 237 轮】把 PagerView 子树里被 disableSwipe 置 NO 的交互全部恢复：
// goTo 的 completion 丢失时，reactPageViewController 的 view 与内部 scrollView 会永久禁用，
// 点击手势根本收不到 —— 现场就是「点一次没反应，之后一直点都没反应」。
static void LXPagerEnableInteraction(UIView *view, NSInteger depth) {
  if (view == nil || depth > 12) return;
  if (view.userInteractionEnabled == NO) view.userInteractionEnabled = YES;
  for (UIView *sub in view.subviews) LXPagerEnableInteraction(sub, depth + 1);
}

// 【第 227 轮】抽成单视图清理：周期扫描与「点击直达 goTo」共用同一段恢复逻辑。
static void LXPagerHealOneView(UIView *view) {
  if (view == nil) return;
  if (view.userInteractionEnabled == NO) view.userInteractionEnabled = YES;
  @try {
    id pageVC = [view valueForKey:@"reactPageViewController"];
    if ([pageVC isKindOfClass:[UIViewController class]]) {
      UIView *pageView = [(UIViewController *)pageVC view];
      if (pageView != nil && pageView.userInteractionEnabled == NO) pageView.userInteractionEnabled = YES;
    }
  } @catch (NSException *exception) {
    (void)exception;
  }
  // 【第 222 轮】清卡住的 animating：库的 Manager 在 animated && animating 时直接丢弃
  // 程序化 setPage（手动左滑不走这条，所以「滑得动、点不动」）。起始页 / 被打断的
  // 转场 completion 丢失后它会永久停在 YES。只在没有拖动 / 惯性时清，避免打断真实手势。
  BOOL busy = NO;
  @try {
    UIScrollView *scrollView = [view valueForKey:@"scrollView"];
    busy = scrollView != nil && (scrollView.isDragging || scrollView.isDecelerating);
  } @catch (NSException *exception) {
    (void)exception;
  }
  if (!busy) {
    @try {
      if ([[view valueForKey:@"animating"] boolValue]) [view setValue:@NO forKey:@"animating"];
    } @catch (NSException *exception) {
      // KVC 不可见时直接写私有 ivar（第 224 轮补的兜底）。
      Ivar ivar = class_getInstanceVariable([view class], "_animating");
      if (ivar != NULL) {
        BOOL *flag = (BOOL *)((uint8_t *)(__bridge void *)view + ivar_getOffset(ivar));
        if (flag != NULL && *flag) *flag = NO;
      }
    }
    UIScrollView *scrollView = nil;
    @try { scrollView = [view valueForKey:@"scrollView"]; } @catch (NSException *exception) { (void)exception; }
    if (scrollView != nil) {
      if (!scrollView.scrollEnabled) scrollView.scrollEnabled = YES;
      if (!scrollView.panGestureRecognizer.enabled) scrollView.panGestureRecognizer.enabled = YES;
    }
  }
  LXPagerEnableInteraction(view, 0);
}

// 在视图自身 / 子树 / 父链里找 RNCPagerView：ref 拿到的 tag 可能是包装宿主。
static UIView *LXPagerFindPagerView(UIView *view) {
  if (view == nil) return nil;
  if ([NSStringFromClass(view.class) containsString:@"RNCPagerView"]) return view;
  for (UIView *sub in view.subviews) {
    UIView *found = LXPagerFindPagerView(sub);
    if (found != nil) return found;
  }
  return nil;
}

// 【第 234 轮】只走 KVC：runtime 扫描 ivar 时 `object_getIvar` 对非对象 / weak ivar 不安全，
// 是点击闪退的嫌疑源。拿不到就返回 nil，由调用方 `done(NO)` 让 JS `setPage` 兜底。
static NSArray *LXPagerControllers(UIView *pager) {
  @try {
    id value = [pager valueForKey:@"reactViewControllers"];
    if ([value isKindOfClass:[NSArray class]]) {
      NSArray *arr = (NSArray *)value;
      if (arr.count > 0 && [arr.firstObject isKindOfClass:[UIViewController class]]) return arr;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
      NSDictionary *dict = (NSDictionary *)value;
      NSArray *keys = [dict.allKeys sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [a compare:b];
      }];
      NSMutableArray *out = [NSMutableArray array];
      for (id key in keys) {
        id controller = dict[key];
        if ([controller isKindOfClass:[UIViewController class]]) [out addObject:controller];
      }
      if (out.count > 0) return out;
    }
  } @catch (NSException *exception) {
    (void)exception;
  }
  return nil;
}

// 【第 262 轮】类名判定缓存：原先每 150ms/每个节点都 NSStringFromClass + containsString，
// 整棵窗口树 6.7 次/秒地构造字符串，是纯空闲开销。找到过一次 PagerView 后记住 Class，
// 之后只做指针比较（必要时 isKindOfClass 兜子类）。
static Class LXPagerCachedClass = Nil;
static BOOL LXPagerHealFoundInLastWalk = NO;

static BOOL LXPagerViewMatchesClass(UIView *view) {
  if (LXPagerCachedClass != Nil) {
    if (object_getClass(view) == LXPagerCachedClass) return YES;
    return [view isKindOfClass:LXPagerCachedClass];
  }
  if ([NSStringFromClass(view.class) containsString:@"RNCPagerView"]) {
    LXPagerCachedClass = view.class;
    return YES;
  }
  return NO;
}

static void LXPagerHealWalk(UIView *view, NSInteger depth) {
  if (view == nil || depth > 30) return;
  if (LXPagerViewMatchesClass(view)) {
    LXPagerHealOneView(view);
    LXPagerHealFoundInLastWalk = YES;
  }
  for (UIView *sub in view.subviews) LXPagerHealWalk(sub, depth + 1);
}

static void LXPagerHealTick(void) {
  if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
  UIWindow *window = nil;
  if (@available(iOS 13.0, *)) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
      if (![scene isKindOfClass:[UIWindowScene class]]) continue;
      for (UIWindow *candidate in [(UIWindowScene *)scene windows]) {
        if (candidate.isKeyWindow) { window = candidate; break; }
      }
      if (window != nil) break;
    }
  }
  if (window == nil) window = [UIApplication sharedApplication].keyWindow;
  if (window == nil) return;
  LXPagerHealFoundInLastWalk = NO;
  LXPagerHealWalk(window, 0);
}

static void LXStopPagerHealTimer(void) {
  if (LXPagerHealTimer == nil) return;
  dispatch_source_cancel(LXPagerHealTimer);
  LXPagerHealTimer = nil;
}

static void LXStartPagerHealTimer(void) {
  if (LXPagerHealTimer != nil) return;
  // 【第 271 轮】退后台停表（原 2s 心跳在后台音频常驻期间整夜唤醒），回前台重启
  static BOOL observersInstalled = NO;
  if (!observersInstalled) {
    observersInstalled = YES;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
      LXStopPagerHealTimer();
    }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(__unused NSNotification *note) {
      LXStartPagerHealTimer();
    }];
  }
  dispatch_queue_t queue = dispatch_queue_create("com.lxmusic.pager.heal", DISPATCH_QUEUE_SERIAL);
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
  // 300ms：用户点下去基本察觉不到「这一下没反应」，同时避免高频扫描整棵视图树。
  // 【第 236 轮】150ms：换行 / 连续点击 / 切出画面后都能尽快把 PagerView 重新激活。
  // 【第 262 轮】按扫描结果动态调速：树里有 PagerView 才用 150ms；没有（绝大多数时间，
  // 只有播放详情页才有）退到 1s。定时器仍常驻，进详情页后最多 1s 发现并提回 150ms，
  // 之前的立即重发由 JS 的回前台/回到栈顶/切页失败事件负责。
  dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, (uint64_t)(0.15 * NSEC_PER_SEC), (uint64_t)(0.05 * NSEC_PER_SEC));
  dispatch_source_set_event_handler(timer, ^{
    // 【第 262 轮】后台 / inactive 不扫也不主队列排队：把定时器降到 2s 一拍（纯记账），
    // 回前台后第一拍再按「树里有没有 PagerView」提到 150ms/1s。
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
      dispatch_source_set_timer(timer,
                                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                                (uint64_t)(2.0 * NSEC_PER_SEC),
                                (uint64_t)(0.1 * NSEC_PER_SEC));
      return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      LXPagerHealTick();
      if (LXPagerHealTimer != nil) {
        uint64_t interval = LXPagerHealFoundInLastWalk
          ? (uint64_t)(0.15 * NSEC_PER_SEC)
          : (uint64_t)NSEC_PER_SEC;
        dispatch_source_set_timer(LXPagerHealTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)interval),
                                  interval,
                                  (uint64_t)(0.05 * NSEC_PER_SEC));
      }
    });
  });
  dispatch_resume(timer);
  LXPagerHealTimer = timer;
}

#pragma mark - Phone Scene Delegate（iOS 13+ 主 App 窗口）

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@property (nonatomic, assign) BOOL didBootstrap;
@end

@implementation AppDelegate

#pragma mark - Scenes（iOS 13+ Phone Scene）

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
  // 【第 85 轮第 2 条】清掉 Metal Performance HUD（Apple 的调试浮层：Metal 设备名 / 分辨率 /
  // 帧率 / 帧柱状图）。它只盖在 App 的 Metal 内容上，而本 App 唯一的 Metal 内容就是液态玻璃的
  // MTKView —— 所以表现为「开液态玻璃才出现、关掉就消失」，且 App 内关不掉。
  // 这里**只删不写**：删除最多让浮层消失；写入等于把调试浮层强开给所有用户。
  // 两条来源分别处理：进程环境变量（Xcode scheme / 注入）与 App 自身 UserDefaults 域
  // （MetalHUDForceEnabled）。设备级「设置 → 开发者 → Graphics HUD」App 无权关闭。
  const char *hudEnvValue = getenv("MTL_HUD_ENABLED");
  if (hudEnvValue != NULL) unsetenv("MTL_HUD_ENABLED");
  BOOL hadHudEnv = hudEnvValue != NULL;
  NSUserDefaults *hudDefaults = [NSUserDefaults standardUserDefaults];
  BOOL hadHudForceKey = [hudDefaults objectForKey:@"MetalHUDForceEnabled"] != nil;
  if (hadHudForceKey) [hudDefaults removeObjectForKey:@"MetalHUDForceEnabled"];
  // 一行判定日志（仅启动一次）：说明黑框来自哪一侧 —— 两侧都没有却仍然出现，那就是设备级开关。
  if (hadHudEnv || hadHudForceKey) {
    NSLog(@"[MetalHUD] cleared env=%d defaults=%d (device-level Graphics HUD cannot be closed by the app)",
          hadHudEnv ? 1 : 0, hadHudForceKey ? 1 : 0);
  }

  LXApplyPowerAwareIOBufferPolicy();
  // 【第 220 轮】从启动就持续激活所有 PagerView，不等进入播放详情页。
  LXStartPagerHealTimer();
  LXRegisterTrackPlayerLifecycleObserver();
  self.launchOptions = launchOptions;
  self.initialProps = @{};

  // 下拉控制中心 / 锁屏瞬间媒体卡片只渲染一次快照：转入 inactive 时补一次
  // 强制重绘，让卡片打开后立即刷新到当前歌词行（后续换行由歌词 tick 驱动）。
  [[NSNotificationCenter defaultCenter] addObserver:self
                                           selector:@selector(handleAppWillResignActiveForLyricCard:)
                                               name:UIApplicationWillResignActiveNotification
                                             object:nil];

  return YES;
}

- (void)handleAppWillResignActiveForLyricCard:(NSNotification *)notification
{
  LXQueueNowPlayingLyricRedraw();
  // 【第 45 轮】锁屏 / 下拉的瞬间再对一次表。
  // 为什么是这一拍：① 锁屏后用户面对的就是这张卡片，而下拉 / 锁屏时系统只渲染**一次**
  // 快照（本方法上面那行重绘就是为这个）；② 锁屏之后**没有任何周期性重发兜底** ——
  // 熄屏（亮度证据可信）时歌词时钟是停的（第 23 轮亮度门 LXIsScreenTrustedOff，
  // LXSyncNowPlayingLyricTimer 会停钟，省电口径来自第 42 轮），第 43 轮又按参考工程
  // 删掉了 1s 可用性看门狗。卡片若在锁屏前已经与播放态分叉（显示 ▶ / 进度不走 /
  // playCommand 已关），用户锁屏后点的每一下都会被 enabled = NO 静默吞掉 ——
  // 正是第 44 轮截图里「灰色 ▶、点了一点反应都没有」。
  // 这里把缓存里的最新状态全量重发一次（速率第 44 轮归一、playbackState、六个 enabled
  // 同源同刻写出），用户看到的第一帧锁屏卡片就是与命令同源的那一版。
  // 只在有歌曲信息时发（没卡片可对）；非播放态也发 —— 那时对表写的就是 ▶ / 速率 0 /
  // play 可用。幂等、无周期性开销（只在转 inactive 这一拍跑一次）。
  if (LXNowPlayingInfoCache.count == 0) return;
  LXApplyNowPlayingInfo();
}

- (UISceneConfiguration *)application:(UIApplication *)application
          configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                                         options:(UISceneConnectionOptions *)options API_AVAILABLE(ios(13.0))
{
  (void)application;
  (void)options;
  UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Phone" sessionRole:UIWindowSceneSessionRoleApplication];
  configuration.delegateClass = [SceneDelegate class];
  return configuration;
}

- (NSArray<id<RCTBridgeModule>> *)extraModulesForBridge:(RCTBridge *)bridge {
  return [ReactNativeNavigation extraModulesForBridge:bridge];
}

// 深链（lxmusic://）与「从文件 App 打开 lxmc/bin」（LSSupportsOpeningDocumentsInPlace）
// 此前声明了 scheme/文档类型却无任何原生入口承接，链路断裂。
// 统一转发给 RN Linking，由 JS 侧 core/init/deeplink 的 Linking 监听接收处理。
- (BOOL)application:(UIApplication *)app
            openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
  return [RCTLinkingManager application:app openURL:url options:options];
}

- (NSURL *)sourceURLForBridge:(RCTBridge *)bridge
{
  return [self getBundleURL];
}

- (NSURL *)getBundleURL
{
  NSURL *bundledURL = [[NSBundle mainBundle] URLForResource:@"main" withExtension:@"jsbundle"];
#if DEBUG
  if (bundledURL != nil) return bundledURL;
  return [[RCTBundleURLProvider sharedSettings] jsBundleURLForBundleRoot:@"index"];
#else
  return bundledURL;
#endif
}

@end

#pragma mark - 键盘首次弹出预热（【第 279 轮】）

// iOS 第一次弹键盘会做一次性的 RemoteTextInput / 输入法守护进程初始化，会抢音频线程一下：
// 自动聚焦的弹窗首次弹键盘时音乐「卡一下」，键盘热过之后所有同类弹窗都不卡。
// 启动时趁 LaunchScreen 还在，用屏外 1pt UITextField 走一遍 become/resignFirstResponder，把这笔开销提前付掉。
static BOOL LXKeyboardWarmUpDone = NO;
static BOOL LXKeyboardWarmUpInFlight = NO;
static NSInteger LXKeyboardWarmUpRetries = 0;

static UIWindow *LXKeyboardWarmUpKeyWindow(void) {
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow *win in ((UIWindowScene *)scene).windows) {
      if (win.isKeyWindow) return win;
    }
  }
  for (UIWindow *win in UIApplication.sharedApplication.windows) {
    if (win.isKeyWindow) return win;
  }
  return nil;
}

static BOOL LXViewTreeHasFirstResponder(UIView *view) {
  if (view == nil) return NO;
  if (view.isFirstResponder) return YES;
  for (UIView *subview in view.subviews) {
    if (LXViewTreeHasFirstResponder(subview)) return YES;
  }
  return NO;
}

static void LXWarmUpKeyboardOnMain(UIWindow *preferredWindow);

static void LXRetryWarmUpKeyboardOnMain(UIWindow *preferredWindow) {
  if (LXKeyboardWarmUpRetries++ >= 12) return;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    LXWarmUpKeyboardOnMain(preferredWindow);
  });
}

static void LXWarmUpKeyboardOnMain(UIWindow *preferredWindow) {
  if (LXKeyboardWarmUpDone || LXKeyboardWarmUpInFlight) return;
  UIWindow *window = preferredWindow.isKeyWindow ? preferredWindow : LXKeyboardWarmUpKeyWindow();
  if (window == nil || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
    LXRetryWarmUpKeyboardOnMain(preferredWindow);
    return;
  }
  // 已有第一响应者（真实输入框 / Spotlight 键盘）说明键盘已被拉起过，不抢焦点
  if (LXViewTreeHasFirstResponder(window)) { LXKeyboardWarmUpDone = YES; return; }
  LXKeyboardWarmUpInFlight = YES;
  // resignFirstResponder 同步等 com.apple.TextInput.kbd：冷启动它还没起，会在主线程等几百毫秒。
  // 先在后台队列用 UITextChecker 把它拉起来，主线程的 become/resign 就是热路径。
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    @try {
      UITextChecker *checker = [[UITextChecker alloc] init];
      NSRange probe = [checker rangeOfMisspelledWordInString:@"lxmusic"
                                                      range:NSMakeRange(0, 7)
                                                 startingAt:0
                                                       wrap:NO
                                                   language:@"en_US"];
      (void)probe;
    } @catch (NSException *exception) {
      (void)exception;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      LXKeyboardWarmUpInFlight = NO;
      UIWindow *target = preferredWindow.isKeyWindow ? preferredWindow : LXKeyboardWarmUpKeyWindow();
      if (target == nil) { LXRetryWarmUpKeyboardOnMain(preferredWindow); return; }
      if (LXViewTreeHasFirstResponder(target)) { LXKeyboardWarmUpDone = YES; return; }
      UITextField *field = [[UITextField alloc] initWithFrame:CGRectMake(-1000, -1000, 1, 1)];
      [target addSubview:field];
      // 不带动画：become/resign 在同一拍内走完，不提交键盘画面（LaunchScreen 上也不会闪出键盘）
      [UIView performWithoutAnimation:^{
        [field becomeFirstResponder];
        [field resignFirstResponder];
      }];
      [field removeFromSuperview];
      LXKeyboardWarmUpDone = YES;
    });
  });
}


@implementation SceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions API_AVAILABLE(ios(13.0)) {
  (void)session;
  (void)connectionOptions;
  if (![scene isKindOfClass:[UIWindowScene class]]) return;
  UIWindowScene *windowScene = (UIWindowScene *)scene;

  AppDelegate *appDelegate = (AppDelegate *)UIApplication.sharedApplication.delegate;

  // 1) 立即创建绑定到 windowScene 的窗口，先用原生 LaunchScreen 兜底并 makeKeyAndVisible，
  //    不依赖 RNN 的 RNNSplashScreen（它用 delegate.window + initWithFrame: 兜底，scene 模式下该窗口不会被渲染导致黑屏）。
  UIWindow *window = [[UIWindow alloc] initWithWindowScene:windowScene];
  window.backgroundColor = [UIColor systemBackgroundColor];
  self.window = window;
  appDelegate.window = window;

  UIStoryboard *launchStoryboard = [UIStoryboard storyboardWithName:@"LaunchScreen" bundle:[NSBundle mainBundle]];
  UIViewController *launchVC = [launchStoryboard instantiateInitialViewController];
  if (launchVC == nil) {
    launchVC = [UIViewController new];
    launchVC.view.backgroundColor = [UIColor systemBackgroundColor];
  }
  window.rootViewController = launchVC;
  [window makeKeyAndVisible];
}

- (void)sceneDidBecomeActive:(UIScene *)scene API_AVAILABLE(ios(13.0)) {
  if (self.didBootstrap) return;
  if (![scene isKindOfClass:[UIWindowScene class]]) return;
  if (!self.window) return;

  AppDelegate *appDelegate = (AppDelegate *)UIApplication.sharedApplication.delegate;
  if (!appDelegate) return;

  self.didBootstrap = YES;
  // 趁 LaunchScreen 还在预热首次键盘（见 LXWarmUpKeyboardOnMain），避免首次弹键盘时音频卡一下
  LXWarmUpKeyboardOnMain(self.window);
  if (!appDelegate.bridge) {
    NSLog(@"###NATIVE_DEBUG### creating RCTBridge");
    appDelegate.bridge = [[RCTBridge alloc] initWithDelegate:appDelegate launchOptions:appDelegate.launchOptions];
    NSLog(@"###NATIVE_DEBUG### RCTBridge created");
  }
  NSLog(@"###NATIVE_DEBUG### bootstrapping ReactNativeNavigation");
  [ReactNativeNavigation bootstrapWithBridge:appDelegate.bridge];
  NSLog(@"###NATIVE_DEBUG### ReactNativeNavigation bootstrap returned");
}

@end

#pragma mark - LXHoleView（【第 230 轮】CD 中心真挖洞）

// 在 layoutSubviews 里给自身 layer 装 even-odd 遮罩：中心透明，直接透出下层页面背景。
// 比「JS 传 tag 再设置 mask」可靠 —— 不依赖 tag、桥调用时机和布局是否完成。
@interface LXHoleView : UIView
@property (nonatomic, assign) CGFloat holeRatio;
@end

@implementation LXHoleView

- (void)setHoleRatio:(CGFloat)holeRatio {
  _holeRatio = holeRatio;
  [self setNeedsLayout];
}

- (void)layoutSubviews {
  [super layoutSubviews];
  CGRect bounds = self.bounds;
  if (bounds.size.width <= 0 || bounds.size.height <= 0) return;
  CGFloat ratio = self.holeRatio > 0 ? self.holeRatio : 0.232;
  CGFloat radius = bounds.size.width * ratio / 2.0;
  CAShapeLayer *mask = (CAShapeLayer *)self.layer.mask;
  if (![mask isKindOfClass:[CAShapeLayer class]]) {
    mask = [CAShapeLayer layer];
    self.layer.mask = mask;
  }
  mask.frame = bounds;
  // 【第 251 轮】外形状改成整圆：封面放大后溢出的边角由这里裁掉，圆内永远铺满；
  // 中心孔仍在 even-odd 里挖空。
  UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:bounds];
  [path appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(
    CGRectGetMidX(bounds) - radius, CGRectGetMidY(bounds) - radius, radius * 2, radius * 2)]];
  path.usesEvenOddFillRule = YES;
  mask.path = path.CGPath;
  mask.fillRule = kCAFillRuleEvenOdd;
}

@end

@interface LXHoleViewManager : RCTViewManager
@end

@implementation LXHoleViewManager

RCT_EXPORT_MODULE(LXHoleView)

- (UIView *)view {
  return [LXHoleView new];
}

RCT_CUSTOM_VIEW_PROPERTY(holeRatio, CGFloat, LXHoleView) {
  view.holeRatio = json ? [RCTConvert CGFloat:json] : 0.232;
}

@end

#pragma mark - LXPagerTapView（【第 233 轮】小歌词常驻隐形按钮）

// 常驻包裹视图：自己在 didMoveToWindow 安装 UITapGestureRecognizer，只识别点击；
// cancelsTouchesInView=NO，不拦子视图（FlatList 滚动 / 行内长按照常）。
// 【第 235 轮】点击只发 NSNotification，由 UtilsModule 转成既有的 pagerTap 事件 ——
// 不再用 RCTDirectEventBlock（上一轮点一下就闪退的嫌疑源）。
@interface LXPagerTapView : RCTView
@property (nonatomic, strong) UITapGestureRecognizer *tapGesture;
@end

@implementation LXPagerTapView

- (void)didMoveToWindow {
  [super didMoveToWindow];
  if (self.window == nil) return;
  if (self.tapGesture != nil) return;
  UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
  tap.cancelsTouchesInView = NO;
  tap.delaysTouchesBegan = NO;
  tap.delaysTouchesEnded = NO;
  [self addGestureRecognizer:tap];
  self.tapGesture = tap;
}

- (void)handleTap:(UITapGestureRecognizer *)gesture {
  @try {
    // 带上点击坐标：JS 用来区分「点播放三角（seek）」与「点区域（切页）」。
    CGPoint point = [gesture locationInView:self];
    NSDictionary *info = @{
      @"x": @(point.x),
      @"y": @(point.y),
      @"w": @(CGRectGetWidth(self.bounds)),
      @"h": @(CGRectGetHeight(self.bounds)),
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:@"LXPagerTapNotification" object:nil userInfo:info];
  } @catch (NSException *exception) {
    (void)exception;
  }
}

@end

@interface LXPagerTapViewManager : RCTViewManager
@end

@implementation LXPagerTapViewManager

RCT_EXPORT_MODULE(LXPagerTapView)

- (UIView *)view {
  return [LXPagerTapView new];
}

@end

#pragma mark - LXAudioVisualizerView（播放详情页音频可视化）

// 频谱数据由 TrackPlayer 音频 Tap 里的 Swift 分析器写入（LXSharedIRConvolutionBridge.mm），
// 这里只负责按桌面端 AudioVisualizer.vue 的样式把频谱画在屏幕底部。
extern "C" void LXAudioVisualizerSetEnabled(int enabled);
extern "C" int LXAudioVisualizerCopy(float *outValues, int maxCount);

static UIColor *LXAudioVisualizerParseColor(NSString *color) {
  UIColor *fallback = [UIColor colorWithRed:141.0 / 255.0 green:204.0 / 255.0 blue:171.0 / 255.0 alpha:0.20];
  if (![color isKindOfClass:[NSString class]]) return fallback;
  NSString *value = [[color stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
  if (value.length == 0) return fallback;
  if ([value hasPrefix:@"rgb"]) {
    NSRange open = [value rangeOfString:@"("];
    NSRange close = [value rangeOfString:@")" options:NSBackwardsSearch];
    if (open.location == NSNotFound || close.location == NSNotFound || close.location <= open.location) return fallback;
    NSString *inner = [value substringWithRange:NSMakeRange(open.location + 1, close.location - open.location - 1)];
    NSArray<NSString *> *parts = [inner componentsSeparatedByString:@","];
    if (parts.count < 3) return fallback;
    CGFloat r = [parts[0] doubleValue] / 255.0;
    CGFloat g = [parts[1] doubleValue] / 255.0;
    CGFloat b = [parts[2] doubleValue] / 255.0;
    CGFloat a = parts.count >= 4 ? [parts[3] doubleValue] : 1.0;
    if (a > 1.0) a = a / 255.0;
    return [UIColor colorWithRed:MIN(MAX(r, 0), 1)
                           green:MIN(MAX(g, 0), 1)
                            blue:MIN(MAX(b, 0), 1)
                           alpha:MIN(MAX(a, 0), 1)];
  }
  if ([value hasPrefix:@"#"]) {
    NSString *hex = [value substringFromIndex:1];
    unsigned int raw = 0;
    NSScanner *scanner = [NSScanner scannerWithString:hex];
    if ([scanner scanHexInt:&raw]) {
      if (hex.length == 6) {
        return [UIColor colorWithRed:((raw >> 16) & 0xFF) / 255.0
                               green:((raw >> 8) & 0xFF) / 255.0
                                blue:(raw & 0xFF) / 255.0
                               alpha:1.0];
      }
      if (hex.length == 8) {
        // CSS #RRGGBBAA
        return [UIColor colorWithRed:((raw >> 24) & 0xFF) / 255.0
                               green:((raw >> 16) & 0xFF) / 255.0
                                blue:((raw >> 8) & 0xFF) / 255.0
                               alpha:(raw & 0xFF) / 255.0];
      }
    }
  }
  return fallback;
}

@interface LXAudioVisualizerView : UIView
@property (nonatomic, assign) BOOL visualizerActive;
@property (nonatomic, strong) UIColor *barColor;
- (void)setColorString:(NSString *)colorString;
@end

@implementation LXAudioVisualizerView {
  CADisplayLink *_displayLink;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self != nil) {
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    self.userInteractionEnabled = NO;
    self.contentMode = UIViewContentModeRedraw;
    self.barColor = [UIColor colorWithRed:141.0 / 255.0 green:204.0 / 255.0 blue:171.0 / 255.0 alpha:0.20];
  }
  return self;
}

- (void)setBarColor:(UIColor *)barColor {
  _barColor = barColor != nil
    ? barColor
    : [UIColor colorWithRed:141.0 / 255.0 green:204.0 / 255.0 blue:171.0 / 255.0 alpha:0.20];
  [self setNeedsDisplay];
}

- (void)setColorString:(NSString *)colorString {
  self.barColor = LXAudioVisualizerParseColor(colorString);
}

- (void)setVisualizerActive:(BOOL)visualizerActive {
  if (_visualizerActive == visualizerActive) return;
  _visualizerActive = visualizerActive;
  [self updateVisualizerDisplayLink];
}

- (void)updateVisualizerDisplayLink {
  BOOL shouldRun = _visualizerActive && self.window != nil;
  if (shouldRun) {
    if (_displayLink == nil) {
      _displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleVisualizerTick:)];
      // 【第 272 轮】不设帧率上限：对齐桌面端 rAF 按屏幕刷新率逐帧绘制（原 30~60 区间会被系统降到 30 掉帧）
      [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
  } else if (_displayLink != nil) {
    [_displayLink invalidate];
    _displayLink = nil;
  }
  LXAudioVisualizerViewWantsData.store(shouldRun ? 1 : 0, std::memory_order_release);
}

- (void)handleVisualizerTick:(CADisplayLink *)link {
  [self setNeedsDisplay];
}

- (void)didMoveToWindow {
  [super didMoveToWindow];
  [self updateVisualizerDisplayLink];
  if (self.window != nil) [self setNeedsDisplay];
}

- (void)dealloc {
  [_displayLink invalidate];
  _displayLink = nil;
  LXAudioVisualizerViewWantsData.store(0, std::memory_order_release);
}

- (void)drawRect:(CGRect)rect {
  [super drawRect:rect];
  CGFloat width = self.bounds.size.width;
  CGFloat height = self.bounds.size.height;
  if (width <= 0 || height <= 0) return;

  float data[128] = {0};
  int count = LXAudioVisualizerCopy(data, 128);
  if (count <= 0) return;
  for (int i = count; i < 128; i++) data[i] = 0;

  // 与桌面端一致：最大高度为可视区域的 40%
  CGFloat maxHeight = round(height * 0.4 / 255.0 * 10000.0) / 10000.0;
  CGFloat barWidth;
  {
    CGFloat candidate = (width / 128.0) * 2.5;
    CGFloat singleWidth = width / 86.0;
    CGFloat diffWidth = candidate - singleWidth;
    if (diffWidth > 32.0) barWidth = width / 128.0;
    else if (diffWidth > 12.0) barWidth = singleWidth;
    else barWidth = candidate;
  }

  float frequencyAvg = 0;
  for (int i = 0; i < 128; i++) {
    int mult = i / 255;
    int num = (mult % 2 == 0) ? (i - 255 * mult) : (255 - (i - 255 * mult));
    float value = num > 90 ? 0 : data[num + 20];
    frequencyAvg += value * 1.2f;
  }
  frequencyAvg /= 128;
  frequencyAvg *= 1.4f;
  frequencyAvg /= 255.0f;

  CGContextRef context = UIGraphicsGetCurrentContext();
  if (context == NULL) return;
  CGContextSetFillColorWithColor(context, self.barColor.CGColor);
  CGFloat x = 0;
  for (int i = 0; i < 128; i++) {
    if (x > width) break;
    CGFloat barHeight = (data[i] * frequencyAvg + data[i] * 0.42f) * maxHeight;
    if (barHeight > 0) {
      // 底部边界固定对齐 View 底部（即屏幕底部），宽度铺满
      CGContextFillRect(context, CGRectMake(x, height - barHeight, barWidth, barHeight));
    }
    x += barWidth;
  }
}

@end

@interface LXAudioVisualizerViewManager : RCTViewManager
@end

@implementation LXAudioVisualizerViewManager

RCT_EXPORT_MODULE(LXAudioVisualizerView)

- (UIView *)view {
  return [LXAudioVisualizerView new];
}

RCT_CUSTOM_VIEW_PROPERTY(color, NSString, LXAudioVisualizerView) {
  [view setColorString:json ? [RCTConvert NSString:json] : nil];
}

RCT_CUSTOM_VIEW_PROPERTY(active, BOOL, LXAudioVisualizerView) {
  view.visualizerActive = json ? [RCTConvert BOOL:json] : NO;
}

@end

