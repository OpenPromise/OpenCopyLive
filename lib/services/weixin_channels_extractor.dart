import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'flv_extractor.dart';

/// 从已登录的电脑版微信缓存中发现当前打开的视频号直播地址。
///
/// 视频号播放地址含短期鉴权参数。地址只在内存中返回给 OBS，不写入配置、
/// 不输出到日志。微信直播窗口必须已经打开并开始播放。
class WeixinChannelsExtractor {
  static const _maxCacheFileBytes = 64 * 1024 * 1024;
  static const _maxCacheFiles = 20;

  Future<FlvExtractResult> extractCurrent({String? preferDifferentFrom}) async {
    if (!Platform.isWindows) {
      return FlvExtractResult.fail(
        '视频号取流目前仅支持 Windows 电脑版微信',
        platform: LivePlatform.weixinChannels,
      );
    }

    if (!await _isWeixinPlayerRunning()) {
      return FlvExtractResult.fail(
        '未检测到视频号直播窗口，请先登录电脑版微信并打开一场直播',
        platform: LivePlatform.weixinChannels,
      );
    }

    final cacheFiles = await _findCacheFiles();
    if (cacheFiles.isEmpty) {
      return FlvExtractResult.fail(
        '未找到微信视频号缓存，请确认直播画面已在电脑版微信中播放',
        platform: LivePlatform.weixinChannels,
      );
    }

    final candidates = await Isolate.run(
      () => _scanFiles(cacheFiles, DateTime.now()),
    );
    if (candidates.isEmpty) {
      return FlvExtractResult.fail(
        '未发现当前视频号直播流，请让微信中的直播画面播放几秒后重试',
        platform: LivePlatform.weixinChannels,
      );
    }

    // 同一路直播的多个 CDN 地址为一组。先试最新签名的直播，避免误用缓存中
    // 尚未过期的上一场直播。
    final groups = groupCandidatesForSelection(
      candidates,
      preferDifferentFrom: preferDifferentFrom,
    );

    for (final group in groups.take(4)) {
      for (final candidate in group.take(5)) {
        if (!await _isPlayableFlv(candidate.url)) continue;
        final urls = <String>[
          candidate.url,
          ...group.where((e) => e.url != candidate.url).map((e) => e.url),
        ];
        final expiry = candidate.expiresAt;
        final note = expiry == null
            ? '来源: 电脑版微信当前视频号直播缓存'
            : '来源: 电脑版微信当前视频号直播缓存；地址有效至 '
                '${_formatLocalTime(expiry)}';
        return FlvExtractResult.ok(
          platform: LivePlatform.weixinChannels,
          roomId: candidate.streamName,
          flvUrls: urls,
          hlsUrls: const [],
          allUrls: urls,
          note: note,
        );
      }
    }

    return FlvExtractResult.fail(
      '发现视频号播放记录，但地址已失效或直播已结束，请在微信中重新进入直播间后重试',
      platform: LivePlatform.weixinChannels,
    );
  }

  static String _formatLocalTime(DateTime value) {
    final local = value.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }

  static int _candidateOrder(
    WeixinChannelsCandidate a,
    WeixinChannelsCandidate b,
  ) {
    final expiryCompare = (b.expiresAt?.millisecondsSinceEpoch ?? 0)
        .compareTo(a.expiresAt?.millisecondsSinceEpoch ?? 0);
    if (expiryCompare != 0) return expiryCompare;
    final modifiedCompare = b.cacheModifiedAt.compareTo(a.cacheModifiedAt);
    if (modifiedCompare != 0) return modifiedCompare;
    final hostCompare = _hostPriority(b.host).compareTo(_hostPriority(a.host));
    if (hostCompare != 0) return hostCompare;
    return b.offset.compareTo(a.offset);
  }

  /// 把同一路直播的 CDN 地址归组。用户再次点击视频号按钮时，优先尝试
  /// 与上一条不同的流，防止仍有效的旧签名把新直播间盖住。
  static List<List<WeixinChannelsCandidate>> groupCandidatesForSelection(
    Iterable<WeixinChannelsCandidate> candidates, {
    String? preferDifferentFrom,
  }) {
    final grouped = <String, List<WeixinChannelsCandidate>>{};
    for (final candidate in candidates) {
      grouped.putIfAbsent(candidate.streamKey, () => []).add(candidate);
    }
    final previous = preferDifferentFrom?.trim() ?? '';
    final groups = grouped.values.toList()
      ..sort((a, b) {
        if (previous.isNotEmpty) {
          final aIsPrevious = a.first.streamName == previous;
          final bIsPrevious = b.first.streamName == previous;
          if (aIsPrevious != bIsPrevious) return aIsPrevious ? 1 : -1;
        }
        return _candidateOrder(a.first, b.first);
      });
    return groups;
  }

