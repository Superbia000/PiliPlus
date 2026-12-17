// Ported from BTR Desktop. See BTR-LICENSE.
import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'config.dart';

part 'downloader.dart';

abstract class BtrSession {
  bool get independent => this is _WorkerSession;
  String get video;
  String? get audio;
  bool get preferD3d11;
  bool get fit8k;
  bool get canCompare;
  bool get closed;
  int get cacheHits;
  String get status;
  void Function()? onInterrupted;
  void prepare({required bool audioOnly, required Duration position});
  void playback({
    required int bufferedSeconds,
    required bool playing,
    required bool buffering,
  });
  void seek();
  void reconnect();
  void cancelComparison();
  Future<Map<String, int>> compare();
  void close();

  // Called only on opening a video. The first Windows 8K request can
  // overlap TLS with metadata. Reuse requires matching signed media URLs.
  static void connect(BtrConfig config, {bool prefer8k = false}) {
    if (!config.enabled ||
        !config.independent ||
        !config.audio ||
        config.connections != 0 ||
        config.wide ||
        config.hosts.length != defaultHosts.length ||
        !config.hosts.every(defaultHosts.contains)) {
      return;
    }
    _WorkerSession.connect(prefer8k && config.fit8k && Platform.isWindows);
  }

  static Future<BtrSession?> open({
    required BtrConfig config,
    bool background = false,
    required String video,
    required String? audio,
    required List<String> videoUrls,
    required List<String> audioUrls,
    required String userAgent,
    required String referer,
  }) async {
    if (!config.enabled) return null;
    _Track? track(String original, List<String> urls, bool audio) {
      final sources = urls
          .map(Uri.tryParse)
          .whereType<Uri>()
          .where(_media)
          .toSet();
      if (sources.isEmpty) return null;
      final clicked = Uri.tryParse(original);
      final direct = clicked != null && _media(clicked)
          ? original
          : sources.first.toString();
      return _Track(direct, sources.toList(), audio);
    }

    final visual = track(video, videoUrls, false);
    if (visual == null) return null;
    final sound = config.audio && audio != null
        ? track(audio, audioUrls, true)
        : null;
    final source = (config, userAgent, referer, visual, sound);
    if (background) return _WorkerSession.start(source);
    return _LocalSession.create(source);
  }
}

// Own the HTTP server, cache, timers and all upstream connections together.
// Only commands and small status messages cross the isolate boundary.
typedef _Source = (BtrConfig, String, String, _Track, _Track?);

class _WorkerSession extends BtrSession {
  _WorkerSession(this.config, this.commands, this.video, this.audio);
  final BtrConfig config;
  final SendPort commands;
  @override
  final String video;
  @override
  final String? audio;
  @override
  bool get fit8k => config.fit8k;
  @override
  bool get preferD3d11 => config.preferD3d11;
  @override
  String status = '正在连接';
  @override
  bool canCompare = false;
  @override
  int cacheHits = 0;
  @override
  bool closed = false;
  Completer<Map<String, int>>? _comparison;

  static final _recent = Stopwatch();
  static bool _tried = false;
  static ReceivePort? _waiting;

  static void connect(bool allowFirst) {
    if ((!_recent.isRunning && (!allowFirst || _tried)) ||
        _recent.elapsed.inMinutes >= 5 ||
        _waiting != null ||
        HttpClient.findProxyFromEnvironment(Uri.https(_nativeHost)) !=
            'DIRECT') {
      return;
    }
    _tried = true;
    final events = _waiting = ReceivePort();
    Isolate.spawn(
      _connect,
      events.sendPort,
      onExit: events.sendPort,
      debugName: 'BTR',
    ).then<void>((_) {}, onError: (Object error) => events.sendPort.send(null));
    Timer(const Duration(seconds: 3), () {
      if (_waiting == events) {
        _waiting = null;
        events.close();
      }
    });
  }

