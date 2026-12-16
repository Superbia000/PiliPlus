import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../lib/plugin/pl_player/btr/config.dart';
import '../lib/plugin/pl_player/btr/session.dart';

const size = 9 * 1024 * 1024 + 123;
const afterSeek = 6 * 1024 * 1024 + 512 * 1024;
const nativeHost = 'upos-hz-mirrorakam.akamaized.net';
const videoPath = '/media/video.m4s';
const audioPath = '/media/audio.m4s';
const userAgent = 'BTR-local-integration-test';
const referer = 'https://www.bilibili.com/video/BV1localtest';

void check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

class FixtureClient implements HttpClient {
  FixtureClient(this.native, this.port);

  final HttpClient native;
  final int port;

  @override
  Future<HttpClientRequest> getUrl(Uri uri) {
    check(
      uri.scheme == 'https' &&
          (uri.host.endsWith('.bilivideo.com') ||
              (uri.host == nativeHost && uri.query == 'fixture=original')) &&
          (uri.path == videoPath || uri.path == audioPath),
      '加速器送出了非測試用的媒體網址：$uri',
    );
    return native.getUrl(
      uri.replace(
        scheme: 'http',
        host: '127.0.0.1',
        port: port,
        queryParameters: {...uri.queryParameters, '_node': uri.host},
      ),
    );
  }

  @override
  void close({bool force = false}) => native.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isSetter) return null;
    return super.noSuchMethod(invocation);
  }
}

class Origin {
  final media = {videoPath: makeMedia(17), audioPath: makeMedia(89)};
  Completer<void>? holdResume;
  Completer<void>? holdTail;
  int? stallAt;
  final stalledRequestDone = Completer<void>();
  final requests = <({String path, String node, int start, int end})>[];
  final badHeaders = <String>[];
  bool corruptNext = false;
  int? failAfter;
  int temporaryFailures = 0;
  ({String path, String node, int start, int end})? corrupted;
  int active = 0;
  int peak = 0;

  static Uint8List makeMedia(int seed) {
    final contents = Uint8List(size);
    for (var i = 0; i < contents.length; i++) {
      contents[i] = (seed + i * 31 + (i >> 8) * 17 + (i >> 16)) & 255;
    }
    return contents;
  }

  Future<void> serve(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    final contents = media[path];
    final range = request.headers.value(HttpHeaders.rangeHeader);
    final match = range == null
        ? null
        : RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
    if (contents == null || match == null) {
      badHeaders.add('${request.method} $path Range=$range');
      response.statusCode = contents == null ? 404 : 400;
      await response.close();
      return;
    }

    if (request.headers.value(HttpHeaders.userAgentHeader) != userAgent ||
        request.headers.value(HttpHeaders.refererHeader) != referer) {
      badHeaders.add('$path 的 User-Agent 或 Referer 不符');
    }
    final start = int.parse(match[1]!);
    final end = match[2]!.isEmpty ? size - 1 : int.parse(match[2]!);
    final node = request.uri.queryParameters['_node']!;
    final attempt = (path: path, node: node, start: start, end: end);
    requests.add(attempt);
    if (start > end || end >= size) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
      await response.close();
      return;
    }

    if (failAfter != null && start >= failAfter!) {
      if (temporaryFailures > 0 && --temporaryFailures == 0) failAfter = null;
      response.statusCode = 503;
      await response.close();
      return;
    }
    active++;
    if (active > peak) peak = active;
    final wrongRange = corruptNext && path == videoPath;
    if (wrongRange) {
      corruptNext = false;
      corrupted = attempt;
    }
    try {
      await Future<void>.delayed(const Duration(milliseconds: 55));
      if (start >= 200000 + afterSeek && holdTail != null) {
        await holdTail!.future;
      }
      if (start == stallAt) response.bufferOutput = false;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        wrongRange
            ? 'bytes ${start + 1}-$end/$size'
            : 'bytes $start-$end/$size',
      );
      response.contentLength = end - start + 1;
      final gate = holdResume;
      if (path == videoPath && start == stallAt) {
        response.add(Uint8List.sublistView(contents, start, start + 8192));
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 1800));
        response.add(Uint8List.sublistView(contents, start + 8192, end + 1));
      } else if (path == videoPath && start == 200000 && gate != null) {
        // Hold the rest of the 512 KiB request until the player has read
        // across the first two 64 KiB slices on the same connection.
        response.add(Uint8List.sublistView(contents, start, start + 131072));
        await response.flush();
        await gate.future.timeout(const Duration(seconds: 3));
        response.add(Uint8List.sublistView(contents, start + 131072, end + 1));
      } else {
        response.add(
          wrongRange
              ? Uint8List(end - start + 1)
              : Uint8List.sublistView(contents, start, end + 1),
        );
      }
      await response.close();
    } on SocketException {
      // 客戶端取消備援下載時，連線可在假站寫完前關閉。
    } on HttpException {
      // 播放已取得其他節點的資料後，可提早關閉這條連線。
    } finally {
      active--;
      if (start == stallAt && !stalledRequestDone.isCompleted) {
        stalledRequestDone.complete();
      }
    }
  }
}