  static int _hostPriority(String host) {
    final lower = host.toLowerCase();
    if (lower.endsWith('.wxlivecdn.com')) return 50;
    if (lower == 'hscdn.flv.wxqcloud.qq.com') return 40;
    if (lower == 'csycdn.flv.wxqcloud.qq.com') return 35;
    if (lower == 'voipfinderliveplaythird.wxqcloud.qq.com') return 30;
    if (lower.endsWith('.flv.wxqcloud.qq.com')) return 25;
    if (lower.endsWith('.bytefcdnrd.com')) return 10;
    return 0;
  }

  Future<bool> _isWeixinPlayerRunning() async {
    try {
      final result = await Process.run('tasklist', const [
        '/FI',
        'IMAGENAME eq WeChatAppEx.exe',
        '/FO',
        'CSV',
        '/NH',
      ]).timeout(const Duration(seconds: 5));
      return LineSplitter.split('${result.stdout}').any(
        (line) => line.trimLeft().toLowerCase().startsWith('"wechatappex.exe"'),
      );
    } catch (_) {
      return false;
    }
  }

  Future<List<_WeixinCacheFile>> _findCacheFiles() async {
    final appData = Platform.environment['APPDATA']?.trim() ?? '';
    if (appData.isEmpty) return const [];
    final profiles = Directory(
      p.join(appData, 'Tencent', 'xwechat', 'radium', 'web', 'profiles'),
    );
    if (!await profiles.exists()) return const [];

    final files = <_WeixinCacheFile>[];
    try {
      await for (final profile in profiles.list(followLinks: false)) {
        if (profile is! Directory ||
            !p.basename(profile.path).toLowerCase().startsWith('multitab_')) {
          continue;
        }
        final cache = Directory(p.join(profile.path, 'Cache', 'Cache_Data'));
        if (!await cache.exists()) continue;
        await for (final entity in cache.list(followLinks: false)) {
          if (entity is! File) continue;
          final name = p.basename(entity.path).toLowerCase();
          final primary = RegExp(r'^data_[0-3]$').hasMatch(name);
          final entry = RegExp(r'^f_[0-9a-f]+$').hasMatch(name);
          if (!primary && !entry) continue;
          try {
            final stat = await entity.stat();
            if (stat.size <= 0 || stat.size > _maxCacheFileBytes) continue;
            // 独立缓存条目只保留近期文件；data_* 是共享索引，始终扫描。
            if (entry &&
                DateTime.now().difference(stat.modified) >
                    const Duration(days: 2)) {
              continue;
            }
            files.add(
              _WeixinCacheFile(
                path: entity.path,
                modifiedAt: stat.modified,
                priority: primary ? _primaryFilePriority(name) : 0,
              ),
            );
          } catch (_) {
            // 单个缓存文件被替换或无权读取时继续扫描其它文件。
          }
        }
      }
    } catch (_) {
      return const [];
    }

    files.sort((a, b) {
      final priority = b.priority.compareTo(a.priority);
      if (priority != 0) return priority;
      return b.modifiedAt.compareTo(a.modifiedAt);
    });
    return files.take(_maxCacheFiles).toList(growable: false);
  }

  static int _primaryFilePriority(String name) => switch (name) {
        'data_1' => 40,
        'data_3' => 35,
        'data_2' => 30,
        'data_0' => 25,
        _ => 0,
      };

