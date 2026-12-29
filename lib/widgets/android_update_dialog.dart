import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/android_apk_cache.dart';
import '../services/android_apk_download.dart';
import '../services/android_update_check.dart';
import '../services/android_update_platform.dart';
import '../services/app_build_info.dart';
import '../services/app_update_models.dart';

class AndroidUpdateDialog extends StatefulWidget {
  const AndroidUpdateDialog({super.key, this.check, this.createDownload});
  final AndroidUpdateCheck? check;
  final AndroidApkDownload Function()? createDownload;

  @override
  State<AndroidUpdateDialog> createState() => _AndroidUpdateDialogState();
}

class _AndroidUpdateDialogState extends State<AndroidUpdateDialog> {
  static const _key = 'android_update_preview';
  late final _check = widget.check ?? AndroidUpdateCheck();
  late bool _preview = _check.channel == 'preview';
  AndroidUpdateResult? _result;
  AndroidApkDownload? _download;
  File? _file;
  double _progress = 0;
  bool _ready = false;
  int? _installId;
  bool get _installing => _installId != null;
  bool _retryDirect = false;
  bool _preferDirect = false;
  bool _stale = false;
  String? _rejectedDigest;
  bool _leaving = false;
  String? _notice;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _preview = prefs.getBool(_key) ?? _preview;
    } on Exception {
      /* Storage unavailable: use the installed channel. */
    }
    if (!mounted || _leaving) return;
    _ready = true;
    await _refresh();
  }

  Future<void> _toggle(bool value) async {
    setState(() {
      _preview = value;
      _ready = false;
    });
    final checking = _refresh();
    var saved = false;
    try {
      saved = await (await SharedPreferences.getInstance()).setBool(
        _key,
        value,
      );
    } on Exception {
      saved = false;
    }
    if (!mounted || _leaving) return;
    setState(() {
      _ready = true;
      if (!saved) _notice = '无法保存渠道选择，本次仍可检查。';
    });
    await checking;
  }

  Future<void> _refresh({bool direct = false}) async {
    final id = ++_generation;
    setState(() {
      _result = null;
      _notice = null;
      _file = null;
      _retryDirect = false;
      _preferDirect = direct;
      _stale = false;
    });
    final result = await _check.check(_preview, direct: direct);
    if (mounted && id == _generation) setState(() => _result = result);
  }

  void _cancel() {
    _leaving = true;
    ++_generation;
    _check.cancel();
    _download?.cancel();
    final id = _installId;
    _installId = null;
    if (id != null) unawaited(AndroidUpdatePlatform.cancelInstall(id));
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  Future<void> _fetch(AndroidApk apk, {bool direct = false}) async {
    if (_download != null || _leaving) return;
    final task = widget.createDownload?.call() ?? AndroidApkDownload();
    setState(() {
      _download = task;
      _preferDirect = direct;
      _progress = 0;
      _notice = null;
    });
    try {
      final file = await task.download(
        apk,
        direct: direct,
        progress: (value) {
          if (mounted && !_leaving && task == _download) {
            setState(() => _progress = value);
          }
        },
      );
      if (!mounted || _leaving || task != _download) return;
      _file = file;
      _notice = '文件大小和 SHA-256 校验通过。安装前会核对签名、包名、版本和架构。';
    } on Exception catch (error) {
      if (!mounted || _leaving || task != _download) return;
      final reason = AndroidDownloadFailure.from(error);
      _stale = {
        AndroidDownloadFailure.integrity,
        AndroidDownloadFailure.assetChanged,
      }.contains(reason);
      _retryDirect =
          !direct &&
          {
            AndroidDownloadFailure.network,
            AndroidDownloadFailure.timeout,
          }.contains(reason);
      _notice = switch (reason) {
        AndroidDownloadFailure.busy => '上次下载或安装尚未结束，请稍后重试。',
        AndroidDownloadFailure.timeout =>
          direct ? '直连下载超时，请重试。' : '下载超时，请重试或使用官方直连。',
        AndroidDownloadFailure.network =>
          direct ? '直连下载失败，请检查网络。' : '下载失败，请检查网络或尝试官方直连。',
        AndroidDownloadFailure.integrity => '文件校验失败，请直连重新检查。',
        AndroidDownloadFailure.assetChanged => '安装包已移除或更新，请直连重新检查。',
        AndroidDownloadFailure.insufficientStorage => '可用空间不足，请清理存储或等待上次安装结束。',
        AndroidDownloadFailure.fileSystem => '无法写入缓存，请稍后重试。',
        AndroidDownloadFailure.cancelled => '下载已取消。',
        AndroidDownloadFailure.unexpected => '下载任务异常结束，请重试。',
      };
    } finally {
      if (mounted && !_leaving && task == _download) {
        setState(() => _download = null);
      }
    }
  }

  Future<void> _install(AndroidApk apk) async {
    if (_installing || _leaving) return;
    final file = _file;
    if (file == null) return;
    final id = AndroidUpdatePlatform.newOperationId();
    setState(() {
      _installId = id;
      _notice = '正在检查安装包并准备系统安装器…';
    });
    try {
      final opened = await AndroidUpdatePlatform.install(
        file.path,
        apk.version,
        apk.code,
        apk.abi,
        operationId: id,
      );
      _notice = opened ? '已交给系统安装器，请按系统提示确认。' : '请允许安装来自本应用的更新，返回后再次点击安装。';
    } on PlatformException catch (error) {
      _notice = error.message ?? '安装失败，请查看发布页。';
      if (error.code == 'MISSING') _file = null;
      const incompatible = {'SIGNATURE', 'PACKAGE', 'ABI'};
      if (incompatible.contains(error.code) ||
          {'PARSE', 'IO', 'VERSION'}.contains(error.code)) {
        _file = null;
        _rejectedDigest = incompatible.contains(error.code) ? apk.digest : null;
        _stale = error.code == 'VERSION';
        _retryDirect = !_preferDirect && _rejectedDigest == null && !_stale;
        if (!_stale) {
          final cleared = await AndroidApkCache.invalidate(file);
          if (_rejectedDigest == null &&
              (cleared == ApkInvalidation.protected ||
                  cleared == ApkInvalidation.failed)) {
            _retryDirect = false;
            _file = file;
            _notice = cleared == ApkInvalidation.protected
                ? '安装包正在使用，请稍后重试安装。'
                : '无法清理缓存，请重试安装或清理应用缓存。';
          }
        }
      }
    } on TimeoutException {
      _notice = '安装准备超时，请重试。';
    } on Exception {
      _notice = '无法打开安装器，请查看发布页。';
    } finally {
      if (mounted && !_leaving && _installId == id) {
        setState(() => _installId = null);
      }
    }
  }

  String _message(AndroidUpdateResult result) {
    if (_stale) return '请重新检查当前发布版本。';
    if (result.freshnessUnknown) return '无法直连确认最新版本，请稍后重试。';
    final apk = result.apk;
    final retry = result.retryAt;
    return switch (result.status) {
      UpdateStatus.available =>
        apk == null
            ? '没有可验证的匹配安装包，请查看发布页。'
            : '${apk.abi} · ${apk.sizeLabel}\n${_preferDirect ? '通过 GitHub 直连下载。' : '默认通过 v6.gh-proxy.org 下载。'}',
      UpdateStatus.current => '已是最新版本',
      UpdateStatus.behind => '当前构建较新，建议保留当前版本。',
      UpdateStatus.unverified =>
        result.target.isEmpty ? '没有可验证的更新清单，请查看发布页。' : '无法确认提交先后，请查看发布页。',
      UpdateStatus.rateLimited =>
        retry == null
            ? '请求过于频繁，请稍后再试。'
            : '请求受限，请于 ${retry.toString().split('.').first} 后重试。',
      UpdateStatus.unsupported => '当前安装包的渠道、签名或架构不支持官方覆盖更新。请使用原发布渠道。',
      UpdateStatus.unavailable => '无法获取更新信息，请检查网络或查看发布页。',
    };
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final rejected =
        _rejectedDigest != null && _rejectedDigest == result?.apk?.digest;
    final apk = rejected || _stale ? null : result?.apk;
    final busy = _download != null || _installing;
    return PopScope<String>(
      canPop: !_installing,
      onPopInvokedWithResult: (popped, _) {
        if (popped) _cancel();
      },
      child: AlertDialog(
        scrollable: true,
        title: Text(
          _stale
              ? '更新包已变化'
              : result?.status == UpdateStatus.available
              ? '发现新版本 ${result!.target}'
              : '检查更新',
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('当前版本：${AppBuildInfo.label}'),
            if (_check.channel == 'preview' && !_preview)
              const Text('当前安装的是预览版。关闭后只检查后续正式版，不会自动切换或降级。'),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('接收预览版'),
              subtitle: Text(_preview ? '检查滚动预览版，可能不稳定' : '只检查正式版'),
              value: _preview,
              onChanged: !_ready || busy ? null : _toggle,
            ),
            if (result == null)
              const LinearProgressIndicator()
            else ...[
              if (result.target.isNotEmpty &&
                  result.status != UpdateStatus.available)
                Text('发布版本：${result.target}'),
              Text(rejected ? '此安装包未通过系统校验，请直连重新检查或查看发布页。' : _message(result)),
              if (_download != null) ...[
                LinearProgressIndicator(value: _progress),
                Text(
                  _progress == 1
                      ? '正在校验文件…'
                      : '下载中 ${(_progress * 100).floor()}%',
                ),
              ],
              if (_notice != null) Text(_notice!),
              if (!busy && _retryDirect && _file == null && apk != null)
                TextButton(
                  onPressed: () => _fetch(apk, direct: true),
                  child: const Text('官方直连下载'),
                ),
              if (!busy && result.status != UpdateStatus.unsupported)
                TextButton(
                  onPressed: () => _refresh(direct: true),
                  child: const Text('直连重新检查'),
                ),
              if (result.status == UpdateStatus.available &&
                  result.notes.isNotEmpty)
                Text(
                  result.notes.length > 1200
                      ? '${result.notes.characters.take(1200)}…'
                      : result.notes,
                ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: _installing ? null : () => Navigator.pop(context),
            child: Text(_download == null ? '关闭' : '取消下载'),
          ),
          if (!busy)
            TextButton(
              onPressed: () => Navigator.pop(
                context,
                AndroidUpdateCheck.releasePage(_preview),
              ),
              child: const Text('查看发布页'),
            ),
          if (!busy && apk != null)
            FilledButton(
              onPressed: () => _file == null
                  ? _fetch(apk, direct: _preferDirect)
                  : _install(apk),
              child: Text(
                _file != null
                    ? '安装更新'
                    : _preferDirect
                    ? '官方直连下载'
                    : '下载 APK',
              ),
            ),
        ],
      ),
    );
  }
}