  static Future<void> _connect(SendPort events) async {
    final gate = ReceivePort();
    events.send(gate.sendPort);
    Future<ConnectionTask<SecureSocket>?> dial() async {
      try {
        final task = await SecureSocket.startConnect(_nativeHost, 443);
        task.socket.ignore();
        return task;
      } on IOException {
        return null;
      }
    }

    final pending = [dial(), dial()];
    void release() {
      for (final opening in pending) {
        opening.then((task) {
          task?.cancel();
          task?.socket.then((socket) => socket.destroy()).ignore();
        });
      }
      pending.clear();
    }

    final expiry = Timer(const Duration(seconds: 4), release);
    try {
      final source = await gate.first.timeout(
        const Duration(seconds: 4),
        onTimeout: () => null,
      );
      if (source is _Source) await _serveMedia((events, source), pending);
    } finally {
      gate.close();
      expiry.cancel();
      release();
    }
  }

  static Future<_WorkerSession?> start(_Source source) async {
    final connecting = _waiting;
    _waiting = null;
    final events = connecting ?? ReceivePort();
    final ready = Completer<_WorkerSession?>();
    _WorkerSession? session;
    events.listen((message) {
      if (message is SendPort) {
        message.send(source);
        return;
      }
      if (message == null) {
        events.close();
        if (!ready.isCompleted) ready.complete(null);
        final current = session;
        if (current != null && !current.closed) {
          current.close();
          current.onInterrupted?.call();
        }
        return;
      }
      if (message case (SendPort port, String video, String? audio)) {
        session = _WorkerSession(source.$1, port, video, audio);
        ready.complete(session);
        return;
      }
      final current = session;
      if (current == null || current.closed) return;
      switch (message) {
        case 'native':
          _recent
            ..reset()
            ..start();
        case (String text, bool enabled, int hits):
          current
            ..status = text
            ..canCompare = enabled
            ..cacheHits = hits;
        case 'interrupted':
          current.onInterrupted?.call();
        case Map<String, int> result:
          current._comparison?.complete(result);
          current._comparison = null;
        case StateError error:
          current._comparison?.completeError(error);
          current._comparison = null;
      }
    });
    if (connecting != null) return ready.future;
    try {
      await Isolate.spawn(
        _serveMedia,
        (events.sendPort, source),
        onExit: events.sendPort,
        debugName: 'BTR',
      );
    } catch (_) {
      events.close();
      rethrow;
    }
    return ready.future;
  }

  static Future<void> _serveMedia(
    (SendPort, _Source) input, [
    List<Future<ConnectionTask<SecureSocket>?>>? pending,
  ]) async {
    final (events, source) = input;
    final _LocalSession session;
    try {
      session = await _LocalSession.create(source, independent: true);
    } on SocketException {
      // The exit notification releases the caller to open the original URL.
      return;
    }
    if (pending != null &&
        session._pool._steer &&
        session._video.nativeRoute(source.$1.hosts) != null &&
        session._audio?.nativeRoute(source.$1.hosts) != null) {
      session._pool.client.connectionFactory = (uri, proxy, port) async {
        if (proxy != null) return Socket.startConnect(proxy, port!);
        if (uri.scheme == 'https' &&
            uri.host == _nativeHost &&
            uri.port == 443 &&
            pending.isNotEmpty) {
          final task = await pending.removeLast();
          if (task != null) return task;
        }
        return uri.scheme == 'https'
            ? SecureSocket.startConnect(uri.host, uri.port)
            : Socket.startConnect(uri.host, uri.port);
      };
    }
    final requests = ReceivePort();
    session.onInterrupted = () => events.send('interrupted');
    events.send((requests.sendPort, session.video, session.audio));
    var reported = false;
    void update() {
      if (!reported &&
          session._video.probeHost == _nativeHost &&
          session._audio?.probeHost == _nativeHost) {
        reported = true;
        events.send('native');
      }
      events.send((session.status, session.canCompare, session.cacheHits));
    }

    final timer = Timer.periodic(const Duration(seconds: 1), (_) => update());
    try {
      await for (final command in requests) {
        switch (command) {
          case (bool audioOnly, Duration position):
            session.prepare(audioOnly: audioOnly, position: position);
          case (int seconds, bool playing, bool buffering):
            session.playback(
              bufferedSeconds: seconds,
              playing: playing,
              buffering: buffering,
            );
          case 'seek':
            session.seek();
          case 'reconnect':
            session.reconnect();
          case 'compare':
            unawaited(
              session.compare().then<void>(
                events.send,
                onError: (Object error) =>
                    events.send(StateError(error.toString())),
              ),
            );
          case 'cancel':
            session.cancelComparison();
          case 'close':
            return;
        }
      }
    } finally {
      timer.cancel();
      requests.close();
      session.close();
    }
  }

