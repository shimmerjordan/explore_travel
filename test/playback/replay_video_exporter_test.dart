import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:explore_journal/services/playback/replay_video_exporter.dart';

class _FakeSink implements VideoSink {
  int? width, height, fps;
  String? path;
  final frames = <Uint8List>[];
  var finished = false;

  @override
  Future<void> start(
      {required int width,
      required int height,
      required int fps,
      required String path}) async {
    this.width = width;
    this.height = height;
    this.fps = fps;
    this.path = path;
    File(path).writeAsStringSync('半截');
  }

  /// 第几帧开始编码器出错。
  int? breaksAt;

  @override
  Future<void> addFrame(Uint8List rgba) async {
    if (frames.length == breaksAt) throw StateError('编码器坏了');
    frames.add(rgba);
  }

  @override
  Future<void> finish() async {
    if (breaksAt != null) throw StateError('编码器坏了');
    finished = true;
  }
}

RawFrame solid(int w, int h, int v) =>
    RawFrame(w, h, Uint8List(w * h * 4)..fillRange(0, w * h * 4, v));

void main() {
  group('ExportPlan', () {
    test('frame count and linear timeline mapping', () {
      const plan = ExportPlan(fps: 30, videoDuration: Duration(seconds: 10));
      expect(plan.frameCount, 300);
      const total = Duration(hours: 3);
      expect(plan.virtualTimeOfFrame(0, total), Duration.zero);
      expect(plan.virtualTimeOfFrame(299, total), total);
      expect(plan.virtualTimeOfFrame(150, total).inSeconds,
          closeTo(total.inSeconds / 2, 40));
    });
  });

  group('cropRgba', () {
    test('top-left crop keeps rows intact', () {
      // 3×2 source, pixel value = x + 10*y
      final src = Uint8List(3 * 2 * 4);
      for (var y = 0; y < 2; y++) {
        for (var x = 0; x < 3; x++) {
          final o = (y * 3 + x) * 4;
          src.fillRange(o, o + 4, x + 10 * y);
        }
      }
      final out = cropRgba(src, 3, 2, 2, 2);
      expect(out.length, 2 * 2 * 4);
      expect(out[0], 0);
      expect(out[4], 1);
      expect(out[8], 10);
      expect(out[12], 11);
    });

    test('same size returns the source buffer', () {
      final src = Uint8List(16);
      expect(identical(cropRgba(src, 2, 2, 2, 2), src), isTrue);
    });

    test('refuses to grow', () {
      expect(() => cropRgba(Uint8List(16), 2, 2, 4, 2), throwsArgumentError);
    });
  });

  group('ReplayVideoExporter.run', () {
    late Directory dir;
    late File out;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('replay_export');
      out = File('${dir.path}/x.mp4');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<bool> run(_FakeSink sink, FrameCapture capture,
            {bool Function()? isCancelled, void Function(double)? onProgress}) =>
        ReplayVideoExporter().run(
          timelineTotal: const Duration(minutes: 10),
          plan: const ExportPlan(fps: 10, videoDuration: Duration(seconds: 1)),
          capture: capture,
          sink: sink,
          outputPath: out.path,
          isCancelled: isCancelled,
          onProgress: onProgress,
        );

    test('odd capture → even output, every frame written, progress to 1',
        () async {
      final sink = _FakeSink();
      final asked = <Duration>[];
      final progress = <double>[];
      final ok = await run(sink, (t) async {
        asked.add(t);
        return solid(7, 5, asked.length);
      }, onProgress: progress.add);
      expect(ok, isTrue);
      expect(out.existsSync(), isTrue);
      expect((sink.width, sink.height, sink.fps), (6, 4, 10));
      expect(sink.frames, hasLength(10));
      expect(sink.frames.first.length, 6 * 4 * 4);
      expect(sink.finished, isTrue);
      expect(asked.first, Duration.zero);
      expect(asked.last, const Duration(minutes: 10));
      expect(progress.last, 1.0);
      expect(progress, orderedEquals([...progress]..sort()));
    });

    test('中途取消、离开页面：编码器关掉，不留半截文件', () async {
      var n = 0;
      final cancelled = _FakeSink();
      expect(
          await run(cancelled, (_) async => solid(4, 4, ++n),
              isCancelled: () => n >= 5),
          isFalse);
      expect(cancelled.frames, hasLength(5));
      expect(cancelled.finished, isTrue);
      expect(out.existsSync(), isFalse);

      n = 0;
      final left = _FakeSink();
      expect(await run(left, (_) async => ++n > 3 ? null : solid(4, 4, n)),
          isFalse);
      expect(left.finished, isTrue);
      expect(out.existsSync(), isFalse);
    });

    test('编码器出错：错误照样抛出来，也不留半截文件', () async {
      final sink = _FakeSink()..breaksAt = 4;
      await expectLater(run(sink, (_) async => solid(4, 4, 1)),
          throwsA(isA<StateError>()));
      expect(out.existsSync(), isFalse);
    });

    test('一帧都没画出来就不会打开编码器', () async {
      final sink = _FakeSink();
      expect(await run(sink, (_) async => null), isFalse);
      expect(sink.path, isNull);
      expect(sink.finished, isFalse);
    });
  });
}
