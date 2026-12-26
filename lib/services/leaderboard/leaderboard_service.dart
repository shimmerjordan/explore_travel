import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../data/iso_country_areas.dart';
import 'leaderboard_model.dart';

/// 本机的排行榜：每人一份成绩，服务器、队友、备份给的都往这里合。
///
/// 收一份成绩要过这几关：
///   * 签名对得上；
///   * 一个编号认准第一次见到的公钥，换了的不收；
///   * 签得比手上那份晚。比的是时间，不是大小：重算之后变小了也得能换上；
///   * 时间没有比现在晚一天以上，不然它会一直压着后来的。服务器也是这么定的。
///
/// 存在 `<documents>/leaderboard/entries.jsonl`，一行一份。网页版没有文件可写，只放在
/// 内存里，每次打开随云同步带来。
class LeaderboardService {
  LeaderboardService(
      {Future<Directory> Function() documents =
          getApplicationDocumentsDirectory})
      : _documents = documents;

  final Future<Directory> Function() _documents;

  static const Duration maxFutureSkew = Duration(hours: 24);

  final _alg = Ed25519();
  final Map<String, LeaderboardEntry> _entries = {};

  final _entriesCtrl =
      StreamController<List<LeaderboardEntry>>.broadcast();
  Stream<List<LeaderboardEntry>> get watch => _entriesCtrl.stream;
  List<LeaderboardEntry> get current => _entries.values.toList();

  LeaderboardEntry? operator [](String peerId) => _entries[peerId];

  Future<void>? _loading;

