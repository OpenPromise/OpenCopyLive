// ignore_for_file: avoid_print

import 'package:kmxzs/services/weixin_channels_extractor.dart';

Future<void> main() async {
  final result = await WeixinChannelsExtractor().extractCurrent();
  if (!result.ok) {
    print('视频号取流失败: ${result.message}');
    return;
  }
  print('视频号取流成功');
  print('流标识: ${result.roomId ?? '未知'}');
  print('可用线路: ${result.playCandidates().length}');
  print('鉴权地址已隐藏');
}
