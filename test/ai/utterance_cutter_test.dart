import 'dart:typed_data';

import 'package:explore_journal/services/ai/utterance_cutter.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_samples.dart';

void main() {
  late VoiceSamples voice;
  late UtteranceCutter cutter;
  setUp(() {
    voice = VoiceSamples();
    cutter = UtteranceCutter();
  });

  /// 喂进去，返回切出来的每一句，以及切出它时喂到了第几秒。
  List<({Uint8List pcm, double at})> feed(List<double> wave, [int size = 2560]) {
    final out = <({Uint8List pcm, double at})>[];
    var fed = 0;
    for (final chunk in chunks(pcmOf(wave), size)) {
      fed += chunk.length;
      final got = cutter.add(chunk);
      if (got != null) out.add((pcm: got, at: fed / 32000));
    }
    return out;
  }

  double seconds(Uint8List pcm) => pcm.length / 32000;

  test('安静 60 秒后开口：头一个字还在，说完停 0.8 秒就切，只留有声的那段', () {
    final said = pcmOf(voice.speech(3));
    final got = feed([
      ...voice.silence(60),
      for (var i = 0; i < said.length; i += 2)
        ByteData.sublistView(said).getInt16(i, Endian.little) / 32767,
      ...voice.silence(3),
    ]);
    expect(got, hasLength(1));
    expect(got.single.at, inInclusiveRange(63.4, 64.1));
    // 3 秒话加头尾各一点，不带那 60 秒安静。
    expect(seconds(got.single.pcm), inInclusiveRange(2.8, 3.7));
    // 开头半秒的内容一个采样都没丢。
    final head = said.sublist(200, 16000);
    final text = String.fromCharCodes(got.single.pcm);
    expect(text.contains(String.fromCharCodes(head)), isTrue);
  });

  test('麦克风一块给多少都一样：40 毫秒、160 毫秒、不成格的零头', () {
    final wave = [
      ...voice.silence(1),
      ...voice.speech(2),
      ...voice.silence(1.5),
    ];
    final sizes = [
      for (final size in [1280, 5120, 1023])
        () {
          cutter = UtteranceCutter();
          return feed(wave, size).single.pcm.length;
        }()
    ];
    expect(sizes.toSet(), hasLength(1));
  });

  test('一路都是路噪，时大时小，一次也不误触发', () {
    expect(
        feed([
          ...voice.road(40, db: -34),
          ...voice.road(20, db: -26),
          ...voice.road(20, db: -20), // 上了高速
          ...voice.road(20, db: -32),
        ]),
        isEmpty);
  });

  test('在路噪里说话：照样听得出开口，说完一秒左右就切', () {
    final got = feed([
      ...voice.road(8),
      ...mix(voice.road(4), voice.speech(4)),
      ...voice.road(4),
    ]);
    expect(got, hasLength(1));
    expect(got.single.at, inInclusiveRange(12.4, 13.6));
    expect(seconds(got.single.pcm), inInclusiveRange(3.7, 5));
  });

  test('关门、按键这种一下子的声音不算话', () {
    final click = voice.speech(.12, db: -10);
    expect(
        feed([
          for (var i = 0; i < 10; i++) ...[...voice.silence(1.5), ...click]
        ]),
        isEmpty);
  });

  test('不停地说：30 秒先送走一段，接着听', () {
    final got = feed([...voice.silence(1), ...voice.speech(40)]);
    expect(got, hasLength(1));
    expect(seconds(got.single.pcm), closeTo(30, .1));
  });

  test('一句说完接着下一句：重新开始听时不用再认一遍底噪', () {
    feed(voice.road(3));
    cutter.begin();
    // 一开始听就有人说话。
    final got = feed([...mix(voice.road(2), voice.speech(2)), ...voice.road(2)]);
    expect(got, hasLength(1));
    expect(seconds(got.single.pcm), greaterThan(1.7));
  });

  test('切出来的没听出字：门槛抬高；听出来了就恢复', () {
    final murmur = voice.speech(2, db: -42);
    final once = [...voice.road(2, db: -44), ...mix(voice.road(2, db: -44), murmur),
      ...voice.road(2, db: -44)];
    expect(feed(once), hasLength(1));
    for (var i = 0; i < 3; i++) {
      cutter.heard(false);
    }
    expect(feed(once), isEmpty);
    cutter.heard(true);
    expect(feed(once), hasLength(1));
  });
}
