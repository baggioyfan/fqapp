import 'dart:io' show GZipCodec, gzip;
import 'dart:typed_data';

/// WebDAV 同步负载的压缩层。
///
/// 云端同步文件（`fqapp-sync.json` / `progress.json`）都是 JSON，重复结构
/// 很多，gzip 后通常只剩原始体积的 1/5 到 1/10 —— 而坚果云免费账号的每月
/// 上传额度是按字节算的，少传一点就能少触发一次额度耗尽。
///
/// 只对**同步文件**压缩，本机手动导出的备份（`fqapp-backup-*.json`）仍是
/// 可读的明文 JSON。读的时候按 gzip 魔数识别：新版本写出的压缩文件与旧版本
/// 留下的明文 JSON 都能读，旧文件会在下一次写回时平滑换成压缩格式。

const _gzipMagic0 = 0x1f;
const _gzipMagic1 = 0x8b;

/// 是否是 gzip 负载（只看两字节魔数）。
bool isGzipPayload(Uint8List bytes) =>
    bytes.length >= 2 && bytes[0] == _gzipMagic0 && bytes[1] == _gzipMagic1;

/// gzip 压缩。同样的输入产出同样的字节（Dart 的 gzip 头不带时间戳），
/// 所以按字节算的内容指纹 / 截断校验都能照常工作。
Uint8List gzipPayload(Uint8List raw) =>
    Uint8List.fromList(GZipCodec().encode(raw));

/// 把云端取回的负载还原成明文 JSON。
///
/// - 明文（旧版本写入）原样返回；
/// - gzip 则解压，解压过程中按 [maxBytes] 设上限：一个损坏的文件或压缩炸弹
///   不该把内存撑爆，超过上限抛 [FormatException]（调用方据此报「超过上限」）。
Uint8List uncompressPayload(
  Uint8List bytes, {
  required int maxBytes,
  required String tooLargeMessage,
}) {
  if (!isGzipPayload(bytes)) {
    if (bytes.length > maxBytes) throw FormatException(tooLargeMessage);
    return bytes;
  }
  final out = BytesBuilder(copy: false);
  final sink = _BoundedByteSink(out, maxBytes, tooLargeMessage);
  try {
    final decoder = gzip.decoder.startChunkedConversion(sink);
    decoder.add(bytes);
    decoder.close();
  } on FormatException {
    rethrow;
  } on Object {
    throw const FormatException('压缩数据已损坏');
  }
  return out.takeBytes();
}

class _BoundedByteSink implements Sink<List<int>> {
  _BoundedByteSink(this._out, this._maxBytes, this._tooLargeMessage);

  final BytesBuilder _out;
  final int _maxBytes;
  final String _tooLargeMessage;
  int _length = 0;

  @override
  void add(List<int> data) {
    _length += data.length;
    if (_length > _maxBytes) throw FormatException(_tooLargeMessage);
    _out.add(data);
  }

  @override
  void close() {}
}