  @override
  void prepare({required bool audioOnly, required Duration position}) =>
      commands.send((audioOnly, position));
  @override
  void playback({
    required int bufferedSeconds,
    required bool playing,
    required bool buffering,
  }) => commands.send((bufferedSeconds, playing, buffering));
  @override
  void seek() => commands.send('seek');
  @override
  void reconnect() => commands.send('reconnect');
  @override
  void cancelComparison() => commands.send('cancel');
  @override
  Future<Map<String, int>> compare() {
    if (closed || _comparison != null) throw StateError('当前无法比较');
    final result = _comparison = Completer<Map<String, int>>();
    commands.send('compare');
    return result.future;
  }

  @override
  void close() {
    if (closed) return;
    closed = true;
    canCompare = false;
    _comparison?.completeError(StateError('比较已停止'));
    _comparison = null;
    commands.send('close');
  }
}

class _LocalSession extends BtrSession {
  @override
  bool get closed => _closed;
  _LocalSession._(this._server, this._pool, this._video, this._audio) {
    final random = Random.secure();
    final token = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final root = 'http://127.0.0.1:${_server.port}/$token';
    video = '$root/video.m4s';
    audio = _audio == null ? null : '$root/audio.m4s';
    _server.listen(_serve);
  }

  static Future<_LocalSession> create(
    _Source source, {
    bool independent = false,
  }) async {
    final (config, userAgent, referer, visual, sound) = source;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _LocalSession._(
      server,
      _Pool(config, userAgent, referer, independent: independent),
      visual,
      sound,
    );
  }

  final HttpServer _server;
  final _Pool _pool;
  @override
  bool get preferD3d11 => _pool.config.preferD3d11;
  @override
  bool get fit8k => _pool.config.fit8k;
  final _Track _video;
  final _Track? _audio;
  @override
  late final String video;
  @override
  late final String? audio;
  final _cache = LinkedHashMap<(bool, int, int), Uint8List>();
  final _loading = <(bool, int, int), _Transfer>{};
  int _cached = 0;
  int _buffered = 0;
  @override
  int cacheHits = 0;
  bool _closed = false;
  bool _playing = false;
  bool _buffering = false;
  int _delivered = 0;
  int _fallbacks = 0;
  int? _seekAt;
  final _seeks = <int>[];
  (int, Uint8List)? _sample;
  _Pool? _trial;
  String _comparison = '';
  int _comparisonId = 0;

  // mpv opens EDL tracks in sequence. Fetch both headers and the
  // beginning of the selected segments without waiting for a second seek.
  @override
  void prepare({required bool audioOnly, required Duration position}) {
    if (!audioOnly) _prime(_video, position).ignore();
    if (_audio case final audio?) _prime(audio, position).ignore();
  }

  final _priming = <_Job>{};

  Future<void> _prime(_Track track, Duration position) async {
    final job = _Job();
    _priming.add(job);
    _pool.jobs.add(job);
    try {
      final total = await _pool.size(track, position: position);
      if (_closed || job.stopped) return;
      final start = track.segmentStart(position);
      if (start == null || start < _prefixSize || start >= total) return;
      if (position > Duration.zero) track.resumeOffset = start;

      Future<void> fill(int from, int to) async {
        await _read(track, from, to, job, true);
      }

      final end = min(total - 1, start + (track.audio ? 128 : 512) * _kib - 1);
      // Stream one ordered response on the connection used for the index.
      // Independent tail requests can finish before the second slice and
      // leave the decoder blocked despite having most of the data locally.
      if ((!track.audio || _pool.independent) &&
          start == track.resumeOffset &&
          end - start + 1 > _prefixSize) {
        track.resumeSlices = List.generate(
          (end - start) ~/ _prefixSize,
          (_) => Completer<Uint8List>(),
        );
      }
      try {
        await fill(start, end);
      } finally {
        track.resumeSlices = null;
      }
      // Keep the first block immediately available. Only extend a large
      // keyframe group while the player has not yet started reading.
      if (!track.audio && !job.stopped && track.readers.isEmpty) {
        final length = min<int>(4 * _mib, track.segmentBytes + 256 * _kib);
        final last = min(total - 1, start + length - 1);
        if (last > end) await fill(end + 1, last);
      }
    } finally {
      _priming.remove(job);
      _pool.jobs.remove(job);
      job.stop();
    }
  }

