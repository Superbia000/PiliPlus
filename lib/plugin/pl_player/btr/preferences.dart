import 'package:PiliPlus/plugin/pl_player/btr/config.dart';
import 'package:PiliPlus/utils/storage.dart';

abstract final class BtrPrefs {
  static const _key = 'btrPlayback';

  static BtrConfig read() {
    final saved = GStorage.setting.get(_key);
    return saved is Map ? BtrConfig.fromJson(saved) : const BtrConfig();
  }

  static Future<void> write(BtrConfig config) =>
      GStorage.setting.put(_key, config.toJson());
}