  /// 读出上次存下的。别的方法都先等它：没读完就存盘，会把还没读到的那些人抹掉。
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    if (kIsWeb) return;
    try {
      final f = await _path();
      if (!await f.exists()) return;
      // 断电可能把最后一个字切成两半，只该坏那一行。
      final text = utf8.decode(await f.readAsBytes(), allowMalformed: true);
      for (final line in const LineSplitter().convert(text)) {
        if (line.trim().isEmpty) continue;
        try {
          final e = LeaderboardEntry.fromJson(
              jsonDecode(line) as Map<String, dynamic>);
          // 收下的时候验过签名了，几百个签名每次启动重验一遍要好几百毫秒。
          final had = _entries[e.peerId];
          if (had == null || e.statsAt.isAfter(had.statsAt)) {
            _entries[e.peerId] = e;
          }
        } catch (e) {
          debugPrint('[Leaderboard] skipping bad line: $e');
        }
      }
      _entriesCtrl.add(current);
    } catch (e) {
      debugPrint('[Leaderboard] load failed: $e');
    }
  }

  Future<File> _path() async =>
      File(p.join((await _documents()).path, 'leaderboard', 'entries.jsonl'));

  /// Generate an Ed25519 keypair. Returns (privateBase64, publicBase64).
  /// Caller should stash both in [AppSettings].
  Future<({String privateKey, String publicKey})> generateKeyPair() async {
    final kp = await _alg.newKeyPair();
    final priv = await kp.extractPrivateKeyBytes();
    final pub = await kp.extractPublicKey();
    return (
      privateKey: base64.encode(priv),
      publicKey: base64.encode(pub.bytes),
    );
  }

  /// Sign [entry] with [privateKeyB64]. Returns a new entry with
  /// `signature` populated.
  Future<LeaderboardEntry> sign(
      LeaderboardEntry entry, String privateKeyB64) async {
    final priv = base64.decode(privateKeyB64);
    final kp = await _alg.newKeyPairFromSeed(priv);
    final sig = await _alg.sign(entry.canonicalBytes(), keyPair: kp);
    return entry.copyWith(signature: base64.encode(sig.bytes));
  }

  Future<bool> verify(LeaderboardEntry entry) async {
    if (entry.signature.isEmpty || entry.publicKey.isEmpty) return false;
    try {
      final sig = Signature(
        base64.decode(entry.signature),
        publicKey: SimplePublicKey(
          base64.decode(entry.publicKey),
          type: KeyPairType.ed25519,
        ),
      );
      return await _alg.verify(entry.canonicalBytes(), signature: sig);
    } catch (e) {
      debugPrint('[Leaderboard] verify error: $e');
      return false;
    }
  }

  /// 把自己的成绩签好名放上去，返回榜上现在的那份。
  ///
  /// 和榜上的一样就不动：重新签一次，看榜的每个人就得把它重新下一遍。
  Future<LeaderboardEntry> publishSelf({
    required String peerId,
    required String publicKeyB64,
    required String privateKeyB64,
    required String displayName,
    required String avatarBase64,
    required double km2,
  }) async {
    await load();
    // 迷雾相同的两台设备，加的先后不一样，末几位就会对不上。留到平方米。
    final area = (km2 * 1e6).round() / 1e6;
    final now = DateTime.now().millisecondsSinceEpoch;
    LeaderboardEntry at(int ms) => LeaderboardEntry(
          peerId: peerId,
          publicKey: publicKeyB64,
          displayName: displayName,
          avatarBase64: avatarBase64,
          globalKm2: area,
          globalPercent: (area / kEarthAreaKm2).clamp(0.0, 1.0),
          monthKm2: const {},
          // 只到毫秒：网页版里的时间存不下更细的，拿回来就验不过了。
          statsAt: DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true),
          signature: '',
        );

    var stamp = now;
    final old = _entries[peerId];
    if (old != null) {
      final prev = old.statsAt.millisecondsSinceEpoch;
      // 车机刚开机时表可能还停在几年以后，那时候签的谁也不收，不用理它。
      if (prev <= now + maxFutureSkew.inMilliseconds) {
        if (listEquals(at(prev).canonicalBytes(), old.canonicalBytes())) {
          return old;
        }
        // 自己另一台设备的表可能快一点，得签得比它晚才换得上。
        stamp = math.max(now, prev + 1);
      }
    }
    final signed = await sign(at(stamp), privateKeyB64);
    _entries[peerId] = signed;
    await _changed();
    return signed;
  }

  /// Merge a batch of entries received from a peer / backup / server.
  /// Returns the number of entries that actually changed local state.
  Future<int> mergeBatch(List<LeaderboardEntry> incoming) async {
    await load();
    var changed = 0;
    for (final e in incoming) {
      if (!wants(e) || !await verify(e)) continue;
      // 验签要一会儿，这当口可能又来了更新的。
      if (!wants(e)) continue;
      _entries[e.peerId] = e;
      changed++;
    }
    if (changed > 0) await _changed();
    return changed;
  }

  /// 除了签名，[e] 是不是该收。
  bool wants(LeaderboardEntry e) {
    if (e.peerId.isEmpty) return false;
    if (e.statsAt.isAfter(DateTime.now().add(maxFutureSkew))) return false;
    final had = _entries[e.peerId];
    return had == null ||
        (had.publicKey == e.publicKey && e.statsAt.isAfter(had.statsAt));
  }

  bool _dirty = false;
  Future<void> _saving = Future.value();

  Future<void> _changed() {
    _entriesCtrl.add(current);
    if (kIsWeb) return Future.value();
    _dirty = true;
    return _saving = _saving.then((_) => _save());
  }

  /// 排着队写；前面那次已经带上的，后面的就不用再写。先写在旁边再改名，断电不会剩下
  /// 半个文件。
  Future<void> _save() async {
    if (!_dirty) return;
    _dirty = false;
    try {
      final f = await _path();
      await f.parent.create(recursive: true);
      final part = File('${f.path}.part');
      await part.writeAsString(
          [for (final e in _entries.values) '${jsonEncode(e.toJson())}\n'].join(),
          flush: true);
      await part.rename(f.path);
    } catch (e) {
      // 内存里的还在，下次有变化再一起存。
      _dirty = true;
      debugPrint('[Leaderboard] save failed: $e');
    }
  }

  /// All current entries as a list of maps, for the backup export.
  List<Map<String, dynamic>> toExportList() =>
      _entries.values.map((e) => e.toJson()).toList();
}