  @override
  String get status {
    final nodes = _pool.nodes.entries.where((e) => e.value.bytes > 0).toList()
      ..sort((a, b) => b.value.bytes.compareTo(a.value.bytes));
    final title = _closed
        ? '已停止'
        : _video.failures >= 2
        ? '已切回原播放来源'
        : _delivered == 0
        ? '等待视频数据'
        : '加速已生效';
    return '$title · ${_pool.active}/${_pool.limit} 条连接 · ${nodes.length} 个站点\n'
        '已交付 ${(_delivered / _mib).toStringAsFixed(2)} MiB · '
        '接收 ${(_pool.received / _mib).toStringAsFixed(2)} MiB · '
        '${(_pool.speed / _mib).toStringAsFixed(2)} MiB/s\n'
        '重试 ${_pool.retries} · 补抓 ${_pool.rescued} · 回退 $_fallbacks · 缓存命中 $cacheHits'
        '${nodes.isEmpty ? '' : '\n主要站点 ${nodes.first.key}'}'
        '${_seeks.isEmpty ? '' : '\n跳转取数 ${_seeks.join(' / ')} ms'}'
        '${_comparison.isEmpty ? '' : '\n$_comparison'}';
  }

  @override
  void playback({
    required int bufferedSeconds,
    required bool playing,
    required bool buffering,
  }) {
    _buffered = bufferedSeconds;
    _playing = playing;
    _buffering = buffering;
    if (playing || buffering) cancelComparison();
    if (playing || buffering) _pool.playback(bufferedSeconds, buffering);
  }

  @override
  void seek() {
    cancelComparison();
    // Release only the old startup reader. An active player may still
    // share the same transfer, or seek within its buffered data.
    for (final job in _priming) {
      job.stop();
    }
    _seekAt = _pool.now;
    _video.seeking = true;
    _audio?.seeking = true;
    _pool.startup();
  }

  @override
  void reconnect() {
    for (final track in [_video, ?_audio]) {
      track.failures = 0;
      for (final reader in track.readers.toList()) {
        reader.stop();
      }
    }
    seek();
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    cancelComparison();
    onInterrupted = null;
    _pool.close();
    unawaited(_server.close(force: true));
    _cache.clear();
    _sample = null;
  }

  Future<Uint8List> _read(
    _Track track,
    int start,
    int end,
    _Job job,
    bool startup, {
    _SeekWindow? prefix,
  }) async {
    // mpv reopens overlapping, open-ended ranges while probing the index.
    // A new offset can reuse a subrange of any verified window on this track.
    bool covers((bool, int, int) k) =>
        k.$1 == track.audio && k.$2 <= start && end <= k.$3;
    final hit = _cache.keys.where(covers).lastOrNull;
    if (hit != null) {
      final saved = _cache.remove(hit)!;
      _cache[hit] = saved;
      cacheHits++;
      return Uint8List.sublistView(saved, start - hit.$2, end + 1 - hit.$2);
    }
    final overlap = _loading.keys.where(covers).firstOrNull;
    final key = overlap ?? (track.audio, start, end);
    final transfer = _loading.putIfAbsent(key, () {
      final fresh = _Transfer();
      fresh.prefix = prefix;
      fresh.bytes = _download(track, start, end, fresh, startup);
      return fresh;
    });
    transfer.readers++;
    void release() {
      if (!job.cancel.remove(release)) return;
      if (--transfer.readers == 0) {
        _loading.remove(key);
        transfer.stop();
      }
    }

    job.cancel.add(release);
    try {
      // Release each complete 64 KiB prefix while the same request continues.
      // Retries and caching still belong to the full transfer.
      final slices = track.resumeSlices;
      final slice = (end - key.$2) ~/ _prefixSize;
      final data =
          slices != null &&
              overlap != null &&
              key.$2 == track.resumeOffset &&
              slice < slices.length
          ? await Future.any([slices[slice].future, transfer.bytes])
          : await transfer.bytes;
      job.check();
      if (overlap == null) return data;
      cacheHits++;
      return Uint8List.sublistView(data, start - key.$2, end + 1 - key.$2);
    } finally {
      release();
    }
  }

