// Ported from BTR Desktop. See BTR-LICENSE.
part of 'session.dart';

const _kib = 1024;
const _mib = 1024 * _kib;
const _window = 2 * _mib;
const _prefixSize = 64 * _kib;
const _nativeHost = 'upos-hz-mirrorakam.akamaized.net';

bool _media(Uri url) =>
    url.scheme == 'https' &&
    url.userInfo.isEmpty &&
    RegExp(r'\.(m4s|mp4|flv)$', caseSensitive: false).hasMatch(url.path) &&
    (validHost(url.host) ||
        url.host.endsWith('.akamaized.net') ||
        url.host.endsWith('.hdslb.com'));

class _Track {
  _Track(this.original, this.sources, this.audio);
  final String original;
  final List<Uri> sources;
  final bool audio;
  int? total;
  Future<int>? probing;
  Uint8List? prefix;
  int headerLength = _prefixSize;
  final headers = <_Job>{};
  int? resumeOffset;
  List<Completer<Uint8List>>? resumeSlices;
  int segmentBytes = 0;

  // Only a complete, flat MP4 segment index can predict a resume range.
  // The player still chooses the actual byte offset.
  int? segmentStart(Duration position) {
    final bytes = prefix;
    if (bytes == null) return null;
    if (position <= Duration.zero) return bytes.length;
    final segment = _segment(bytes, position: position);
    if (segment == null) return null;
    segmentBytes = segment.$2;
    return segment.$1;
  }

  int seekBytes(int start) {
    final bytes = prefix;
    if (bytes == null) return 0;
    return _segment(bytes, start: start)?.$2 ?? 0;
  }

  (int, int)? _segment(Uint8List bytes, {Duration? position, int? start}) {
    final data = ByteData.sublistView(bytes);
    var box = 0;
    while (box + 8 <= bytes.length) {
      final length = data.getUint32(box);
      final end = box + length;
      if (length < 8 || end > bytes.length) return null;
      if (data.getUint32(box + 4) != 0x73696478) {
        // sidx
        box = end;
        continue;
      }
      if (length < 32) return null;
      final version = bytes[box + 8];
      final scale = data.getUint32(box + 16);
      if (version > 1 || scale == 0) return null;
      var entry = box + (version == 0 ? 32 : 40);
      if (entry > end) return null;
      final count = data.getUint16(entry - 2);
      if (entry + count * 12 > end) return null;
      var time = version == 0
          ? data.getUint32(box + 20)
          : data.getUint64(box + 20);
      final gap = version == 0
          ? data.getUint32(box + 24)
          : data.getUint64(box + 28);
      if (time < 0 || gap < 0 || gap > total! - end) return null;
      var offset = end + gap;
      final target = (position?.inMilliseconds ?? 0) * scale ~/ 1000;
      var previousSize = 0;
      for (var i = 0; i < count; i++, entry += 12) {
        final size = data.getUint32(entry);
        final duration = data.getUint32(entry + 4);
        if (size == 0 ||
            size >= 0x80000000 ||
            size > total! - offset ||
            duration == 0) {
          return null;
        }
        if (start != null) {
          if (start < offset) return null;
          if (start < offset + size) return (start, offset + size - start);
        } else if (target < time + duration) {
          // mpv aligns audio to the preceding video keyframe. Include the
          // previous audio fragment within the same 128 KiB warm-up budget.
          if (audio &&
              previousSize > 0 &&
              offset - previousSize >= _prefixSize) {
            return (offset - min(previousSize, 80 * _kib), size);
          }
          return (offset, size);
        }
        previousSize = size;
        time += duration;
        offset += size;
      }
      return null;
    }
    return null;
  }

  String? probeHost;
  int failures = 0;
  final readers = <_Job>{};
  bool seeking = false;

  // The overseas URL returned by the play API has its own signature.
  // Keep it intact and only use it alongside the built-in standard set.
  Uri? nativeRoute(List<String> hosts) {
    if (hosts.length != defaultHosts.length ||
        !hosts.every(defaultHosts.contains))
      return null;
    return sources
        .where(
          (u) => u.host == _nativeHost && u.port == 443,
        )
        .firstOrNull;
  }

