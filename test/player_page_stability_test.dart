import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/player_page.dart';
import 'package:fqapp/services/native_player.dart';
import 'package:fqapp/widgets/video_player_chrome.dart';

import 'support/controlled_player.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({'player_playback_rate': 1.25});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('fqapp/native_player'),
          (call) async => null,
        );
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('fqapp/native_player'),
          null,
        );
  });

  testWidgets(
    'paging waits for the finger to settle before creating a player',
    (tester) async {
      final session = _Session();
      await _mount(tester, session);
      final gesture = await tester.startGesture(const Offset(200, 400));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -650));
      await _flush(tester);
      expect(_chrome(tester).currentIndex, 1);
      expect(session.players, hasLength(1));
      await gesture.moveBy(const Offset(0, -800));
      await _flush(tester);
      expect(_chrome(tester).currentIndex, 2);
      expect(session.players, hasLength(1));
      await gesture.up();
      await tester.pumpAndSettle();
      await _flush(tester);
      expect(session.players, hasLength(2));
      expect(
        session.players.last.calls.first,
        'create:https://example.invalid/3.mp4',
      );
      expect(session.players.last.isPlaying, true);
      expect(session.store.entry?['episodeId'], '3');
    },
  );

  testWidgets('immediate reentry waits for the previous page history save', (
    tester,
  ) async {
    final session = _Session();
    await _mount(tester, session);
    session.players.single.emitPosition(const Duration(seconds: 73));
    final write = session.store.writeGate = Completer<void>();
    addTearDown(() {
      if (!write.isCompleted) write.complete();
    });
    await tester.pumpWidget(const SizedBox.shrink());
    await _flush(tester);
    await tester.pumpWidget(session.app());
    await _flush(tester);
    expect(session.players, hasLength(1));
    write.complete();
    await _flush(tester);
    expect(session.players, hasLength(2));
    expect(session.players.last.position, const Duration(seconds: 73));
    expect(session.players.last.isPlaying, true);
    expect(session.store.entry?['position'], 73);
  });

  testWidgets('a source that finishes in the background starts on foreground', (
    tester,
  ) async {
    final source = Completer<Map<String, dynamic>>();
    final session = _Session(loader: (_) => source.future);
    await _mount(tester, session);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    source.complete(_source('1'));
    await _flush(tester);
    expect(session.players.single.calls, isNot(contains('play')));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flush(tester);
    expect(session.players.single.isPlaying, true);
    await tester.tap(find.byTooltip('暂停'));
    await _flush(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await _flush(tester);
    expect(session.players.single.isPlaying, false);
  });

  testWidgets(
    'backgrounding saves the latest position without waiting for a timer',
    (tester) async {
      final session = _Session();
      await _mount(tester, session);
      session.players.single.emitPosition(const Duration(seconds: 37));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await _flush(tester);
      expect(session.store.entry?['position'], 37);
      expect(session.players.single.isPlaying, false);
    },
  );

  for (final order in [
    ['2', '3', '4'],
    ['4', '2', '3'],
    ['3', 'error:2', '4'],
  ]) {
    testWidgets('only the last selection plays when sources finish $order', (
      tester,
    ) async {
      final sources = {
        for (final id in ['2', '3', '4']) id: Completer<Map<String, dynamic>>(),
      };
      final session = _Session(
        loader: (chapter) =>
            sources[chapter.itemId]?.future ??
            Future.value(_source(chapter.itemId)),
      );
      await _mount(tester, session);
      session.players.single.emitPosition(const Duration(seconds: 41));
      for (final index in [1, 2, 3]) {
        await _choose(tester, index);
      }
      expect(session.requests, ['1', '2', '3', '4']);
      for (final result in order) {
        if (result.startsWith('error:')) {
          sources[result.split(':').last]!.completeError(
            StateError('old request failed'),
          );
        } else {
          sources[result]!.complete(_source(result));
        }
        await _flush(tester);
      }
      expect(session.players, hasLength(2));
      expect(session.players.first.disposed, true);
      expect(
        session.players.last.calls.first,
        'create:https://example.invalid/4.mp4',
      );
      expect(session.players.last.isPlaying, true);
      expect(session.players.last.rate, 1.25);
      expect(_chrome(tester).playingIndex, 3);
      expect(session.store.entry?['episodeId'], '4');
      expect(session.store.entry?['position'], 0);
      expect(
        session.store.writes
            .where((entry) => entry['episodeId'] == '1')
            .last['position'],
        41,
      );
      expect(find.textContaining('old request failed'), findsNothing);
    });
  }

  testWidgets(
    'reversing a pending selection resumes the actual previous episode',
    (tester) async {
      final second = Completer<Map<String, dynamic>>();
      final session = _Session(
        loader: (chapter) => chapter.itemId == '2'
            ? second.future
            : Future.value(_source(chapter.itemId)),
      );
      await _mount(tester, session);
      session.players.single.emitPosition(const Duration(seconds: 54));
      await _choose(tester, 1);
      await _choose(tester, 0);
      expect(session.players, hasLength(2));
      expect(session.players.last.position, const Duration(seconds: 54));
      expect(session.players.last.isPlaying, true);
      second.completeError(StateError('stale source failed'));
      await _flush(tester);
      expect(_chrome(tester).playingIndex, 0);
      expect(find.textContaining('stale source failed'), findsNothing);
    },
  );

  testWidgets(
    'new selections all wait for a detached player to finish releasing',
    (tester) async {
      final release = Completer<void>();
      final first = ControlledNativePlayer(releaseGate: release);
      var created = 0;
      final session = _Session(
        factory: () => created++ == 0 ? first : ControlledNativePlayer(),
      );
      await _mount(tester, session);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await _choose(tester, 1);
      await _choose(tester, 2);
      expect(session.players, hasLength(1));
      expect(first.disposed, true);
      expect(first.calls, isNot(contains('released')));
      release.complete();
      await _flush(tester);
      expect(first.calls, contains('released'));
      expect(session.players, hasLength(2));
      expect(
        session.players.last.calls.first,
        'create:https://example.invalid/3.mp4',
      );
      expect(session.players.last.isPlaying, true);
    },
  );

  // 恢复进度已并入 create（原生 prepare 前定位），装载期能卡住的只剩三处。
  for (final operation in ['create', 'rate', 'play']) {
    testWidgets(
      'switching during $operation never activates the stale player',
      (tester) async {
        final gate = Completer<void>();
        final first = ControlledNativePlayer(
          createGate: operation == 'create' ? gate : null,
          rateGate: operation == 'rate' ? gate : null,
          playGate: operation == 'play' ? gate : null,
        );
        var created = 0;
        final session = _Session(
          store: ControlledReaderStore(entry: {'episode': 0, 'position': 42}),
          factory: () => created++ == 0 ? first : ControlledNativePlayer(),
        );
        await _mount(tester, session);
        addTearDown(() {
          if (!gate.isCompleted) gate.complete();
        });
        await _choose(tester, 2);
        expect(first.disposed, true);
        expect(session.players.last.isPlaying, true);
        gate.complete();
        await _flush(tester);
        expect(first.isPlaying, false);
        if (operation != 'play') expect(first.calls, isNot(contains('play')));
        expect(first.calls.where((call) => call == 'dispose'), hasLength(1));
        expect(_chrome(tester).playingIndex, 2);
        expect(session.store.entry?['episodeId'], '3');
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'leaving during creation releases the candidate and ignores its result',
    (tester) async {
      final gate = Completer<void>();
      final session = _Session(
        factory: () => ControlledNativePlayer(createGate: gate),
      );
      await _mount(tester, session);
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await _flush(tester);
      expect(session.players.single.disposed, true);
      gate.complete();
      await _flush(tester);
      expect(session.players.single.calls, isNot(contains('play')));
      expect(session.store.entry, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a native playback error retries the same episode at its saved position',
    (tester) async {
      final session = _Session();
      await _mount(tester, session);
      session.players.single.emitPosition(const Duration(seconds: 62));
      session.players.single.errors.add(StateError('decode failed'));
      await _flush(tester);
      expect(find.text('播放失败'), findsOneWidget);
      expect(find.textContaining('decode failed'), findsNothing);
      expect(session.players.single.disposed, true);
      await tester.tap(find.widgetWithText(OutlinedButton, '重试'));
      await tester.pump(const Duration(milliseconds: 350));
      await _flush(tester);
      expect(session.players, hasLength(2));
      expect(session.players.last.position, const Duration(seconds: 62));
      expect(session.players.last.isPlaying, true);
      expect(find.textContaining('decode failed'), findsNothing);
    },
  );

  testWidgets('建播放器连续失败两次仍自动换地址，用户看不到失败页', (tester) async {
    var created = 0;
    final session = _Session(
      factory: () =>
          created++ < 2 ? _CreateFailsPlayer() : ControlledNativePlayer(),
    );
    await _mount(tester, session);
    // 自动重试是一条 unawaited 链，逐帧推进直到第三个播放器建起来。
    for (var i = 0; i < 8 && session.players.length < 3; i++) {
      await _flush(tester);
    }
    // create 抛错（CDN 拒了这次取流的典型表现）后必须换地址：403 是这份地址
    // 本身被拒，同一地址重来多少次都是同一个结果。三次尝试 = 三次地址请求。
    expect(session.requests.where((id) => id == '1'), hasLength(3));
    expect(session.players, hasLength(3));
    expect(session.players.first.disposed, isTrue);
    expect(session.players.last.isPlaying, true);
    expect(find.text('播放失败'), findsNothing);
  });

  testWidgets('四次尝试全失败才展示失败页', (tester) async {
    final session = _Session(factory: () => _CreateFailsPlayer());
    await _mount(tester, session);
    for (var i = 0; i < 16 && find.text('播放失败').evaluate().isEmpty; i++) {
      await _flush(tester);
    }
    // 4 次 create = 首次 + 3 次重试，每跳都换一份新地址，所以地址请求 4 次。
    expect(session.players, hasLength(4));
    expect(session.requests.where((id) => id == '1'), hasLength(4));
    expect(find.text('播放失败'), findsOneWidget);
  });

  testWidgets('首帧前取流失败静默换地址重来，不弹失败页', (tester) async {
    // hasFirstFrame: false —— Android 的 create 只建播放器 + prepare() 就返回，
    // CDN 拒了这次取流是之后经 errorStream 冒出来的，那时还没出画面。
    final session = _Session(
      factory: () => ControlledNativePlayer(hasFirstFrame: false),
    );
    await _mount(tester, session);
    expect(session.players, hasLength(1));
    session.players.single.errors.add(
      const NativePlaybackException(
        'Playback failed',
        errorCode: 2004,
        httpStatusCode: 503,
      ),
    );
    for (var i = 0; i < 8 && session.players.length < 2; i++) {
      await _flush(tester);
    }
    expect(session.players, hasLength(2));
    // 5xx 是这份地址被拒（与 403 同理），必须换一份新地址，不能原地重来。
    expect(session.requests.where((id) => id == '1'), hasLength(2));
    expect(session.players.first.disposed, isTrue);
    expect(find.text('播放服务暂时不可用'), findsNothing);
    expect(find.text('播放失败'), findsNothing);
  });

  testWidgets('出过画面之后再失败不静默换地址，直接给失败页', (tester) async {
    final session = _Session();
    await _mount(tester, session);
    expect(session.players.single.firstFrameRendered, isTrue);
    session.players.single.errors.add(
      const NativePlaybackException('Playback failed', errorCode: 2001),
    );
    await _flush(tester);
    // 已经看过的集不该被悄悄从头重来：保住位置，把原因交给用户。
    expect(session.players, hasLength(1));
    expect(session.requests.where((id) => id == '1'), hasLength(1));
    expect(find.text('网络连接异常'), findsOneWidget);
  });

  testWidgets('解码失败不静默换地址，换一份地址也解不出来', (tester) async {
    final session = _Session(
      factory: () => ControlledNativePlayer(hasFirstFrame: false),
    );
    await _mount(tester, session);
    // 3002 = media3 的 DECODING_FORMAT_UNSUPPORTED。这类失败与「这份地址被
    // CDN 拒了」无关，重试只会多拉一次流，还把失败页往后拖几秒。
    session.players.single.errors.add(
      const NativePlaybackException('Decode failed', errorCode: 3002),
    );
    for (var i = 0; i < 8; i++) {
      await _flush(tester);
    }
    expect(session.players, hasLength(1));
    expect(session.requests.where((id) => id == '1'), hasLength(1));
    expect(find.text('视频解析失败'), findsOneWidget);
  });

  testWidgets('首帧前连续失败用尽自动重试后仍落到失败页', (tester) async {
    final session = _Session(
      factory: () => ControlledNativePlayer(hasFirstFrame: false),
    );
    await _mount(tester, session);
    // 闸门是 3 次自动重试 = 初始这次 + 3 个新播放器。每轮喂同一个 503，
    // 能不能新建出播放器就是闸门有没有放行。
    for (var round = 0; round < 3; round++) {
      final before = session.players.length;
      session.players.last.errors.add(_serviceUnavailable);
      for (var i = 0; i < 8 && session.players.length == before; i++) {
        await _flush(tester);
      }
      expect(session.players, hasLength(before + 1));
    }
    session.players.last.errors.add(_serviceUnavailable);
    await _flush(tester);
    // 第 4 次失败不再换地址：不能无限重试，用户得拿到「重试」按钮。
    expect(session.players, hasLength(4));
    expect(session.requests.where((id) => id == '1'), hasLength(4));
    expect(find.text('播放服务暂时不可用'), findsOneWidget);
  });

  testWidgets(
    'a retry superseded by a new selection cannot replace its player',
    (tester) async {
      var attempts = 0;
      final retry = Completer<Map<String, dynamic>>();
      final session = _Session(
        loader: (chapter) {
          if (chapter.itemId != '1') {
            return Future.value(_source(chapter.itemId));
          }
          return attempts++ == 0
              ? Future.error(StateError('source unavailable'))
              : retry.future;
        },
      );
      await _mount(tester, session);
      expect(find.text('播放失败'), findsOneWidget);
      expect(find.textContaining('source unavailable'), findsNothing);
      await tester.tap(find.widgetWithText(OutlinedButton, '重试'));
      await tester.pump(const Duration(milliseconds: 350));
      await _flush(tester);
      expect(session.requests, ['1', '1']);
      await _choose(tester, 3);
      retry.completeError(StateError('stale retry failed'));
      await _flush(tester);
      expect(session.players, hasLength(1));
      expect(
        session.players.single.calls.first,
        'create:https://example.invalid/4.mp4',
      );
      expect(session.players.single.isPlaying, true);
      expect(find.textContaining('stale retry failed'), findsNothing);
    },
  );

  testWidgets(
    'manual selection wins over automatic advance and duplicate completion',
    (tester) async {
      final second = Completer<Map<String, dynamic>>();
      final session = _Session(
        loader: (chapter) => chapter.itemId == '2'
            ? second.future
            : Future.value(_source(chapter.itemId)),
      );
      await _mount(tester, session);
      final first = session.players.single;
      first.emitCompleted();
      first.emitCompleted();
      await _choose(tester, 3);
      second.complete(_source('2'));
      await _flush(tester);
      expect(session.requests, ['1', '2', '4']);
      expect(session.players, hasLength(2));
      expect(_chrome(tester).playingIndex, 3);
      expect(session.store.entry?['episodeId'], '4');
    },
  );

  testWidgets(
    'completion during a cancelled page drag advances after settling',
    (tester) async {
      final session = _Session();
      await _mount(tester, session);
      final gesture = await tester.startGesture(const Offset(200, 400));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -70));
      await _flush(tester);
      session.players.single.emitCompleted();
      expect(session.requests, ['1']);
      await gesture.cancel();
      // Let the page spring settle, then flush native stream cancellation when
      // automatic advance starts. Loading can keep pumpAndSettle animating.
      for (
        var step = 0;
        step < 6 && _chrome(tester).playingIndex != 1;
        step++
      ) {
        await tester.pump(const Duration(milliseconds: 250));
        await _flush(tester);
      }
      expect(session.requests, ['1', '2']);
      expect(_chrome(tester).playingIndex, 1);
      expect(session.players.last.isPlaying, true);
    },
  );

  testWidgets(
    'current selection and first or last episode boundaries do not reload',
    (tester) async {
      final session = _Session();
      await _mount(tester, session);
      for (final index in [-1, 0, 5]) {
        await _choose(tester, index);
      }
      expect(session.requests, ['1']);
      await _choose(tester, 4);
      session.players.last.emitCompleted();
      session.players.last.emitCompleted();
      await _flush(tester);
      expect(session.requests, ['1', '5']);
      expect(_chrome(tester).playingIndex, 4);
      expect(session.players, hasLength(2));
    },
  );

  for (final scenario
      in <({String name, Map<String, dynamic> saved, int milliseconds})>[
        (
          name: 'legacy index',
          saved: {'episode': 0, 'position': 37.5},
          milliseconds: 37500,
        ),
        (
          name: 'matching id after reorder',
          saved: {'episodeId': '1', 'episode': 2, 'position': 37.5},
          milliseconds: 37500,
        ),
        (
          name: 'mismatching id',
          saved: {'episodeId': '2', 'episode': 0, 'position': 37.5},
          milliseconds: 0,
        ),
        (
          name: 'wrong type',
          saved: {'episode': 'broken', 'position': 'broken'},
          milliseconds: 0,
        ),
        (
          name: 'negative position',
          saved: {'episode': 0, 'position': -5},
          milliseconds: 0,
        ),
        (
          name: 'nonfinite position',
          saved: {'episode': 0, 'position': double.nan},
          milliseconds: 0,
        ),
        (
          name: 'completed episode',
          saved: {'episode': 0, 'position': 120},
          milliseconds: 0,
        ),
        (
          name: 'oversized position',
          saved: {'episode': 0, 'position': 1e308},
          milliseconds: 0,
        ),
      ]) {
    testWidgets('resume handles ${scenario.name}', (tester) async {
      final session = _Session(
        store: ControlledReaderStore(entry: scenario.saved),
      );
      await _mount(tester, session);
      expect(session.players.single.isPlaying, true);
      expect(
        session.players.single.position.inMilliseconds,
        scenario.milliseconds,
      );
      expect(session.store.entry?['position'], scenario.milliseconds / 1000);
      expect(find.text('重试'), findsNothing);
    });
  }

  testWidgets(
    'resume position is preserved while native duration is still unknown',
    (tester) async {
      final session = _Session(
        store: ControlledReaderStore(
          entry: {'episode': 0, 'position': 37.5, 'duration': 120},
        ),
        factory: () => ControlledNativePlayer()..totalDuration = Duration.zero,
      );
      await _mount(tester, session);
      expect(session.players.single.position.inMilliseconds, 37500);
      expect(session.store.entry?['position'], 37.5);
      await tester.pumpWidget(const SizedBox.shrink());
      await _flush(tester);
      expect(session.store.entry?['position'], 37.5);
    },
  );

  testWidgets('a failed history write does not stop playback or later saves', (
    tester,
  ) async {
    final store = ControlledReaderStore()..failNextWrite = true;
    final session = _Session(store: store);
    await _mount(tester, session);
    expect(session.players.single.isPlaying, true);
    session.players.single.emitPosition(const Duration(seconds: 44));
    await tester.pump(const Duration(seconds: 2));
    await _flush(tester);
    expect(store.entry?['position'], 44);
    expect(store.entry?['episodeId'], '1');
  });
}

Map<String, dynamic> _source(String id) => {
  'video_url': 'https://example.invalid/$id.mp4',
};

/// CDN 拒了这次取流（403/5xx 同一类：问题在「这份地址」，不在「这次请求」）。
const _serviceUnavailable = NativePlaybackException(
  'Playback failed',
  errorCode: 2004,
  httpStatusCode: 503,
);

VideoPlayerChrome _chrome(WidgetTester tester) =>
    tester.widget<VideoPlayerChrome>(find.byType(VideoPlayerChrome));

Future<void> _choose(WidgetTester tester, int index) async {
  unawaited(_chrome(tester).onSelectEpisode(index));
  await _flush(tester);
}

Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  // Stream cancellation can complete on the real event loop. Keep virtual
  // time bounded while a network/native gate or loading indicator is pending.
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

Future<void> _mount(WidgetTester tester, _Session session) async {
  await tester.binding.setSurfaceSize(const Size(400, 800));
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _flush(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.binding.setSurfaceSize(null);
  });
  await tester.pumpWidget(session.app());
  await _flush(tester);
}

/// 建播放器必失败的假播放器：用来验证 create 失败后会换地址自动重来、并最终
/// 兜到失败页。
class _CreateFailsPlayer extends ControlledNativePlayer {
  @override
  Future<int> create(
    String cdnUrl,
    String keyHex, {
    int? startMs,
    String? decoderOverride,
  }) async {
    calls.add('create:$cdnUrl');
    throw StateError('create failed');
  }
}

class _Session {
  final ControlledReaderStore store;
  final Future<Map<String, dynamic>> Function(Chapter)? loader;
  final ControlledNativePlayer Function()? factory;
  final players = <ControlledNativePlayer>[];
  final requests = <String>[];

  _Session({ControlledReaderStore? store, this.loader, this.factory})
    : store = store ?? ControlledReaderStore();

  Widget app({int startIndex = 0}) => MaterialApp(
    home: PlayerPage(
      bookId: 'stability-book',
      title: '连续播放测试',
      eps: [
        for (var index = 1; index <= 5; index++)
          Chapter(itemId: '$index', title: '第 $index 集', volumeName: ''),
      ],
      startIndex: startIndex,
      historyStore: store,
      contentLoader: (chapter) {
        requests.add(chapter.itemId);
        return loader?.call(chapter) ?? Future.value(_source(chapter.itemId));
      },
      playerFactory: () {
        // 这份用例集假定「2 分钟的已知片长」（完成态续播要按它判是否播完）。
        final player =
            factory?.call() ??
            ControlledNativePlayer(duration: const Duration(minutes: 2));
        players.add(player);
        return player;
      },
    ),
  );
}