  Future<Uint8List> _download(
    _Track track,
    int start,
    int end,
    _Job job,
    bool startup,
  ) async {
    final key = (track.audio, start, end);
    final data = await _pool.block(track, start, end, job, startup: startup);
    job.check();
    if (data.length >= 32 * _kib) {
      _cached -= _cache.remove(key)?.length ?? 0;
      _cache[key] = data;
      _cached += data.length;
      while (_cache.length > 24 || _cached > 96 * _mib) {
        _cached -= _cache.remove(_cache.keys.first)!.length;
      }
    }
    if (!track.audio && data.length >= 64 * _kib) _sample = (start, data);
    return data;
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    final track = path == Uri.parse(video).path
        ? _video
        : audio != null && path == Uri.parse(audio!).path
        ? _audio
        : null;
    final job = _Job();
    _pool.jobs.add(job);
    unawaited(
      response.done.then<void>(
        (_) => job.stop(),
        onError: (Object _) => job.stop(),
      ),
    );
    bool sent = false;
    try {
      if (track == null || !const ['GET', 'HEAD'].contains(request.method)) {
        response.statusCode = 404;
        return;
      }
      if (track.failures >= 2) {
        await response.redirect(Uri.parse(track.original), status: 307);
        return;
      }
      final range = request.headers[HttpHeaders.rangeHeader]?.join(',');
      final match = range == null
          ? null
          : RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range);
      final size = await _pool.size(track);
      job.check();
      if (track.prefix case final prefix?) {
        // Keep the same header available for later seeks after cache eviction.
        final key = (track.audio, 0, prefix.length - 1);
        if (!_cache.containsKey(key)) {
          _cache[key] = prefix;
          _cached += prefix.length;
        }
      }
      int start = 0;
      int end = size - 1;
      if (range != null) {
        if (match == null || (match[1]!.isEmpty && match[2]!.isEmpty)) {
          start = size;
        } else if (match[1]!.isEmpty) {
          start = max(0, size - (int.tryParse(match[2]!) ?? 0));
        } else {
          start = int.tryParse(match[1]!) ?? size;
          end = min(end, int.tryParse(match[2]!) ?? end);
        }
        if (start > end || start >= size) {
          response.statusCode = 416;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
          return;
        }
      }
      // Keep queued ranges ordered and cancel them together on seek.
      final head = request.method == 'HEAD';
      // A resume opens bytes=0- to read the index, then opens the real
      // media offset. The header socket can remain writable indefinitely.
      // Only a valid replacement stream may retire it, never HEAD or 416.
      final landing = track.seeking && start >= _prefixSize && end == size - 1;
      final seekEnd = landing && !track.audio
          ? start + min<int>(6 * _mib, track.seekBytes(start))
          : start;
      final burstDepth = _pool._steer && seekEnd > start
          ? _pool._burstDepth
          : 8;
      // With several ready sockets, begin the first full range immediately.
      // Its reader can still deliver a prefix while the range is in flight.
      final warmHead =
          fit8k &&
          _pool._steer &&
          seekEnd - start > _mib &&
          (_pool.nodes[track.probeHost]?.warm(_pool.now) ?? 0) >= 3;
      var compact =
          _pool._steer &&
          !landing &&
          !track.audio &&
          start == track.resumeOffset &&
          track.segmentBytes > 0 &&
          track.segmentBytes <= 512 * _kib;
      var transitionEnd = 0;
      if (!head) {
        if (track.seeking) {
          for (final reader in track.readers.toList()) {
            reader.stop();
          }
          track.seeking = false;
        } else if (start >= _prefixSize && end == size - 1) {
          for (final header in track.headers.toList()) {
            header.stop();
          }
        }
        track.readers.add(job);
        if (start == 0 && end == size - 1) track.headers.add(job);
      }
      var cursor = start;
      var first = true;
      var next = start;
      final pending = Queue<(Future<Uint8List>, _SeekWindow?)>();
      // Keep the tail in its queue slot. Delivering a verified prefix
      // must not increase the number of outstanding ranges.
      Future<Uint8List> takeWindow() async {
        final (read, prefix) = pending.first;
        final data = prefix == null ? await read : await prefix.take(read);
        if (prefix == null || prefix.sent == prefix.length) {
          pending.removeFirst();
        }
        return data;
      }

      do {
        // A seek can stop this reader while its last flush is blocked.
        // Never enqueue another window for the retired socket.
        job.check();
        final opening = cursor < 256 * _kib;
        if (cursor == track.headerLength &&
            track.resumeOffset != null &&
            track.headers.contains(job)) {
          // mpv only replaces the audio header after receiving video data.
          // Let the indexed read win, with a bound for demuxers needing more.
          // Don't fetch video from the beginning while mpv is still
          // opening the audio index for a nonzero playback position.
          final audioIndex = _audio?.probing;
          if (_pool.independent && !track.audio && audioIndex != null) {
            await audioIndex
                .then<void>(
                  (_) {},
                  onError: (Object _) {
                    // The audio request reports its own failure to the player.
                  },
                )
                .timeout(const Duration(milliseconds: 500), onTimeout: () {});
            job.check();
          }
          await Future<void>.delayed(
            Duration(milliseconds: track.audio ? 1100 : 250),
          );
          job.check();
        }
        // The old position's buffer says nothing about this seek. Once mpv
        // requests the new range, pipeline small contiguous reads so the
        // decoder can start on the first one. Stay below two normal windows.
        final seekingVideo =
            landing && !track.audio && cursor < start + 6 * _mib;
        // A small indexed group can already cover several seconds. Do not
        // queue two 2 MiB windows just because the first MiB has drained.
        // Enter the first larger group one window at a time. Jumping from
        // 256 KiB straight to two 2 MiB windows can strand both on a seek.
        if (compact && cursor >= start + _mib) {
          final remaining = track.seekBytes(cursor);
          compact = remaining > 0 && remaining <= 512 * _kib;
          if (!compact) transitionEnd = cursor + remaining;
        }
        final transition =
            cursor < transitionEnd && _playing && !_buffering && _buffered > 0;
        final resuming =
            !landing &&
            !track.audio &&
            start == track.resumeOffset &&
            track.segmentBytes <= 512 * _kib &&
            (cursor < start + _mib || compact);
        // Keep the decoder's first 512 KiB on its original socket. Divide
        // only the next requested block, so a later seek can reuse these
        // connections without a probe or extending the requested range.
        final splitResume =
            compact &&
            fit8k &&
            track.probeHost == _nativeHost &&
            _pool.now >= _pool.restrictedUntil &&
            _pool.limit >= 12 &&
            cursor == start + 512 * _kib &&
            next == cursor &&
            end >= start + _mib - 1;
        // Only replenish the first burst within the requested index entry.
        final burst =
            seekingVideo && _playing && _pool.limit >= 12 && next < seekEnd;
        // Don't drain the queue at the 6 MiB boundary and then wait for
        // a whole 2 MiB block. Deliver each completed window in order.
        final rolling =
            landing &&
            !track.audio &&
            seekEnd > start &&
            next >= seekEnd &&
            _playing &&
            _buffered < 3 &&
            _pool.limit >= 8;
        // After the landing burst, keep one or two windows if playback
        // is already ahead. Use all four again on an empty buffer.
        final refill = _pool._steer && !_buffering && _buffered > 0
            ? 3 - _buffered
            : 4;
        final depth = burst
            ? (_pool._adaptive && _pool.limit >= 16 ? burstDepth : 5)
            : splitResume
            ? 4
            : rolling
            ? refill
            : (first && !landing) ||
                  seekingVideo ||
                  resuming ||
                  transition ||
                  opening ||
                  track.audio ||
                  _pool.limit < 8 ||
                  _buffered >= 3 ||
                  !_playing
            ? 1
            : 2;
        void queueWindow() {
          final window = track.audio || splitResume
              ? 128 * _kib
              : seekingVideo || rolling
              ? (next == start && !(warmHead && burst)
                    ? (burst ? _prefixSize : 256 * _kib)
                    : 512 * _kib)
              : compact && next >= start + _mib
              ? 256 * _kib
              : resuming
              ? 512 * _kib
              : first || opening
              ? 256 * _kib
              : _buffered >= 3
              ? 512 * _kib
              : transition
              ? _mib
              : _window;
          var last = min(end, next + window - 1);
          if (transition) last = min(last, transitionEnd - 1);
          if (burst) {
            last = min(last, seekEnd - 1);
            // Some CDNs cut a response at a MiB boundary. Align the
            // following ranges without extending either end of the seek.
            final boundary = _mib - next % _mib;
            if (_pool._steer &&
                (next != start || (warmHead && boundary >= _prefixSize))) {
              last = min(last, next + boundary - 1);
            }
          }
          final offset = track.resumeOffset;
          if (track.resumeSlices != null &&
              offset != null &&
              next >= offset &&
              next < offset + track.resumeSlices!.length * _prefixSize) {
            last = min(
              last,
              next + _prefixSize - 1 - (next - offset) % _prefixSize,
            );
          }
          for (final key in _cache.keys.followedBy(_loading.keys)) {
            if (key.$1 != track.audio || key.$3 < next) continue;
            last = min(last, key.$2 > next ? key.$2 - 1 : key.$3);
          }
          final prefix =
              _pool._steer &&
                  (burst || rolling) &&
                  last - next + 1 > _prefixSize
              ? _SeekWindow(next, last - next + 1)
              : null;
          final read = _read(track, next, last, job, first, prefix: prefix);
          pending.add((read, prefix));
          next = last + 1;
          if (burst && _pool._steer) {
            // A later range can finish while the player waits for the head.
            // Reuse that slot within the same index entry. Keep at most two
            // extra completed windows and never race the missing range.
            read.then<void>((_) {
              if (pending.length >= depth &&
                  pending.length < depth + 2 &&
                  pending.first.$1 != read &&
                  next < seekEnd &&
                  _playing &&
                  !track.seeking &&
                  !job.stopped &&
                  !_closed &&
                  _pool.limit >= 12) {
                queueWindow();
              }
            }).ignore();
          } else {
            // The active reader awaits the original future. A seek can
            // abandon it before it reaches the front of the queue.
            read.ignore();
          }
        }

        while (!head && pending.length < depth && next <= end) {
          if (burst && next >= seekEnd) break;
          queueWindow();
        }
        final bytes = head ? null : await takeWindow();
        job.check();
        if (first) {
          response.headers
            ..set(
              HttpHeaders.contentTypeHeader,
              track.audio ? 'audio/mp4' : 'video/mp4',
            )
            ..set(HttpHeaders.acceptRangesHeader, 'bytes')
            ..set(HttpHeaders.cacheControlHeader, 'no-store');
          if (range != null) {
            response.statusCode = 206;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$size',
            );
          }
          response.contentLength = end - start + 1;
          if (bytes == null) return;
          first = false;
        }
        sent = true;
        try {
          response.add(bytes!);
          await response.flush();
        } on IOException {
          // The socket belongs to mpv, which can close it on a new seek.
          return;
        }
        if (landing && !track.audio && !job.stopped && _seekAt != null) {
          _seeks.insert(0, _pool.now - _seekAt!);
          if (_seeks.length > 3) _seeks.removeLast();
          _seekAt = null;
        }
        _delivered += bytes.length;
        cursor += bytes.length;
      } while (cursor <= end);
      track.failures = 0;
    } on Exception {
      if (!job.stopped && track != null && !_closed) {
        track.failures++;
        _fallbacks++;
        if (!sent) {
          await response.redirect(Uri.parse(track.original), status: 307);
        } else {
          // A 206 already has headers. Reopen at the current playback time.
          track.failures = 2;
          onInterrupted?.call();
        }
      }
    } finally {
      job.stop();
      _pool.jobs.remove(job);
      track?.readers.remove(job);
      track?.headers.remove(job);
      try {
        await response.close();
      } on IOException {
        // The player can abandon an open-ended range on seek or track change.
      }
    }
  }

  @override
  bool get canCompare =>
      !_closed && !_playing && !_buffering && _sample != null && _trial == null;

  @override
  void cancelComparison() {
    _comparisonId++;
    _trial?.close();
    _trial = null;
    _comparison = '';
  }

  @override
  Future<Map<String, int>> compare() async {
    if (!canCompare) throw StateError('请先播放视频，再暂停比较');
    final token = ++_comparisonId;
    final deadline = _pool.now + 15000;
    while (_pool.active > 0 && _pool.now < deadline) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (token != _comparisonId) throw StateError('比较已停止');
    }
    if (_pool.active > 0) throw StateError('播放器仍在缓冲，请稍后重试');
    final (offset, sample) = _sample!;
    final length = min(sample.length, 2 * _mib);
    final groups = [
      ('精選 4', defaultHosts.take(4).toList(), false),
      ('標準 12', defaultHosts, false),
      ('放寬 12', defaultHosts, true),
      ('全部 22', [...mainlandHosts, ...overseasHosts], false),
    ];
    final times = {for (final group in groups) group.$1: <int>[]};
    var traffic = 0;
    try {
      for (int i = 0; i < 16; i++) {
        if (token != _comparisonId) throw StateError('比较已停止');
        final round = i ~/ 4;
        final (name, hosts, wide) = groups[(i + round) % 4];
        _comparison = '正在比较 ${i + 1}/16 · $name';
        final trial = _Pool(
          BtrConfig(enabled: true, hosts: hosts, wide: wide, connections: 16),
          _pool.userAgent,
          _pool.referer,
          onBytes: (count) {
            traffic += count;
            if (traffic > 44 * _mib) throw const HttpException('Traffic limit');
          },
        );
        _trial = trial;
        final track = _Track(_video.original, _video.sources, false)
          ..total = _video.total;
        final job = _Job();
        trial.jobs.add(job);
        final timeout = Timer(const Duration(seconds: 5), job.stop);
        final start = (sample.length - length) * round ~/ 3;
        try {
          for (int part = 0; part < 2; part++) {
            final pos = start + part * length ~/ 2;
            final end = start + (part + 1) * length ~/ 2 - 1;
            final bytes = await trial.block(
              track,
              offset + pos,
              offset + end,
              job,
              startup: part == 0,
            );
            for (int j = 0; j < bytes.length; j++) {
              if (bytes[j] != sample[pos + j]) {
                throw const HttpException('Sample mismatch');
              }
            }
          }
          times[name]!.add(max(1, trial.now));
        } on Exception {
          if (token != _comparisonId) throw StateError('比较已停止');
          if (traffic > 44 * _mib) throw StateError('已达到本次流量上限');
          if (trial.restrictedUntil > 0) throw StateError('站点暂时限制请求，已停止比较');
          // Failed or mismatched samples are never ranked.
        } finally {
          timeout.cancel();
          trial.close();
        }
      }
      final results = <String, int>{};
      for (final entry in times.entries) {
        final values = entry.value..sort();
        if (values.length == 4)
          results[entry.key] = ((values[1] + values[2]) / 2).round();
      }
      if (results.isEmpty) throw StateError('没有站点组通过四轮数据核对');
      return results;
    } finally {
      if (token == _comparisonId) {
        _trial = null;
        _comparison = '';
      }
    }
  }
}