  List<Uri> routes(List<String> hosts) {
    final ordinary = sources
        .where(
          (s) =>
              !s.host.contains('.mcdn.') &&
              !s.path.startsWith('/v1/resource/') &&
              s.queryParameters['os'] != 'mcdn',
        )
        .toList();
    if (ordinary.isEmpty) return sources;
    final donor = ordinary
        .where((s) => !s.host.endsWith('.akamaized.net'))
        .firstOrNull;
    final home = hosts.where(mainlandHosts.contains).toList();
    final away = hosts.where(overseasHosts.contains).toList();
    final order = hosts.length > 8 && home.isNotEmpty && away.isNotEmpty
        ? [
            for (int i = 0; i < max(home.length, away.length); i++) ...[
              if (i < home.length) home[i],
              if (i < away.length) away[i],
            ],
            ...hosts.where((h) => !home.contains(h) && !away.contains(h)),
          ]
        : hosts;
    return {
      for (final host in order.where(validHost).take(32))
        for (final url in donor == null ? ordinary : [donor])
          url.replace(host: host, port: 443),
      ...ordinary.where((u) => hosts.contains(u.host)),
    }.toList();
  }
}

// Only the reader at the front of the queue needs partial results. A slow
// reader can consume all the newly arrived bytes with a single flush.
class _SeekWindow {
  _SeekWindow(this.start, this.length);

  final int start;
  final int length;
  int sent = 0;
  Uint8List? ready;
  Completer<Uint8List>? waiting;

  void advance(Uint8List bytes, int count) {
    if (count == length) {
      // A queued reader can take the finished range in a single write.
      ready = null;
      return;
    }
    if (count - (ready?.length ?? sent) < _prefixSize) return;
    ready = Uint8List.sublistView(bytes, 0, count);
    waiting?.complete(ready);
    waiting = null;
  }

  Future<Uint8List> take(Future<Uint8List> full) async {
    final data =
        ready ??
        await Future.any<Uint8List>([
          full,
          (waiting = Completer<Uint8List>()).future,
        ]);
    ready = null;
    final from = sent;
    sent = data.length;
    return Uint8List.sublistView(data, from);
  }
}

// A player request can outlive a seek or a disconnected socket.
class _Job {
  bool stopped = false;
  _SeekWindow? prefix;
  final Set<void Function()> cancel = {};

  void check() {
    if (stopped) throw const HttpException('Cancelled');
  }

  void stop() {
    if (stopped) return;
    stopped = true;
    for (final fn in cancel.toList()) {
      fn();
    }
    cancel.clear();
  }
}

// The transfer belongs to all overlapping readers, not the first socket.
class _Transfer extends _Job {
  late final Future<Uint8List> bytes;
  int readers = 0;
}

class _Node {
  // Estimate reusable sockets from fully consumed, persistent responses.
  // The client can retire a socket earlier, so this is a scheduling hint.
  final idle = Queue<int>();
  int warm(int t) {
    while (idle.isNotEmpty && t - idle.first >= 12000) {
      idle.removeFirst();
    }
    return idle.length;
  }

  int videoAt = -1;
  double videoRate = 0;
  double speed = 0;
  int firstByteMs = 0;
  int connectMs = 0;
  int deliveredAt = -1;
  int inFlight = 0;
  int last = 0;
  int misses = 0;
  int rest = 0;
  int bytes = 0;
}

class _Pool {
  _Pool(
    this.config,
    this.userAgent,
    this.referer, {
    this.onBytes,
    this.independent = false,
  }) : limit = config.connections == 0 ? 16 : config.connections {
    client
      ..autoUncompress = false
      ..connectionTimeout = const Duration(milliseconds: 5500)
      ..idleTimeout = const Duration(seconds: 15);
  }

  final BtrConfig config;
  final bool independent;
  final String userAgent;
  final String referer;
  final void Function(int)? onBytes;
  final client = HttpClient();
  final clock = Stopwatch()..start();
  final nodes = <String, _Node>{};
  final jobs = <_Job>{};
  final _queue = Queue<Completer<void>>();
  final _rates = Queue<(int, int, bool)>();
  int get now => clock.elapsedMilliseconds;
  int limit;
  int active = 0;
  int received = 0;
  int retries = 0;
  int rescued = 0;
  int restrictedUntil = 0;
  int _restUntil = 0;
  int _changed = 0;
  int _start = 0;
  int _pressure = 0;
  int _lastBuffer = 0;
  bool get _adaptive =>
      onBytes == null && config.connections == 0 && !config.wide;
  bool get _steer => independent && _adaptive;
  int _lastMove = -1000;
  int get _burstDepth {
    final t = now;
    final ready = nodes.values
        .where((n) => n.rest <= t && n.misses == 0)
        .fold(0, (sum, n) => sum + n.warm(t));
    return ready.clamp(5, 8);
  }

