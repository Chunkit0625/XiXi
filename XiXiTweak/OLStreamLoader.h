//
//  OLStreamLoader.h
//  xixi
//
//  ATS 绕过层：TikTok 的 Info.plist 里 NSAllowsArbitraryLoads = NO，
//  直接给 AVPlayer 一个 http:// 地址会被系统拒绝。
//
//  做法：把真实地址（http://192.168.1.10:8080/live/x.m3u8）注册进来，
//  交给 AVPlayer 一个自定义协议的短地址 xixi://<uuid>，由本类代理下载：
//    - NSURLSession 访问"数字 IP"不受 ATS 限制（Apple 明确豁免 IP 字面量）
//    - m3u8 里的分片地址会被重写成同样的 xixi:// 短地址，逐片代理
//  这样既不用改 Info.plist，也不用自签 HTTPS 证书。
//

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OLStreamLoader : NSObject <AVAssetResourceLoaderDelegate>

+ (instancetype)shared;

/// 用真实地址（http/https）造一个可被 AVPlayer 播放的 asset
- (AVURLAsset *)assetWithURL:(NSURL *)url;

@end

NS_ASSUME_NONNULL_END
