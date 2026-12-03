import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmxzs/services/flv_extractor.dart';
import 'package:kmxzs/services/weixin_channels_extractor.dart';

void main() {
  group('WeixinChannelsExtractor.parseCacheBytes', () {
    final now = DateTime.utc(2026, 9, 17, 12);

    String url({
      required String host,
      required String stream,
      required DateTime expiry,
      String token = 'token',
    }) {
      final txTime = (expiry.millisecondsSinceEpoch ~/ 1000).toRadixString(16);
      return 'https://$host/trtc_1400419933/$stream.flv'
          '?txSecret=0123456789abcdef0123456789abcdef'
          '&txTime=$txTime&wxtoken=$token&vcodec=2';
    }

    test('提取允许的视频号 CDN 地址并按最新有效期排序', () {
      final older = url(
        host: 'csycdn.flv.wxqcloud.qq.com',
        stream: 'orig_old',
        expiry: now.add(const Duration(hours: 6)),
      );
      final newest = url(
        host: 'pull-m1.wxlivecdn.com',
        stream: 'orig_current',
        expiry: now.add(const Duration(hours: 24)),
      );
      final bytes =
          Uint8List.fromList(latin1.encode('xx\x00$older\x00$newest\x00'));

      final candidates = WeixinChannelsExtractor.parseCacheBytes(
        bytes,
        cacheModifiedAt: now,
        now: now,
      );

      expect(candidates, hasLength(2));
      expect(candidates.first.streamName, 'orig_current');
      expect(candidates.first.host, 'pull-m1.wxlivecdn.com');
      expect(candidates.first.expiresAt, now.add(const Duration(hours: 24)));
    });

    test('丢弃过期地址、非 TRTC 地址与伪造域名', () {
      final expired = url(
        host: 'hscdn.flv.wxqcloud.qq.com',
        stream: 'orig_expired',
        expiry: now.subtract(const Duration(hours: 1)),
      );
      final fake = url(
        host: 'wxqcloud.qq.com.example.com',
        stream: 'orig_fake',
        expiry: now.add(const Duration(hours: 1)),
      );
      const notTrtc = 'https://hscdn.flv.wxqcloud.qq.com/live/test.flv'
          '?txSecret=abc&txTime=ffffffff';
      final bytes = Uint8List.fromList(
        latin1.encode('$expired\x00$fake\x00$notTrtc\x00'),
      );

      expect(
        WeixinChannelsExtractor.parseCacheBytes(
          bytes,
          cacheModifiedAt: now,
          now: now,
        ),
        isEmpty,
      );
    });

    test('平台枚举能够表达视频号结果', () {
      final result = FlvExtractResult.ok(
        platform: LivePlatform.weixinChannels,
        roomId: 'orig_test',
        flvUrls: const ['https://example.test/test.flv'],
        hlsUrls: const [],
        allUrls: const ['https://example.test/test.flv'],
      );
      expect(result.platform, LivePlatform.weixinChannels);
    });

    test('再次读取时优先选择与上一条不同的直播流', () {
      final newerSame = WeixinChannelsCandidate(
        url: 'https://pull-m1.wxlivecdn.com/trtc_1/orig_same.flv?txSecret=a',
        streamKey: '/trtc_1/orig_same.flv',
        streamName: 'orig_same',
        host: 'pull-m1.wxlivecdn.com',
        expiresAt: now.add(const Duration(hours: 24)),
        cacheModifiedAt: now,
        offset: 200,
      );
      final olderDifferent = WeixinChannelsCandidate(
        url:
            'https://hscdn.flv.wxqcloud.qq.com/trtc_1/orig_other.flv?txSecret=b',
        streamKey: '/trtc_1/orig_other.flv',
        streamName: 'orig_other',
        host: 'hscdn.flv.wxqcloud.qq.com',
        expiresAt: now.add(const Duration(hours: 12)),
        cacheModifiedAt: now,
        offset: 100,
      );

      final groups = WeixinChannelsExtractor.groupCandidatesForSelection(
        [newerSame, olderDifferent],
        preferDifferentFrom: 'orig_same',
      );

      expect(groups.first.first.streamName, 'orig_other');
      expect(groups.last.first.streamName, 'orig_same');
    });
  });
}