  final _sampled = <String>{};
  double _baseline = 0;
  double _pieceMs = 0;
  double _bps = 0;
  static const steps = [8, 12, 16, 24, 32, 48, 64];

  void close() {
    for (final job in jobs.toList()) {
      job.stop();
    }
    client.close(force: true);
  }

  void _wake() {
    while (_queue.isNotEmpty && active < limit) {
      active++;
      _queue.removeFirst().complete();
    }
  }

  Future<void> _enter(_Job job, bool urgent) async {
    job.check();
    if (active < limit) {
      active++;
      return;
    }
    final ready = Completer<void>();
    void cancel() {
      if (_queue.remove(ready))
        ready.completeError(const HttpException('Cancelled'));
    }

    job.cancel.add(cancel);
    if (urgent) {
      _queue.addFirst(ready);
    } else {
      _queue.addLast(ready);
    }
    try {
      await ready.future;
    } finally {
      job.cancel.remove(cancel);
    }
  }

  double get speed {
    final t = now;
    while (_rates.isNotEmpty && t - _rates.first.$1 > 5000) {
      _rates.removeFirst();
    }
    if (_rates.isEmpty) return 0;
    return (received - _rates.first.$2) * 1000 / max(250, t - _rates.first.$1);
  }

  void _set(int count) {
    limit = count;
    _changed = now;
    _baseline = 0;
    _wake();
  }

  void startup() {
    _start = now;
    if (config.connections == 0 && limit < 16 && now >= _restUntil) _set(16);
  }

  void playback(int buffer, bool stalled) {
    if (config.connections != 0) return;
    final t = now;
    final rate = speed;
    final busy = active > 0 && _rates.isNotEmpty && t - _rates.last.$1 < 1500;
    if (!busy || buffer > _lastBuffer || buffer >= 6) _pressure = t;
    _lastBuffer = buffer;
    final index = steps.indexOf(limit);
    if (t - _changed < 2500) return;
    if (_baseline > 0 && t - _changed >= 10000) {
      if (rate < _baseline &&
          _rates.isNotEmpty &&
          _rates.where((e) => e.$3).length >= _rates.length * .6) {
        _restUntil = t + 90000;
        _set(steps[index - 1]);
        return;
      }
      _baseline = 0;
    }
    if (index > 0 && buffer >= 15 && !stalled) {
      _set(steps[index - 1]);
    } else if (t >= _restUntil &&
        index < steps.length - 1 &&
        _baseline == 0 &&
        (stalled || (busy && t - _pressure >= 1000))) {
      _set(steps[index + 1]);
      _baseline = rate;
    } else if (index > 0 && t - _start > 30000 && !busy && !stalled) {
      _set(steps[index - 1]);
    }
  }

  List<Uri> _rank(_Track track, bool startup) {
    final urls = track.routes(config.hosts);
    final original = onBytes == null ? track.nativeRoute(config.hosts) : null;
    if (original != null) {
      urls.remove(original);
      urls.insert(0, original);
    }
    final t = now;
    double score(Uri url) {
      final n = nodes[url.host];
      if (n == null || t - n.last > 90000) return 0;
      if (n.rest > t) return -1;
      if (_steer && _start > 0 && t - _start < 6000 && !track.audio) {
        final rate = n.videoAt >= 0 && t - n.videoAt < 15000
            ? n.videoRate
            : n.speed;
        // A single early sample on a spare mirror can be stale by the
        // next seek. Prefer fresh delivery for the front of the burst.
        final staleSample =
            config.fit8k && n.bytes <= 256 * _kib && t - n.videoAt > 6000;
        final cost = n.warm(t) > 0 && !staleSample ? 1 : 3 + n.inFlight;
        return rate / (cost * (1 + n.misses));
      }
      return n.speed / (1 + n.misses + n.inFlight);
    }

    final order = urls.asMap().map((i, u) => MapEntry(u, i));
    urls.sort((a, b) {
      final cmp = score(b).compareTo(score(a));
      return cmp == 0 ? order[a]!.compareTo(order[b]!) : cmp;
    });
    final wide =
        config.wide &&
        !track.audio &&
        limit >= 12 &&
        config.hosts.length == 12 &&
        config.hosts.every(defaultHosts.contains);
    final count = wide ? 12 : (startup ? 8 : 6);
    final best = urls.where((u) => score(u) >= 0).take(count).toList();
    if (!startup && best.length == count) {
      final fresh = urls.skip(count).where((u) => score(u) == 0).firstOrNull;
      if (fresh != null) best.last = fresh;
    }
    return best;
  }