  Future<bool> _isPlayableFlv(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 7)
      ..idleTimeout = const Duration(seconds: 3)
      ..autoUncompress = false;
    try {
      final request = await client.getUrl(uri).timeout(
            const Duration(seconds: 8),
          );
      request.followRedirects = true;
      request.maxRedirects = 4;
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-4095');
      request.headers.set(HttpHeaders.userAgentHeader, FlvExtractor.browserUa);
      final response = await request.close().timeout(
            const Duration(seconds: 8),
          );
      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        return false;
      }
      final first = await response.first.timeout(const Duration(seconds: 8));
      return first.length >= 3 &&
          first[0] == 0x46 &&
          first[1] == 0x4c &&
          first[2] == 0x56;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// 纯解析入口，供本地测试验证缓存格式；不会访问网络。
  static List<WeixinChannelsCandidate> parseCacheBytes(
    Uint8List bytes, {
    required DateTime cacheModifiedAt,
    DateTime? now,
  }) {
    final text = latin1.decode(bytes, allowInvalid: true);
    final matches = _playUrlPattern.allMatches(text);
    final current = now ?? DateTime.now();
    final seen = <String>{};
    final out = <WeixinChannelsCandidate>[];
    for (final match in matches) {
      final raw = match.group(0);
      if (raw == null || !seen.add(raw)) continue;
      final uri = Uri.tryParse(raw);
      if (uri == null || !_isAllowedPlaybackUri(uri)) continue;
      final expiry = _expiryFromUri(uri);
      if (expiry != null &&
          expiry.isBefore(current.subtract(const Duration(minutes: 2)))) {
        continue;
      }
      out.add(
        WeixinChannelsCandidate(
          url: raw,
          streamKey: uri.path,
          streamName: p.basenameWithoutExtension(uri.path),
          host: uri.host,
          expiresAt: expiry,
          cacheModifiedAt: cacheModifiedAt,
          offset: match.start,
        ),
      );
    }
    out.sort(_candidateOrder);
    return out;
  }

  static bool _isAllowedPlaybackUri(Uri uri) {
    if (uri.scheme.toLowerCase() != 'https') return false;
    final host = uri.host.toLowerCase();
    final allowedHost = host.endsWith('.wxlivecdn.com') ||
        host.endsWith('.flv.wxqcloud.qq.com') ||
        host == 'voipfinderliveplaythird.wxqcloud.qq.com' ||
        host.endsWith('.bytefcdnrd.com');
    if (!allowedHost) return false;
    final path = uri.path.toLowerCase();
    if (!path.startsWith('/trtc_') || !path.endsWith('.flv')) return false;
    final keys = uri.queryParameters.keys.map((e) => e.toLowerCase()).toSet();
    return keys.contains('txsecret') ||
        keys.contains('txlivecode') ||
        keys.contains('wxtoken');
  }

  static DateTime? _expiryFromUri(Uri uri) {
    String? raw;
    for (final entry in uri.queryParameters.entries) {
      if (entry.key.toLowerCase() == 'txtime') {
        raw = entry.value.trim();
        break;
      }
    }
    if (raw == null || raw.isEmpty) return null;
    int? seconds;
    if (RegExp(r'[a-f]', caseSensitive: false).hasMatch(raw) ||
        raw.length <= 8) {
      seconds = int.tryParse(raw, radix: 16);
    } else {
      seconds = int.tryParse(raw);
    }
    if (seconds == null || seconds < 1000000000 || seconds > 5000000000) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
  }

  static final RegExp _playUrlPattern = RegExp(
    r"https://[A-Za-z0-9._:-]+/trtc_[A-Za-z0-9_./-]+\.flv\?[A-Za-z0-9._~!$&'()*+,;=:@%/?-]{20,2200}",
    caseSensitive: false,
  );
}

class WeixinChannelsCandidate {
  const WeixinChannelsCandidate({
    required this.url,
    required this.streamKey,
    required this.streamName,
    required this.host,
    required this.expiresAt,
    required this.cacheModifiedAt,
    required this.offset,
  });

  final String url;
  final String streamKey;
  final String streamName;
  final String host;
  final DateTime? expiresAt;
  final DateTime cacheModifiedAt;
  final int offset;
}

class _WeixinCacheFile {
  const _WeixinCacheFile({
    required this.path,
    required this.modifiedAt,
    required this.priority,
  });

  final String path;
  final DateTime modifiedAt;
  final int priority;
}

List<WeixinChannelsCandidate> _scanFiles(
  List<_WeixinCacheFile> files,
  DateTime now,
) {
  final out = <WeixinChannelsCandidate>[];
  for (final file in files) {
    try {
      final bytes = _WindowsSharedFileReader.read(file.path);
      out.addAll(
        WeixinChannelsExtractor.parseCacheBytes(
          bytes,
          cacheModifiedAt: file.modifiedAt,
          now: now,
        ),
      );
    } catch (_) {
      // 微信可能在扫描期间轮换缓存文件；单个失败不影响其它候选。
    }
  }

  final seen = <String>{};
  final unique = out.where((e) => seen.add(e.url)).toList();
  unique.sort(WeixinChannelsExtractor._candidateOrder);
  return unique;
}

