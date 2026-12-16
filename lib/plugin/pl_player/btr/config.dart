// Ported from BTR Desktop. See BTR-LICENSE.
const mainlandHosts = <String>[
  'upos-sz-mirror08ct.bilivideo.com',
  'upos-sz-mirrorhwb.bilivideo.com',
  'upos-sz-mirror08c.bilivideo.com',
  'upos-sz-mirroralib.bilivideo.com',
  'upos-sz-mirrorali.bilivideo.com',
  'upos-sz-mirrorhw.bilivideo.com',
  'upos-sz-mirrorbos.bilivideo.com',
  'upos-sz-mirrorbd.bilivideo.com',
  'upos-sz-mirror14b.bilivideo.com',
  'upos-sz-estgoss.bilivideo.com',
  'upos-sz-mirrorcos.bilivideo.com',
  'upos-sz-mirrorcoso1.bilivideo.com',
];

const overseasHosts = <String>[
  'cn-hk-eq-01-14.bilivideo.com',
  'cn-hk-eq-01-03.bilivideo.com',
  'cn-hk-eq-01-12.bilivideo.com',
  'cn-hk-eq-01-01.bilivideo.com',
  'cn-hk-eq-01-10.bilivideo.com',
  'cn-hk-eq-01-09.bilivideo.com',
  'cn-hk-eq-01-13.bilivideo.com',
  'upos-sz-mirror08h.bilivideo.com',
  'upos-sz-mirrorcosov.bilivideo.com',
  'upos-sz-mirroraliov.bilivideo.com',
];

const defaultHosts = <String>[
  'upos-sz-mirror08ct.bilivideo.com',
  'cn-hk-eq-01-14.bilivideo.com',
  'upos-sz-mirrorhwb.bilivideo.com',
  'cn-hk-eq-01-03.bilivideo.com',
  'upos-sz-mirror08c.bilivideo.com',
  'cn-hk-eq-01-12.bilivideo.com',
  'upos-sz-mirroralib.bilivideo.com',
  'cn-hk-eq-01-01.bilivideo.com',
  'cn-hk-eq-01-10.bilivideo.com',
  'cn-hk-eq-01-09.bilivideo.com',
  'cn-hk-eq-01-13.bilivideo.com',
  'upos-sz-mirror08h.bilivideo.com',
];

final _host = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+bilivideo\.(com|cn|net)$',
);

bool validHost(String host) => host.length <= 253 && _host.hasMatch(host);

class BtrConfig {
  const BtrConfig({
    this.enabled = false,
    this.connections = 0,
    this.hosts = defaultHosts,
    this.wide = false,
    this.audio = true,
    this.preferD3d11 = false,
    this.fit8k = false,
    this.independent = false,
  });

  final bool enabled;
  final int connections;
  final List<String> hosts;
  final bool wide;
  final bool audio;
  final bool preferD3d11;
  final bool fit8k;
  final bool independent;

  factory BtrConfig.fromJson(Map map) {
    final raw = map['hosts'];
    final hosts = raw is List
        ? raw.whereType<String>().where(validHost).toSet().take(32).toList()
        : defaultHosts;
    final count = map['connections'];
    return BtrConfig(
      enabled: map['enabled'] == true,
      audio: map['audio'] != false,
      preferD3d11: map['preferD3d11'] == true && map['fit8k'] != true,
      fit8k: map['fit8k'] == true,
      independent: map['independent'] == true,
      connections: count is int && const [4, 8, 16, 32, 64, 128].contains(count)
          ? count
          : 0,
      hosts: hosts.isEmpty ? defaultHosts : hosts,
      wide:
          map['wide'] == true &&
          hosts.length == defaultHosts.length &&
          hosts.every(defaultHosts.contains),
    );
  }

  Map<String, Object> toJson() => {
    'enabled': enabled,
    'connections': connections,
    'audio': audio,
    'preferD3d11': preferD3d11,
    'fit8k': fit8k,
    'independent': independent,
    'hosts': hosts,
    'wide': wide,
  };
}