  // Retire one laggard at a time, only to an idle connection that completed
  // a useful video range during this wait. Audio and old seeks cannot vote.
  bool _move(
    _Track track,
    _Node from,
    int since,
    int left,
    int got, {
    bool stalledTail = false,
  }) {
    final t = now;
    if (since < _start || t - since < 450 || t - _lastMove < 350) return false;
    for (final u in _rank(track, true)) {
      final n = nodes[u.host];
      if (n == from) continue;
      // _piece retries on the top-ranked alternative. Do not abandon this
      // request on evidence from some other host further down the list.
      if (n == null ||
          n.misses > 0 ||
          n.videoAt <= since ||
          t - n.videoAt > 800 ||
          n.warm(t) == 0 ||
          n.videoRate < _mib) {
        return false;
      }
      if (got > 0 && !stalledTail) {
        final projected = left * (t - since) / got;
        if (projected < 2 * (100 + left * 1000 / n.videoRate)) {
          return false;
        }
      }
      _lastMove = t;
      return true;
    }
    return false;
  }

  // Validate the server's coordinates before accepting any bytes. A short,
  // otherwise valid response can resume from the last verified offset.
  Future<Uint8List> _attempt(
    _Track track,
    Uri url,
    int start,
    int end,
    _Job job,
    bool urgent,
    void Function(int) progress, {
    int? idleMs,
    bool watch = false,
  }) async {
    job.check();
    final node = nodes.putIfAbsent(url.host, _Node.new);
    if (_steer && node.warm(now) > 0) node.idle.removeFirst();
    await _enter(job, urgent);
    HttpClientRequest? request;
    final begin = now;
    void abort() => request?.abort(const HttpException('Cancelled'));
    job.cancel.add(abort);
    final timeout = Timer(const Duration(seconds: 15), abort);
    try {
      job.check();
      var since = begin;
      var count = 0;
      var length = end - start + 1;
      // Poll the same pending operation, including gaps between body chunks.
      // A quiet group gets time to recover. Never send a second range here.
      Future<T> waitForProgress<T extends Object>(
        Future<T> next,
        int remaining, {
        bool headers = false,
      }) {
        final interval = watch ? min(500, remaining) : remaining;
        return next.timeout(
          Duration(milliseconds: interval),
          onTimeout: () {
            job.check();
            if (watch && interval < remaining) {
              final left = length - count;
              // After a silent half-second the earlier throughput cannot
              // predict when a missing tail will arrive. Only the blocked
              // reader at the front can ask a proven peer for that tail.
              final stalledTail =
                  count > 0 &&
                  left > 0 &&
                  left <= _prefixSize &&
                  job.prefix?.waiting != null;
              if ((stalledTail || left >= 32 * _kib) &&
                  _move(
                    track,
                    node,
                    since,
                    left,
                    count,
                    stalledTail: stalledTail,
                  )) {
                throw TimeoutException('Faster media route available');
              }
              return waitForProgress(next, remaining - interval);
            }
            if (headers &&
                !watch &&
                independent &&
                idleMs != null &&
                _start > 0 &&
                !nodes.values.any((n) => n != node && n.deliveredAt > begin)) {
              return next.timeout(const Duration(milliseconds: 800));
            }
            throw TimeoutException('Slow media response');
          },
        );
      }

      // Match the timeout callback type to the public HTTP result types.
      final opening = Future<HttpClientRequest>.value(client.getUrl(url));
      final quietMs = idleMs == null
          ? 4000
          : watch
          ? 2400
          : idleMs;
      final HttpClientRequest req;
      try {
        req = idleMs == null && !watch
            ? await opening
            : await waitForProgress<HttpClientRequest>(opening, quietMs);
      } on Exception {
        // A delayed socket must never launch the abandoned range.
        opening.then((late) => late.abort()).ignore();
        rethrow;
      }
      request = req;
      if (job.stopped) abort();
      job.check();
      req.followRedirects = false;
      req.headers
        ..set(HttpHeaders.rangeHeader, 'bytes=$start-$end')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.userAgentHeader, userAgent)
        ..set(HttpHeaders.refererHeader, referer);
      since = now;
      final response = await waitForProgress(
        Future<HttpClientResponse>.value(req.close()),
        watch ? 3000 + min(5, node.inFlight) * 150 : idleMs ?? 5500,
        headers: true,
      );
      final status = response.statusCode;
      if (status == 412 || status == 429) {
        restrictedUntil = _restUntil = now + 180000;
        if (config.connections == 0)
          _set(steps[max(0, steps.indexOf(limit) - 1)]);
      }
      final range = response.headers.value(HttpHeaders.contentRangeHeader);
      final match = RegExp('^bytes $start-([0-9]+)/([0-9]+)\$')
          .firstMatch(range ?? '');
      final total = match == null ? null : int.tryParse(match[2]!);
      final last = match == null ? null : int.tryParse(match[1]!);
      // HTTP ranges ending beyond EOF are clipped to the real last byte.
      length = (total == null ? end : min(end, total - 1)) - start + 1;
      if (status != 206 ||
          total == null ||
          length <= 0 ||
          last != start + length - 1 ||
          (track.total != null && track.total != total) ||
          (response.contentLength >= 0 && response.contentLength != length)) {
        await response.listen(null).cancel();
        throw HttpException('Invalid media response ($status)');
      }
      final bytes = Uint8List(length);
      var latency = 0;
      final stream = StreamIterator(response);
      try {
        while (await waitForProgress(stream.moveNext(), quietMs)) {
          final chunk = stream.current;
          job.check();
          if (now - begin > 15000) throw TimeoutException('Transfer timeout');
          if (count + chunk.length > length)
            throw const HttpException('Oversized range');
          bytes.setRange(count, count + chunk.length, chunk);
          if (count == 0) latency = max(1, now - begin);
          received += chunk.length;
          if (_rates.isEmpty || now - _rates.last.$1 >= 250) {
            _rates.add((now, received - chunk.length, active >= limit * .8));
            while (_rates.length > 21) {
              _rates.removeFirst();
            }
          }
          onBytes?.call(chunk.length);
          count += chunk.length;
          progress(count);
          // A retry starts at the missing offset and cannot replace the
          // original prefix. Never expose bytes beyond a validated range.
          if (job.prefix case final prefix? when prefix.start == start) {
            prefix.advance(bytes, count);
          }
          if (watch &&
              length - count >= 128 * _kib &&
              count ~/ (32 * _kib) != (count - chunk.length) ~/ (32 * _kib) &&
              _move(track, node, since, length - count, count)) {
            break;
          }
          // Only publish a complete slice after validating the 206 range.
          // Later bytes go into a disjoint part of the same buffer.
          final slices = track.resumeSlices;
          if (slices != null && start == track.resumeOffset) {
            for (
              var i = (count - chunk.length) ~/ _prefixSize;
              i < count ~/ _prefixSize && i < slices.length;
              i++
            ) {
              if (!slices[i].isCompleted) {
                slices[i].complete(
                  Uint8List.sublistView(bytes, 0, (i + 1) * _prefixSize),
                );
              }
            }
          }
        }
      } on IOException {
        if (count == 0 || count >= length) rethrow;
      } on TimeoutException {
        if (count == 0 || count >= length) rethrow;
      } finally {
        await stream.cancel();
      }
      job.check();
      if (count == 0 || (track.total != null && track.total != total)) {
        throw const HttpException('Inconsistent media');
      }
      track.total = total;
      if (start == 0) track.probeHost = url.host;
      if (count < length) {
        // The range was validated. Preserve even a short prefix and resume
        // exactly at its end, without rewarding a stalled node.
        node.last = now;
        node.misses++;
        return Uint8List.sublistView(bytes, 0, count);
      }
      final elapsed = max(1, now - begin);
      final rate = count * 1000 / elapsed;
      if (_steer) {
        if (response.persistentConnection) node.idle.add(now);
        if (!track.audio && count >= 128 * _kib && begin >= _start) {
          node
            ..videoAt = now
            ..videoRate = rate;
        }
      }
      // A first sample on a new socket includes the handshake. Count it
      // again only when this request actually needs another connection.
      final connectMs = since - begin;
      node
        ..last = now
        ..deliveredAt = now
        ..connectMs = max(node.connectMs, connectMs)
        ..firstByteMs = max(1, latency - connectMs)
        ..misses = 0
        ..bytes += count
        ..speed = node.speed == 0 ? rate : node.speed * .7 + rate * .3;
      _pieceMs = _pieceMs == 0
          ? elapsed.toDouble()
          : _pieceMs * .8 + elapsed * .2;
      _bps = _bps == 0 ? rate : _bps * .8 + rate * .2;
      return Uint8List.sublistView(bytes, 0, count);
    } on Exception catch (error) {
      abort();
      if (!job.stopped) {
        node.last = now;
        node.misses++;
        // A scheduling deadline is not an outage. Never blacklist a
        // working route for two concurrent early switches.
        if (idleMs != null && error is TimeoutException) {
          node.misses = 1;
        } else if (node.misses >= 2) {
          node.rest = now + 90000;
        }
      }
      rethrow;
    } finally {
      timeout.cancel();
      job.cancel.remove(abort);
      active--;
      _wake();
    }
  }

  // Duplicate a slow piece only while useful. The first valid result wins.
  Future<Uint8List> _race(
    _Track track,
    List<Uri> urls,
    int start,
    int end,
    _Job parent, {
    bool probe = false,
    bool landing = false,
    bool retry = false,
  }) async {
    if (_adaptive && !probe && start > 0 && urls.length > 1) {
      // A new route carries a distinct part of the player's request. Only
      // abandon a known route early when another has actually delivered.
      final node = nodes.putIfAbsent(urls.first.host, _Node.new);
      final backup = urls.skip(1).any((u) => (nodes[u.host]?.bytes ?? 0) > 0);
      // Reserve synchronously, before _enter yields. Other queued reads
      // can now choose a less busy route instead of all following one host.
      final queued = node.inFlight++;
      try {
        final idle = retry || !backup
            ? null
            : node.bytes == 0
            ? 850
            : min(2400, 1000 + 300 * queued);
        return await _attempt(
          track,
          urls.first,
          start,
          end,
          parent,
          landing,
          (_) {},
          idleMs: idle,
          watch:
              _steer &&
              !retry &&
              !track.audio &&
              node.bytes > 0 &&
              _start > 0 &&
              now - _start < 6000,
        );
      } finally {
        node.inFlight--;
      }
    }
    // A signed index request is already on the preferred origin. Move to
    // the next route on timeout, without racing duplicate headers.
    if (independent &&
        _adaptive &&
        probe &&
        urls.first == track.nativeRoute(config.hosts)) {
      return _attempt(
        track,
        urls.first,
        start,
        end,
        parent,
        true,
        (_) {},
        idleMs: 1500,
      );
    }
    final race = _Job();
    parent.check();
    parent.cancel.add(race.stop);
    final winner = Completer<Uint8List>();
    var pending = 0;
    var got = 0;
    Future<void> run(Uri url, bool backup) async {
      pending++;
      try {
        final data = await _attempt(
          track,
          url,
          start,
          end,
          race,
          backup || probe || landing,
          (n) {
            if (!backup) got = n;
          },
        );
        if (!winner.isCompleted) {
          if (backup) rescued++;
          winner.complete(data);
        }
      } on Exception catch (e) {
        if (pending == 1 && !winner.isCompleted) winner.completeError(e);
      } on Error catch (error, stack) {
        if (!winner.isCompleted) winner.completeError(error, stack);
      } finally {
        pending--;
      }
    }

    unawaited(run(urls.first, false));
    Timer? timer;
    // A mirror can outrank the signed route mid-seek. Keep a single active
    // request per media range across that switch. _piece retries failures.
    final signed = track.nativeRoute(config.hosts);
    final native = urls.first == signed;
    if (probe && !native) {
      for (final url in urls.skip(1)) {
        unawaited(run(url, true));
      }
    } else if (urls.length > 1 && (signed == null || probe)) {
      final delay = _pieceMs == 0
          ? 900
          : (_pieceMs * 1.5).round().clamp(250, 900);
      timer = Timer(
        // A busy decoder can delay the first network callback. Give the
        // signed route time to respond before opening a duplicate range.
        Duration(
          milliseconds: probe
              ? min(350, delay)
              : landing
              ? min(325, delay)
              : delay,
        ),
        () {
          if (race.stopped || winner.isCompleted || active >= limit) return;
          // A partial response can resume at its verified offset in _piece.
          // Racing it now would fetch the already delivered prefix again.
          if (got == 0) {
            unawaited(run(urls[1], true));
          }
        },
      );
    }
    try {
      return await winner.future;
    } finally {
      timer?.cancel();
      race.stop();
      parent.cancel.remove(race.stop);
    }
  }

  Future<Uint8List> _piece(
    _Track track,
    List<Uri> urls,
    int index,
    int start,
    int end,
    _Job job,
    bool landing, {
    bool probe = false,
  }) async {
    final bytes = BytesBuilder(copy: false);
    String? previous;
    var disconnected = false;
    for (var round = 0; round < 5; round++) {
      job.check();
      // Keep completed siblings while a transient outage clears. Re-rank
      // only the missing piece, without restarting the player's response.
      if (round >= 2 && onBytes == null && now >= restrictedUntil) {
        await Future<void>.delayed(Duration(milliseconds: 250 << (round - 2)));
        job.check();
        urls = _rank(track, true);
      }
      final direct = round == 4 || urls.isEmpty || now < restrictedUntil;
      if (direct && onBytes != null)
        throw const HttpException('Trial unavailable');
      // Start with stations that have delivered data. Unmeasured stations
      // are still available for a delayed hedge or a subsequent attempt.
      final proven = round == 0 && !probe
          ? urls
                .where(
                  (u) =>
                      (nodes[u.host]?.bytes ?? 0) > 0 ||
                      (landing && u.host == track.probeHost),
                )
                .toList()
          : const <Uri>[];
      // The ranked list already discounts busy and unsuccessful routes.
      // Do not cycle a slow mirror back into a critical read by index.
      final lane = _adaptive ? 0 : index;
      final rotated = direct
          ? [Uri.parse(track.original)]
          : proven.isNotEmpty
          ? [
              proven[lane % proven.length],
              ...urls.where((u) => u != proven[lane % proven.length]),
            ]
          : [
              for (int i = 0; i < urls.length; i++)
                urls[(index + i + round) % urls.length],
            ];
      if (_adaptive && !direct && !probe && start > 0) {
        // A compact read has no trailing pieces. With playback buffered,
        // let one requested window establish a spare route before a seek.
        // Never send a probe, open an extra range or delay the initial read.
        final spare =
            _steer &&
            !landing &&
            _start == 0 &&
            _sampled.isEmpty &&
            _lastBuffer >= 2 &&
            track.resumeOffset != null &&
            start >= track.resumeOffset! + _mib &&
            track.segmentBytes <= 512 * _kib &&
            end - start + 1 == 256 * _kib;
        if (round == 0 &&
            !track.audio &&
            (index >= 2 || spare) &&
            _sampled.length < 2 &&
            proven.isNotEmpty) {
          final candidate = urls
              .where(
                (u) =>
                    !nodes.containsKey(u.host) &&
                    !_sampled.contains(u.host) &&
                    overseasHosts.contains(u.host),
              )
              .firstOrNull;
          if (candidate != null) {
            _sampled.add(candidate.host);
            rotated
              ..remove(candidate)
              ..insert(0, candidate);
          }
        } else if (previous != null) {
          final ranked = _rank(track, true);
          var next = ranked.where((u) => u.host != previous).firstOrNull;
          // A dropped idle socket does not mean the origin failed. Prefer
          // another proven host, or reconnect once before trying a cold one.
          if (independent &&
              round == 1 &&
              (bytes.isNotEmpty || disconnected) &&
              (nodes[next?.host]?.bytes ?? 0) == 0) {
            next = ranked.where((u) => u.host == previous).firstOrNull ?? next;
          }
          if (next != null) {
            rotated
              ..remove(next)
              ..insert(0, next);
          }
        }
      }
      previous = rotated.first.host;
      try {
        final chunk = await _race(
          track,
          rotated,
          start + bytes.length,
          end,
          job,
          landing: landing,
          probe: probe && round == 0,
          retry: round != 0,
        );
        bytes.add(chunk);
        if (bytes.length == end - start + 1 ||
            (probe && start + bytes.length == track.total)) {
          return bytes.takeBytes();
        }
      } on Exception catch (error) {
        if (direct || (onBytes != null && round >= 1)) rethrow;
        job.check();
        disconnected =
            _steer &&
            (nodes[previous]?.bytes ?? 0) > 0 &&
            (error is SocketException ||
                (error is HttpException && error.uri != null));
      }
      retries++;
    }
    throw const HttpException('Incomplete range');
  }

  Future<int> size(_Track track, {Duration position = Duration.zero}) {
    if (track.probing case final pending?) return pending;
    if (track.total case final size?) return Future.value(size);
    return track.probing = _probeSize(track, position);
  }

  Future<int> _probeSize(_Track track, Duration position) async {
    // Concurrent HEAD and GET share one probe. Either reader may close first.
    final job = _Job();
    jobs.add(job);
    final timer = Timer(const Duration(seconds: 12), job.stop);
    try {
      final urls = _rank(track, true);
      // Use the winning response for both Content-Range and the MP4 header.
      // Leave slots for the other track while both are opening.
      final compact =
          position > Duration.zero && track.nativeRoute(config.hosts) != null;
      final length = compact ? 32 * _kib : _prefixSize;
      track.prefix = await _piece(
        track,
        urls.take(min(max(1, limit ~/ 2), track.audio ? 2 : 3)).toList(),
        0,
        0,
        length - 1,
        job,
        false,
        probe: true,
      );
      // Some long videos need a larger sidx. Extend the checked header
      // without fetching the first half a second time.
      if (compact &&
          track.total! > length &&
          track.segmentStart(position) == null) {
        final rest = await _piece(
          track,
          _rank(track, true),
          0,
          length,
          min(_prefixSize, track.total!) - 1,
          job,
          true,
        );
        track.prefix =
            (BytesBuilder(copy: false)
                  ..add(track.prefix!)
                  ..add(rest))
                .takeBytes();
      }
      track.headerLength = track.prefix!.length;
      return track.total!;
    } finally {
      timer.cancel();
      job.stop();
      jobs.remove(job);
      track.probing = null;
    }
  }

  Future<Uint8List> block(
    _Track track,
    int start,
    int end,
    _Job parent, {
    required bool startup,
  }) async {
    final job = _Job();
    parent.check();
    parent.cancel.add(job.stop);
    final timeout = Timer(const Duration(seconds: 25), job.stop);
    try {
      final urls = _rank(track, startup);
      final length = end - start + 1;
      // Time to first byte matters more than bulk throughput for the
      // decoder's initial range. Reuse a proven route, without a probe.
      if (independent &&
          _adaptive &&
          startup &&
          !track.audio &&
          _start > 0 &&
          length <= _prefixSize &&
          urls.length > 1) {
        final warm = urls.where((u) {
          final node = nodes[u.host];
          return node != null &&
              node.firstByteMs > 0 &&
              node.misses == 0 &&
              now - node.deliveredAt < 15000;
        }).toList();
        int cost(Uri u) {
          final node = nodes[u.host]!;
          // Other active requests don't queue this read if a socket is free.
          if (_steer && node.warm(now) > 0) return node.firstByteMs;
          return node.connectMs + node.firstByteMs * (1 + node.inFlight);
        }

        if (warm.isNotEmpty) {
          final best = warm.reduce((a, b) => cost(a) <= cost(b) ? a : b);
          urls
            ..remove(best)
            ..insert(0, best);
        }
      }
      // Keep the indexed first read on the connection that returned this
      // track's header. Don't wait for a new handshake for every 64 KiB.
      if (startup && start == track.resumeOffset && length <= 512 * _kib) {
        final winner = urls.indexWhere((u) => u.host == track.probeHost);
        if (winner > 0) urls.insert(0, urls.removeAt(winner));
        return await _piece(track, urls, 0, start, end, job, true);
      }
      final available = track.audio ? min(4, limit) : limit;
      final reserve = available < 8 ? 0 : min(8, (available / 8).ceil());
      final slots = now < restrictedUntil || urls.isEmpty
          ? 1
          : (startup ? min(22, available) : available - reserve);
      final spread = (length / min(max(4, urls.length), slots)).ceil();
      final chunk = max(
        64 * _kib,
        min(spread, min(_mib, (_bps * .6 / 65536).floor() * 65536)),
      );
      // A warm CDN connection can serve a larger slice without a new
      // handshake. Limit fan-out while keeping independently retriable ranges.
      final warm = urls.isNotEmpty && (nodes[urls.first.host]?.bytes ?? 0) > 0;
      final automatic =
          warm && onBytes == null && !config.wide && config.connections == 0;
      // A working source can send a short window in one request.
      // The ordered reader already pipelines the next windows. Splitting
      // each again would block delivery on its slowest sub-request.
      final contiguous = automatic && length <= 512 * _kib;
      final lanes = automatic
          ? min(slots, track.audio || contiguous ? 1 : 4)
          : slots;
      final n = min(lanes, max(1, length ~/ chunk));
      if (n == 1) job.prefix = parent.prefix;
      final pieces = await Future.wait([
        for (int i = 0; i < n; i++)
          _piece(
            track,
            urls,
            i,
            start + i * length ~/ n,
            start + (i + 1) * length ~/ n - 1,
            job,
            startup,
          ),
      ], eagerError: true);
      job.check();
      if (pieces.length == 1) return pieces.first;
      final result = BytesBuilder(copy: false);
      pieces.forEach(result.add);
      return result.takeBytes();
    } finally {
      timeout.cancel();
      job.stop();
      parent.cancel.remove(job.stop);
    }
  }
}