class MediaReply {
  MediaReply(this.status, this.contentLength, this.contentRange, this.bytes);

  final int status;
  final int contentLength;
  final String? contentRange;
  final Uint8List bytes;
}

Future<MediaReply> request(
  HttpClient client,
  String url, {
  String method = 'GET',
  String? range,
  Completer<void>? receivedPrefix,
}) async {
  final outgoing = await client.openUrl(method, Uri.parse(url));
  if (range != null) outgoing.headers.set(HttpHeaders.rangeHeader, range);
  final incoming = await outgoing.close();
  final body = BytesBuilder(copy: false);
  await for (final chunk in incoming) {
    body.add(chunk);
    if (body.length >= afterSeek && receivedPrefix?.isCompleted == false) {
      receivedPrefix!.complete();
    }
  }
  return MediaReply(
    incoming.statusCode,
    incoming.contentLength,
    incoming.headers.value(HttpHeaders.contentRangeHeader),
    body.takeBytes(),
  );
}

void expectBytes(
  MediaReply reply,
  Uint8List expected,
  int start,
  int end,
  String label,
) {
  check(reply.status == HttpStatus.partialContent, '$label 未回傳 206');
  check(reply.contentRange == 'bytes $start-$end/$size', '$label 範圍標頭錯誤');
  final length = end - start + 1;
  check(reply.bytes.length == length, '$label 回傳資料長度錯誤');
  for (var i = 0; i < length; i++) {
    if (reply.bytes[i] != expected[start + i]) {
      throw StateError('$label 在第 ${start + i} 個位元組讀到錯誤資料');
    }
  }
}

