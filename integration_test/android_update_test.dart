import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/android_apk_download.dart';
import 'package:fqapp/services/android_update_check.dart';
import 'package:fqapp/services/android_update_platform.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Android 原生身份及无效 APK 拒绝路径', (tester) async {
    final identity = await AndroidUpdatePlatform.identity();
    expect(identity.code, greaterThan(0));
    expect(identity.version, isNotEmpty);
    final cache = await getTemporaryDirectory();
    final directory = await Directory('${cache.path}/apk-updates').create();
    final file = File(
      '${directory.path}/invalid-${DateTime.now().microsecondsSinceEpoch}.apk',
    );
    await file.writeAsString('invalid package');
    addTearDown(() => file.delete());
    // Debug builds fail the local identity check. Official builds reach the
    // Android archive parser. Neither path should prompt for installation.
    await expectLater(
      AndroidUpdatePlatform.install(
        file.path,
        identity.version,
        identity.code,
        'arm64-v8a',
        operationId: AndroidUpdatePlatform.newOperationId(),
      ),
      throwsA(
        isA<PlatformException>().having(
          (e) => e.code,
          'code',
          identity.official ? 'PARSE' : 'PACKAGE',
        ),
      ),
    );
  }, skip: !Platform.isAndroid);

  // Device acceptance: use the official signed release variant built with
  // FQAPP_ANDROID_UPDATES=true and the same FQAPP_BUILD_CHANNEL, FQAPP_BUILD_SHA
  // and FQAPP_BUILD_REPOSITORY defines as CI. Use a disposable test profile
  // with a newer V2 target. FQAPP_TEST_PREVIEW=true selects rolling builds.
  // Set FQAPP_TEST_INSTALL_HANDOFF=settings before granting permission (API 26+),
  // then installer after granting it. This asserts hand-off only. On both ABIs
  // manually cancel, retry and confirm installation; verify version, bookshelf
  // and reading/playback positions after relaunch. Never auto-confirm install.
  const handoff = String.fromEnvironment('FQAPP_TEST_INSTALL_HANDOFF');
  testWidgets('真实更新包可打开授权页面或系统安装器', (tester) async {
    expect(handoff, isIn(['settings', 'installer']));
    final result = await AndroidUpdateCheck().check(
      const bool.fromEnvironment('FQAPP_TEST_PREVIEW'),
    );
    expect(result.apk, isNotNull, reason: result.status.name);
    final apk = result.apk!;
    final file = await AndroidApkDownload().download(apk, progress: (_) {});
    final opened = await AndroidUpdatePlatform.install(
      file.path,
      apk.version,
      apk.code,
      apk.abi,
      operationId: AndroidUpdatePlatform.newOperationId(),
    );
    expect(opened, handoff == 'installer');
  }, skip: !Platform.isAndroid || handoff.isEmpty);
}