/// Windows 上以 FILE_SHARE_READ/WRITE/DELETE 打开微信正在使用的缓存文件。
abstract final class _WindowsSharedFileReader {
  static const _genericRead = 0x80000000;
  static const _fileShareRead = 0x00000001;
  static const _fileShareWrite = 0x00000002;
  static const _fileShareDelete = 0x00000004;
  static const _openExisting = 3;
  static const _fileAttributeNormal = 0x00000080;
  static const _fileFlagSequentialScan = 0x08000000;
  static const _chunkBytes = 1024 * 1024;

  static Uint8List read(String path) {
    if (!Platform.isWindows) return File(path).readAsBytesSync();
    final api = _KernelFileApi.instance;
    final nativePath = path.toNativeUtf16();
    final handle = api.createFile(
      nativePath,
      _genericRead,
      _fileShareRead | _fileShareWrite | _fileShareDelete,
      nullptr,
      _openExisting,
      _fileAttributeNormal | _fileFlagSequentialScan,
      nullptr,
    );
    calloc.free(nativePath);
    if (_isInvalidHandle(handle)) {
      throw FileSystemException('无法共享读取微信缓存', path);
    }

    final sizeOut = calloc<Int64>();
    final readOut = calloc<Uint32>();
    final buffer = calloc<Uint8>(_chunkBytes);
    try {
      if (api.getFileSizeEx(handle, sizeOut) == 0) {
        throw FileSystemException('无法读取微信缓存大小', path);
      }
      final size = sizeOut.value;
      if (size <= 0 || size > WeixinChannelsExtractor._maxCacheFileBytes) {
        throw FileSystemException('微信缓存大小异常', path);
      }
      final builder = BytesBuilder(copy: true);
      var remaining = size;
      while (remaining > 0) {
        final wanted = remaining > _chunkBytes ? _chunkBytes : remaining;
        readOut.value = 0;
        final ok = api.readFile(
          handle,
          buffer.cast<Void>(),
          wanted,
          readOut,
          nullptr,
        );
        if (ok == 0 || readOut.value == 0) break;
        builder.add(buffer.asTypedList(readOut.value));
        remaining -= readOut.value;
      }
      return builder.takeBytes();
    } finally {
      calloc.free(buffer);
      calloc.free(readOut);
      calloc.free(sizeOut);
      api.closeHandle(handle);
    }
  }

  static bool _isInvalidHandle(Pointer<Void> handle) {
    if (handle == nullptr) return true;
    final invalid = sizeOf<IntPtr>() == 8 ? 0xffffffffffffffff : 0xffffffff;
    return handle.address == invalid;
  }
}

class _KernelFileApi {
  _KernelFileApi._() : _library = DynamicLibrary.open('kernel32.dll') {
    createFile = _library.lookupFunction<_CreateFileWNative, _CreateFileW>(
      'CreateFileW',
    );
    getFileSizeEx =
        _library.lookupFunction<_GetFileSizeExNative, _GetFileSizeEx>(
      'GetFileSizeEx',
    );
    readFile = _library.lookupFunction<_ReadFileNative, _ReadFile>('ReadFile');
    closeHandle = _library.lookupFunction<_CloseHandleNative, _CloseHandle>(
      'CloseHandle',
    );
  }

  static final _KernelFileApi instance = _KernelFileApi._();

  final DynamicLibrary _library;
  late final _CreateFileW createFile;
  late final _GetFileSizeEx getFileSizeEx;
  late final _ReadFile readFile;
  late final _CloseHandle closeHandle;
}

typedef _CreateFileWNative = Pointer<Void> Function(
  Pointer<Utf16>,
  Uint32,
  Uint32,
  Pointer<Void>,
  Uint32,
  Uint32,
  Pointer<Void>,
);
typedef _CreateFileW = Pointer<Void> Function(
  Pointer<Utf16>,
  int,
  int,
  Pointer<Void>,
  int,
  int,
  Pointer<Void>,
);
typedef _GetFileSizeExNative = Int32 Function(
  Pointer<Void>,
  Pointer<Int64>,
);
typedef _GetFileSizeEx = int Function(Pointer<Void>, Pointer<Int64>);
typedef _ReadFileNative = Int32 Function(
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<Uint32>,
  Pointer<Void>,
);
typedef _ReadFile = int Function(
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<Uint32>,
  Pointer<Void>,
);
typedef _CloseHandleNative = Int32 Function(Pointer<Void>);
typedef _CloseHandle = int Function(Pointer<Void>);