Future<void> verify(Origin origin, HttpClient client) async {
  check(
    !BtrConfig.fromJson(const {}).independent &&
        BtrConfig.fromJson(const BtrConfig(independent: true).toJson())
            .independent,
    '背景下載應預設關閉並可儲存',
  );
  check(
    !BtrConfig.fromJson(const {}).fit8k &&
        BtrConfig.fromJson(const BtrConfig(fit8k: true).toJson()).fit8k &&
        !BtrConfig.fromJson(const {'fit8k': true, 'preferD3d11': true})
            .preferD3d11,
    '螢幕適配須明確啟用，且不可同時強制硬體解碼',
  );
  check(
    !BtrConfig.fromJson(const {}).preferD3d11 &&
        BtrConfig.fromJson(const BtrConfig(preferD3d11: true).toJson())
            .preferD3d11,
    '舊設定應保留原解碼方式，選用 D3D11 後應可存取',
  );
  final config = BtrConfig(
    enabled: true,
    connections: 4,
    hosts: defaultHosts,
    audio: true,
  );
  final videoUrl = 'https://${defaultHosts.first}$videoPath';
  final audioUrl = 'https://${defaultHosts.first}$audioPath';

  Future<BtrSession?> open(
    BtrConfig settings, {
    String? video,
    bool native = false,
    bool background = false,
  }) => BtrSession.open(
    background: background,
    config: settings,
    video: video ?? videoUrl,
    audio: audioUrl,
    videoUrls: [
      if (native) 'https://$nativeHost$videoPath?fixture=original',
      video ?? videoUrl,
    ],
    audioUrls: [audioUrl],
    userAgent: userAgent,
    referer: referer,
  );

  final defaultSession = await open(BtrConfig());
  defaultSession?.close();
  check(defaultSession == null, '加速應預設關閉');
  final worker = (await open(config, background: true))!;
  try {
    final reply = await request(client, worker.video, method: 'POST');
    check(reply.status == 404 && worker.audio != null, '背景通道未正常啟動');
    worker.seek();
    worker.reconnect();
    var rejected = false;
    try {
      await worker.compare().timeout(const Duration(seconds: 2));
    } on StateError {
      rejected = true;
    }
    check(rejected && !worker.closed, '背景通道未回傳比較結果');
  } finally {
    worker.close();
    worker.close();
  }
  final address = Uri.parse(worker.video);
  for (var attempt = 0; attempt < 40; attempt++) {
    try {
      final socket = await Socket.connect(address.host, address.port);
      socket.destroy();
    } on SocketException {
      break;
    }
    check(attempt < 39, '關閉後背景通道仍在監聽');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  print('PASS 獨立背景下載啟動、控制、錯誤回報及退出');
  check(
    defaultHosts.length == 12 && defaultHosts.toSet().length == 12,
    '預設應有 12 個不同的節點',
  );
  check(defaultHosts.every(validHost), '內建節點未通過網域驗證');
  check(!validHost('spoof.bilivideo.com.example.test'), '相似網域應遭拒絕');
  check(!validHost('https://${defaultHosts.first}'), '節點欄位只接受網域');
  final outside = await open(
    config,
    video: 'https://spoof.bilivideo.com.example.test$videoPath',
  );
  outside?.close();
  check(outside == null, '非媒體網域不應被代理');
  check(origin.requests.isEmpty, '停用或拒絕的網址不應發送媒體請求');

  final videoOnly = await open(
    const BtrConfig(enabled: true, connections: 4, audio: false),
  );
  if (videoOnly == null) throw StateError('關閉音訊加速不應停用視訊加速');
  try {
    check(
      videoOnly.audio == null || videoOnly.audio == audioUrl,
      '關閉音訊加速後，音軌仍使用本機通道',
    );
  } finally {
    videoOnly.close();
  }
  print('PASS 預設關閉、網域限制與音訊開關');

  final indexed = await open(const BtrConfig(enabled: true, connections: 12));
  if (indexed == null) throw StateError('無法開啟索引測試');
  try {
    for (final path in [videoPath, audioPath]) {
      final wide = path == audioPath;
      final header = wide ? 40 : 32;
      final bytes = ByteData.sublistView(origin.media[path]!);
      bytes
        ..setUint32(0, header + 24)
        ..setUint32(4, 0x73696478)
        ..setUint8(8, wide ? 1 : 0)
        ..setUint32(16, 1000)
        ..setUint16(header - 2, 2)
        ..setUint32(header, 100000)
        ..setUint32(header + 4, 5000)
        ..setUint32(header + 12, 1000000)
        ..setUint32(header + 16, 5000);
      if (wide) {
        bytes
          ..setUint64(20, 0)
          ..setUint64(28, 100000 - header - 24);
      } else {
        bytes
          ..setUint32(20, 0)
          ..setUint32(24, 100000 - header - 24);
      }
    }
    origin.holdResume = Completer<void>();
    indexed.prepare(audioOnly: false, position: const Duration(seconds: 5));
    for (
      var i = 0;
      i < 300 &&
          !origin.requests.any((r) => r.path == audioPath && r.start == 118080);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    for (final path in [videoPath, audioPath]) {
      final url = path == videoPath ? indexed.video : indexed.audio!;
      await request(client, url, method: 'HEAD');
      final start = path == videoPath ? 200000 : 132615;
      final last = path == videoPath ? 320000 : 240000;
      final result = await request(
        client,
        url,
        range: 'bytes=$start-$last',
      ).timeout(const Duration(seconds: 2));
      if (path == videoPath) {
        origin.holdResume!.complete();
        origin.holdResume = null;
      }
      expectBytes(result, origin.media[path]!, start, last, '索引續播');
      final offset = path == videoPath ? 200000 : 118080;
      final end = offset + (path == videoPath ? 512 : 128) * 1024 - 1;
      final first = origin.requests.where(
        (r) => r.path == path && r.start >= offset && r.start <= end,
      );
      check(
        first.length == 1 &&
            first.single.start == offset &&
            first.single.end == end,
        '續播首段應沿用檔頭線路一次讀取，避免等待多條新連線',
      );
    }
    check(indexed.cacheHits >= 2, '未共用續播資料');
    // Leave an index request open, as mpv does during resume. Its old
    // connection must stop even if the client keeps draining the socket.
    final probe = await client.getUrl(Uri.parse(indexed.video));
    probe.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
    final header = await probe.close();
    final probeDone = header
        .fold<int>(0, (n, bytes) => n + bytes.length)
        .onError<HttpException>((_, _) => -1);
    final invalid = await request(client, indexed.video, range: 'bytes=$size-');
    check(invalid.status == 416, '無效請求沒有被拒絕');
    final resumed = await request(
      client,
      indexed.video,
      range: 'bytes=200000-',
    );
    expectBytes(resumed, origin.media[videoPath]!, 200000, size - 1, '跳過檔頭續播');
    check(await probeDone != size, '原來的檔頭請求繼續下載整支影片');
    check(
      !origin.requests.any(
        (r) => r.path == videoPath && r.start >= 65536 && r.start < 200000,
      ),
      '續播後仍從片頭抓取',
    );
    print('PASS 音畫索引、續播資料共用及回收檔頭連線');
  } finally {
    origin.holdResume?.complete();
    origin.holdResume = null;
    indexed.close();
    origin.peak = 0;
    origin.requests.clear();
  }

  final interrupted = (await open(config, native: true))!;
  try {
    interrupted.prepare(audioOnly: false, position: const Duration(seconds: 5));
    interrupted.seek();
    await request(client, interrupted.video, method: 'HEAD');
    await request(client, interrupted.audio!, method: 'HEAD');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    check(
      origin.requests.every((r) => r.start < 65536),
      '跳轉後仍下載原位置的音畫片段',
    );
    print('PASS 跳轉時取消未完成的原位置讀取');
  } finally {
    interrupted.close();
    origin.requests.clear();
  }

  // The fixture still has a complete flat index. A larger index must
  // be extended at the exact boundary without re-reading the first bytes.
  for (final large in [false, true]) {
    final bytes = ByteData.sublistView(origin.media[videoPath]!);
    if (large) {
      bytes
        ..setUint32(0, 40000)
        ..setUint32(24, 60000);
    }
    final route = (await open(
      large ? const BtrConfig(enabled: true) : config,
      native: true,
    ))!;
    try {
      route.prepare(audioOnly: false, position: const Duration(seconds: 5));
      await request(client, route.video, method: 'HEAD');
      final last = large ? 200000 + 512 * 1024 - 1 : 240000;
      final resumed = await request(
        client,
        route.video,
        range: 'bytes=200000-$last',
      );
      expectBytes(resumed, origin.media[videoPath]!, 200000, last, '索引定位');
      if (large) {
        final pieces = origin.requests.where(
          (r) => r.path == videoPath && r.start >= 200000 && r.start <= last,
        );
        check(
          pieces.length == 1 &&
              pieces.single.node == nativeHost &&
              pieces.single.start == 200000 &&
              pieces.single.end == last,
          '續播首段應沿用索引線路依序交付，避免慢分段阻塞',
        );
      }
      final reads = origin.requests
          .where((r) => r.path == videoPath && r.start < 65536)
          .toList();
      check(
        reads.length == (large ? 2 : 1) &&
            reads.first.node == nativeHost &&
            reads.first.start == 0 &&
            reads.first.end == 32767 &&
            (!large || (reads.last.start == 32768 && reads.last.end == 65535)),
        '原始播放網址或索引延伸範圍不正確',
      );
    } finally {
      route.close();
      bytes
        ..setUint32(0, 56)
        ..setUint32(24, 100000 - 56);
      origin.requests.clear();
    }
  }
  for (final indexedSeek in [true, false]) {
    final bytes = ByteData.sublistView(origin.media[videoPath]!);
    if (indexedSeek) bytes.setUint32(44, 8 * 1024 * 1024);
    final jump = (await open(BtrConfig(enabled: true), native: true))!;
    try {
      await request(client, jump.video, method: 'HEAD');
      jump.playback(
        bufferedSeconds: indexedSeek ? 0 : 12,
        playing: true,
        buffering: false,
      );
      jump.seek();
      final target = indexedSeek ? 200000 : 1024 * 1024 + 37;
      // A stalled tail must not hold the first playable window past 6 MiB.
      if (indexedSeek) origin.holdTail = Completer<void>();
      final pending = request(
        client,
        jump.video,
        range: 'bytes=$target-',
        receivedPrefix: origin.holdTail,
      );
      if (indexedSeek) {
        await origin.holdTail!.future.timeout(const Duration(seconds: 2));
      }
      final result = await pending;
      expectBytes(result, origin.media[videoPath]!, target, size - 1, '跳轉分段交付');
      final reads = origin.requests.where((r) => r.start >= target).toList()
        ..sort((a, b) => a.start.compareTo(b.start));
      var next = target;
      for (final read in reads) {
        check(read.start == next, '跳轉分段重複或中間缺漏');
        next = read.end + 1;
      }
      check(next == size, '未完整交付跳轉後的資料');
      print('PASS 跳轉資料完整且沒有重複下載 (indexed=$indexedSeek)');
    } finally {
      if (origin.holdTail?.isCompleted == false) origin.holdTail!.complete();
      origin.holdTail = null;
      bytes.setUint32(44, 1000000);
      jump.close();
      origin.requests.clear();
    }
  }
  final custom = (await open(
    BtrConfig(enabled: true, hosts: [defaultHosts.first]),
    native: true,
  ))!;
  try {
    await request(client, custom.video, method: 'HEAD');
    final headers = origin.requests.where(
      (r) => r.path == videoPath && r.start == 0,
    );
    check(
      headers.length == 1 && headers.single.node == defaultHosts.first,
      '自選站點應只向指定站點取得索引',
    );
  } finally {
    custom.close();
    origin.requests.clear();
  }
  print('PASS 原始播放網址、分段索引與自選站點');

  final adaptive = (await open(const BtrConfig(enabled: true), native: true))!;
  try {
    await request(client, adaptive.video, method: 'HEAD');
    const first = 2000000;
    const batch = first + 256 * 1024;
    const last = batch + 2 * 1024 * 1024 - 1;
    const stalled = batch + 1024 * 1024;
    origin.stallAt = stalled;
    final result = await request(
      client,
      adaptive.video,
      range: 'bytes=$first-$last',
    );
    expectBytes(result, origin.media[videoPath]!, first, last, '自動換線');
    final reads = origin.requests.where((r) => r.start >= batch);
    final slow = reads.singleWhere((r) => r.start == stalled);
    final resumed = reads.singleWhere((r) => r.start == stalled + 8192);
    check(
      slow.node != nativeHost &&
          resumed.node != slow.node &&
          resumed.end == slow.end &&
          reads.length == 5,
      '換線應只補缺少的尾段，已交付的資料不能再抓一次',
    );
    print('PASS 慢速分段換線續傳，保留首 8 KiB 及其他已完成分段');
    final before = origin.requests.length;
    const block = 256 * 1024;
    final offsets = [for (var i = 0; i < 4; i++) last + 1 + i * block];
    final replies = await Future.wait([
      for (final offset in offsets)
        request(
          client,
          adaptive.video,
          range: 'bytes=$offset-${offset + block - 1}',
        ),
    ]);
    for (final (i, offset) in offsets.indexed) {
      expectBytes(
        replies[i],
        origin.media[videoPath]!,
        offset,
        offset + block - 1,
        '分散排程',
      );
    }
    final batchReads = origin.requests.skip(before);
    check(
      batchReads.length == offsets.length &&
          batchReads.map((r) => r.node).toSet().length >= 2,
      '同批請求應分散到可用線路且不重複下載',
    );
    print('PASS 同批四個分段分散至多條已驗證線路');
  } finally {
    if (origin.stallAt != null) {
      await origin.stalledRequestDone.future.timeout(
        const Duration(seconds: 3),
      );
    }
    origin.stallAt = null;
    adaptive.close();
    origin.requests.clear();
  }

  final parallel = await open(const BtrConfig(enabled: true, connections: 12));
  if (parallel == null) throw StateError('無法開啟預讀');
  try {
    final before = origin.requests.length;
    final overlapping = await Future.wait([
      request(client, parallel.video, method: 'HEAD'),
      request(client, parallel.video, range: 'bytes=2000000-2262143'),
      request(client, parallel.video, range: 'bytes=2100000-2327679'),
    ]);
    expectBytes(
      overlapping[1],
      origin.media[videoPath]!,
      2000000,
      2262143,
      '並行下載',
    );
    expectBytes(
      overlapping.last,
      origin.media[videoPath]!,
      2100000,
      2327679,
      '重疊下載',
    );
    final downloaded = origin.requests
        .skip(before)
        .where((r) => r.start >= 2000000)
        .fold<int>(0, (n, r) => n + r.end - r.start + 1);
    check(downloaded == 327680, '並行重疊範圍被重複下載');
    print('PASS 並行重疊範圍只下載一次');
    check(overlapping.first.contentLength == size, '並行查詢長度錯誤');
    final full = await request(client, parallel.video, range: 'bytes=0-');
    expectBytes(full, origin.media[videoPath]!, 0, size - 1, '跨窗預讀');
    final reads = origin.requests.skip(before);
    final prefix = reads.where((r) => r.start == 0);
    check(
      prefix.isNotEmpty &&
          prefix.length <= 6 &&
          prefix.every((r) => r.end == 65535),
      '首批資料沒有共用檔頭或額外探測大小',
    );
    print('PASS 同時查詢與跨窗預讀，逐位元組一致');
  } finally {
    parallel.close();
    origin.peak = 0;
    origin.requests.clear();
  }

  final session = await open(config);
  if (session == null) throw StateError('未建立加速工作階段');
  final video = session.video;
  var stopped = false;
  try {
    final audio = session.audio;
    check(Uri.parse(video).host == '127.0.0.1', '視訊未使用本機通道');
    check(
      audio != null && audio != video && Uri.parse(audio).host == '127.0.0.1',
      '音訊未建立獨立的本機通道',
    );
    final videoBytes = origin.media[videoPath]!;
    final audioBytes = origin.media[audioPath]!;

    const firstEnd = 512 * 1024 - 1;
    expectBytes(
      await request(client, video, range: 'bytes=0-$firstEnd'),
      videoBytes,
      0,
      firstEnd,
      '首段視訊',
    );
    final startup = origin.requests.where((item) => item.path == videoPath);
    check(startup.map((item) => item.start).toSet().length > 1, '首段視訊沒有拆分');
    check(startup.map((item) => item.node).toSet().length > 1, '首段視訊沒有使用多個節點');
    check(
      origin.peak >= 2 && origin.peak <= 4,
      '首段同時連線數應介於 2 至 4，實際為 ${origin.peak}',
    );
    print('PASS 首段拆分、多節點並行與連線上限');

    final count = origin.requests.length;
    expectBytes(
      await request(client, video, range: 'bytes=17023-250000'),
      videoBytes,
      17023,
      250000,
      '播放器重讀部分範圍',
    );
    check(origin.requests.length == count, '重讀首段不應再下載');

    final head = await request(client, video, method: 'HEAD');
    check(
      head.status == HttpStatus.ok && head.bytes.isEmpty,
      'HEAD 應回傳 200 且沒有內容',
    );
    check(head.contentLength == size, 'HEAD 未提供正確檔案大小');

    const tailStart = size - 90 * 1024;
    expectBytes(
      await request(client, video, range: 'bytes=$tailStart-'),
      videoBytes,
      tailStart,
      size - 1,
      '開放範圍',
    );
    expectBytes(
      await request(client, audio!, range: 'bytes=100-65635'),
      audioBytes,
      100,
      65635,
      '獨立音訊範圍',
    );
    final invalid = await request(client, video, range: 'bytes=$size-');
    check(
      invalid.status == HttpStatus.requestedRangeNotSatisfiable,
      '超出檔尾應回傳 416',
    );
    check(invalid.contentRange == 'bytes */$size', '416 未提供正確檔案大小');
    print('PASS 雙軌、HEAD、開放範圍與 416');

    const seekStart = 2 * 1024 * 1024 + 33;
    const seekEnd = seekStart + 256 * 1024 - 1;
    const seekRange = 'bytes=$seekStart-$seekEnd';
    final beforeFailure = origin.requests.length;
    session.seek();
    origin.corruptNext = true;
    expectBytes(
      await request(client, video, range: seekRange),
      videoBytes,
      seekStart,
      seekEnd,
      '首次跳轉與錯誤範圍重試',
    );
    final corrupted = origin.corrupted;
    if (corrupted == null) throw StateError('測試未送出刻意錯誤的 Content-Range');
    final recovery = origin.requests.skip(beforeFailure).toList();
    final wrongIndex = recovery.indexOf(corrupted);
    check(
      wrongIndex >= 0 &&
          recovery
              .skip(wrongIndex + 1)
              .any(
                (item) =>
                    item.path == corrupted.path &&
                    item.start <= corrupted.start &&
                    item.end >= corrupted.end,
              ),
      '範圍校驗錯誤後沒有重新取回受影響的資料',
    );
    final beforeCache = origin.requests.length;
    final hits = session.cacheHits;
    session.seek();
    expectBytes(
      await request(client, video, range: seekRange),
      videoBytes,
      seekStart,
      seekEnd,
      '重複跳轉',
    );
    check(session.cacheHits == hits + 1, '重複跳轉沒有命中快取');
    check(origin.requests.length == beforeCache, '快取命中仍向假站要求資料');
    print('PASS 錯誤範圍重試與跳轉快取');

    session.playback(bufferedSeconds: 2, playing: true, buffering: true);
    check(RegExp(r'\d').hasMatch(session.status), '播放狀態沒有連線或傳輸數字');
    session.playback(bufferedSeconds: 20, playing: false, buffering: false);
    check(session.canCompare, '收到完整視訊後無法比較節點');
    final interrupted = session.compare();
    session.playback(bufferedSeconds: 10, playing: true, buffering: false);
    var cancelled = false;
    try {
      await interrupted;
    } on StateError catch (error) {
      cancelled = error.message.contains('停止');
    }
    check(cancelled && !session.canCompare, '恢復播放後應停止比較');
    session.playback(bufferedSeconds: 20, playing: false, buffering: false);
    final beforeCompare = origin.requests.length;
    final comparison = await session.compare();
    const labels = {'精選 4', '標準 12', '放寬 12', '全部 22'};
    check(
      comparison.length == labels.length &&
          labels.every((label) => (comparison[label] ?? 0) > 0),
      '節點比較結果不完整：$comparison',
    );
    check(origin.requests.length > beforeCompare, '節點比較沒有實際下載');
    check(origin.badHeaders.isEmpty, '請求標頭錯誤：${origin.badHeaders}');
    print('PASS 節點實測與媒體請求標頭');

    // A single missing piece outlasts the old three attempts. The receiver
    // must get a contiguous response, without re-fetching its cached prefix.
    const offset = firstEnd + 1;
    final beforeRepair = origin.requests.length;
    origin.failAfter = offset;
    origin.temporaryFailures = 3;
    expectBytes(
      await request(client, video, range: 'bytes=0-${offset + 65535}'),
      videoBytes,
      0,
      offset + 65535,
      '暫時斷線後補回缺口',
    );
    check(
      origin.requests.skip(beforeRepair).every((r) => r.start >= offset),
      '重連時重複下載已驗證的內容',
    );
    check(origin.temporaryFailures == 0, '未觸發三次中斷');
    print('PASS 暫時斷線三次後接續，原有資料未重抓');

    final disconnected = Completer<void>();
    session.onInterrupted = disconnected.complete;
    origin.failAfter = firstEnd + 1;
    try {
      await request(client, video, range: 'bytes=0-900000');
    } on IOException {
      // The receiver must reopen the original stream after a truncated 206.
    }
    await disconnected.future.timeout(const Duration(seconds: 5));
    final direct = await client.getUrl(Uri.parse(video));
    direct.followRedirects = false;
    final redirect = await direct.close();
    check(
      redirect.statusCode == 307 &&
          redirect.headers.value(HttpHeaders.locationHeader) == videoUrl,
      '下載中斷後應回到原站',
    );
    await redirect.drain<void>();
    origin.failAfter = null;
    session.reconnect();
    expectBytes(
      await request(client, video, range: 'bytes=0-900000'),
      videoBytes,
      0,
      900000,
      '重連後恢復原有進度',
    );
    print('PASS 恢復播放中止比較、片段中斷後退回原站');

    session.close();
    stopped = true;
    try {
      final response = await request(client, video, range: 'bytes=0-1023');
      check(response.status >= 400, '停止加速後仍能使用本機通道');
    } on SocketException {
      // 關閉本機服務後，連不上端口是預期結果。
    } on HttpException {
      // 連線被關閉時，用戶端也可能收到 HTTP 連線錯誤。
    }
    print('PASS 關閉本機通道');
  } finally {
    if (!stopped) session.close();
  }
}

Future<void> main() async {
  final origin = Origin();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final outside = Zone.current;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  final upstreams = <HttpClient>[];
  server.listen(origin.serve);
  try {
    await HttpOverrides.runZoned(
      () => verify(origin, client),
      createHttpClient: (_) {
        final native = outside.run(HttpClient.new);
        upstreams.add(native);
        return FixtureClient(native, server.port);
      },
    ).timeout(const Duration(seconds: 90));
    print('PASS BTR 播放加速整合驗證');
  } finally {
    client.close(force: true);
    for (final upstream in upstreams) {
      upstream.close(force: true);
    }
    await server.close(force: true);
  }
}
