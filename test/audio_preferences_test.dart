import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/audio_extra.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AudioPreferences.instance.resetForTest();
  });

  test('defaults to background playback enabled', () async {
    expect(AudioPreferences.instance.backgroundPlayback.value, true);
    await AudioPreferences.instance.load();
    expect(AudioPreferences.instance.backgroundPlayback.value, true);
  });

  test('loads saved background playback preference when false', () async {
    SharedPreferences.setMockInitialValues({
      'audio_background_playback_enabled': false,
    });
    await AudioPreferences.instance.load();
    expect(AudioPreferences.instance.backgroundPlayback.value, false);
  });

  test('saves and persists background playback preference', () async {
    await AudioPreferences.instance.setBackgroundPlayback(false);
    expect(AudioPreferences.instance.backgroundPlayback.value, false);

    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('audio_background_playback_enabled'), false);

    AudioPreferences.instance.resetForTest();
    await AudioPreferences.instance.load();
    expect(AudioPreferences.instance.backgroundPlayback.value, false);
  });

  // issue #170：1.0.133 把听书默认变速引擎改成 WSOLA（FFmpeg atempo 移植）
  // 后，部分设备一直停在「缓冲中」且没有任何声音；1.0.121 正常。默认先退回
  // 内建 Sonic（1.0.121 的行为），WSOLA 只作为设置里的可选项。
  test('defaults the listen-mode rate engine to the built-in Sonic', () async {
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.builtIn);
    await AudioPreferences.instance.load();
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.builtIn);
  });

  test('keeps WSOLA selectable and persisted for opt-in', () async {
    await AudioPreferences.instance.setRateEngine(AudioRateEngine.wsola);
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.wsola);

    final sp = await SharedPreferences.getInstance();
    expect(sp.getString('audio_rate_engine'), 'wsola');

    AudioPreferences.instance.resetForTest();
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.builtIn);
    await AudioPreferences.instance.load();
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.wsola);
  });

  test('loads and persists the saved rate engine', () async {
    await AudioPreferences.instance.setRateEngine(AudioRateEngine.builtIn);
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.builtIn);

    final sp = await SharedPreferences.getInstance();
    expect(sp.getString('audio_rate_engine'), 'builtIn');

    AudioPreferences.instance.resetForTest();
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.builtIn);
    await AudioPreferences.instance.load();
    expect(AudioPreferences.instance.rateEngine.value, AudioRateEngine.builtIn);
  });

  test(
    'unknown persisted rate engine names fall back to the built-in Sonic',
    () async {
      SharedPreferences.setMockInitialValues({'audio_rate_engine': 'turbo'});
      await AudioPreferences.instance.load();
      expect(
        AudioPreferences.instance.rateEngine.value,
        AudioRateEngine.builtIn,
      );
    },
  );

  test('a concrete default voice persists by id with a title cache', () async {
    final prefs = AudioPreferences.instance;
    await prefs.setDefaultVoice(
      const DefaultVoicePreference.tone(toneId: '1', title: '甜美少女音'),
    );
    const expected = DefaultVoicePreference.tone(toneId: '1', title: '甜美少女音');
    expect(prefs.defaultVoice.value, expected);
    final storage = await SharedPreferences.getInstance();
    final saved = storage.getString('audio_default_listening_voice')!;
    expect(saved, contains('"mode":"tone"'));
    expect(saved, contains('"id":"1"'));
    expect(saved, contains('"title":"甜美少女音"'));

    prefs.resetForTest();
    expect(prefs.defaultVoice.value, const DefaultVoicePreference.automatic());
    await prefs.load();
    expect(prefs.defaultVoice.value, expected);
  });

  test(
    'legacy enum voice values migrate to concrete tone preferences',
    () async {
      const legacy = {
        DefaultListeningVoice.automatic: (id: '', title: ''),
        DefaultListeningVoice.dialogueUpgraded: (id: '96', title: '多角色对话升级版'),
        DefaultListeningVoice.dialogueClassic: (id: '57', title: '多角色对话经典版'),
        DefaultListeningVoice.matureUpgraded: (id: '74', title: '成熟大叔升级版'),
        DefaultListeningVoice.matureClassic: (id: '64', title: '成熟大叔'),
      };
      for (final entry in legacy.entries) {
        SharedPreferences.setMockInitialValues({
          'audio_default_listening_voice': entry.key.name,
        });
        final prefs = AudioPreferences.instance;
        prefs.resetForTest();
        await prefs.load();
        final expected = entry.value.id.isEmpty
            ? const DefaultVoicePreference.automatic()
            : DefaultVoicePreference.tone(
                toneId: entry.value.id,
                title: entry.value.title,
              );
        expect(prefs.defaultVoice.value, expected, reason: entry.key.name);
        final storage = await SharedPreferences.getInstance();
        expect(
          storage.getString('audio_default_listening_voice'),
          expected.toStorageValue(),
          reason: '旧枚举名应迁移写回新格式：${entry.key.name}',
        );
      }
    },
  );

  test(
    'corrupt or non-string voice preference does not abort other loads',
    () async {
      SharedPreferences.setMockInitialValues({
        'audio_default_listening_voice': 42,
        'audio_default_listening_rate': 1.5,
        'audio_background_playback_enabled': false,
        'audio_rate_engine': 'wsola',
        'audio_rate_locked': true,
        'audio_sleep_at_chapter_end': true,
      });
      final prefs = AudioPreferences.instance;
      await prefs.load();
      expect(
        prefs.defaultVoice.value,
        const DefaultVoicePreference.automatic(),
      );
      expect(prefs.defaultRate.value, 1.5);
      expect(prefs.backgroundPlayback.value, false);
      expect(prefs.rateEngine.value, AudioRateEngine.wsola);
      expect(prefs.rateLocked, true);
      expect(prefs.sleepAtChapterEnd, true);
    },
  );

  test(
    'wrongly typed preferences fall back per key and keep loading',
    () async {
      SharedPreferences.setMockInitialValues({
        'audio_default_listening_voice': false,
        'audio_default_listening_rate': 1.75,
        'audio_background_playback_enabled': 'yes',
        'audio_rate_engine': 5,
        'audio_rate_locked': 'true',
        'audio_sleep_at_chapter_end': 1,
        'audio_listen_engine': 7,
      });
      final prefs = AudioPreferences.instance;
      await prefs.load();
      expect(
        prefs.defaultVoice.value,
        const DefaultVoicePreference.automatic(),
      );
      expect(prefs.defaultRate.value, 1.75);
      expect(prefs.backgroundPlayback.value, true);
      expect(prefs.rateEngine.value, AudioRateEngine.builtIn);
      expect(prefs.rateLocked, false);
      expect(prefs.sleepAtChapterEnd, false);
      expect(prefs.listenEngine.value, ListenEngine.smart);
    },
  );

  test('dart and kotlin rate engine names stay in sync', () {
    // Kotlin 侧 AudioRateEngine 用 wireName 逐字解析（BUILT_IN ↔ builtIn），
    // 改一处必须同步另一处。
    expect(AudioRateEngine.values.map((value) => value.name), [
      'wsola',
      'platform',
      'builtIn',
    ]);
  });
}
