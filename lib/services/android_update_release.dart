import 'dart:convert';

// fork 适配：更新检查读本 fork 的 GitHub Release（上游硬编码已改）
const androidRepository = 'baggioyfan/fqapp';
const androidProxy = 'https://v6.gh-proxy.org/';
const androidReleases = 'https://github.com/$androidRepository/releases';
final androidShaPattern = RegExp(r'^[a-f0-9]{40}$');
final androidVersionPattern = RegExp(
  r'^(?:0|[1-9]\d{0,8})(?:\.(?:0|[1-9]\d{0,8})){2}$',
);
final _v2 = RegExp(r'<!-- fqapp-android-v2 ([^\r\n]{1,8192}?) -->');

class AndroidApk {
  const AndroidApk({
    required this.direct,
    required this.digest,
    required this.bytes,
    required this.version,
    required this.code,
    required this.abi,
  });
  final String direct;
  final String digest;
  final int bytes;
  final String version;
  final int code;
  final String abi;
  String get url => '$androidProxy$direct';
  String get sizeLabel => '${(bytes / 1048576).toStringAsFixed(1)} MiB';
}

class AndroidRelease {
  const AndroidRelease(this.ref, this.ancestors, this.apk, this.notes);
  final String ref;
  final Set<String> ancestors;
  final AndroidApk apk;
  final String notes;
  String get version => apk.version;

  static AndroidRelease parse(
    Map<String, dynamic> data,
    bool preview,
    String arch,
  ) {
    final tag = data['tag_name'];
    final assets = data['assets'];
    if (data['draft'] != false ||
        data['prerelease'] != preview ||
        tag is! String ||
        assets is! List ||
        (preview ? tag != 'preview' : !tag.startsWith('v'))) {
      throw const FormatException();
    }
    final body = data['body'] is String ? data['body'] as String : '';
    // Both channels require exactly one V2 manifest, including a pinned ABI digest.
    final match = _v2.allMatches(body).singleOrNull;
    if (match == null || '<!-- fqapp-android-'.allMatches(body).length != 1) {
      throw const FormatException();
    }
    final ancestors = <String>{};
    int? code;
    String? pinnedHash;
    final meta = jsonDecode(match[1]!);
    if (meta is! Map ||
        meta['tag'] != tag ||
        meta['version'] is! String ||
        meta['revision'] is! String ||
        meta['assets'] is! Map ||
        meta['run'] is! String ||
        !RegExp(r'^[1-9]\d{0,17}$').hasMatch(meta['run'])) {
      throw const FormatException();
    }
    final version = meta['version'] as String;
    final ref = meta['revision'] as String;
    final history = meta['parents'];
    if (!androidShaPattern.hasMatch(ref) ||
        (!preview && !tag.startsWith('v$version')) ||
        history is! List ||
        history.length > 65) {
      throw const FormatException();
    }
    for (final parent in history) {
      if (parent is! String ||
          !androidShaPattern.hasMatch(parent) ||
          parent == ref) {
        throw const FormatException();
      }
      ancestors.add(parent);
    }
    // fork 适配：只发 arm64 APK（上游双 ABI 校验收窄）
    for (final abi in ['arm64-v8a']) {
      final info = meta['assets'][abi];
      if (info is! Map ||
          info['code'] is! int ||
          info['code'] <= 0 ||
          info['code'] > 2100000000 ||
          info['sha256'] is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(info['sha256'])) {
        throw const FormatException();
      }
      if (abi == arch) {
        code = info['code'];
        pinnedHash = info['sha256'];
      }
    }
    if (code == null ||
        pinnedHash == null ||
        !androidVersionPattern.hasMatch(version)) {
      throw const FormatException();
    }
    final name = 'fqapp-$tag-$arch.apk';
    final url = '$androidReleases/download/$tag/$name';
    final asset = assets
        .whereType<Map<String, dynamic>>()
        .where((a) => a['name'] == name)
        .singleOrNull;
    final size = asset?['size'];
    final digest = asset?['digest'];
    if (asset?['state'] != 'uploaded' ||
        asset?['browser_download_url'] != url ||
        size is! int ||
        size <= 0 ||
        size > 512 * 1024 * 1024 ||
        digest != 'sha256:$pinnedHash') {
      throw const FormatException();
    }
    final apk = AndroidApk(
      direct: url,
      digest: pinnedHash,
      bytes: size,
      version: version,
      code: code,
      abi: arch,
    );
    return AndroidRelease(
      ref,
      ancestors,
      apk,
      _notes(body.replaceFirst(_v2, '')),
    );
  }

  static String _notes(String body) {
    // The manifest is already validated. Limit human-readable Markdown work
    // independently of the transport limit, especially on older devices.
    final changes = RegExp(
      r"^#{1,6}[ \t]+(?:What's Changed|自上个正式版以来的变更|更新内容|更新日志|主要变化)[：:]?[ \t]*\r?$",
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(body);
    if (changes == null &&
        (body.contains('发布基准提交') || body.contains('SHA256SUMS'))) {
      return '';
    }
    body = body.substring(changes?.end ?? 0);
    if (body.length > 16384) body = String.fromCharCodes(body.runes.take(8192));
    return body
        .split(
          RegExp(
            r'^#{1,6} +(?:New Contributors|贡献者|安装说明|其他平台|构建信息)(?:\s|[：:]|$)|^\*\*Full Changelog',
            caseSensitive: false,
            multiLine: true,
          ),
        )
        .first
        .replaceAll(
          RegExp(
            r"^#{1,6} +What's Changed[ \t]*\r?$",
            multiLine: true,
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll(RegExp(r'^#{1,6} +', multiLine: true), '')
        .replaceAllMapped(
          RegExp(r'!?\[([^\]\n]{1,256})\]\(https?://[^)\n]+\)'),
          (match) => match[1]!,
        )
        .replaceAll(
          RegExp(
            r' by @[\w-]+ in (?:#\d+|https://github\.com/\S+)\s*$',
            multiLine: true,
          ),
          '',
        )
        .replaceAll('**', '')
        .replaceAll('`', '')
        .trim();
  }
}
